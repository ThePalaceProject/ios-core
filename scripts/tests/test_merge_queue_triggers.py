"""The develop merge queue gets its required checks, and only those workflows run in it.

A required check that no `merge_group` run reports leaves every queued pull
request waiting until the queue times out. The required checks are the job IDs
below (a job reports its `name:`, or its ID when it has none). Workflows that
read the pull request itself (Jira, PR text, uploads, releases) or that are
long and optional stay off the queue.

On a `merge_group` run `github.event.pull_request` is empty, so every job that
can run there must reach it only behind an event check or an `||` fallback.
"""

from __future__ import annotations

import re
from pathlib import Path

import pytest

yaml = pytest.importorskip("yaml")

_WORKFLOWS = Path(__file__).resolve().parents[2] / ".github/workflows"

# workflow file -> {job ID: check name the merge queue requires}.
REQUIRED = {
    "tooling-checks.yml": {"tooling-integrity": "tooling-integrity", "flake-lint": "flake-lint"},
    "non-drm-build.yml": {"build": "build-nodrm"},
    "unit-testing.yml": {"build-and-test": "build-and-test"},
}

# unit-testing.yml jobs the merge queue skips: the pull request's own run did
# them; the nightly full run covers the combined tree.
SHARD_JOBS = ["build", "test", "report"]

# Required jobs the queue skips (owner, 2026-12-01): the queue runs no macOS job,
# so it cannot time out waiting for a runner. They still run on every PR.
QUEUE_SKIPS = {("non-drm-build.yml", "build")}

_PR_REF = "github.event.pull_request"
_EXPR = re.compile(r"\$\{\{(.*?)\}\}", re.S)


def _load(name):
    return yaml.safe_load((_WORKFLOWS / name).read_text())


def _triggers(doc):
    # PyYAML reads the bare key `on` as the boolean True.
    on = doc.get("on", doc.get(True))
    if isinstance(on, str):
        return {on: None}
    if isinstance(on, list):
        return {k: None for k in on}
    return on or {}


def _merge_group_workflows():
    return [p.name for p in sorted(_WORKFLOWS.glob("*.yml"))
            if "merge_group" in _triggers(_load(p.name))]


def _expr_is_guarded(expr: str) -> bool:
    """An expression may read the pull request if it also checks the event, or
    if every pull-request reference is followed by an `||` fallback."""
    if _PR_REF not in expr:
        return True
    if "github.event_name" in expr:
        return True
    return all("||" in expr[m.end():] for m in re.finditer(re.escape(_PR_REF), expr))


def _exprs(value):
    text = str(value)
    return [m.group(1) for m in _EXPR.finditer(text)] or ([text] if _PR_REF in text else [])


def _excludes_merge_group(cond: str) -> bool:
    return ("github.event_name == 'pull_request'" in cond
            or "github.event_name != 'merge_group'" in cond)


def _unguarded(doc) -> list[str]:
    """Places in a workflow that read github.event.pull_request with no guard."""
    found = []
    for key in ("concurrency", "env"):
        for e in _exprs(doc.get(key, "")):
            if not _expr_is_guarded(e):
                found.append(f"workflow {key}: {e.strip()}")
    for job_id, job in (doc.get("jobs") or {}).items():
        job_if = str(job.get("if", ""))
        if _PR_REF in job_if and not _expr_is_guarded(job_if):
            found.append(f"{job_id}.if: {job_if}")
        if _excludes_merge_group(job_if):
            continue
        rest = {k: v for k, v in job.items() if k not in ("if", "steps")}
        for e in _exprs(rest):
            if not _expr_is_guarded(e):
                found.append(f"{job_id}: {e.strip()}")
        for step in job.get("steps") or []:
            label = f"{job_id}/{step.get('name', step.get('uses', '?'))}"
            step_if = str(step.get("if", ""))
            if _excludes_merge_group(step_if):
                continue
            if _PR_REF in step_if:
                found.append(f"{label}.if: {step_if}")
            run = str(step.get("run", ""))
            for var, val in (step.get("env") or {}).items():
                for e in _exprs(val):
                    if _expr_is_guarded(e):
                        continue
                    # A step env var is guarded when the script checks the
                    # event before its first use of that variable.
                    use = re.search(r"\$\{?" + re.escape(var) + r"\b", run)
                    check = run.find("github.event_name")
                    if not (use and 0 <= check < use.start()):
                        found.append(f"{label} env {var}: {e.strip()}")
            for key in ("run", "with"):
                for e in _exprs(step.get(key, "")):
                    if not _expr_is_guarded(e):
                        found.append(f"{label} {key}: {e.strip()}")
    return found


