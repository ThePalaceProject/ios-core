#!/usr/bin/env python3
"""Audit test selection against the nightly full run, and report whether selection may run.

After each nightly full Unit Tests run on develop, `audit` compares the tests
that failed every iteration of that run with the selection.json of every pull
request merged since the previous green nightly. A failing test whose class a
`selected` or `lint-only` selection left out is a miss, and the audit ends red.
A selection that cannot be found is also red: an unproven selection counts as a
possible miss. A test that failed some iterations only is listed, not counted.

`state` runs in the Unit Tests `changes` job. It reads the audit workflow's
recent runs and prints `ok`, or the reason selection must stay off:

  missing   no audit run has finished
  stale     the newest finished run is more than 48 hours old
  red       a run failed, and no reviewed run has passed since

Selection comes back after a red audit only when a person dispatches the audit
with `reviewed=true` and that run passes; a later scheduled green run does not
clear a red one on its own.

    python3 scripts/ci-test-selection-audit.py audit --failures failures.json \\
        --selections DIR [--out audit.json]
    python3 scripts/ci-test-selection-audit.py state --runs runs.json [--now ISO]
    python3 scripts/ci-test-selection-audit.py nightly-failures --run ID --out failures.json
    python3 scripts/ci-test-selection-audit.py collect --run ID --out-dir DIR
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import shutil
import subprocess
import sys
import tempfile
from datetime import datetime, timedelta, timezone
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
MAX_AGE = timedelta(hours=48)
# The audit workflow names a dispatch with reviewed=true by this run title.
REVIEWED_TITLE = "Test selection audit (reviewed)"


# --------------------------------------------------------------------------
# audit
# --------------------------------------------------------------------------

def audit(failures: list[dict], selections: dict[str, dict | None]) -> dict:
    """-> {"misses", "unproven", "listed"}.

    `failures`: [{"test": "Class.method", "verdicts": [...]}] from the nightly.
    `selections`: {pull request: selection.json, or None when it could not be read}.
    """
    solid = [f for f in failures if f.get("verdicts") and
             all(v in ("failed", "killed") for v in f["verdicts"])]
    listed = [f for f in failures if f not in solid]
    misses, unproven = [], []
    for pr, sel in sorted(selections.items()):
        if sel is None or sel.get("mode") not in ("full", "selected", "lint-only", "none"):
            unproven.append(pr)
            continue
        if sel["mode"] not in ("selected", "lint-only"):
            continue
        chosen = {c.split("/", 1)[-1] for c in sel.get("classes") or {}}
        for f in solid:
            cls = f["test"].split(".", 1)[0]
            if cls not in chosen:
                misses.append({"pull_request": pr, "test": f["test"], "mode": sel["mode"]})
    return {"misses": misses, "unproven": unproven, "listed": listed}


def _history():
    spec = importlib.util.spec_from_file_location("ci_test_history", REPO / "scripts" / "ci-test-history.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def nightly_failures(run_id: int, repo: str) -> list[dict]:
    """-> every test that failed at least one iteration of the run, with its verdicts."""
    h = _history()
    log = h.log_for(repo, run_id, use_cache=False, attempt=1)
    if not h.log_is_readable(log):
        raise ValueError(f"run {run_id}: the log holds no test results")
    return [{"test": t, "verdicts": v} for t, v in sorted(h.scan_log(log).items())]


# --------------------------------------------------------------------------
# collect: which pull requests a nightly covers, and their selections
# --------------------------------------------------------------------------

def previous_green_nightly(runs: list[dict], nightly: dict) -> dict | None:
    """-> the newest successful nightly before `nightly`. `runs` are Unit Tests
    runs from `gh run list --event workflow_dispatch --branch develop`."""
    before = [r for r in runs if r.get("conclusion") == "success"
              and _time(r["createdAt"]) < _time(nightly["createdAt"])
              and r["databaseId"] != nightly["databaseId"]]
    return max(before, key=lambda r: _time(r["createdAt"]), default=None)


def merged_between(prs: list[dict], start: datetime, end: datetime) -> list[dict]:
    """-> pull requests (`gh pr list --json number,mergedAt,headRefOid`) merged in [start, end)."""
    return [p for p in prs if p.get("mergedAt") and start <= _time(p["mergedAt"]) < end]


def selection_run(runs: list[dict]) -> dict | None:
    """-> the newest pull_request Unit Tests run for the pull request's head commit."""
    prs = [r for r in runs if r.get("event") == "pull_request"]
    return max(prs, key=lambda r: _time(r["createdAt"]), default=None)


