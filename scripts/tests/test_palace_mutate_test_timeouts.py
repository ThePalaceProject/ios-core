"""A mutant that makes a test hang is killed by that test, not graded errored.

Without per-test timeouts a hung continuation ran until the whole run's
subprocess timeout, and the mutant was graded errored, which the kill rate
leaves out. With `-test-timeouts-enabled YES` XCTest fails the hung test at its
allowance, as CI does, and the mutant is killed by a named test.
"""
import os
import sys

# One shared module object: another test file reloads it from sys.modules.
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import palace_mutate as pm  # noqa: E402

# Serial run, as palace_mutate runs it: the allowance kill fails the case and
# the runner restarts for the rest of the class.
ALLOWANCE_KILL = """\
Test Suite 'AudiobookLoaderTests' started at 2026-12-03 10:00:00.000.
Test Case '-[PalaceTests.AudiobookLoaderTests testLoads]' started.
Test Case '-[PalaceTests.AudiobookLoaderTests testLoads]' passed (0.010 seconds).
Test Case '-[PalaceTests.AudiobookLoaderTests testAwaitsReady]' started.
/x/AudiobookLoaderTests.swift:0: error: -[PalaceTests.AudiobookLoaderTests testAwaitsReady] : Test exceeded execution time allowance of 1 minute
Test Case '-[PalaceTests.AudiobookLoaderTests testAwaitsReady]' failed (60.120 seconds).
Restarting after unexpected exit, crash, or test timeout in AudiobookLoaderTests.testAwaitsReady(); summary will include totals from previous launches.
Test Case '-[PalaceTests.AudiobookLoaderTests testStops]' started.
Test Case '-[PalaceTests.AudiobookLoaderTests testStops]' passed (0.010 seconds).
Executed 3 tests, with 1 failure (0 unexpected) in 60.140 (60.200) seconds
** TEST FAILED **
"""


def _flag_value(argv, flag):
    return argv[argv.index(flag) + 1] if flag in argv else None


def test_the_test_run_enables_test_timeouts_with_a_short_default_allowance(monkeypatch):
    monkeypatch.delenv("PALACE_MUTATE_TEST_ALLOWANCE", raising=False)
    monkeypatch.setattr(pm, "require_sim_id", lambda: "SIM")
    argv = pm.build_xcodebuild_command(["PalaceTests/X"], [], [])
    assert _flag_value(argv, "-test-timeouts-enabled") == "YES"
    assert _flag_value(argv, "-default-test-execution-time-allowance") == "60"
    assert _flag_value(argv, "-maximum-test-execution-time-allowance") == "60"
    assert argv.index("-test-timeouts-enabled") < argv.index("-only-testing:PalaceTests/X")


def test_the_allowance_can_be_raised(monkeypatch):
    monkeypatch.setenv("PALACE_MUTATE_TEST_ALLOWANCE", "180")
    monkeypatch.setattr(pm, "require_sim_id", lambda: "SIM")
    argv = pm.build_xcodebuild_command(["PalaceTests/X"], [], [])
    assert _flag_value(argv, "-default-test-execution-time-allowance") == "180"
    assert _flag_value(argv, "-maximum-test-execution-time-allowance") == "180"


def test_fast_flag_overrides_do_not_drop_the_timeouts(monkeypatch):
    """PALACE_MUTATE_XCB_EXTRA_FLAGS replaces the fast flags only."""
    monkeypatch.delenv("PALACE_MUTATE_TEST_ALLOWANCE", raising=False)
    monkeypatch.setenv("PALACE_MUTATE_XCB_EXTRA_FLAGS", "-quiet")
    monkeypatch.setattr(pm, "require_sim_id", lambda: "SIM")
    argv = pm.build_xcodebuild_command(["PalaceTests/X"], pm.resolve_fast_flags(), [])
    assert _flag_value(argv, "-test-timeouts-enabled") == "YES"


def test_an_allowance_kill_names_the_hung_test_as_a_timeout():
    names, kind = pm.failing_tests(ALLOWANCE_KILL)
    assert names == ["AudiobookLoaderTests.testAwaitsReady"]
    assert "timeout" in kind.split("+")


def test_a_mutant_that_hangs_a_test_is_killed_not_errored(monkeypatch):
    class Done:
        returncode, stdout, stderr = 65, ALLOWANCE_KILL, ""
    monkeypatch.setattr(pm, "require_sim_id", lambda: "SIM")
    monkeypatch.setattr(pm.subprocess, "run", lambda *a, **k: Done())
    passed, outcome, _last, killed_by = pm.run_targeted_tests(["PalaceTests/AudiobookLoaderTests"])
    assert (passed, outcome) == (False, "failed")
    assert killed_by[0] == ["AudiobookLoaderTests.testAwaitsReady"]
    assert "timeout" in killed_by[1]


