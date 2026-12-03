#!/usr/bin/env python3
"""Replay the test selector over merged pull requests, offline.

For each pull request: rebuild the tree CI tested (the merge commit; its first
parent is the base), run scripts/ci-test-impact.py on its changed files, apply the
same guards as scripts/ci-test-selection.py and the planner's 60% rule, and
record the mode, the selection size and every reason for `full`. With
--failures it also reads the Unit Tests logs of the pull request's own runs and
lists each test that failed every iteration of a first attempt; a failure in a
class the selection left out is a miss.

Nothing here changes what CI runs. The selector's own data files (the safety
set) come from this checkout, so the replay measures the selector as it is now
against each historical tree.

    python3 scripts/ci-test-selection-replay.py --prs prs.json --files-dir DIR \\
        --out replay.json [--stage package] [--failures]

prs.json is `gh pr list --state merged --json number,title,mergeCommit,headRefName,labels`;
DIR holds <number>.txt, one changed path per line (the pull request files API).
"""
from __future__ import annotations

import argparse
import importlib.util
import io
import json
import shutil
import subprocess
import sys
import tarfile
import tempfile
from collections import Counter
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
REPO_SLUG = "ThePalaceProject/ios-core"


def _load(name: str, file: str):
    spec = importlib.util.spec_from_file_location(name, REPO / "scripts" / file)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


impact = _load("ci_test_impact", "ci-test-impact.py")
selection = _load("ci_test_selection", "ci-test-selection.py")
shards = _load("ci_test_shards", "ci-test-shards.py")
history = _load("ci_test_history", "ci-test-history.py")


def git(*args: str, text: bool = True):
    return subprocess.run(["git", "-C", str(REPO), *args], capture_output=True, text=text, check=True).stdout


def materialize(commit: str, dest: Path) -> None:
    """Write the parts of `commit`'s tree the selector reads into `dest`."""
    data = git("archive", "--format=tar", commit, "Palace", "PalaceTests", "scripts", ".github",
               ".gitmodules", "Palace.xcodeproj/project.pbxproj", text=False)
    with tarfile.open(fileobj=io.BytesIO(data)) as tar:
        keep = [m for m in tar.getmembers()
                if m.isfile() and (m.name.endswith(".swift") or m.name.startswith(("scripts/", ".github/"))
                                   or m.name in (".gitmodules", "Palace.xcodeproj/project.pbxproj"))]
        tar.extractall(dest, members=keep, filter="data")
    # The selector's configuration is the one under test, not the historical one.
    shutil.copy(REPO / "scripts" / "ci-test-safety-set.txt", dest / "scripts" / "ci-test-safety-set.txt")


def replay_one(pr: dict, changed: list[str], stage: str) -> dict:
    merge = pr["mergeCommit"]["oid"]
    base = git("rev-parse", f"{merge}^1").strip()
    labels = [lb["name"] for lb in pr.get("labels") or []]
    rec = {"number": pr["number"], "title": pr.get("title", ""), "base": base,
           "changed_files": len(changed)}
    with tempfile.TemporaryDirectory(prefix="selection-replay-") as tmp:
        root = Path(tmp)
        materialize(merge, root)
        diff = None
        if impact.PROJECT_FILE in changed:
            diff = git("diff", base, merge, "--", impact.PROJECT_FILE)
        try:
            index = impact.build_test_index(root)
            changes = impact.classify(changed, project_diff=diff, repo=root, index=index)
            proposal = impact.propose(stage, changes, repo=root, index=index)
        except Exception as exc:  # the CLI turns this into a full proposal too
            proposal = impact.full_proposal(stage, [f"the selector failed: {type(exc).__name__}: {exc}"])
            index = None
        p = root / "proposal.json"
        p.write_text(json.dumps(proposal))
        sel = selection.decide(changed, event="pull_request", base_ref="develop",
                               head_ref=pr.get("headRefName", ""), switch=stage, labels=labels,
                               proposals=[str(p)], audit_state="ok")
        total = sum(len(v) for v in index.classes_by_file.values()) if index else 0
        rec.update(mode=sel["mode"], reasons=sel["reasons"], total_classes=total,
                   kinds=dict(Counter(c.kind for c in changes)) if index else {})
        if sel["mode"] == "selected":
            n = len(sel["classes"])
            rec["selected"] = n
            rec["selected_classes"] = sorted(sel["classes"])
            rec["extras"] = sel["extras"]
            if total and n > shards.MAX_SELECTED_SHARE * total:
                rec["mode"] = "full"
                rec["reasons"] = [f"planner: {n} of {total} classes selected, more than 60%"]
    return rec


def first_attempt_failures(pr: dict) -> list[dict]:
    """-> [{"run", "test", "verdicts"}] for tests that failed every iteration of a
    first attempt of the pull request's own Unit Tests runs."""
    runs = history.runs(REPO_SLUG, "Unit Tests", 50, pr.get("headRefName"))
    out = []
    for r in runs:
        if r.get("conclusion") in ("cancelled", "skipped"):
            continue
        # Attempt 1 only, and not cached: about 20 MB per run.
        try:
            log = subprocess.run(["gh", "run", "view", str(r["databaseId"]), "--repo", REPO_SLUG,
                                  "--attempt", "1", "--log"], capture_output=True, text=True,
                                 errors="replace", timeout=600).stdout
        except Exception:
            continue
        if not history.log_is_readable(log):
            continue
        for test, verdicts in history.scan_log(log).items():
            out.append({"run": r["databaseId"], "test": test, "verdicts": verdicts,
                        "counted": counts_as_failure(verdicts)})
    return out


# A regression fails every iteration the run gives it. A test killed at the
# time allowance in every iteration is a runner stall as often as a hang, so
# a kill-only record is listed, not counted, unless an assertion also failed.
def counts_as_failure(verdicts: list[str]) -> bool:
    return (bool(verdicts) and all(v in ("failed", "killed") for v in verdicts)
            and "failed" in verdicts)


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--prs", required=True)
    ap.add_argument("--files-dir", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--stage", choices=impact.STAGES, default="package")
    ap.add_argument("--failures", action="store_true")
    args = ap.parse_args(argv[1:])
    prs = json.loads(Path(args.prs).read_text())
    results = []
    for pr in prs:
        f = Path(args.files_dir) / f"{pr['number']}.txt"
        if not f.is_file():
            results.append({"number": pr["number"], "mode": "skipped", "reasons": ["no file list"]})
            continue
        rec = replay_one(pr, f.read_text().splitlines(), args.stage)
        if args.failures:
            rec["failures"] = first_attempt_failures(pr)
            selected = set(rec.get("selected_classes", []))
            outside = [x for x in rec["failures"] if rec["mode"] == "selected"
                       and f"PalaceTests/{x['test'].split('.')[0]}" not in selected]
            rec["misses"] = [x for x in outside if x["counted"]]
            rec["listed"] = [x for x in outside if not x["counted"]]
        results.append(rec)
        print(f"#{rec['number']}: {rec['mode']} {rec.get('selected', '')}", flush=True)
    Path(args.out).write_text(json.dumps(results, indent=1) + "\n")
    modes = Counter(r["mode"] for r in results)
    print(f"modes: {dict(modes)}")
    if args.failures:
        print(f"failures counted: {sum(1 for r in results for f in r.get('failures', []) if f['counted'])}; "
              f"listed only: {sum(1 for r in results for f in r.get('failures', []) if not f['counted'])}; "
              f"misses: {sum(len(r.get('misses', [])) for r in results)}; "
              f"listed outside a selection: {sum(len(r.get('listed', [])) for r in results)}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
