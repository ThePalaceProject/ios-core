"""Tests for scripts/ci-test-selection-audit.py: the post-nightly audit and the state it hands to selection.

The planted-miss test runs the chain the design asks for: a selected run that
left out a class, a nightly where that class fails every iteration, an audit
that ends red, and a `changes` decision that then runs the full suite.
"""
from __future__ import annotations

import importlib.util
import json
import subprocess
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "scripts" / "ci-test-selection-audit.py"
spec = importlib.util.spec_from_file_location("ci_test_selection_audit", SCRIPT)
aud = importlib.util.module_from_spec(spec)
spec.loader.exec_module(aud)
spec2 = importlib.util.spec_from_file_location("ci_test_selection", REPO / "scripts" / "ci-test-selection.py")
sel = importlib.util.module_from_spec(spec2)
spec2.loader.exec_module(sel)

NOW = datetime(2026, 12, 3, 12, 0, tzinfo=timezone.utc)
FAIL3 = {"test": "BrokenTests.testA", "verdicts": ["failed", "failed", "failed"]}
FLAKY = {"test": "FlakyTests.testB", "verdicts": ["failed", "passed"]}


def _selected(*classes, mode="selected"):
    return {"mode": mode, "classes": {f"PalaceTests/{c}": "r" for c in classes}}


# --------------------------------------------------------------------------
# audit
# --------------------------------------------------------------------------

def test_audit_AFailureOutsideASelection_IsAMiss():
    r = aud.audit([FAIL3], {"1901": _selected("OtherTests")})
    assert r["misses"] == [{"pull_request": "1901", "test": "BrokenTests.testA", "mode": "selected"}]


def test_audit_AFailureInsideTheSelection_IsNotAMiss():
    assert aud.audit([FAIL3], {"1901": _selected("BrokenTests")})["misses"] == []


@pytest.mark.parametrize("mode", ["full", "none"])
def test_audit_AFullOrSkippedRun_CannotMiss(mode):
    assert aud.audit([FAIL3], {"1901": {"mode": mode, "classes": None}})["misses"] == []


def test_audit_ALintOnlySelectionCanMiss():
    assert aud.audit([FAIL3], {"1901": _selected("LintTests", mode="lint-only")})["misses"]


def test_audit_AFailureInSomeIterationsOnly_IsListedNotCounted():
    r = aud.audit([FLAKY], {"1901": _selected("OtherTests")})
    assert r["misses"] == [] and r["listed"] == [FLAKY]


def test_audit_AnUnreadableSelection_IsUnproven():
    r = aud.audit([], {"1901": None, "1902": {"mode": "bogus"}})
    assert r["unproven"] == ["1901", "1902"]


# --------------------------------------------------------------------------
# state
# --------------------------------------------------------------------------

def _run(id_, hours_ago, conclusion="success", title="Test selection audit", status="completed"):
    return {"databaseId": id_, "createdAt": (NOW - timedelta(hours=hours_ago)).isoformat(),
            "conclusion": conclusion, "status": status, "displayTitle": title}


@pytest.mark.parametrize("runs,expected", [
    ([], "missing"),
    ([_run(1, 1, status="in_progress", conclusion="")], "missing"),
    ([_run(1, 1, conclusion="cancelled")], "missing"),
    ([_run(1, 49)], "stale"),
    ([_run(1, 47)], "ok"),
    ([_run(1, 1, "failure")], "red"),
    # A scheduled green run after a red one does not clear it.
    ([_run(2, 1), _run(1, 20, "failure")], "red"),
    # A reviewed green run does.
    ([_run(3, 1), _run(2, 5, title=aud.REVIEWED_TITLE), _run(1, 20, "failure")], "ok"),
    # A red run after the reviewed one is red again.
    ([_run(3, 1, "failure"), _run(2, 5, title=aud.REVIEWED_TITLE), _run(1, 20, "failure")], "red"),
    # A reviewed run that failed clears nothing.
    ([_run(2, 1, "failure", title=aud.REVIEWED_TITLE), _run(1, 20, "failure")], "red"),
])
def test_state(runs, expected):
    assert aud.state(runs, NOW)[0] == expected


# --------------------------------------------------------------------------
# The planted miss, end to end through the command line
# --------------------------------------------------------------------------

