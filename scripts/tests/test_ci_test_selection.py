"""Tests for scripts/ci-test-selection.py: the mode decision and the plan check.

The property this tooling must keep is one-sided: any doubt runs the full
suite. Each guard therefore has a test that it forces `full`, and the one path
that does not end in `full` (a switched-on stage with a valid proposal) has a
test that it is reached only when every guard passes.
"""
from __future__ import annotations

import importlib.util
import json
import subprocess
import sys
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "scripts" / "ci-test-selection.py"
spec = importlib.util.spec_from_file_location("ci_test_selection", SCRIPT)
sel = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sel)

APP_CHANGE = ["Palace/Book/TPPBook.swift"]
# The relevance script reads the tree for its scripts/ set; a fixed set keeps
# these tests independent of it. Its own tests cover that census.
RELEVANT: set[str] = set()


def _proposal(tmp_path, name="p.json", **over):
    doc = {"stage": "package", "mode": "selected",
           "classes": {"PalaceTests/TPPBookTests": "imports the package"},
           "extras": ["packages"], "reasons": ["change inside Palace/Packages/PalaceBookModel"]}
    doc.update(over)
    path = tmp_path / name
    path.write_text(json.dumps(doc))
    return str(path)


def _decide(tmp_path, changed=APP_CHANGE, **over):
    kw = dict(event="pull_request", base_ref="develop", head_ref="fix/thing",
              switch="package", labels=[], proposals=[_proposal(tmp_path, "default.json")],
              relevant=RELEVANT)
    kw.update(over)
    return sel.decide(changed, **kw)


def test_decide_WithEveryGuardPassed_UsesTheProposal(tmp_path):
    doc = _decide(tmp_path)
    assert doc["mode"] == "selected"
    assert doc["classes"] == {"PalaceTests/TPPBookTests": "imports the package"}
    assert doc["extras"] == ["packages"] and doc["stage"] == "package"


@pytest.mark.parametrize("over,reason", [
    (dict(event="workflow_dispatch"), "not a pull request"),
    (dict(event="merge_group"), "not a pull request"),
    (dict(event="schedule"), "not a pull request"),
    (dict(base_ref="main"), "is not develop"),
    (dict(base_ref="release/3.4.0"), "is not develop"),
    (dict(base_ref="hotfix/3.3.2-x"), "is not develop"),
    (dict(head_ref="feature/PP-1-x"), "feature branch"),
    (dict(labels=None), "labels could not be read"),
    (dict(labels=["bug", "full-ci"]), "full-ci label"),
    (dict(switch=None), "CI_TEST_SELECTION is off"),
    (dict(switch=""), "CI_TEST_SELECTION is off"),
    (dict(switch="off"), "CI_TEST_SELECTION is off"),
    (dict(switch="on"), "is not one of"),
    (dict(switch="lint-only"), "package selection is not switched on"),
    (dict(proposals=[]), "no selector ran"),
    (dict(changed=None), "could not be listed"),
])
def test_decide_WhenAGuardFails_RunsTheFullSuite(tmp_path, over, reason):
    doc = _decide(tmp_path, **over)
    assert doc["mode"] == "full"
    assert doc["classes"] is None
    assert doc["extras"] == list(sel.EXTRAS)
    assert any(reason in r for r in doc["reasons"]), doc["reasons"]


def test_decide_WithTheFileListAtTheApiCap_RunsTheFullSuite(tmp_path):
    changed = [f"Palace/F{i}.swift" for i in range(sel.MAX_CHANGED_FILES)]
    doc = _decide(tmp_path, changed=changed)
    assert doc["mode"] == "full" and "may be truncated" in doc["reasons"][0]


def test_decide_JustUnderTheApiCap_StillSelects(tmp_path):
    changed = [f"Palace/F{i}.swift" for i in range(sel.MAX_CHANGED_FILES - 1)]
    assert _decide(tmp_path, changed=changed)["mode"] == "selected"


def test_decide_WhenNothingRelevantChanged_RunsNothing(tmp_path):
    doc = _decide(tmp_path, changed=["docs/README.md"], switch="off")
    assert doc["mode"] == "none" and doc["extras"] == []


def test_decide_DocsOnlyOffAPullRequest_StillRunsFull(tmp_path):
    """The nightly and dispatch runs are the backstop; they never skip."""
    doc = _decide(tmp_path, changed=["docs/README.md"], event="workflow_dispatch")
    assert doc["mode"] == "full"


def test_decide_SwitchIsCaseAndSpaceInsensitive(tmp_path):
    assert _decide(tmp_path, switch=" Package ")["mode"] == "selected"


