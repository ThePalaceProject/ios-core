"""The macOS workflows wait for the cheap checks, and a red one never starts the shards.

Unit Tests and NonDRM Build each have a `preflight` job that runs
scripts/ci-preflight-wait.py. In Unit Tests the shards wait for it and the
build does not; the build polls once before it compiles and stops on a red
check. These tests read the workflow YAML and evaluate
the real `if:` conditions and gate script, so a condition that reads right but
evaluates wrong fails here.

A skipped job reports as passed, so a red cheap check must leave the required
checks red, not skipped: Unit Tests' `build-and-test` fails on a red preflight,
and `build-nodrm` runs on Ubuntu and fails in its first step. Each workflow
then stays red until it is re-run, whatever the other one saw.
"""
from __future__ import annotations

import importlib.util
import os
import subprocess
import sys
from pathlib import Path

import pytest
import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
from gh_expr import evaluate  # noqa: E402

REPO = Path(__file__).resolve().parents[2]
WF = REPO / ".github" / "workflows"
CHEAP = ["tooling-integrity", "flake-lint", "pr-text"]
MACOS = ["unit-testing.yml", "non-drm-build.yml"]

_spec = importlib.util.spec_from_file_location("ci_preflight_wait", REPO / "scripts/ci-preflight-wait.py")
pw = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(pw)


def load(name):
    return yaml.safe_load((WF / name).read_text())


def needs(job):
    n = job.get("needs", [])
    return [n] if isinstance(n, str) else list(n)


def preflight(name):
    return load(name)["jobs"]["preflight"]


# --- the preflight job ------------------------------------------------------

@pytest.mark.parametrize("wf", MACOS)
def test_preflight_runs_on_ubuntu_with_no_needs_and_read_only_checks(wf):
    job = preflight(wf)
    assert job["runs-on"] == "ubuntu-latest"
    assert "needs" not in job, "preflight must start at once, beside `changes`"
    assert "if" not in job, "a skipped preflight would skip the build"
    assert job["permissions"] == {"checks": "read", "contents": "read"}


@pytest.mark.parametrize("wf", MACOS)
def test_preflight_waits_for_exactly_the_cheap_checks_on_the_head_commit(wf):
    step = next(s for s in preflight(wf)["steps"] if "ci-preflight-wait.py" in str(s.get("run", "")))
    words = step["run"].split()
    named = [words[i + 1] for i, w in enumerate(words) if w == "--check"]
    assert named == CHEAP
    assert step["env"]["SHA"] == "${{ github.event.pull_request.head.sha }}"
    assert "--deadline-minutes" not in step["run"], "the script's 20-minute default is the design"
    assert preflight(wf)["timeout-minutes"] > 20


def test_the_cheap_check_names_are_real_job_names():
    """A renamed job would leave the poll waiting for a check that never appears."""
    tooling = load("tooling-checks.yml")["jobs"]
    hygiene = load("pr-hygiene.yml")["jobs"]
    for name in CHEAP:
        job = tooling.get(name) or hygiene.get(name)
        assert job is not None, f"no job named {name}"
        assert job.get("name", name) == name


@pytest.mark.parametrize("wf", MACOS)
@pytest.mark.parametrize("event,author,waits", [
    ("merge_group", "", False),
    ("workflow_dispatch", "", False),
    ("pull_request", "dependabot[bot]", False),
    ("pull_request", "someone", True),
])
def test_preflight_waits_only_on_human_pull_requests(wf, event, author, waits):
    """Every step skips otherwise, so the job passes at once."""
    ctx = {"github.event_name": event, "github.event.pull_request.user.login": author}
    steps = preflight(wf)["steps"]
    assert steps
    assert [evaluate(s.get("if"), ctx) for s in steps] == [waits] * len(steps)


# --- the macOS jobs never start on a red preflight --------------------------

def _ctx(event="pull_request", run="true", changes="success", pre="success"):
    return {"github.event_name": event, "needs.changes.outputs.run": run,
            "needs.changes.result": changes, "needs.preflight.result": pre}


