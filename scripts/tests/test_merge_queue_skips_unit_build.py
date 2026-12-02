"""The merge queue runs no macOS job: it re-runs the Ubuntu checks on the combined tree.

A queue entry needed two macOS jobs (Unit Tests `build` and `build-nodrm`). Both
waited behind the pull request queue past the merge queue's 60-minute check
timeout, and pull requests were dropped with nothing red. A pull request enters
the queue only with its own build-and-test and build-nodrm green, so both skip
in the queue (a skipped job reports as passed); the nightly full run builds and
tests the combined tree. On a pull request both still run, and build-and-test
still fails when the build or a shard fails.
"""
from __future__ import annotations

import os
import subprocess
import sys
from pathlib import Path

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
from gh_expr import evaluate  # noqa: E402

REPO = Path(__file__).resolve().parents[2]
WF = REPO / ".github" / "workflows"


def load(name):
    return yaml.safe_load((WF / name).read_text())


def ctx(event, run="true", changes="success"):
    return {"github.event_name": event, "needs.changes.outputs.run": run,
            "needs.changes.result": changes, "needs.preflight.result": "success"}


def test_the_unit_build_skips_only_in_the_merge_queue():
    cond = load("unit-testing.yml")["jobs"]["build"]["if"]
    assert evaluate(cond, ctx("pull_request"))
    assert evaluate(cond, ctx("workflow_dispatch"))
    assert not evaluate(cond, ctx("merge_group"))
    assert not evaluate(cond, ctx("pull_request", run="false"))


def test_build_nodrm_runs_on_pull_requests_and_skips_in_the_queue():
    doc = load("non-drm-build.yml")
    on = doc.get("on") or doc.get(True)
    assert "merge_group" in on, "the workflow still reports its required check in the queue"
    cond = doc["jobs"]["build"]["if"]
    assert evaluate(cond, ctx("pull_request"))
    assert evaluate(cond, ctx("workflow_dispatch"))
    assert evaluate(cond, ctx("pull_request", run="", changes="failure")), "fail-safe kept"
    assert not evaluate(cond, ctx("merge_group"))
    assert not evaluate(cond, ctx("merge_group", run="", changes="failure"))


def _gate(tmp_path, **env):
    job = load("unit-testing.yml")["jobs"]["build-and-test"]
    run = next(s for s in job["steps"] if s.get("id") == "eval")["run"]
    out = tmp_path / "out"
    out.write_text("")
    base = {"GITHUB_OUTPUT": str(out), "CHANGES": "success", "RUN": "true", "FLOORS": "",
            "FLOORS_STATUS": "", "DRAFT": "false", "PREFLIGHT": "success"}
    return subprocess.run(["bash", "-c", run], capture_output=True, text=True,
                          env={**os.environ, **base, **env})


def test_the_gate_passes_the_queue_on_the_pull_requests_evidence(tmp_path):
    r = _gate(tmp_path, EVENT="merge_group", BUILD="skipped", TEST="skipped", REPORT="skipped")
    assert r.returncode == 0, r.stdout
    assert "nightly full run builds and tests the combined tree" in r.stdout


def test_the_gate_still_fails_a_pull_request_whose_shards_failed(tmp_path):
    r = _gate(tmp_path, EVENT="pull_request", BUILD="success", TEST="failure", REPORT="success")
    assert r.returncode == 1
    assert "one or more test shards: failure" in r.stdout


def test_the_gate_still_fails_a_pull_request_whose_build_failed(tmp_path):
    r = _gate(tmp_path, EVENT="pull_request", BUILD="failure", TEST="skipped", REPORT="skipped")
    assert r.returncode == 1


def test_the_gate_fails_the_queue_if_a_build_ran_there(tmp_path):
    r = _gate(tmp_path, EVENT="merge_group", BUILD="failure", TEST="skipped", REPORT="skipped")
    assert r.returncode == 1