@pytest.mark.parametrize("switch,stage,expected", [
    ("lint-only", "lint-only", "lint-only"),
    ("package", "lint-only", "lint-only"),
    ("impact", "lint-only", "lint-only"),
    ("lint-only", "package", "full"),
    ("package", "package", "selected"),
    ("impact", "package", "selected"),
    ("lint-only", "impact", "full"),
    ("package", "impact", "full"),
    ("impact", "impact", "selected"),
])
def test_decide_TheSwitchIsALadderOfStages(tmp_path, switch, stage, expected):
    mode = "lint-only" if stage == "lint-only" else "selected"
    p = _proposal(tmp_path, stage=stage, mode=mode)
    assert _decide(tmp_path, switch=switch, proposals=[p])["mode"] == expected


@pytest.mark.parametrize("over,problem", [
    (dict(stage="everything"), "unknown stage"),
    (dict(mode="none"), "names mode"),
    (dict(mode="full", reasons=["a project setting changed"]), "a project setting changed"),
    (dict(classes={}), "proposed no classes"),
    (dict(classes=None), "proposed no classes"),
    (dict(classes=["PalaceTests/TPPBookTests"]), "proposed no classes"),
    (dict(classes={"TPPBookTests": "x"}), "malformed class names"),
    (dict(classes={"PalaceTests/TPPBookTests/testA": "x"}), "malformed class names"),
    (dict(classes={"OtherBundle/X": "x"}), "malformed class names"),
    (dict(extras=["everything"]), "unknown extras"),
    (dict(extras="packages"), "unknown extras"),
])
def test_decide_AnInvalidProposal_RunsTheFullSuite(tmp_path, over, problem):
    doc = _decide(tmp_path, proposals=[_proposal(tmp_path, **over)])
    assert doc["mode"] == "full"
    assert any(problem in r for r in doc["reasons"]), doc["reasons"]


def test_decide_AMissingOrBrokenProposalFile_RunsTheFullSuite(tmp_path):
    broken = tmp_path / "broken.json"
    broken.write_text("{not json")
    for p in (str(tmp_path / "absent.json"), str(broken)):
        doc = _decide(tmp_path, proposals=[p])
        assert doc["mode"] == "full"


def test_decide_TakesTheFirstAllowedProposal(tmp_path):
    lint = _proposal(tmp_path, "lint.json", stage="lint-only", mode="lint-only",
                     classes={"PalaceTests/LintTests": "reads sources"})
    pkg = _proposal(tmp_path, "pkg.json")
    assert _decide(tmp_path, proposals=[lint, pkg])["mode"] == "lint-only"
    # A full proposal first does not stop a later valid one.
    full = _proposal(tmp_path, "full.json", mode="full", reasons=["x"])
    assert _decide(tmp_path, proposals=[full, pkg])["mode"] == "selected"


def test_read_labels_MissingFileMeansUnreadable(tmp_path):
    assert sel.read_labels(str(tmp_path / "nope")) is None
    assert sel.read_labels(None) is None
    f = tmp_path / "labels"
    f.write_text("full-ci\n\nbug\n")
    assert sel.read_labels(str(f)) == ["full-ci", "bug"]


# --------------------------------------------------------------------------
# check-plan
# --------------------------------------------------------------------------

FULL_SEL = {"mode": "full", "classes": None, "extras": list(sel.EXTRAS)}
CLASSES = {"PalaceTests/A": 0, "PalaceTests/B": 1, "TenPrintCoverTests/C": 0}


def _plan(mode="full", classes=CLASSES, extras=None, **over):
    extras = extras if extras is not None else {"streaming-on": 0, "packages": 1}
    doc = {"mode": mode, "shards": 2, "classes": dict(classes), "extras": extras,
           "enumerated": len(classes)}
    doc.update(over)
    return doc


def test_check_plan_AFullPlanOfEveryClass_Passes():
    assert sel.check_plan(FULL_SEL, _plan()) == []


def test_check_plan_AFullPlanShortOfTheEnumeration_Fails():
    assert sel.check_plan(FULL_SEL, _plan(enumerated=4))


def test_check_plan_AFullPlanWithoutAnEnumerationCount_Fails():
    plan = _plan()
    del plan["enumerated"]
    assert sel.check_plan(FULL_SEL, plan)


def test_check_plan_AFullPlanThatDropsAnExtra_Fails():
    assert sel.check_plan(FULL_SEL, _plan(extras={"streaming-on": 0, "packages": None}))


def test_check_plan_ASelectedPlanForAFullSelection_Fails():
    assert sel.check_plan(FULL_SEL, _plan(mode="selected"))