NODRM_RUNS_ON = "${{ needs.preflight.result == 'success' && 'macos-26' || 'ubuntu-latest' }}"


def nodrm_runner(pre: str) -> str:
    """The runner the build-nodrm job gets for a preflight result."""
    build = load("non-drm-build.yml")["jobs"]["build"]
    assert build["runs-on"] == NODRM_RUNS_ON
    return "macos-26" if pre == "success" else "ubuntu-latest"


def nodrm_stop_step():
    return load("non-drm-build.yml")["jobs"]["build"]["steps"][0]


def run_nodrm_stop_step(pre: str):
    step = nodrm_stop_step()
    assert step["env"]["PREFLIGHT"] == "${{ needs.preflight.result }}"
    return subprocess.run(["bash", "-c", step["run"]], capture_output=True, text=True,
                          env={**os.environ, "PREFLIGHT": pre})


PRS = [("pull_request", "true", "success"),
       ("pull_request", "", "failure"),          # noDRM builds when `changes` failed
       ("workflow_dispatch", "true", "success")]


@pytest.mark.parametrize("pre", ["failure", "cancelled", "skipped"])
@pytest.mark.parametrize("event,run,changes", PRS)
def test_unit_tests_shards_and_report_skip_unless_preflight_succeeded(pre, event, run, changes):
    jobs = load("unit-testing.yml")["jobs"]
    for job_id in ("test", "report"):
        assert "preflight" in needs(jobs[job_id]), job_id
        ctx = {**_ctx(event, run, changes, pre), "needs.build.result": "success"}
        assert not evaluate(jobs[job_id]["if"], ctx), job_id
        if run == "true":
            assert evaluate(jobs[job_id]["if"], {**ctx, "needs.preflight.result": "success"}), job_id


@pytest.mark.parametrize("pre", ["failure", "cancelled", "skipped", "success"])
def test_the_unit_tests_build_starts_without_waiting_for_preflight(pre):
    build = load("unit-testing.yml")["jobs"]["build"]
    assert "preflight" not in needs(build)
    assert evaluate(build["if"], _ctx(pre=pre))
    assert build["permissions"] == {"checks": "read", "contents": "read"}


def _build_steps():
    return load("unit-testing.yml")["jobs"]["build"]["steps"]


def _stop_step():
    return next(s for s in _build_steps() if s.get("name") == "Stop if a cheap check is already red")


def test_the_build_polls_the_cheap_checks_once_before_it_compiles():
    names = [s.get("name") for s in _build_steps()]
    stop = names.index("Stop if a cheap check is already red")
    assert stop < names.index("Build for testing")
    assert names.index("Checkout main repo and submodules") < stop
    step = _stop_step()
    words = step["run"].split()
    assert [words[i + 1] for i, w in enumerate(words) if w == "--check"] == CHEAP
    assert words[words.index("--deadline-minutes") + 1] == "0"
    assert step["env"]["SHA"] == "${{ github.event.pull_request.head.sha }}"
    assert "continue-on-error" not in step


@pytest.mark.parametrize("event,author,runs", [
    ("merge_group", "", False), ("workflow_dispatch", "", False),
    ("pull_request", "dependabot[bot]", False), ("pull_request", "someone", True)])
def test_the_build_poll_runs_only_on_human_pull_requests(event, author, runs):
    ctx = {"github.event_name": event, "github.event.pull_request.user.login": author}
    assert evaluate(_stop_step()["if"], ctx) == runs


@pytest.mark.parametrize("pre", ["failure", "cancelled", "skipped"])
@pytest.mark.parametrize("event,run,changes", PRS)
def test_build_nodrm_fails_on_ubuntu_unless_preflight_succeeded(pre, event, run, changes):
    """The job runs (so its required check reports) but never on macOS."""
    build = load("non-drm-build.yml")["jobs"]["build"]
    assert "preflight" in needs(build)
    assert evaluate(build["if"], _ctx(event, run, changes, pre))
    assert nodrm_runner(pre) == "ubuntu-latest"
    step = nodrm_stop_step()
    assert evaluate(step["if"], {"needs.preflight.result": pre})
    r = run_nodrm_stop_step(pre)
    assert r.returncode == 1
    assert f"preflight: {pre}" in r.stdout