def test_planted_miss_TurnsTheAuditRedAndTheNextDecisionFull(tmp_path):
    failures = tmp_path / "failures.json"
    failures.write_text(json.dumps([FAIL3, FLAKY]))
    sels = tmp_path / "selections"
    sels.mkdir()
    (sels / "1901.json").write_text(json.dumps(_selected("OtherTests", "SignInTests")))
    (sels / "1902.json").write_text(json.dumps({"mode": "full", "classes": None}))
    r = subprocess.run([sys.executable, str(SCRIPT), "audit", "--failures", str(failures),
                        "--selections", str(sels), "--out", str(tmp_path / "a.json")],
                       capture_output=True, text=True)
    assert r.returncode == 1
    assert "miss: #1901" in r.stdout and "BrokenTests.testA" in r.stdout

    runs = tmp_path / "runs.json"
    runs.write_text(json.dumps([_run(10, 1, "failure")]))
    r = subprocess.run([sys.executable, str(SCRIPT), "state", "--runs", str(runs),
                        "--now", NOW.isoformat()], capture_output=True, text=True)
    state = r.stdout.split("\t")[0]
    assert state == "red"

    proposal = tmp_path / "p.json"
    proposal.write_text(json.dumps({"stage": "package", "mode": "selected",
                                    "classes": {"PalaceTests/OtherTests": "r"}}))
    doc = sel.decide(["Palace/Packages/PalaceAuth/Sources/PalaceAuth/X.swift"], event="pull_request",
                     base_ref="develop", head_ref="fix/x", switch="package", labels=[],
                     proposals=[str(proposal)], relevant=set(), audit_state=state)
    assert doc["mode"] == "full" and "audit" in doc["reasons"][0]


def test_audit_AMissingSelectionFileMarker_IsRed(tmp_path):
    failures = tmp_path / "failures.json"
    failures.write_text("[]")
    sels = tmp_path / "selections"
    sels.mkdir()
    (sels / "1903.missing").write_text("")
    r = subprocess.run([sys.executable, str(SCRIPT), "audit", "--failures", str(failures),
                        "--selections", str(sels)], capture_output=True, text=True)
    assert r.returncode == 1 and "#1903" in r.stdout


def test_audit_NoFailuresAndFullSelections_IsGreen(tmp_path):
    failures = tmp_path / "failures.json"
    failures.write_text(json.dumps([FAIL3]))
    sels = tmp_path / "selections"
    sels.mkdir()
    (sels / "1904.json").write_text(json.dumps({"mode": "full", "classes": None}))
    r = subprocess.run([sys.executable, str(SCRIPT), "audit", "--failures", str(failures),
                        "--selections", str(sels)], capture_output=True, text=True)
    assert r.returncode == 0, r.stdout


def test_state_AnUnreadableRunListIsMissing(tmp_path):
    r = subprocess.run([sys.executable, str(SCRIPT), "state", "--runs", str(tmp_path / "x.json")],
                       capture_output=True, text=True)
    assert r.returncode == 0 and r.stdout.startswith("missing\t")


# --------------------------------------------------------------------------
# collect helpers
# --------------------------------------------------------------------------

def _r(id_, hours_ago, conclusion="success", event="workflow_dispatch"):
    return {"databaseId": id_, "createdAt": (NOW - timedelta(hours=hours_ago)).isoformat(),
            "conclusion": conclusion, "event": event}


def test_previous_green_nightly_SkipsRedOnesAndLaterOnes():
    nightly = _r(5, 0)
    runs = [nightly, _r(6, -1), _r(4, 24, "failure"), _r(3, 48), _r(2, 72)]
    assert aud.previous_green_nightly(runs, nightly)["databaseId"] == 3
    assert aud.previous_green_nightly([nightly, _r(4, 24, "failure")], nightly) is None


def test_merged_between_IsHalfOpen():
    prs = [{"number": 1, "mergedAt": (NOW - timedelta(hours=10)).isoformat()},
           {"number": 2, "mergedAt": NOW.isoformat()},
           {"number": 3, "mergedAt": (NOW - timedelta(hours=30)).isoformat()},
           {"number": 4, "mergedAt": None}]
    got = aud.merged_between(prs, NOW - timedelta(hours=30), NOW)
    assert [p["number"] for p in got] == [1, 3]


def test_selection_run_TakesTheNewestPullRequestRun():
    runs = [_r(1, 5, event="pull_request"), _r(2, 1, event="pull_request"), _r(3, 0, event="merge_group")]
    assert aud.selection_run(runs)["databaseId"] == 2
    assert aud.selection_run([_r(3, 0, event="merge_group")]) is None


# --------------------------------------------------------------------------
# Wiring
# --------------------------------------------------------------------------

