#!/usr/bin/env python3
"""Cancel a closed pull request's queued and running macOS workflow runs.

  ci-cancel-pr-runs.py --repo OWNER/NAME --sha HEAD_SHA [--dry-run]

When a pull request closes, merged or not, the runs started for its head
commit are of no further use, but they keep holding macOS runners, and the
organization gets about five at a time. This cancels the runs of the
workflows in CANCEL whose head commit is the pull request's and that have not
finished. Runs of other workflows (Palace Build, which ships the merge, and
the Jira and hygiene workflows) are never touched, nor is any run for another
commit. A merge's own runs are on the merge commit, so they are untouched too.

Best effort: a run that finished meanwhile, or a failed list or cancel, is
reported and skipped. It always exits 0 so it can never fail a build.
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys

# The macOS lanes a pull request starts, by workflow name.
CANCEL = ("Unit Tests", "Thread Sanitizer", "UI Journeys", "NonDRM Build",
          "Ledger Analysis", "Audiobook Toolkit Tests")
UNFINISHED = {"queued", "in_progress", "waiting", "requested", "pending"}


def gh(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run(["gh", *args], capture_output=True, text=True, check=False)


def runs_to_cancel(runs: list[dict], sha: str) -> list[dict]:
    return [r for r in runs
            if r.get("workflowName") in CANCEL
            and r.get("headSha") == sha
            and r.get("status") in UNFINISHED]


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", required=True)
    ap.add_argument("--sha", required=True)
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_args(argv)
    listed = gh("run", "list", "--repo", a.repo, "--commit", a.sha, "--limit", "100",
                "--json", "databaseId,workflowName,status,headSha")
    if listed.returncode != 0:
        print(f"could not list runs for {a.sha}: {listed.stderr.strip()}; nothing cancelled")
        return 0
    try:
        runs = json.loads(listed.stdout or "[]")
    except json.JSONDecodeError:
        print(f"unreadable run list for {a.sha}; nothing cancelled")
        return 0
    todo = runs_to_cancel(runs, a.sha)
    if not todo:
        print(f"no unfinished macOS runs for {a.sha}")
        return 0
    for r in todo:
        what = f"{r['workflowName']} run {r['databaseId']} ({r['status']})"
        if a.dry_run:
            print(f"would cancel {what}")
            continue
        done = gh("run", "cancel", str(r["databaseId"]), "--repo", a.repo)
        print(f"cancelled {what}" if done.returncode == 0
              else f"could not cancel {what} (finished meanwhile?): {done.stderr.strip()}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