def test_merge_group_runs_exactly_the_required_check_workflows():
    assert set(_merge_group_workflows()) == set(REQUIRED), (
        "Only workflows holding a merge-queue required check may run on merge_group; "
        "update REQUIRED (and the branch ruleset) to add one on purpose.")


@pytest.mark.parametrize("name", sorted(REQUIRED))
def test_required_check_workflow_is_never_path_filtered(name):
    """A workflow a path filter skips reports no check, and the PR waits for it."""
    for event, cfg in _triggers(_load(name)).items():
        cfg = cfg or {}
        assert "paths" not in cfg and "paths-ignore" not in cfg, f"{name}: {event} {cfg}"


@pytest.mark.parametrize("name", sorted(REQUIRED))
def test_required_workflow_runs_on_checks_requested(name):
    mg = _triggers(_load(name))["merge_group"] or {}
    assert mg.get("types") == ["checks_requested"], f"{name}: merge_group {mg}"


def _check_name(job_id, job):
    return str(job.get("name", job_id))


@pytest.mark.parametrize("name,job_id,check", [
    (n, j, c) for n, jobs in REQUIRED.items() for j, c in jobs.items()])
def test_required_job_reports_the_required_check_name_on_merge_group(name, job_id, check):
    job = _load(name)["jobs"][job_id]
    assert _check_name(job_id, job) == check, f"{name}:{job_id} reports {_check_name(job_id, job)!r}"
    cond = str(job.get("if", ""))
    if (name, job_id) in QUEUE_SKIPS:
        # Skipped in the queue on purpose; a skipped job reports its check as passed.
        assert "github.event_name != 'merge_group'" in cond, f"{name}:{job_id}.if: {cond}"
        return
    assert "merge_group" not in cond, f"{name}:{job_id} is conditioned on merge_group: {cond}"


def test_each_required_check_name_is_reported_by_exactly_one_job():
    """Required checks match by name alone; a second job with the name could satisfy it."""
    names = [_check_name(j, job) for p in sorted(_WORKFLOWS.glob("*.yml"))
             for j, job in (_load(p.name).get("jobs") or {}).items()]
    required = [c for jobs in REQUIRED.values() for c in jobs.values()]
    assert {c: names.count(c) for c in required} == {c: 1 for c in required}


@pytest.mark.parametrize("job_id", SHARD_JOBS)
def test_test_shards_and_report_skip_in_the_merge_queue(job_id):
    cond = str(_load("unit-testing.yml")["jobs"][job_id].get("if", ""))
    assert "github.event_name != 'merge_group'" in cond, f"{job_id}.if: {cond}"


@pytest.mark.parametrize("name", sorted(REQUIRED))
def test_merge_group_workflow_reads_the_pull_request_only_behind_a_guard(name):
    assert _unguarded(_load(name)) == []


def test_the_guard_scan_flags_an_unguarded_pull_request_read():
    doc = {"jobs": {"j": {"steps": [
        {"name": "s", "run": "echo ${{ github.event.pull_request.number }}"},
        {"name": "ok", "run": "echo ${{ github.event.pull_request.number || github.ref }}"},
        {"name": "gated", "if": "github.event_name == 'pull_request'",
         "run": "echo ${{ github.event.pull_request.head.sha }}"},
        {"name": "late", "env": {"PR": "${{ github.event.pull_request.number }}"},
         "run": 'gh api pulls/$PR\nif [ "${{ github.event_name }}" != pull_request ]; then exit 0; fi'},
    ]}}}
    assert _unguarded(doc) == [
        "j/s run: github.event.pull_request.number",
        "j/late env PR: github.event.pull_request.number",
    ]
