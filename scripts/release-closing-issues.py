#!/usr/bin/env python3
"""List, or add to a release PR, the issues that the develop PRs it ships say they close.

GitHub closes an issue from "Closes #N" only when the PR merges into the
default branch (main). Fixes land on develop, and the squash commit there drops
the PR body, so those issues stay open after the release ships. This script
takes the develop PRs whose merge commit is on the release head but not on
main (`git rev-list MAIN..HEAD`), reads their bodies for closing keywords
(close, closes, closed, fix, fixes, fixed, resolve, resolves, resolved, any
case) followed on the same line by `#N`, `<this repo>#N` or this repo's issue
URL, drops issues that are already closed or are PRs, and prints one
"Closes #N" line per issue. A hotfix cut from main carries no develop PRs, so
it gets none; a develop PR merged after the release branch was cut waits for
the release that contains it.

  release-closing-issues.py --repo OWNER/NAME                    # next release: HEAD=origin/develop
  release-closing-issues.py --repo OWNER/NAME --head origin/release/3.5.0
  release-closing-issues.py --repo OWNER/NAME --pr 2001          # write into release PR #2001

With --pr the head is the PR's head commit, and the lines go in a marked
section at the end of the PR body, replaced on every run, so the edit is
idempotent. A PR whose head is not release/* or hotfix/* is left alone. Run it
in a clone that has MAIN and HEAD (full history). Needs the GitHub CLI (`gh`)
with read access to PRs and issues, and write access to PRs for --pr.

Exit codes: 0 done, 1 a gh or git call failed.
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
import tempfile
from datetime import date, timedelta

MARK_START = "<!-- release-closing-issues:start -->"
MARK_END = "<!-- release-closing-issues:end -->"
HEADING = "### Issues fixed on develop"
RELEASE_HEAD = re.compile(r"^(release|hotfix)/")
KEYWORD = r"(?<![\w-])(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\b:?[ \t]+"


def closing_refs(body: str | None, repo: str) -> list[int]:
    """Issue numbers that `body` closes in `repo`, in first-seen order."""
    if not body:
        return []
    owner_repo = re.escape(repo)
    target = (rf"(?:#(\d+)|{owner_repo}#(\d+)"
              rf"|https://github\.com/{owner_repo}/issues/(\d+))(?![\w/])")
    seen: list[int] = []
    for m in re.finditer(KEYWORD + target, body, re.IGNORECASE):
        n = int(next(g for g in m.groups() if g))
        if n not in seen:
            seen.append(n)
    return seen


def issues_to_close(prs: list[dict], lookup, repo: str):
    """([(issue, [PRs that close it])] for open issues, sorted; [issues that could
    not be read]). `lookup(n)` returns {"state", "is_pr"} or None."""
    by_issue: dict[int, list[int]] = {}
    for pr in prs:
        for n in closing_refs(pr.get("body"), repo):
            by_issue.setdefault(n, [])
            if pr["number"] not in by_issue[n]:
                by_issue[n].append(pr["number"])
    found, unread = [], []
    for n in sorted(by_issue):
        info = lookup(n)
        if info is None:
            unread.append(n)
        elif not info["is_pr"] and info["state"] == "OPEN":
            found.append((n, sorted(by_issue[n])))
    return found, unread


def prs_on_head(prs: list[dict], commits: set[str]) -> list[dict]:
    """The PRs whose merge commit is one of `commits` (on HEAD, not on MAIN)."""
    return [p for p in prs if ((p.get("mergeCommit") or {}).get("oid") or "") in commits]


def with_closing_lines(body: str, found: list[tuple[int, list[int]]]) -> str:
    """`body` with the marked section replaced by one line per issue (or removed)."""
    text = (body or "").replace("\r\n", "\n")
    base = re.sub(rf"\n*{re.escape(MARK_START)}.*?{re.escape(MARK_END)}\n*", "\n",
                  text, flags=re.S).rstrip("\n")
    if not found:
        return base + "\n"
    lines = "\n".join(f"Closes #{n} (from {', '.join(f'#{p}' for p in prs)})"
                      for n, prs in found)
    return f"{base}\n\n{MARK_START}\n{HEADING}\n{lines}\n{MARK_END}\n"


def git(*args: str) -> str:
    r = subprocess.run(["git", *args], capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"git {' '.join(args)} failed: {r.stderr.strip()}")
    return r.stdout


class GitHub:
    def __init__(self, repo: str):
        self.repo = repo
        self.owner, self.name = repo.split("/", 1)

    def _gh(self, *args: str) -> str:
        r = subprocess.run(["gh", *args], capture_output=True, text=True)
        if r.returncode != 0:
            raise RuntimeError(f"gh {' '.join(args[:2])} failed: {r.stderr.strip()}")
        return r.stdout

    def merged_develop_prs(self, since: str) -> list[dict]:
        return json.loads(self._gh(
            "pr", "list", "--repo", self.repo, "--base", "develop", "--state", "merged",
            "--limit", "1000", "--search", f"merged:>={since}",
            "--json", "number,body,mergeCommit"))

    def issue(self, n: int) -> dict | None:
        query = ("query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,"
                 "name:$name){issueOrPullRequest(number:$number){__typename "
                 "... on Issue{state} ... on PullRequest{state}}}}")
        try:
            data = json.loads(self._gh("api", "graphql", "-f", f"query={query}",
                                       "-F", f"owner={self.owner}", "-F", f"name={self.name}",
                                       "-F", f"number={n}"))
        except RuntimeError:
            return None
        node = ((data.get("data") or {}).get("repository") or {}).get("issueOrPullRequest")
        if not node:
            return None
        return {"state": node.get("state"), "is_pr": node.get("__typename") == "PullRequest"}

    def pr(self, n: str) -> dict:
        return json.loads(self._gh("pr", "view", n, "--repo", self.repo, "--json",
                                   "body,baseRefName,headRefName,headRefOid"))

    def set_body(self, n: str, body: str) -> None:
        with tempfile.NamedTemporaryFile("w", suffix=".md", delete=False) as f:
            f.write(body)
        self._gh("pr", "edit", n, "--repo", self.repo, "--body-file", f.name)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--repo", required=True, help="OWNER/NAME")
    ap.add_argument("--pr", help="release PR into main whose body gets the lines")
    ap.add_argument("--head", help="commit the release ships (default: the PR head, "
                                   "else origin/develop)")
    ap.add_argument("--main", default="origin/main", help="default-branch ref (origin/main)")
    args = ap.parse_args(argv)
    gh = GitHub(args.repo)
    try:
        release_pr = None
        head = args.head or "origin/develop"
        if args.pr:
            release_pr = gh.pr(args.pr)
            if not RELEASE_HEAD.match(release_pr.get("headRefName", "")):
                print(f"#{args.pr} is from {release_pr.get('headRefName')!r}, not a release or "
                      "hotfix branch; nothing to do.")
                return 0
            head = args.head or release_pr["headRefOid"]
        log = git("log", "--format=%H %cs", f"{args.main}..{head}").split("\n")
        dated = [line.split() for line in log if line.strip()]
        commits = {oid for oid, _ in dated}
        prs = []
        if dated:
            # The oldest commit on HEAD and not on MAIN bounds the search; the
            # merge base does not, because merging main into develop moves it
            # past develop commits that main still lacks. A day of slack covers
            # the time-zone gap between the commit date and the merge date.
            oldest = min(date.fromisoformat(d) for _, d in dated) - timedelta(days=1)
            prs = prs_on_head(gh.merged_develop_prs(oldest.isoformat()), commits)
        found, unread = issues_to_close(prs, gh.issue, args.repo)
    except RuntimeError as e:
        print(f"release-closing-issues: {e}", file=sys.stderr)
        return 1

    print(f"{len(prs)} develop PR(s) on {head} and not on {args.main}; "
          f"{len(found)} open issue(s) to close:")
    for n, sources in found:
        print(f"  Closes #{n} (from {', '.join(f'#{p}' for p in sources)})")
    for n in unread:
        print(f"  warning: could not read #{n}; it is left out", file=sys.stderr)
    if release_pr is not None:
        old = (release_pr.get("body") or "").replace("\r\n", "\n")
        new_body = with_closing_lines(old, found)
        if new_body.rstrip("\n") == old.rstrip("\n"):
            print(f"#{args.pr} body is already up to date.")
            return 0
        try:
            gh.set_body(args.pr, new_body)
        except RuntimeError as e:
            print(f"release-closing-issues: {e}", file=sys.stderr)
            return 1
        print(f"#{args.pr} body updated.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
