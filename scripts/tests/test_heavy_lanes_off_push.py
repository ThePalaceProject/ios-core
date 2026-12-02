"""Thread Sanitizer, UI Journeys and Ledger Analysis no longer run on every push.

Each took a macOS runner, from a pool of about five, on every push to a pull
request into develop (about 49 macOS minutes a push together). They now run on
a pull request into develop only with the `full-ci` label, always on one into
main, release/* or hotfix/*, on a dispatch, and every night on develop through
nightly.yml. Each macOS job's condition is evaluated (scripts/tests/gh_expr.py)
under each kind of event, not grepped.
"""
from __future__ import annotations

import sys
from pathlib import Path

import pytest
import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
from gh_expr import evaluate  # noqa: E402

REPO = Path(__file__).resolve().parents[2]
WF = REPO / ".github" / "workflows"
LANES = {"tsan.yml": "tsan", "ui-journeys.yml": "journeys", "ledger.yml": "analyze"}


def load(name):
    d = yaml.safe_load((WF / name).read_text())
    d["on"] = d.get("on") or d.get(True)
    return d


def ctx(event="pull_request", base="develop", labels=(), actor="someone", fork=False):
    return {"github.event_name": event, "github.base_ref": base if event == "pull_request" else "",
            "github.event.pull_request.labels.*.name": list(labels),
            "github.event.pull_request.head.repo.full_name": "someone/fork" if fork else "ThePalaceProject/ios-core",
            "github.repository": "ThePalaceProject/ios-core", "github.actor": actor}


def runs(name, **kw):
    job = load(name)["jobs"][LANES[name]]
    return evaluate(job.get("if"), ctx(**kw))


@pytest.mark.parametrize("name", LANES)
def test_a_pull_request_into_develop_does_not_run_it(name):
    assert not runs(name)
    assert not runs(name, labels=["bug", "ready"])


@pytest.mark.parametrize("name", LANES)
def test_the_full_ci_label_runs_it(name):
    assert runs(name, labels=["full-ci"])
    assert runs(name, labels=["bug", "full-ci"])


@pytest.mark.parametrize("name", LANES)
@pytest.mark.parametrize("base", ["main", "release/2.4.0", "hotfix/2.3.1"])
def test_a_pull_request_into_main_release_or_hotfix_runs_it(name, base):
    assert runs(name, base=base)


@pytest.mark.parametrize("name", LANES)
@pytest.mark.parametrize("event", ["workflow_dispatch", "schedule"])
def test_a_dispatch_or_schedule_runs_it(name, event):
    assert runs(name, event=event)


@pytest.mark.parametrize("name", LANES)
def test_adding_the_label_triggers_a_run(name):
    """`labeled` starts the workflow; the condition then sees the label."""
    on = load(name)["on"]["pull_request"]
    assert "labeled" in on["types"]
    assert {"opened", "synchronize", "reopened"} <= set(on["types"])
    assert "workflow_dispatch" in load(name)["on"]


def test_tsan_still_skips_dependabot_and_forks():
    assert not runs("tsan.yml", labels=["full-ci"], actor="dependabot[bot]")
    assert not runs("tsan.yml", labels=["full-ci"], fork=True)


def test_nightly_starts_every_full_lane_on_develop():
    doc = load("nightly.yml")
    assert doc["on"]["schedule"][0]["cron"] == "17 7 * * *"
    assert "workflow_dispatch" in doc["on"]
    assert doc["permissions"]["actions"] == "write"
    job = doc["jobs"]["dispatch"]
    assert job["runs-on"] == "ubuntu-latest"
    run = job["steps"][0]["run"]
    for wf in ("unit-testing.yml", "tsan.yml", "ui-journeys.yml", "ledger.yml"):
        assert wf in run and (WF / wf).exists()
        assert "workflow_dispatch" in load(wf)["on"], f"{wf} cannot be started by dispatch"
    assert "--ref develop" in run
    assert "rc=1" in run and "exit $rc" in run, "a lane that fails to start turns the nightly red"


def test_the_evaluator_rejects_unknown_context():
    with pytest.raises(AssertionError):
        evaluate("github.event.unknown == 'x'", {})