def test_the_per_mutant_bound_leaves_room_for_an_allowance_kill_and_a_restart():
    """A short baseline must not cut the run before XCTest's own kill lands,
    or the hang is graded errored again."""
    bound = pm.per_mutant_timeout(baseline_elapsed=20.0, allowance=60, ceiling=1200)
    assert bound >= 20 + 60 + 60
    assert pm.per_mutant_timeout(baseline_elapsed=600.0, allowance=60, ceiling=1200) == 1200
    assert pm.per_mutant_timeout(baseline_elapsed=100.0, allowance=60, ceiling=1200) >= 300
    # Here only the allowance term is above the 180 s floor and 3x the baseline.
    assert pm.per_mutant_timeout(baseline_elapsed=60.0, allowance=120, ceiling=1200) == 300
    assert pm.per_mutant_timeout(baseline_elapsed=30.0, allowance=300, ceiling=1200) == 450


def test_an_allowance_is_rounded_up_to_whole_minutes(monkeypatch):
    """Xcode kills at whole minutes; the bound and the timeout label must use the same value."""
    monkeypatch.setenv("PALACE_MUTATE_TEST_ALLOWANCE", "90")
    assert pm.test_allowance() == 120
    monkeypatch.setattr(pm, "require_sim_id", lambda: "SIM")
    argv = pm.build_xcodebuild_command(["PalaceTests/X"], [], [])
    assert _flag_value(argv, "-default-test-execution-time-allowance") == "120"


def test_the_exceeded_line_alone_names_a_timeout(monkeypatch):
    """Output cut off before the failed line still names the hung test."""
    monkeypatch.delenv("PALACE_MUTATE_TEST_ALLOWANCE", raising=False)
    out = ("Test Case '-[PalaceTests.A testHangs]' started.\n"
           "/x/A.swift:0: error: -[PalaceTests.A testHangs] : Test exceeded execution time allowance of 1 minute\n")
    names, kind = pm.failing_tests(out)
    assert names == ["A.testHangs"]
    assert kind.split("+")[0] == "timeout"



def _raise_timeout(output: str):
    def run(*a, **k):
        raise pm.subprocess.TimeoutExpired(cmd="xcodebuild", timeout=k.get("timeout", 1),
                                           output=output.encode(), stderr=b"")
    return run


def test_a_run_cut_by_the_bound_after_allowance_kills_is_still_a_kill(monkeypatch):
    """Several tests can hang on one mutant; the run is cut before the last
    kill lands. The kills already logged decide it."""
    monkeypatch.delenv("PALACE_MUTATE_TEST_ALLOWANCE", raising=False)
    monkeypatch.setattr(pm, "require_sim_id", lambda: "SIM")
    monkeypatch.setattr(pm.subprocess, "run", _raise_timeout(ALLOWANCE_KILL.split("Test Case '-[PalaceTests.AudiobookLoaderTests testStops]'")[0]))
    passed, outcome, _last, killed_by = pm.run_targeted_tests(["PalaceTests/AudiobookLoaderTests"], timeout=5)
    assert (passed, outcome) == (False, "failed")
    assert killed_by[0] == ["AudiobookLoaderTests.testAwaitsReady"]
    assert "timeout" in killed_by[1]


def test_a_run_cut_by_the_bound_with_no_failure_logged_is_errored(monkeypatch):
    monkeypatch.setattr(pm, "require_sim_id", lambda: "SIM")
    partial = ("Test Case '-[PalaceTests.A testA]' started.\n"
               "Test Case '-[PalaceTests.A testA]' passed (0.010 seconds).\n")
    monkeypatch.setattr(pm.subprocess, "run", _raise_timeout(partial))
    passed, outcome, _last, killed_by = pm.run_targeted_tests(["PalaceTests/A"], timeout=5)
    assert (passed, outcome) == (False, "errored")
    assert killed_by == ([], "timeout")


# Copied from CI (run 47170804837, shard 2): the console log of an allowance
# kill carries no "exceeded" text, only the failed line at the allowance.
CI_ALLOWANCE_KILL_LINE = (
    "Test case 'AccountDetailCredentialStateTests.testIsSignedIn_falseWhenSAMLCredentialsStale()' "
    "failed on 'Clone 1 of iPhone 17 Pro - Palace (7388)' (120.000 seconds)\n")


def test_a_failure_that_ran_for_the_whole_allowance_is_named_a_timeout(monkeypatch):
    monkeypatch.setenv("PALACE_MUTATE_TEST_ALLOWANCE", "120")
    names, kind = pm.failing_tests(CI_ALLOWANCE_KILL_LINE)
    assert names == ["AccountDetailCredentialStateTests.testIsSignedIn_falseWhenSAMLCredentialsStale"]
    assert "timeout" in kind.split("+")


def test_a_quick_assertion_failure_is_not_called_a_timeout(monkeypatch):
    monkeypatch.setenv("PALACE_MUTATE_TEST_ALLOWANCE", "60")
    line = "Test Case '-[PalaceTests.A testB]' failed (0.020 seconds).\n"
    assert pm.failing_tests(line) == (["A.testB"], "failed")


def test_a_run_cut_with_only_a_test_in_flight_is_errored(monkeypatch):
    """A test still running when the run was cut is not a confirmed kill."""
    monkeypatch.setattr(pm, "require_sim_id", lambda: "SIM")
    partial = "Test Case '-[PalaceTests.A testA]' started.\n"
    monkeypatch.setattr(pm.subprocess, "run", _raise_timeout(partial))
    _passed, outcome, _last, _killed_by = pm.run_targeted_tests(["PalaceTests/A"], timeout=5)
    assert outcome == "errored"