yaml = pytest.importorskip("yaml")
AUDIT_WF = yaml.safe_load((REPO / ".github/workflows/test-selection-audit.yml").read_text())
UNIT_WF = yaml.safe_load((REPO / ".github/workflows/unit-testing.yml").read_text())


def test_the_audit_runs_after_nightlies_and_by_hand():
    on = AUDIT_WF.get("on", AUDIT_WF.get(True))
    assert on["workflow_run"]["workflows"] == ["Unit Tests"]
    assert on["workflow_run"]["branches"] == ["develop"]
    assert on["workflow_dispatch"]["inputs"]["reviewed"]["type"] == "boolean"
    cond = AUDIT_WF["jobs"]["audit"]["if"]
    assert "github.event.workflow_run.event == 'workflow_dispatch'" in cond


def test_a_reviewed_dispatch_carries_the_title_state_reads():
    assert aud.REVIEWED_TITLE in AUDIT_WF["run-name"]


def test_the_audit_step_fails_on_a_miss_unless_reviewed():
    run = next(s for s in AUDIT_WF["jobs"]["audit"]["steps"] if s.get("name") == "Audit")["run"]
    assert "scripts/ci-test-selection-audit.py audit" in run
    assert 'rc=${PIPESTATUS[0]}' in run and '[ "$REVIEWED" = "true" ]' in run and 'exit "$rc"' in run
    assert "continue-on-error" not in next(s for s in AUDIT_WF["jobs"]["audit"]["steps"]
                                         if s.get("name") == "Audit")


def test_the_changes_job_hands_the_audit_state_to_the_decision():
    steps = UNIT_WF["jobs"]["changes"]["steps"]
    read = next(s for s in steps if s.get("name") == "Read the selection audit state")
    assert "--workflow test-selection-audit.yml" in read["run"]
    assert "ci-test-selection-audit.py state" in read["run"]
    decide = next(s for s in steps if s.get("id") == "decide")
    assert '--audit-state "$(cut -f1 audit-state.txt)"' in decide["run"]
    # Listed with a limit, and the limit is handed to `state` so a cut list is caught.
    assert "--limit 1000" in read["run"] and "state --runs audit-runs.json --limit 1000" in read["run"]


# --------------------------------------------------------------------------
# Review gaps: lists cut at their limit, the audit step's exit, the default state
# --------------------------------------------------------------------------

def test_collect_SearchesByMergeDateAndRefusesAListAtItsLimit(tmp_path, monkeypatch):
    calls = []
    nightly = {"databaseId": 9, "conclusion": "success", "createdAt": NOW.isoformat()}

    def fake(args):
        calls.append(args)
        if args[:2] == ["run", "list"] and "--event" in args:
            return [nightly]
        if args[:2] == ["pr", "list"]:
            return [{"number": i, "mergedAt": NOW.isoformat(), "headRefOid": "x"}
                    for i in range(aud.PR_LIMIT)]
        return []
    monkeypatch.setattr(aud, "_gh_json", fake)
    with pytest.raises(aud.IncompleteListError):
        aud.collect("o/r", 9, tmp_path / "sel")
    pr_call = next(a for a in calls if a[:2] == ["pr", "list"])
    assert any(a.startswith("merged:>=") for a in pr_call)


def test_check_complete_PassesBelowTheLimit():
    aud.check_complete([1, 2], 3)
    with pytest.raises(aud.IncompleteListError):
        aud.check_complete([1, 2, 3], 3)


@pytest.mark.parametrize("runs,truncated,expected", [
    ([_run(2, 1), _run(1, 20)], True, "missing"),
    ([_run(2, 1), _run(1, 20)], False, "ok"),
    ([_run(2, 1), _run(1, 20, title=aud.REVIEWED_TITLE)], True, "ok"),
])
def test_state_ATruncatedListMustReachAReviewedRun(runs, truncated, expected):
    assert aud.state(runs, NOW, truncated=truncated)[0] == expected


def test_state_cli_UsesTheLimitToDetectTruncation(tmp_path):
    runs = tmp_path / "runs.json"
    runs.write_text(json.dumps([_run(2, 1), _run(1, 20)]))
    args = [sys.executable, str(SCRIPT), "state", "--runs", str(runs), "--now", NOW.isoformat()]
    assert subprocess.run(args + ["--limit", "2"], capture_output=True, text=True).stdout.startswith("missing")
    assert subprocess.run(args + ["--limit", "3"], capture_output=True, text=True).stdout.startswith("ok")


def test_audit_ATestKilledInEveryIteration_IsAMiss():
    killed = {"test": "HangTests.testA", "verdicts": ["killed"]}
    assert aud.audit([killed], {"1": _selected("OtherTests")})["misses"]


