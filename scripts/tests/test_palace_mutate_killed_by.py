"""A killed mutant names the test that killed it, read from xcodebuild output,
including a test that crashed the runner rather than failing an assertion.
"""
import importlib.util
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
SPEC = importlib.util.spec_from_file_location(
    "palace_mutate", os.path.join(HERE, "..", "palace_mutate.py"))
pm = importlib.util.module_from_spec(SPEC)
sys.modules["palace_mutate"] = pm
SPEC.loader.exec_module(pm)

ASSERTION_FAILURE = """\
Test Suite 'AdobeLicensorRefreshTests' started at 2026-11-20 10:00:00.000.
Test Case '-[PalaceTests.AdobeLicensorRefreshTests testKeepsStored]' started.
Test Case '-[PalaceTests.AdobeLicensorRefreshTests testKeepsStored]' passed (0.010 seconds).
Test Case '-[PalaceTests.AdobeLicensorRefreshTests testPrefersFetched]' started.
/x/AdobeLicensorRefreshTests.swift:42: error: -[PalaceTests.AdobeLicensorRefreshTests testPrefersFetched] : XCTAssertTrue failed
Test Case '-[PalaceTests.AdobeLicensorRefreshTests testPrefersFetched]' failed (0.020 seconds).
Executed 2 tests, with 1 failure (0 unexpected) in 0.030 (0.031) seconds
** TEST FAILED **
"""

PARALLEL_FAILURE = """\
Test case 'SignInModalAutoDismissTests.testDismissesOnce()' failed on 'Clone 1 of iPhone 16 Pro' (0.2 seconds)
"""

CRASH_WITH_RESTART = """\
Test Case '-[PalaceTests.NowPlayingDryStreamShapeTests testA]' started.
Test Case '-[PalaceTests.NowPlayingDryStreamShapeTests testA]' passed (0.010 seconds).
Test Case '-[PalaceTests.NowPlayingDryStreamShapeTests testB]' started.
Restarting after unexpected exit, crash, or test timeout in NowPlayingDryStreamShapeTests.testB(); summary will include totals from previous launches.
Test Case '-[PalaceTests.NowPlayingDryStreamShapeTests testC]' started.
Test Case '-[PalaceTests.NowPlayingDryStreamShapeTests testC]' passed (0.010 seconds).
** TEST FAILED **
"""

CRASH_IN_FLIGHT = """\
Test Case '-[PalaceTests.NowPlayingDryStreamShapeTests testA]' started.
Test Case '-[PalaceTests.NowPlayingDryStreamShapeTests testA]' passed (0.010 seconds).
Test Case '-[PalaceTests.NowPlayingDryStreamShapeTests testB]' started.
Fatal error: Unexpectedly found nil while unwrapping an Optional value
** TEST FAILED **
"""


def test_assertion_failure_names_only_the_failing_test():
    assert pm.failing_tests(ASSERTION_FAILURE) == (
        ["AdobeLicensorRefreshTests.testPrefersFetched"], "failed")


def test_parallel_clone_failure_line_is_parsed():
    assert pm.failing_tests(PARALLEL_FAILURE) == (
        ["SignInModalAutoDismissTests.testDismissesOnce"], "failed")


def test_restart_line_names_the_crashed_test():
    assert pm.failing_tests(CRASH_WITH_RESTART) == (
        ["NowPlayingDryStreamShapeTests.testB"], "crash")


def test_test_left_in_flight_is_named_but_marked_unconfirmed():
    assert pm.failing_tests(CRASH_IN_FLIGHT) == (
        ["NowPlayingDryStreamShapeTests.testB"], "in-flight")


def test_failed_text_inside_a_message_body_is_not_a_failure():
    out = ("Test Case '-[PalaceTests.A testOne]' started.\n"
           "/x/A.swift:3: error: -[PalaceTests.A testOne] : XCTAssertEqual failed: "
           "(\"Test Case '-[PalaceTests.B testTwo]' failed\") is not equal to (\"\")\n"
           "Test Case '-[PalaceTests.A testOne]' failed (0.01 seconds).\n")
    assert pm.failing_tests(out) == (["A.testOne"], "failed")


def test_no_name_returns_an_empty_list_and_a_reason():
    names, reason = pm.failing_tests("** TEST FAILED **\n")
    assert names == []
    assert reason == "no failing test named in xcodebuild output"


def test_run_targeted_tests_returns_the_names_with_a_failed_run(monkeypatch):
    class Done:
        returncode, stdout, stderr = 65, ASSERTION_FAILURE, ""
    monkeypatch.setattr(pm, "require_sim_id", lambda: "SIM")
    monkeypatch.setattr(pm.subprocess, "run", lambda *a, **k: Done())
    passed, outcome, _last, killed_by = pm.run_targeted_tests(["PalaceTests/X"])
    assert (passed, outcome) == (False, "failed")
    assert killed_by == (["AdobeLicensorRefreshTests.testPrefersFetched"], "failed")