def test_a_green_preflight_keeps_both_builds_running_on_macos():
    assert evaluate(load("unit-testing.yml")["jobs"]["build"]["if"], _ctx())
    assert evaluate(load("non-drm-build.yml")["jobs"]["build"]["if"], _ctx())
    assert nodrm_runner("success") == "macos-26"
    assert not evaluate(nodrm_stop_step()["if"], {"needs.preflight.result": "success"})


def test_build_nodrm_still_skips_when_no_input_changed():
    build = load("non-drm-build.yml")["jobs"]["build"]
    assert not evaluate(build["if"], _ctx(run="false", pre="failure"))
    assert not evaluate(build["if"], _ctx(event="merge_group", pre="success"))


# --- a red cheap check leaves a required check red ---------------------------

def _gate(tmp_path, **env):
    job = load("unit-testing.yml")["jobs"]["build-and-test"]
    run = next(s for s in job["steps"] if s.get("id") == "eval")["run"]
    out = tmp_path / "out"
    out.write_text("")
    base = {"GITHUB_OUTPUT": str(out), "CHANGES": "success", "RUN": "true", "FLOORS": "",
            "FLOORS_STATUS": "", "EVENT": "pull_request", "PREFLIGHT": "success",
            "BUILD": "skipped", "TEST": "skipped", "REPORT": "skipped"}
    return subprocess.run(["bash", "-c", run], capture_output=True, text=True,
                          env={**os.environ, **base, **env})


def test_the_gate_reads_the_preflight_result():
    job = load("unit-testing.yml")["jobs"]["build-and-test"]
    assert "preflight" in needs(job)
    assert job["if"] == "always()"
    ev = next(s for s in job["steps"] if s.get("id") == "eval")
    assert ev["env"]["PREFLIGHT"] == "${{ needs.preflight.result }}"


@pytest.mark.parametrize("red", CHEAP)
@pytest.mark.parametrize("run", ["true", "false"])
def test_a_red_cheap_check_leaves_the_required_checks_red(tmp_path, red, run):
    """The chain end to end: the poll ends red, so preflight fails, the Unit Tests
    shards are skipped and build-and-test is red, and build-nodrm fails on Ubuntu."""
    runs = {n: [{"name": n, "id": 1, "status": "completed", "conclusion": "success"}] for n in CHEAP}
    runs[red] = [{"name": red, "id": 1, "status": "completed", "conclusion": "failure"}]
    rc = pw.wait(lambda: [r for rs in runs.values() for r in rs], CHEAP, deadline_s=0, interval_s=0,
                 now=lambda: 0, sleep=lambda _s: None, log=lambda _m: None)
    assert rc == 1
    pre = "failure"
    assert not evaluate(load("unit-testing.yml")["jobs"]["test"]["if"], _ctx(pre=pre))
    r = _gate(tmp_path, RUN=run, PREFLIGHT=pre)
    assert r.returncode == 1, r.stdout
    assert "preflight: failure" in r.stdout
    assert "the shards did not run" in r.stdout
    if run == "true":
        assert nodrm_runner(pre) == "ubuntu-latest"
        assert run_nodrm_stop_step(pre).returncode == 1


def test_build_and_test_still_passes_a_docs_only_pull_request(tmp_path):
    r = _gate(tmp_path, RUN="false", PREFLIGHT="success")
    assert r.returncode == 0, r.stdout


def test_build_and_test_still_passes_the_merge_queue(tmp_path):
    r = _gate(tmp_path, EVENT="merge_group", PREFLIGHT="success")
    assert r.returncode == 0, r.stdout


def test_the_required_check_names_are_unchanged():
    unit = load("unit-testing.yml")["jobs"]
    assert "build-and-test" in unit and "name" not in unit["build-and-test"]
    assert load("non-drm-build.yml")["jobs"]["build"]["name"] == "build-nodrm"
    for wf in MACOS:
        assert "name" not in preflight(wf), "preflight must not take a required check's name"