def test_audit_cli_AnUnreadableSelectionFile_IsUnproven(tmp_path):
    failures = tmp_path / "f.json"
    failures.write_text("[]")
    sels = tmp_path / "s"
    sels.mkdir()
    (sels / "1905.json").write_text("{not json")
    r = subprocess.run([sys.executable, str(SCRIPT), "audit", "--failures", str(failures),
                        "--selections", str(sels)], capture_output=True, text=True)
    assert r.returncode == 1 and "#1905" in r.stdout


def _audit_step(tmp_path, rc, reviewed):
    step = next(s for s in AUDIT_WF["jobs"]["audit"]["steps"] if s.get("name") == "Audit")
    stub = tmp_path / "bin"
    stub.mkdir()
    (stub / "python3").write_text(f"#!/bin/sh\necho audit output\nexit {rc}\n")
    (stub / "python3").chmod(0o755)
    summary = tmp_path / "summary"
    summary.write_text("")
    env = {"PATH": f"{stub}:/usr/bin:/bin", "REVIEWED": reviewed, "GITHUB_STEP_SUMMARY": str(summary)}
    return subprocess.run(["bash", "-c", step["run"]], env=env, capture_output=True, text=True).returncode


@pytest.mark.parametrize("rc,reviewed,expected", [
    (1, "false", 1), (1, "", 1), (1, "true", 0), (0, "false", 0), (0, "true", 0), (2, "false", 2),
])
def test_the_audit_step_passes_a_red_audit_only_when_reviewed(tmp_path, rc, reviewed, expected):
    assert _audit_step(tmp_path, rc, reviewed) == expected


def test_decide_cli_WithoutAnAuditState_RunsTheFullSuite(tmp_path):
    changed = tmp_path / "c.txt"
    changed.write_text("Palace/Packages/PalaceAuth/Sources/PalaceAuth/X.swift\n")
    labels = tmp_path / "l.txt"
    labels.write_text("")
    prop = tmp_path / "p.json"
    prop.write_text(json.dumps({"stage": "package", "mode": "selected",
                                "classes": {"PalaceTests/OtherTests": "r"}}))
    out = tmp_path / "s.json"
    subprocess.run([sys.executable, str(REPO / "scripts/ci-test-selection.py"), "decide",
                    "--event", "pull_request", "--base-ref", "develop", "--head-ref", "fix/x",
                    "--switch", "package", "--changed", str(changed), "--labels", str(labels),
                    "--proposal", str(prop), "--out", str(out)], check=True, capture_output=True)
    doc = json.loads(out.read_text())
    assert doc["mode"] == "full" and "audit is unknown" in doc["reasons"][0]


def _fake_gh(nightly, prs, prior=()):
    def fake(args):
        if args[:2] == ["run", "list"] and "--event" in args:
            return [nightly, *prior]
        if args[:2] == ["pr", "list"]:
            return prs
        return []          # no Unit Tests run for the head: the pull request is marked missing
    return fake


def test_main_collect_ExitsRedWhenThePullRequestListIsCut(tmp_path, monkeypatch):
    """The error comes before any selection file is written; exiting 0 would
    leave the Audit step an empty directory to pass."""
    nightly = {"databaseId": 9, "conclusion": "success", "createdAt": NOW.isoformat()}
    prs = [{"number": i, "mergedAt": NOW.isoformat(), "headRefOid": "x"} for i in range(aud.PR_LIMIT)]
    monkeypatch.setattr(aud, "_gh_json", _fake_gh(nightly, prs))
    assert aud.main(["x", "collect", "--run", "9", "--out-dir", str(tmp_path / "sel")]) == 1


def test_collect_WithNoEarlierGreenNightly_AuditsTheLast48Hours(tmp_path, monkeypatch):
    nightly = {"databaseId": 9, "conclusion": "success", "createdAt": NOW.isoformat()}
    red = {"databaseId": 8, "conclusion": "failure", "createdAt": (NOW - timedelta(hours=24)).isoformat()}
    prs = [{"number": 1, "mergedAt": (NOW - timedelta(hours=40)).isoformat(), "headRefOid": "a"},
           {"number": 2, "mergedAt": (NOW - timedelta(hours=50)).isoformat(), "headRefOid": "b"}]
    monkeypatch.setattr(aud, "_gh_json", _fake_gh(nightly, prs, prior=[red]))
    assert aud.collect("o/r", 9, tmp_path / "sel") == ["1"]
    assert (tmp_path / "sel" / "1.missing").exists()