def _selected(classes, extras=("packages",), mode="selected"):
    return {"mode": mode, "classes": {c: "r" for c in classes}, "extras": list(extras)}


def test_check_plan_ASelectedPlanEqualToTheSelection_Passes():
    s = _selected(["PalaceTests/A", "PalaceTests/B"])
    plan = _plan("selected", {"PalaceTests/A": 0, "PalaceTests/B": 0},
                 extras={"streaming-on": None, "packages": 0}, enumerated=900)
    assert sel.check_plan(s, plan) == []


def test_check_plan_ASelectedPlanMissingAClass_Fails():
    s = _selected(["PalaceTests/A", "PalaceTests/B"])
    plan = _plan("selected", {"PalaceTests/A": 0}, extras={"streaming-on": None, "packages": 0})
    problems = sel.check_plan(s, plan)
    assert any("not planned: PalaceTests/B" in p for p in problems)


def test_check_plan_ASelectedPlanWithAnUnselectedClass_Fails():
    s = _selected(["PalaceTests/A"])
    plan = _plan("selected", {"PalaceTests/A": 0, "PalaceTests/B": 0},
                 extras={"streaming-on": None, "packages": 0})
    assert any("not selected: PalaceTests/B" in p for p in sel.check_plan(s, plan))


def test_check_plan_AnExtraTheSelectionDidNotAskFor_Fails():
    s = _selected(["PalaceTests/A"], extras=())
    plan = _plan("selected", {"PalaceTests/A": 0}, extras={"streaming-on": None, "packages": 0})
    assert any("extra packages" in p for p in sel.check_plan(s, plan))


def test_check_plan_AModeMismatch_Fails():
    s = _selected(["PalaceTests/A"], extras=(), mode="lint-only")
    plan = _plan("selected", {"PalaceTests/A": 0}, extras={"streaming-on": None, "packages": None})
    assert sel.check_plan(s, plan)


def test_check_plan_APlannerFallbackToFull_PassesOnlyWithItsReason():
    s = _selected(["PalaceTests/A"])
    assert sel.check_plan(s, _plan(fallback="2 of 3 classes selected, more than 60%")) == []
    assert sel.check_plan(s, _plan())


def test_check_plan_ANoneSelectionHasNoPlan():
    problems = sel.check_plan({"mode": "none"}, _plan())
    assert problems == ["selection mode 'none' cannot have a shard plan"]


# --------------------------------------------------------------------------
# Command line, as the workflow calls it
# --------------------------------------------------------------------------

def _cli(tmp_path, *args):
    out = tmp_path / "gh-output"
    out.touch()
    r = subprocess.run([sys.executable, str(SCRIPT), *args], capture_output=True, text=True,
                       env={"GITHUB_OUTPUT": str(out), "PATH": "/usr/bin:/bin"})
    return r, out.read_text()


def test_cli_DefaultsToFullAndWritesTheOutputs(tmp_path):
    changed = tmp_path / "changed.txt"
    changed.write_text("Palace/Book/TPPBook.swift\n")
    labels = tmp_path / "labels.txt"
    labels.write_text("")
    r, out = _cli(tmp_path, "decide", "--event", "pull_request", "--base-ref", "develop",
                  "--head-ref", "fix/x", "--changed", str(changed), "--labels", str(labels),
                  "--out", str(tmp_path / "selection.json"), "--github-output")
    assert r.returncode == 0, r.stderr
    assert "mode=full\n" in out and "run=true\n" in out and "selected=0\n" in out
    doc = json.loads((tmp_path / "selection.json").read_text())
    assert doc["mode"] == "full" and doc["reasons"] == ["CI_TEST_SELECTION is off"]


def test_cli_ADocsOnlyPullRequestRunsNothing(tmp_path):
    changed = tmp_path / "changed.txt"
    changed.write_text("docs/README.md\n")
    r, out = _cli(tmp_path, "decide", "--event", "pull_request", "--base-ref", "develop",
                  "--changed", str(changed), "--out", str(tmp_path / "s.json"), "--github-output")
    assert r.returncode == 0, r.stderr
    assert "mode=none\n" in out and "run=false\n" in out


def test_cli_SelectsWithTheSwitchOnAndAProposal(tmp_path):
    changed = tmp_path / "changed.txt"
    changed.write_text("Palace/Packages/PalaceBookModel/Sources/X.swift\n")
    labels = tmp_path / "labels.txt"
    labels.write_text("bug\n")
    r, out = _cli(tmp_path, "decide", "--event", "pull_request", "--base-ref", "develop",
                  "--head-ref", "fix/x", "--switch", "package", "--changed", str(changed),
                  "--labels", str(labels), "--proposal", _proposal(tmp_path),
                  "--out", str(tmp_path / "s.json"), "--github-output")
    assert r.returncode == 0, r.stderr
    assert "mode=selected\n" in out and "selected=1\n" in out