PR_LIMIT = 500


class IncompleteListError(Exception):
    """A list came back at its limit, so it may be cut short."""


def check_complete(items: list, limit: int) -> None:
    if len(items) >= limit:
        raise IncompleteListError(f"the list returned {len(items)} entries, its limit; "
                                  "it may be cut short, so the audit cannot prove it saw every one")


def _gh_json(args: list[str]):
    out = subprocess.run(["gh", *args], capture_output=True, text=True, check=True).stdout
    return json.loads(out or "null")


def collect(repo: str, nightly_id: int, out_dir: Path) -> list[str]:
    """Writes <pr>.json (its selection) or <pr>.missing for each pull request
    merged into develop between the previous green nightly and this one."""
    out_dir.mkdir(parents=True, exist_ok=True)
    runs = _gh_json(["run", "list", "--repo", repo, "--workflow", "Unit Tests", "--branch", "develop",
                     "--event", "workflow_dispatch", "--limit", "60",
                     "--json", "databaseId,conclusion,createdAt"])
    nightly = next((r for r in runs if r["databaseId"] == nightly_id), None)
    if nightly is None:
        nightly = _gh_json(["run", "view", str(nightly_id), "--repo", repo, "--json",
                            "databaseId,conclusion,createdAt"])
    prev = previous_green_nightly(runs, nightly)
    end = _time(nightly["createdAt"])
    start = _time(prev["createdAt"]) if prev else end - MAX_AGE
    # Searched by merge date: `gh pr list` alone orders by creation, so a pull
    # request open for weeks would fall outside a fixed-size list.
    prs = _gh_json(["pr", "list", "--repo", repo, "--base", "develop", "--state", "merged",
                    "--search", f"merged:>={start.strftime('%Y-%m-%dT%H:%M:%SZ')}",
                    "--limit", str(PR_LIMIT), "--json", "number,mergedAt,headRefOid"])
    check_complete(prs, PR_LIMIT)
    names = []
    for pr in merged_between(prs, start, end):
        n = str(pr["number"])
        names.append(n)
        try:
            run = selection_run(_gh_json(["run", "list", "--repo", repo, "--workflow", "Unit Tests",
                                          "--commit", pr["headRefOid"], "--limit", "20",
                                          "--json", "databaseId,event,createdAt"]))
            if run is None:
                raise FileNotFoundError("no pull_request run")
            with tempfile.TemporaryDirectory() as tmp:
                subprocess.run(["gh", "run", "download", str(run["databaseId"]), "--repo", repo,
                                "--name", "test-selection", "--dir", tmp], check=True,
                               capture_output=True)
                shutil.copy(Path(tmp) / "selection.json", out_dir / f"{n}.json")
        except (subprocess.CalledProcessError, OSError, ValueError) as exc:
            (out_dir / f"{n}.missing").write_text(f"{exc}\n")
    print(f"nightly {nightly_id}; previous green nightly "
          f"{prev['databaseId'] if prev else 'none (48 hours used)'}; {len(names)} pull request(s)")
    return names


# --------------------------------------------------------------------------
# state
# --------------------------------------------------------------------------

def _time(s: str) -> datetime:
    return datetime.fromisoformat(s.replace("Z", "+00:00"))


