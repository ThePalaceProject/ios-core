"""scripts/ci-cancel-pr-runs.py and the job in cleanup-pr-caches.yml that runs it.

A closed pull request's unfinished macOS runs keep holding runners from a
pool of about five. The script cancels exactly those: the listed macOS
workflows, for the pull request's head commit, not yet finished. `gh` is
replaced by a stub that serves a run list and records the cancels.
"""
from __future__ import annotations

import importlib.util
import json
import os
import stat
import subprocess
import sys
from pathlib import Path

import yaml

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "scripts" / "ci-cancel-pr-runs.py"
WORKFLOW = REPO / ".github" / "workflows" / "cleanup-pr-caches.yml"
SHA = "a" * 40
OTHER = "b" * 40

GH = """#!/bin/bash
echo "$*" >> "$GH_LOG"
if [ "$1 $2" = "run list" ]; then
  [ -n "${GH_LIST_FAIL:-}" ] && { echo "boom" >&2; exit 1; }
  cat "$GH_RUNS"; exit 0
fi
if [ "$1 $2" = "run cancel" ]; then
  [ "$3" = "${GH_CANCEL_FAIL:-}" ] && { echo "already completed" >&2; exit 1; }
  exit 0
fi
exit 2
"""


def run(tmp_path, runs, *extra, **env):
    b = tmp_path / "bin"
    b.mkdir(parents=True, exist_ok=True)
    g = b / "gh"
    g.write_text(GH)
    g.chmod(g.stat().st_mode | stat.S_IEXEC)
    (tmp_path / "runs.json").write_text(json.dumps(runs))
    log = tmp_path / "gh.log"
    e = {**os.environ, "PATH": f"{b}:{os.environ['PATH']}", "GH_LOG": str(log),
         "GH_RUNS": str(tmp_path / "runs.json"), **env}
    r = subprocess.run([sys.executable, str(SCRIPT), "--repo", "o/r", "--sha", SHA, *extra],
                       capture_output=True, text=True, env=e)
    lines = log.read_text().splitlines() if log.exists() else []
    return r, [l.split()[2] for l in lines if l.startswith("run cancel")]


def R(i, name, status="in_progress", sha=SHA):
    return {"databaseId": i, "workflowName": name, "status": status, "headSha": sha}


def test_it_cancels_only_the_unfinished_macos_runs_of_the_head_commit(tmp_path):
    runs = [R(1, "Unit Tests"), R(2, "Thread Sanitizer", "queued"), R(3, "UI Journeys", "waiting"),
            R(4, "NonDRM Build"), R(5, "Ledger Analysis", "pending"), R(6, "Audiobook Toolkit Tests"),
            R(7, "Palace Build"), R(8, "Update Jira on PR Open"), R(9, "PR Hygiene"),
            R(10, "Unit Tests", "completed"), R(11, "Unit Tests", sha=OTHER)]
    r, cancels = run(tmp_path, runs)
    assert r.returncode == 0, r.stderr
    assert sorted(cancels, key=int) == ["1", "2", "3", "4", "5", "6"]


def test_nothing_to_cancel_is_fine(tmp_path):
    r, cancels = run(tmp_path, [R(1, "Unit Tests", "completed")])
    assert r.returncode == 0 and cancels == []
    assert "no unfinished macOS runs" in r.stdout


def test_a_failed_list_never_fails_the_job(tmp_path):
    r, cancels = run(tmp_path, [R(1, "Unit Tests")], GH_LIST_FAIL="1")
    assert r.returncode == 0 and cancels == [] and "nothing cancelled" in r.stdout


def test_a_failed_cancel_is_reported_and_the_rest_still_cancel(tmp_path):
    r, cancels = run(tmp_path, [R(1, "Unit Tests"), R(2, "UI Journeys")], GH_CANCEL_FAIL="1")
    assert r.returncode == 0 and cancels == ["1", "2"]
    assert "could not cancel Unit Tests run 1" in r.stdout
    assert "cancelled UI Journeys run 2" in r.stdout


def test_dry_run_cancels_nothing(tmp_path):
    r, cancels = run(tmp_path, [R(1, "Unit Tests")], "--dry-run")
    assert cancels == [] and "would cancel Unit Tests run 1" in r.stdout


def test_the_list_names_real_macos_workflows_and_never_palace_build_or_jira():
    spec = importlib.util.spec_from_file_location("cancel_pr_runs", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    assert set(mod.CANCEL) == {"Unit Tests", "Thread Sanitizer", "UI Journeys", "NonDRM Build",
                               "Ledger Analysis", "Audiobook Toolkit Tests"}
    names = {yaml.safe_load(p.read_text()).get("name") for p in (REPO / ".github/workflows").glob("*.yml")}
    assert set(mod.CANCEL) <= names, "every listed workflow exists under that name"
    assert not any("Jira" in n or n == "Palace Build" for n in mod.CANCEL)


def test_the_close_workflow_runs_it_for_the_head_commit():
    doc = yaml.safe_load(WORKFLOW.read_text())
    on = doc.get("on") or doc.get(True)
    assert on["pull_request"]["types"] == ["closed"]
    assert doc["permissions"]["actions"] == "write"
    job = doc["jobs"]["cancel-macos-runs"]
    script = "\n".join(s.get("run", "") for s in job["steps"])
    assert "scripts/ci-cancel-pr-runs.py" in script
    env = {k: v for s in job["steps"] for k, v in (s.get("env") or {}).items()}
    assert env.get("HEAD_SHA") == "${{ github.event.pull_request.head.sha }}"
    assert "macos" not in str(job.get("runs-on", "")), "cancelling must not itself wait for a macOS runner"