def test_cli_WithNoAuditRun_SelectsAtTheDefaultImpactSwitch(tmp_path):
    """The post-nightly audit does not gate selection; the nightly full run is the safety net."""
    changed = tmp_path / "changed.txt"
    changed.write_text("Palace/Packages/PalaceBookModel/Sources/X.swift\n")
    labels = tmp_path / "labels.txt"
    labels.write_text("")
    r, out = _cli(tmp_path, "decide", "--event", "pull_request", "--base-ref", "develop",
                  "--head-ref", "fix/x", "--switch", "impact", "--changed", str(changed),
                  "--labels", str(labels), "--proposal", _proposal(tmp_path),
                  "--out", str(tmp_path / "s.json"), "--github-output")
    assert r.returncode == 0, r.stderr
    assert "mode=selected\n" in out
    assert _cli(tmp_path, "decide", "--event", "pull_request", "--audit-state", "red",
                "--out", str(tmp_path / "x.json"))[0].returncode == 2


def test_cli_CheckPlanExitStatus(tmp_path):
    s, p = tmp_path / "s.json", tmp_path / "p.json"
    s.write_text(json.dumps(FULL_SEL))
    p.write_text(json.dumps(_plan()))
    assert _cli(tmp_path, "check-plan", "--selection", str(s), "--plan", str(p))[0].returncode == 0
    p.write_text(json.dumps(_plan(enumerated=99)))
    assert _cli(tmp_path, "check-plan", "--selection", str(s), "--plan", str(p))[0].returncode == 1
    assert _cli(tmp_path, "check-plan", "--selection", str(tmp_path / "x"),
                "--plan", str(p))[0].returncode == 1


def test_decide_ATruncatedListOfSkippablePaths_RunsTheFullSuite(tmp_path):
    """The API returns at most 3000 files; the ones after the cap are unseen,
    so a docs-only first page must not skip the tests. Holds with the switch off."""
    changed = [f"docs/x{i}.md" for i in range(sel.MAX_CHANGED_FILES)]
    doc = _decide(tmp_path, changed=changed, switch=None)
    assert doc["mode"] == "full" and "may be truncated" in doc["reasons"][0]


def test_decide_AProposalNamingAPerRunClass_RunsTheFullSuite(tmp_path):
    p = _proposal(tmp_path, classes={"PalaceTests/EgressAuditGateCase": "x", "PalaceTests/A": "y"})
    doc = _decide(tmp_path, proposals=[p])
    assert doc["mode"] == "full" and "EgressAuditGateCase" in doc["reasons"][0]


def test_the_per_run_class_sets_agree():
    spec = importlib.util.spec_from_file_location("ci_test_shards_for_sel", REPO / "scripts" / "ci-test-shards.py")
    shards = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(shards)
    assert sel.PER_RUN_CLASSES == shards.PER_RUN_CLASSES


def test_main_ASelectorExceptionWritesAFullSelection(tmp_path, monkeypatch):
    def boom(*a, **k):
        raise RuntimeError("selector defect")
    monkeypatch.setattr(sel, "decide", boom)
    out = tmp_path / "s.json"
    assert sel.main(["x", "decide", "--event", "pull_request", "--switch", "package",
                     "--out", str(out)]) == 0
    doc = json.loads(out.read_text())
    assert doc["mode"] == "full" and "selector defect" in doc["reasons"][0]


def test_replay_one_CallsDecideWithTheArgumentsItTakes(tmp_path, monkeypatch):
    """The offline replay calls `decide` directly, so a change to its signature must not break it."""
    spec = importlib.util.spec_from_file_location("ci_test_selection_replay",
                                                  REPO / "scripts" / "ci-test-selection-replay.py")
    replay = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(replay)
    monkeypatch.setattr(replay, "git", lambda *a, **k: "base\n")
    monkeypatch.setattr(replay, "materialize", lambda commit, dest: None)

    def no_index(root):
        raise RuntimeError("no tree")
    monkeypatch.setattr(replay.impact, "build_test_index", no_index)
    rec = replay.replay_one({"number": 7, "mergeCommit": {"oid": "m"}, "labels": []},
                            APP_CHANGE, "impact")
    assert rec["mode"] == "full"
    assert any("the selector failed: RuntimeError: no tree" in r for r in rec["reasons"]), rec
