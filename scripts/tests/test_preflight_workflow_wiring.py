"""The macOS workflows wait for the cheap checks, and a red one never starts macOS.

Unit Tests and NonDRM Build each have a `preflight` job that runs
scripts/ci-preflight-wait.py. These tests read the workflow YAML and evaluate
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
# tooling-quick, not tooling-integrity: the latter also runs the scripts/tests
# pytest suite (about 10 minutes), which the macOS jobs need not wait for.
CHEAP = ["tooling-quick", "flake-lint", "pr-text"]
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
def test_unit_tests_build_skips_unless_preflight_succeeded(pre, event, run, changes):
    build = load("unit-testing.yml")["jobs"]["build"]
    assert "preflight" in needs(build)
    assert not evaluate(build["if"], _ctx(event, run, changes, pre))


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
    build is skipped and build-and-test is red, and build-nodrm fails on Ubuntu."""
    runs = {n: [{"name": n, "id": 1, "status": "completed", "conclusion": "success"}] for n in CHEAP}
    runs[red] = [{"name": red, "id": 1, "status": "completed", "conclusion": "failure"}]
    rc = pw.wait(lambda: [r for rs in runs.values() for r in rs], CHEAP, deadline_s=0, interval_s=0,
                 now=lambda: 0, sleep=lambda _s: None, log=lambda _m: None)
    assert rc == 1
    pre = "failure"
    assert not evaluate(load("unit-testing.yml")["jobs"]["build"]["if"], _ctx(pre=pre))
    r = _gate(tmp_path, RUN=run, PREFLIGHT=pre)
    assert r.returncode == 1, r.stdout
    assert "preflight: failure" in r.stdout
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


# --- tooling-quick is what the preflight waits for; tooling-integrity stays whole ---

PYTEST_SUITE = "python3 -m pytest scripts/tests/"


def _tooling():
    return load("tooling-checks.yml")["jobs"]


def _runs(job):
    return [str(step.get("run", "")) for step in job["steps"]]


def test_the_preflight_waits_for_no_job_that_runs_the_pytest_suite():
    jobs = _tooling()
    assert not any(PYTEST_SUITE in r for r in _runs(jobs["tooling-quick"]))
    assert not any(PYTEST_SUITE in r for r in _runs(jobs["flake-lint"]))


def test_tooling_integrity_runs_the_pytest_suite_and_only_slow_work():
    """The quick gates live in tooling-quick; a copy here would run them twice."""
    jobs = _tooling()
    pytest_steps = [st for st in jobs["tooling-integrity"]["steps"] if PYTEST_SUITE in str(st.get("run", ""))]
    assert len(pytest_steps) == 1
    # The whole directory, not one file of it: the last command of the step.
    last = [l.strip() for l in pytest_steps[0]["run"].splitlines() if l.strip()][-1]
    assert last == "python3 -m pytest scripts/tests/ -q", last
    assert not any("bash -n" in r for r in _runs(jobs["tooling-integrity"]))
    assert any("bash -n" in r for r in _runs(jobs["tooling-quick"]))


def test_tooling_quick_runs_on_every_event_tooling_integrity_did():
    job = _tooling()["tooling-quick"]
    assert job["runs-on"] == "ubuntu-latest"
    assert "if" not in job and "needs" not in job


def _quick_gate_step():
    job = _tooling()["tooling-integrity"]
    return next(st for st in job["steps"] if "TOOLING_QUICK" in (st.get("env") or {}))


@pytest.mark.parametrize("quick", ["success", "failure", "cancelled", "skipped"])
def test_the_required_tooling_integrity_still_fails_when_tooling_quick_does(quick):
    """The merge queue and branch rules require tooling-integrity by name. It
    needs tooling-quick and runs whatever that result was, so a red quick gate
    still turns the required check red."""
    job = _tooling()["tooling-integrity"]
    assert needs(job) == ["tooling-quick"]
    # always(), not !cancelled(): a cancelled queue run would skip the required
    # check, and a skipped check reads as passed.
    assert job["if"] == "always()"
    assert evaluate(job["if"], {"needs.tooling-quick.result": quick})
    step = _quick_gate_step()
    assert step["env"]["TOOLING_QUICK"] == "${{ needs.tooling-quick.result }}"
    assert "if" not in step and not step.get("continue-on-error")
    r = subprocess.run(["bash", "-c", step["run"]], capture_output=True, text=True,
                       env={**os.environ, "TOOLING_QUICK": quick})
    assert (r.returncode == 0) == (quick == "success"), r.stdout + r.stderr


def test_tooling_integrity_checks_tooling_quick_before_anything_else():
    """When concurrency cancels a run, tooling-integrity still starts (if:
    always()). With the gate first it fails in seconds instead of running the
    whole pytest suite first (run 47239671291: 13 minutes, then red)."""
    steps = _tooling()["tooling-integrity"]["steps"]
    assert "TOOLING_QUICK" in (steps[0].get("env") or {}), [s.get("name") for s in steps]
    pytest_at = next(i for i, st in enumerate(steps) if PYTEST_SUITE in str(st.get("run", "")))
    assert pytest_at > 0
