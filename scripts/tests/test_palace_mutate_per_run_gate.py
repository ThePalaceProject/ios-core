"""EgressAuditGateCase runs in every PalaceTests bundle run, whatever `--tests`
selects. It must neither count as an executed test nor kill a mutant.
"""

import os
import subprocess
import sys
from types import SimpleNamespace

SCRIPTS = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, SCRIPTS)

import palace_mutate  # noqa: E402

GATE = "Test Case '-[PalaceTests.EgressAuditGateCase verifyNoUnlistedEgressViolations]'"

GATE_ONLY = f"""\
{GATE} started.
{GATE} passed (0.010 seconds).
\t Executed 1 test, with 0 failures (0 unexpected) in 0.010 (0.010) seconds
** TEST SUCCEEDED **
"""

NAMED_PASS_GATE_FAILS = f"""\
Test Case '-[PalaceTests.FooTests testBar]' passed (0.004 seconds).
{GATE} failed (0.010 seconds).
\t Executed 2 tests, with 1 failure (0 unexpected) in 0.014 (0.015) seconds
** TEST FAILED **
"""

NAMED_FAILS = """\
Test Case '-[PalaceTests.FooTests testBar]' failed (0.004 seconds).
Test Case '-[PalaceTests.EgressAuditGateCase verifyNoUnlistedEgressViolations]' passed (0.010 seconds).
\t Executed 2 tests, with 1 failure (0 unexpected) in 0.014 (0.015) seconds
** TEST FAILED **
"""


def _run(monkeypatch, output: str, returncode: int):
    monkeypatch.setattr(palace_mutate, "build_xcodebuild_command", lambda *a, **k: ["xcodebuild"])
    monkeypatch.setattr(subprocess, "run",
                        lambda *a, **k: SimpleNamespace(stdout=output, stderr="", returncode=returncode))
    return palace_mutate.run_targeted_tests(["PalaceTests/FooTests"])


def test_a_run_of_only_the_gate_case_executed_zero_tests():
    assert palace_mutate.executed_test_count(GATE_ONLY) == 0
    assert not palace_mutate.any_tests_ran(GATE_ONLY)


def test_a_gate_only_run_is_errored_not_survived(monkeypatch):
    _, outcome, _, _ = _run(monkeypatch, GATE_ONLY, 0)
    assert outcome == "errored"


def test_a_mutant_failed_only_by_the_gate_is_not_a_named_kill(monkeypatch):
    _, outcome, last, _ = _run(monkeypatch, NAMED_PASS_GATE_FAILS, 65)
    assert outcome == "passed"
    assert "EgressAuditGateCase" in last


def test_a_named_failure_alongside_the_gate_is_a_kill(monkeypatch):
    assert palace_mutate.named_failures(NAMED_FAILS) == ["FooTests.testBar"]
    _, outcome, _, _ = _run(monkeypatch, NAMED_FAILS, 65)
    assert outcome == "failed"


NAMED_AND_GATE_FAIL = f"""\
Test Case '-[PalaceTests.FooTests testBar]' failed (0.004 seconds).
{GATE} failed (0.010 seconds).
\t Executed 2 tests, with 2 failures (0 unexpected) in 0.014 (0.015) seconds
** TEST FAILED **
"""


def test_the_gate_case_is_never_named_as_the_killing_test(monkeypatch):
    _, outcome, _, (killed_by, _) = _run(monkeypatch, NAMED_AND_GATE_FAIL, 65)
    assert outcome == "failed"
    assert killed_by == ["FooTests.testBar"]


def test_rollup_only_output_still_counts():
    """Without per-case lines the rollup is the only signal."""
    assert palace_mutate.executed_test_count("\t Executed 3 tests, with 0 failures\n") == 3
