#!/usr/bin/env python3
"""Wait for the cheap Ubuntu checks on a commit before the macOS jobs start.

`needs` cannot cross workflows, so each macOS workflow runs this in a
`preflight` job. It polls the check runs of the pull request's head commit and
reads the newest run of each name given with --check.

Exit 0 (start macOS):
  * the newest run of every check ended green (success, neutral or skipped);
  * at the deadline no check is red: one is still running, cancelled or absent;
  * the API cannot be read (an error, bad JSON, no token).
  The last two cost macOS minutes and lose no coverage.
Exit 1 (do not start macOS):
  * at the deadline the newest run of at least one check is red.

Unit Tests' build also runs it once with --deadline-minutes 0, just before it
compiles: one poll, exit 1 only if a check is already red.

A red check does not end the wait early. PR text is fixed by an edit, which
starts a new `pr-text` run on the same commit, and a tooling flake is fixed by
a re-run; the poll then sees the newer run.
"""
from __future__ import annotations

import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Callable

GREEN = {"success", "neutral", "skipped"}
RED = {"failure", "timed_out", "action_required", "startup_failure"}


class ApiError(Exception):
    """The check runs could not be read."""


def newest(runs: list[dict]) -> dict | None:
    """The run created last (highest id); a re-run or an edit supersedes earlier
    runs. A queued re-run has no start time yet, so the id is the only order."""
    if not runs:
        return None
    return max(runs, key=lambda r: int(r.get("id") or 0))


def state(run: dict | None) -> str:
    """'green', 'red', 'absent' or 'pending' for one check's newest run."""
    if run is None:
        return "absent"
    if run.get("status") != "completed":
        return "pending"
    conclusion = run.get("conclusion")
    if conclusion in GREEN:
        return "green"
    if conclusion in RED:
        return "red"
    # cancelled, stale or a value added later: not proof of a red check.
    return "pending"


def poll_once(fetch: Callable[[], list[dict]], checks: list[str]) -> dict[str, str]:
    runs = fetch()
    return {name: state(newest([r for r in runs if r.get("name") == name])) for name in checks}


def wait(fetch: Callable[[], list[dict]], checks: list[str], *, deadline_s: float,
         interval_s: float, now: Callable[[], float] = time.monotonic,
         sleep: Callable[[float], None] = time.sleep,
         log: Callable[[str], None] = print) -> int:
    start = now()
    while True:
        try:
            states = poll_once(fetch, checks)
        except ApiError as exc:
            log(f"::warning::could not read the check runs ({exc}); starting the macOS jobs")
            return 0
        summary = " ".join(f"{k}={v}" for k, v in states.items())
        log(summary)
        if all(v == "green" for v in states.values()):
            log("Every cheap check passed; starting the macOS jobs.")
            return 0
        if now() - start >= deadline_s:
            red = sorted(k for k, v in states.items() if v == "red")
            if red:
                log(f"::error::red at the deadline: {', '.join(red)}. After the fix (a PR "
                    "text edit or a re-run), use 'Re-run failed jobs' on both Unit Tests "
                    "and NonDRM Build; a push starts new runs of both.")
                return 1
            log(f"::warning::deadline reached with no red check ({summary}); "
                "starting the macOS jobs")
            return 0
        sleep(interval_s)


MAX_PAGES = 5


def github_fetch(api: str, repo: str, sha: str, token: str,
                 timeout_s: float = 30) -> Callable[[], list[dict]]:
    """Every check run on the commit, in one request per 100 runs.

    The token's rate limit is per repository and shared by every workflow, so
    one listing per poll replaces a request per check name. `filter=all` keeps
    superseded runs, which `newest` orders itself."""
    def page(n: int) -> dict:
        query = urllib.parse.urlencode({"filter": "all", "per_page": 100, "page": n})
        req = urllib.request.Request(
            f"{api}/repos/{repo}/commits/{sha}/check-runs?{query}",
            headers={"Accept": "application/vnd.github+json",
                     "Authorization": f"Bearer {token}",
                     "X-GitHub-Api-Version": "2022-11-28"})
        try:
            with urllib.request.urlopen(req, timeout=timeout_s) as resp:
                body = json.load(resp)
        except (urllib.error.URLError, OSError, ValueError) as exc:
            raise ApiError(str(exc)) from exc
        if not isinstance(body, dict) or not isinstance(body.get("check_runs"), list):
            raise ApiError("the response has no check_runs list")
        return body

    def fetch() -> list[dict]:
        runs: list[dict] = []
        for n in range(1, MAX_PAGES + 1):
            body = page(n)
            runs.extend(r for r in body["check_runs"] if isinstance(r, dict))
            if len(runs) >= int(body.get("total_count") or 0) or not body["check_runs"]:
                return runs
        raise ApiError(f"more than {MAX_PAGES * 100} check runs on the commit")
    return fetch


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="Wait for the cheap checks on a commit.")
    p.add_argument("--repo", required=True)
    p.add_argument("--sha", required=True)
    p.add_argument("--check", action="append", required=True,
                   help="check run name; repeat for each")
    p.add_argument("--deadline-minutes", type=float, default=20)
    p.add_argument("--interval-seconds", type=float, default=20)
    a = p.parse_args(argv)
    token = os.environ.get("GH_TOKEN", "")
    if not token:
        print("::warning::GH_TOKEN is not set; starting the macOS jobs")
        return 0
    api = os.environ.get("GITHUB_API_URL", "https://api.github.com")
    return wait(github_fetch(api, a.repo, a.sha, token), a.check,
                deadline_s=a.deadline_minutes * 60, interval_s=a.interval_seconds)


if __name__ == "__main__":
    sys.exit(main())
