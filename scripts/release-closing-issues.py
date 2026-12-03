#!/usr/bin/env python3
"""List, or add to a release PR, the issues that develop PRs say they close.

GitHub closes an issue from "Closes #N" only when the PR merges into the
default branch (main). Fixes land on develop, and the squash commit there drops
the PR body, so those issues stay open after the release ships. This script
reads the bodies of PRs merged into develop since the last release/* or
hotfix/* merge into main, collects every closing keyword (close, closes,
closed, fix, fixes, fixed, resolve, resolves, resolved, case-insensitive)
followed by `#N`, `<this repo>#N` or this repo's issue URL, drops issues that
are already closed or are PRs, and prints one "Closes #N" line per issue.

  release-closing-issues.py --repo OWNER/NAME            # print the list
  release-closing-issues.py --repo OWNER/NAME --pr 2001  # add it to release PR #2001

With --pr the lines go in a marked section at the end of the PR body, replaced
on every run, so the edit is idempotent. A PR whose head is not release/* or
hotfix/* is left alone. Needs the GitHub CLI (`gh`) with read access to PRs and
issues, and write access to PRs for --pr.

Exit codes: 0 done, 1 a gh call failed.
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
import tempfile

MARK_START = "<!-- release-closing-issues:start -->"
MARK_END = "<!-- release-closing-issues:end -->"
RELEASE_HEAD = re.compile(r"^(release|hotfix)/")
KEYWORD = r"(?<![\w-])(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\b:?\s+"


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


def issues_to_close(prs: list[dict], lookup, repo: str) -> list[tuple[int, list[int]]]:
    """[(issue, [PRs that close it])] for open issues only, sorted by issue.
    `lookup(n)` returns {"state": "OPEN"|"CLOSED", "is_pr": bool} or None."""
    by_issue: dict[int, list[int]] = {}
    for pr in prs:
        for n in closing_refs(pr.get("body"), repo):
            by_issue.setdefault(n, [])
            if pr["number"] not in by_issue[n]:
                by_issue[n].append(pr["number"])
    out = []
    for n in sorted(by_issue):
        info = lookup(n)
        if info and not info["is_pr"] and info["state"] == "OPEN":
            out.append((n, sorted(by_issue[n])))
    return out


def with_closing_lines(body: str, found: list[tuple[int, list[int]]]) -> str:
    """`body` with the marked section replaced by one line per issue (or removed)."""
    base = re.sub(rf"\n*{re.escape(MARK_START)}.*?{re.escape(MARK_END)}\n*", "\n",
                  body or "", flags=re.S).rstrip("\n")
    if not found:
        return base + "\n"
    lines = "\n".join(f"Closes #{n} (from {', '.join(f'#{p}' for p in prs)})"
                      for n, prs in found)
    return (f"{base}\n\n{MARK_START}\n### Issues fixed on develop\n{lines}\n{MARK_END}\n")


def last_release_merge(merged_into_main: list[dict]) -> dict | None:
    releases = [p for p in merged_into_main if RELEASE_HEAD.match(p.get("headRefName", ""))]
    return max(releases, key=lambda p: p["mergedAt"], default=None)


class GitHub:
    def __init__(self, repo: str):
        self.repo = repo
        self.owner, self.name = repo.split("/", 1)

    def _gh(self, *args: str) -> str:
        r = subprocess.run(["gh", *args], capture_output=True, text=True)
        if r.returncode != 0:
            raise RuntimeError(f"gh {' '.join(args[:2])} failed: {r.stderr.strip()}")
        return r.stdout

    def merged_prs(self, base: str, fields: str, since: str | None = None) -> list[dict]:
        args = ["pr", "list", "--repo", self.repo, "--base", base, "--state", "merged",
                "--limit", "1000", "--json", fields]
        if since:
            args += ["--search", f"merged:>={since[:10]}"]
        return json.loads(self._gh(*args))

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
                                   "body,baseRefName,headRefName"))

    def set_body(self, n: str, body: str) -> None:
        with tempfile.NamedTemporaryFile("w", suffix=".md", delete=False) as f:
            f.write(body)
        self._gh("pr", "edit", n, "--repo", self.repo, "--body-file", f.name)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--repo", required=True, help="OWNER/NAME")
    ap.add_argument("--pr", help="release PR into main whose body gets the lines")
    args = ap.parse_args(argv)
    gh = GitHub(args.repo)
    try:
        release_pr = None
        if args.pr:
            release_pr = gh.pr(args.pr)
            if not RELEASE_HEAD.match(release_pr.get("headRefName", "")):
                print(f"#{args.pr} is from {release_pr.get('headRefName')!r}, not a release or "
                      "hotfix branch; nothing to do.")
                return 0
        last = last_release_merge(gh.merged_prs("main", "number,headRefName,mergedAt"))
        since = last["mergedAt"] if last else None
        prs = [p for p in gh.merged_prs("develop", "number,body,mergedAt", since)
               if not since or p["mergedAt"] > since]
        found = issues_to_close(prs, gh.issue, args.repo)
    except RuntimeError as e:
        print(f"release-closing-issues: {e}", file=sys.stderr)
        return 1

    where = f"since #{last['number']} ({last['headRefName']}, {since})" if last else "(no earlier release)"
    print(f"{len(prs)} PR(s) merged into develop {where}; {len(found)} open issue(s) to close:")
    for n, sources in found:
        print(f"  Closes #{n} (from {', '.join(f'#{p}' for p in sources)})")
    if release_pr is not None:
        new_body = with_closing_lines(release_pr.get("body") or "", found)
        if new_body.rstrip("\n") == (release_pr.get("body") or "").rstrip("\n"):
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
