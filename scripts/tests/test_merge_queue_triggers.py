"""The develop merge queue gets its required checks, and only those workflows run in it.

A required check that no `merge_group` run reports leaves every queued pull
request waiting until the queue times out. The required checks are the job IDs
below (a job with no `name:` reports its ID as the check name). Workflows that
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

# workflow file -> job IDs whose check names the merge queue requires.
REQUIRED = {
    "tooling-checks.yml": ["tooling-integrity", "flake-lint"],
    "non-drm-build.yml": ["build"],
    "unit-testing.yml": ["build"],
}

# unit-testing.yml jobs that only make sense after the test shards ran.
SHARD_JOBS = ["test", "report"]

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
        if "github.event_name" in job_if:
            continue  # the job itself is scoped to an event
        rest = {k: v for k, v in job.items() if k not in ("if", "steps")}
        for e in _exprs(rest):
            if not _expr_is_guarded(e):
                found.append(f"{job_id}: {e.strip()}")
        for step in job.get("steps") or []:
            label = f"{job_id}/{step.get('name', step.get('uses', '?'))}"
            step_if = str(step.get("if", ""))
            if "github.event_name" in step_if:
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
def test_required_workflow_runs_on_checks_requested(name):
    mg = _triggers(_load(name))["merge_group"] or {}
    assert mg.get("types") == ["checks_requested"], f"{name}: merge_group {mg}"


@pytest.mark.parametrize("name,job_id", [(n, j) for n, jobs in REQUIRED.items() for j in jobs])
def test_required_job_reports_its_id_as_the_check_name_on_merge_group(name, job_id):
    job = _load(name)["jobs"][job_id]
    # A `name:` would change the check name the ruleset matches.
    assert "name" not in job, f"{name}:{job_id} sets name {job['name']!r}"
    cond = str(job.get("if", ""))
    assert "merge_group" not in cond, f"{name}:{job_id} is conditioned on merge_group: {cond}"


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