def state(runs: list[dict], now: datetime, truncated: bool = False) -> tuple[str, str]:
    """-> (ok | missing | stale | red, reason). `runs` as `gh run list --json
    conclusion,status,createdAt,displayTitle,databaseId`, any order. With
    `truncated` (the list came back at its limit), a list with neither a red
    nor a reviewed run cannot prove no older red run exists: missing."""
    done = sorted((r for r in runs if r.get("status") == "completed"
                   and r.get("conclusion") in ("success", "failure")),
                  key=lambda r: _time(r["createdAt"]), reverse=True)
    if not done:
        return "missing", "no selection audit has finished"
    newest = done[0]
    if now - _time(newest["createdAt"]) > MAX_AGE:
        return "stale", f"the newest selection audit ({newest['databaseId']}) is older than 48 hours"
    for r in done:
        if r["conclusion"] == "failure":
            return "red", (f"selection audit {r['databaseId']} found a miss or could not prove a "
                           "selection; a person must dispatch the audit with reviewed=true")
        if r.get("displayTitle") == REVIEWED_TITLE:
            break
    else:
        if truncated:
            return "missing", ("the audit run list reached its limit with no reviewed run; an "
                               "older red run cannot be ruled out")
    return "ok", f"selection audit {newest['databaseId']} passed"


# --------------------------------------------------------------------------
# main
# --------------------------------------------------------------------------

def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    a = sub.add_parser("audit")
    a.add_argument("--failures", required=True)
    a.add_argument("--selections", required=True,
                   help="directory of <pull request>.json; <pull request>.missing marks one not found")
    a.add_argument("--out")
    s = sub.add_parser("state")
    s.add_argument("--runs", required=True)
    s.add_argument("--now")
    s.add_argument("--limit", type=int, help="the --limit the runs were listed with")
    c = sub.add_parser("collect")
    c.add_argument("--run", type=int, required=True, help="the nightly Unit Tests run")
    c.add_argument("--repo", default="ThePalaceProject/ios-core")
    c.add_argument("--out-dir", required=True)
    n = sub.add_parser("nightly-failures")
    n.add_argument("--run", type=int, required=True)
    n.add_argument("--repo", default="ThePalaceProject/ios-core")
    n.add_argument("--out", required=True)
    args = ap.parse_args(argv[1:])

    if args.cmd == "state":
        try:
            runs = json.loads(Path(args.runs).read_text(encoding="utf-8"))
        except (OSError, ValueError) as exc:
            print(f"missing\tthe audit runs could not be read: {exc}")
            return 0
        now = _time(args.now) if args.now else datetime.now(timezone.utc)
        st, why = state(runs, now, truncated=args.limit is not None and len(runs) >= args.limit)
        print(f"{st}\t{why}")
        return 0

    if args.cmd == "collect":
        try:
            collect(args.repo, args.run, Path(args.out_dir))
        except IncompleteListError as exc:
            print(f"::error::{exc}")
            return 1
        return 0

    if args.cmd == "nightly-failures":
        Path(args.out).write_text(json.dumps(nightly_failures(args.run, args.repo), indent=1) + "\n")
        return 0

    failures = json.loads(Path(args.failures).read_text(encoding="utf-8"))
    selections: dict[str, dict | None] = {}
    for f in sorted(Path(args.selections).iterdir()):
        if f.suffix == ".missing":
            selections[f.stem] = None
        elif f.suffix == ".json":
            try:
                selections[f.stem] = json.loads(f.read_text(encoding="utf-8"))
            except ValueError:
                selections[f.stem] = None
    result = audit(failures, selections)
    if args.out:
        Path(args.out).write_text(json.dumps(result, indent=1) + "\n")
    print(f"{len(selections)} pull request(s) audited against {len(failures)} nightly failure(s)")
    for f in result["listed"]:
        print(f"  listed (failed some iterations only): {f['test']} {f['verdicts']}")
    for m in result["misses"]:
        print(f"::error::miss: #{m['pull_request']} ran a {m['mode']} selection without {m['test']}, "
              "which failed every iteration of the nightly")
    for pr in result["unproven"]:
        print(f"::error::#{pr}: its selection.json could not be found or read")
    return 1 if result["misses"] or result["unproven"] else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
