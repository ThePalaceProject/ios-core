"""End-to-end wiring test for scripts/ci-run-test-shard.sh, with Xcode stubbed.

The stubbed-PATH shape is the one test_find_test_polluter_end_to_end.py uses.

The planner's own tests prove the plan partitions the classes. This proves the
shell that CONSUMES the plan: that it hands each class to the right pass, keeps
the retry scoping, fails the shard when a pass fails, and fails it when a class
it was given does not appear in the result bundle — plus the clean path, where
it must pass. `xcodebuild` and `xcrun` are replaced by stubs that record their
arguments and fabricate a result bundle holding exactly the classes they were
asked to run (optionally minus one), so every branch runs without a simulator.
"""
from __future__ import annotations

import importlib.util
import json
import os
import platform
import re
import signal
import stat
import subprocess
import textwrap
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]
RUNNER = REPO / "scripts" / "ci-run-test-shard.sh"

XCODEBUILD = textwrap.dedent("""\
    #!/bin/bash
    # Records its arguments, then writes a fake bundle: one line per test case,
    # "Bundle|Class|method|result|message". A class-level -only-testing id runs
    # one case "t"; a method-level id (the second chance) runs that method.
    # STUB_HANG=<Bundle/Class>: the runner given that class never connects, the
    # first time only (always, with STUB_HANG_AGAIN): the class is absent and a
    # System Failures case is recorded, as on run 36797084975.
    # STUB_SYSFAIL_ONLY: record that runner failure once, losing nothing.
    # STUB_CRASH=<n>: the first n invocations abort the way Xcode 26.3's
    # XCTHarness does (PRs #1562, #1565): the INTERNAL ERROR marker, exit 134,
    # and a bundle directory with nothing readable in it. STUB_CRASH_FAILED
    # also prints a failed test: "after" logs it after the marker, the way Xcode
    # 26.6 fails the test in flight when it gives up on it (run 36952741418);
    # "nomarker" exits without the marker; any other value logs it before the
    # marker. STUB_CRASH_EXIT overrides 134.
    # STUB_INTERRUPT=parallel|serial|relaunch|rerun: the first pass of that kind
    # (relaunch: a relaunch of lost classes; rerun: the second chance) is stopped at
    # the shard budget (runs 37947147417, 37962677753): the INTERRUPTED marker,
    # exit 73, and a bundle marked "nocoverage" that holds the runner failure
    # only, or with STUB_INTERRUPT_RAN its classes as passed (one Failed with
    # STUB_INTERRUPT_FAILED, killed if it is STUB_KILL), or nothing readable with
    # STUB_INTERRUPT_UNREADABLE. STUB_INTERRUPT_LOGGED_FAILURE logs a failed
    # test that the bundle does not record, as for the test in flight.
    # STUB_INTERRUPT_LATE=parallel|serial: the budget fires after that pass's
    # tests finished, while coverage is collected (run 38261917670): the tests
    # are recorded, the bundle is marked "nocoverage", and the stub prints
    # SUCCEEDED and exits 0. Either interrupt writes the shard's budget marker,
    # as its watchdog does before it sends SIGINT. STUB_OUTLAST_BUDGET=<kind>
    # ends the same way after sleeping past the budget, without writing the
    # marker, so only the shard's own watchdog can; it waits for that marker
    # (up to 30 s) rather than for a fixed time, after logging one finished
    # class suite, which is not the end of the run. STUB_INTERRUPT_NO_MARK keeps
    # STUB_INTERRUPT from writing the marker, leaving only the log line.
    # STUB_INTERRUPT_IN_FLIGHT logs the first class's test as failed in 0.000 s
    # after the INTERRUPTED line, as Xcode does for the test it cuts off (run
    # 38278109196); =bundle also records it Failed in the bundle.
    # STUB_RERUN_SAVE_FAIL: a method-level re-run (the second chance) runs its
    # tests, then cannot save the bundle and exits 73 (run 38292451781); with
    # =nobundle the bundle holds nothing readable, and with =loggedfail the log
    # shows a failed test the bundle records as passed; =noresult leaves a
    # readable bundle that records none of the re-run tests and logs no failure.
    # STUB_FINISH_THEN_SAVE=<seconds>: a serial pass runs its tests, logs its
    # last suite ("Test Suite 'Selected tests' passed|failed"), then spends up
    # to that long saving its bundle, as on #1922 and #1918. If the budget
    # marker appears meanwhile it ends the way an interrupt during the save
    # does: no coverage, the INTERRUPTED marker, exit 73.
    # STUB_IGNORE_SIGNALS=parallel|serial: that pass records its pid, ignores
    # SIGINT and SIGTERM and never ends, as xcodebuild did on #1923 shard 2;
    # only SIGKILL stops it, and a child of it keeps its output open for 45 s
    # after. Its bundle holds nothing readable.
    # STUB_DEFAULT_SIGINT=parallel|serial: the first pass of that kind records
    # its pid and runs until SIGINT, which it handles the way xcodebuild does
    # (the INTERRUPTED marker, exit 73, a bundle holding the runner failure).
    # Bash cannot trap a signal it inherited ignored, so a launch that leaves
    # SIGINT ignored leaves this pass running until the hard stop's SIGTERM.
    # The toolchain report reads the version; it is not a test pass, so it is
    # not logged with them.
    [ "$1" = "-version" ] && { printf 'Xcode 26.3\\nBuild version 17C529\\n'; exit 0; }
    echo "$*" >> "$STUB_LOG"
    bundle=""; prev=""; ids=()
    for a in "$@"; do
      [ "$prev" = "-resultBundlePath" ] && bundle="$a"
      case "$a" in -only-testing:*) ids+=("${a#-only-testing:}");; esac
      prev="$a"
    done
    crashes="$STUB_LOG.crashes"
    n=$(cat "$crashes" 2>/dev/null || echo 0)
    if [ "$n" -lt "${STUB_CRASH:-0}" ]; then
      echo $((n + 1)) > "$crashes"
      mkdir -p "$bundle"
      failure="Test case 'A.t()' failed on 'Clone 1 of iPhone 16 Pro - Palace (123)' (120.000 seconds)"
      case "${STUB_CRASH_FAILED:-}" in ""|after|nomarker) ;; *) echo "$failure";; esac
      if [ "${STUB_CRASH_FAILED:-}" != "nomarker" ]; then
        echo "** INTERNAL ERROR: Uncaught exception **"
        echo "Uncaught Exception: Unexpected operation <IDERunOperation: 0x1; state = aReF!C>, current operation is (null)"
      fi
      case "${STUB_CRASH_FAILED:-}" in after|nomarker) echo "$failure";; esac
      exit "${STUB_CRASH_EXIT:-134}"
    fi
    kind=serial; case "$*" in *"-parallel-testing-enabled YES"*) kind=parallel;; esac
    if [ "${STUB_DEFAULT_SIGINT:-}" = "$kind" ] && [ ! -e "$STUB_LOG.defint" ]; then
      touch "$STUB_LOG.defint"
      echo $$ > "$STUB_LOG.pid"
      mkdir -p "$bundle"; touch "$bundle/nocoverage"
      echo "PalaceTests|System Failures|Palace (6129) encountered an error|Failed|The test runner hung before establishing connection." > "$bundle/cases"
      trap 'rm -f "$STUB_LOG.pid"; echo "** TEST EXECUTE INTERRUPTED **"; exit 73' INT
      while :; do sleep 0.2; done
    fi
    if [ "${STUB_IGNORE_SIGNALS:-}" = "$kind" ]; then
      trap '' INT TERM
      echo $$ > "$STUB_LOG.pid"
      mkdir -p "$bundle"; touch "$bundle/nocoverage"
      echo "Test Suite 'Selected tests' started at 2026-12-01 04:15:07.000."
      # A child that outlives the SIGKILL with the pass's output still open, as
      # xcodebuild's children did on #1923 (orphans terminated after the step).
      # Its PID goes to $STUB_LOG.orphan; the test that asked for it reaps it.
      ( trap '' INT TERM; sleep 45 ) &
      echo $! > "$STUB_LOG.orphan"
      while :; do sleep 0.2; done
    fi
    stage=""; case "$(basename "$bundle")" in relaunch-*) stage=relaunch;; rerun*) stage=rerun;; esac
    interrupted="$STUB_LOG.interrupted"
    if { [ "${STUB_INTERRUPT:-}" = "$kind" ] || { [ -n "$stage" ] && [ "${STUB_INTERRUPT:-}" = "$stage" ]; }; } && [ ! -e "$interrupted" ]; then
      touch "$interrupted"
      [ -n "${STUB_INTERRUPT_NO_MARK:-}" ] || touch "$(dirname "$bundle")/budget-exceeded"
      mkdir -p "$bundle"; touch "$bundle/nocoverage"
      if [ -z "${STUB_INTERRUPT_UNREADABLE:-}" ]; then
        : > "$bundle/cases"
        if [ -n "${STUB_INTERRUPT_RAN:-}" ]; then
          for id in "${ids[@]}"; do
            IFS=/ read -r b c m <<< "$id"
            result="Passed"; msg=""
            [ "$b/$c" = "${STUB_KILL:-}" ] && { result="Failed"; msg="Test exceeded execution time allowance of 2 minutes"; }
            if [ -n "${STUB_INTERRUPT_FAILED:-}" ]; then
              result="Failed"; msg="XCTAssertEqual failed"
              echo "Test case '$c.t()' failed on 'Clone 1 of iPhone 16 Pro - Palace (123)' (0.010 seconds)"
            fi
            echo "$b|$c|t|$result|$msg" >> "$bundle/cases"
          done
        else
          echo "PalaceTests|System Failures|Palace (6129) encountered an error|Failed|The test runner hung before establishing connection." >> "$bundle/cases"
        fi
      fi
      if [ -n "${STUB_INTERRUPT_LOGGED_FAILURE:-}" ]; then
        echo "Test Case '-[PalaceTests.Iso t]' failed (0.010 seconds)."
      fi
      echo "** TEST EXECUTE INTERRUPTED **"
      if [ -n "${STUB_INTERRUPT_IN_FLIGHT:-}" ]; then
        IFS=/ read -r b c m <<< "${ids[0]}"
        echo "Test case '$c.t()' failed on 'Clone 1 of iPhone 16 Pro - Palace (123)' (0.000 seconds)"
        [ "$STUB_INTERRUPT_IN_FLIGHT" = "bundle" ] && echo "$b|$c|t|Failed|" >> "$bundle/cases"
      fi
      exit 73
    fi
    # STUB_RERUN_WAIT=<s>: the second chance takes s seconds before it runs its
    # tests, and ends as interrupted if the watchdog writes the budget or the
    # hard-stop mark meanwhile, as its SIGINT would end it.
    if [ "$stage" = "rerun" ] && [ -n "${STUB_RERUN_WAIT:-}" ]; then
      for _ in $(seq $(( STUB_RERUN_WAIT * 10 ))); do
        if [ -e "$(dirname "$bundle")/budget-exceeded" ] || [ -e "$(dirname "$bundle")/hard-stop" ]; then
          mkdir -p "$bundle"; : > "$bundle/cases"; touch "$bundle/nocoverage"
          echo "** TEST EXECUTE INTERRUPTED **"; exit 73
        fi
        sleep 0.1
      done
    fi
    # STUB_PASS_SLEEP=<s>: the pass marks that it started, then runs s seconds.
    if [ -n "${STUB_PASS_SLEEP:-}" ]; then
      echo $$ > "$STUB_LOG.running"
      sleep "$STUB_PASS_SLEEP"
    fi
    mkdir -p "$bundle"; : > "$bundle/cases"
    if [ "${STUB_OUTLAST_BUDGET:-}" = "$kind" ] && [ ! -e "$interrupted" ]; then
      touch "$interrupted" "$bundle/nocoverage"
      # Mid-pass output: a class suite has finished, the run has not.
      echo "Test Suite 'Iso' passed at 2026-12-01 02:37:31.233."
      for _ in $(seq 300); do [ -e "$(dirname "$bundle")/budget-exceeded" ] && break; sleep 0.1; done
      late=1
    fi
    if [ "${STUB_INTERRUPT_LATE:-}" = "$kind" ] && [ ! -e "$interrupted" ]; then
      touch "$interrupted" "$(dirname "$bundle")/budget-exceeded" "$bundle/nocoverage"
      late=1
    fi
    failed=0
    hung="$STUB_LOG.hung"
    if [ -n "${STUB_SYSFAIL_ONLY:-}" ] && [ ! -e "$hung" ]; then
      touch "$hung"; failed=1
      echo "PalaceTests|System Failures|Palace (36741) encountered an error|Failed|The test runner hung before establishing connection." >> "$bundle/cases"
    fi
    for id in "${ids[@]}"; do
      [ "$id" = "${STUB_DROP:-}" ] && continue
      if [ "$id" = "${STUB_HANG:-}" ] && { [ ! -e "$hung" ] || [ -n "${STUB_HANG_AGAIN:-}" ]; }; then
        touch "$hung"; failed=1
        echo "PalaceTests|System Failures|Palace (36741) encountered an error|Failed|The test runner hung before establishing connection." >> "$bundle/cases"
        continue
      fi
      IFS=/ read -r b c m <<< "$id"
      rerun=0; [ -n "$m" ] && rerun=1 && any_rerun=1; m="${m:-t}"
      result="Passed"; msg=""
      if [ "$b/$c" = "${STUB_KILL:-}" ] && { [ $rerun -eq 0 ] || [ -n "${STUB_KILL_AGAIN:-}" ]; }; then
        result="Failed"; msg="Test exceeded execution time allowance of 2 minutes"
      fi
      if [ "$b/$c" = "${STUB_FAIL:-}" ]; then result="Failed"; msg="XCTAssertEqual failed"; fi
      [ "$result" = "Failed" ] && { failed=1; echo "Test case '$c.$m()' failed on 'Clone 1 of iPhone 16 Pro - Palace (123)' (0.010 seconds)"; }
      echo "$b|$c|$m|$result|$msg" >> "$bundle/cases"
    done
    [ -n "${late:-}" ] && [ $failed -eq 0 ] && echo "** TEST EXECUTE SUCCEEDED **"
    if [ -n "${STUB_FINISH_THEN_SAVE:-}" ] && [ "$kind" = serial ] && [ -z "$stage" ]; then
      verdict=passed; [ $failed -eq 1 ] && verdict=failed
      echo "Test Suite 'Selected tests' $verdict at 2026-12-01 02:37:43.654."
      for _ in $(seq $(( STUB_FINISH_THEN_SAVE * 10 ))); do
        if [ -e "$(dirname "$bundle")/budget-exceeded" ]; then
          touch "$bundle/nocoverage"; echo "** TEST EXECUTE INTERRUPTED **"; exit 73
        fi
        sleep 0.1
      done
    fi
    # STUB_MAIN_SAVE_FAIL=parallel|serial: that main pass runs its classes, then
    # cannot save its bundle, with no interrupt: no coverage report, exit 73.
    if [ "${STUB_MAIN_SAVE_FAIL:-}" = "$kind" ] && [ -z "$stage" ] && [ ! -e "$STUB_LOG.mainsave" ]; then
      touch "$STUB_LOG.mainsave" "$bundle/nocoverage"
      echo "Error saving invocation record to resultBundlePath: Could not write the 1_Test action log because the log hasn't finished recording"
      exit 73
    fi
    # STUB_RELAUNCH_SAVE_FAIL: a relaunch runs its classes, then cannot save its
    # bundle: no coverage report, and exit 73 (=exit0: exits 0 regardless).
    if [ -n "${STUB_RELAUNCH_SAVE_FAIL:-}" ] && [ "$stage" = relaunch ]; then
      touch "$bundle/nocoverage"
      echo "Error saving invocation record to resultBundlePath: Could not write the 1_Test action log because the log hasn't finished recording"
      [ "$STUB_RELAUNCH_SAVE_FAIL" = "exit0" ] && exit 0
      exit 73
    fi
    if [ -n "${STUB_RERUN_SAVE_FAIL:-}" ] && [ -n "${any_rerun:-}" ]; then
      touch "$bundle/nocoverage"
      [ "$STUB_RERUN_SAVE_FAIL" = "nobundle" ] && rm -f "$bundle/cases"
      [ "$STUB_RERUN_SAVE_FAIL" = "noresult" ] && : > "$bundle/cases"
      [ "$STUB_RERUN_SAVE_FAIL" = "loggedfail" ] && echo "Test Case '-[PalaceTests.A t]' failed (0.010 seconds)." && failed=1
      [ $failed -eq 0 ] && echo "** TEST EXECUTE SUCCEEDED **"
      echo "Error saving invocation record to resultBundlePath: Could not write the 1_Test action log because the log hasn't finished recording"
      exit 73
    fi
    [ $failed -eq 1 ] && exit 65
    exit "${STUB_XCB_EXIT:-0}"
    """)

XCRUN = textwrap.dedent("""\
    #!/bin/bash
    if [ "$1 $2" = "simctl bootstatus" ]; then
      echo "$*" >> "$STUB_LOG.simctl"
      # STUB_BOOTSTATUS=fail: the template does not report a booted device.
      # =hang: it never returns, so only the bounded wait around it can end it.
      [ "${STUB_BOOTSTATUS:-}" = "hang" ] && sleep 120
      [ "${STUB_BOOTSTATUS:-}" = "fail" ] && exit 164
      echo "All devices have finished booting."; exit 0
    fi
    if [ "$1 $2 $3" = "simctl list -j" ]; then
      echo '{"runtimes": [{"name": "iOS 18.5", "version": "18.5", "isAvailable": true,
              "identifier": "com.apple.CoreSimulator.SimRuntime.iOS-18-5"}],
             "devices": {"com.apple.CoreSimulator.SimRuntime.iOS-18-5": [
               {"name": "iPhone 16", "udid": "99999999-2222-3333-4444-555555555555", "state": "Shutdown", "isAvailable": true},
               {"name": "iPhone 16 Pro", "udid": "11111111-2222-3333-4444-555555555555", "state": "Shutdown", "isAvailable": true}]}}'
      exit 0
    fi
    if [ "$*" = "--sdk iphonesimulator --show-sdk-version" ]; then echo "26.2"; exit 0; fi
    if [ "$1" = "simctl" ]; then
      echo "    iPhone 16 Pro (11111111-2222-3333-4444-555555555555) (Shutdown)"; exit 0
    fi
    if [ "$1 $2" = "xcresulttool merge" ]; then
      out="$4"; shift 4
      # A bundle xcodebuild abandoned has no Info.plist, and merge refuses it.
      for b in "$@"; do [ -e "$b/cases" ] || { echo "error: $b is not a result bundle" >&2; exit 1; }; done
      mkdir -p "$out"
      # One input without a coverage report leaves the merged bundle unreadable to xccov.
      for b in "$@"; do cat "$b/cases" >> "$out/cases"; [ -e "$b/nocoverage" ] && touch "$out/nocoverage"; done; exit 0
    fi
    if [ "$1 $2" = "xccov view" ]; then
      b="${@: -1}"
      [ -e "$b/cases" ] && [ ! -e "$b/nocoverage" ] || { echo "error: Failed to load coverage report" >&2; exit 1; }
      exit 0
    fi
    if [ "$1 $2 $3 $4" = "xcresulttool get test-results tests" ]; then
      [ -e "$6/cases" ] || { echo "error: $6 is not a result bundle" >&2; exit 1; }
      python3 - "$6/cases" <<'PY'
    import json, sys
    bundles = {}
    for line in open(sys.argv[1]).read().splitlines():
        b, c, m, result, msg = line.split("|")
        name, ident = (m, m) if c == "System Failures" else (f"{m}()", f"{c}/{m}()")
        case = {"nodeType": "Test Case", "name": name, "nodeIdentifier": ident,
                "result": result, "children": [{"nodeType": "Failure Message", "name": msg}] if msg else []}
        suites = bundles.setdefault(b, {})
        suites.setdefault(c, {"nodeType": "Test Suite", "name": c, "children": []})["children"].append(case)
    print(json.dumps({"testNodes": [{"nodeType": "Unit test bundle", "name": b,
                                     "children": list(s.values())} for b, s in bundles.items()]}))
    PY
      exit 0
    fi
    echo "unexpected xcrun $*" >&2; exit 2
    """)


# The watchdog's pkill must reach only this test's stub, never an
# xcodebuild run elsewhere on the machine.
PKILL = textwrap.dedent("""\
    #!/bin/bash
    echo "$* $(perl -MTime::HiRes=time -e 'printf "%.2f", time')" >> "$STUB_LOG.pkill"
    # Signals reach only the stub that recorded its pid (STUB_IGNORE_SIGNALS).
    [ -f "$STUB_LOG.pid" ] && kill "$1" "$(cat "$STUB_LOG.pid")" 2>/dev/null
    exit 0
    """)

# "Is xcodebuild still running?" answers for the stub that recorded its pid only.
PGREP = textwrap.dedent("""\
    #!/bin/bash
    echo "$*" >> "$STUB_LOG.pgrep"
    [ -f "$STUB_LOG.pid" ] && kill -0 "$(cat "$STUB_LOG.pid")" 2>/dev/null
    """)


def _exe(path: Path, body: str) -> None:
    path.write_text(body)
    path.chmod(path.stat().st_mode | stat.S_IEXEC)


@pytest.fixture
def env(tmp_path):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    _exe(bin_dir / "xcodebuild", XCODEBUILD)
    _exe(bin_dir / "xcrun", XCRUN)
    _exe(bin_dir / "pkill", PKILL)
    _exe(bin_dir / "pgrep", PGREP)
    plan = {
        "shards": 2,
        "classes": {"PalaceTests/A": 0, "PalaceTests/Iso": 0, "TenPrintCoverTests/T": 0,
                    "PalaceTests/B": 1},
        "isolated": ["PalaceTests/Iso"],
        "extras": {"streaming-on": 1, "packages": 1},
        "estimated_seconds": [1, 1], "hashed": [],
    }
    (tmp_path / "plan.json").write_text(json.dumps(plan))
    # The stubs above report the reference toolchain; the arch is this host's.
    (tmp_path / "toolchain.ini").write_text(
        "[reference]\nrunner_image = test\nxcode_version = 26.3\nxcode_build = 17C529\n"
        "sdk = iphonesimulator26.2\nruntime = iOS 18.5\ndevice = iPhone 16 Pro\n"
        f"arch = {platform.machine()}\nconfiguration = Debug\n")
    e = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}",
         "STUB_LOG": str(tmp_path / "xcodebuild.log"), "SHARD_BUDGET_SECONDS": "120",
         "REFERENCE_TOOLCHAIN_CONFIG": str(tmp_path / "toolchain.ini")}
    return tmp_path, e


# Each run of the shard script gets its own process group, so everything it
# starts (watchdog, sampler, log follower, the stub xcodebuild and its
# children) can be found and stopped. The autouse fixture below fails a test
# whose script left any of them running, then kills the group. Without it,
# leftovers lived on for hours and kept other runs' stubs and logs open.
_SHARD_GROUPS: list[int] = []


def _start_shard(args, env, **kw):
    proc = subprocess.Popen(args, env=env, start_new_session=True, **kw)
    _SHARD_GROUPS.append(proc.pid)
    return proc


def _group_members(pgid: int) -> list[str]:
    """Live members of the group as "pid command"; zombies count as gone."""
    pids = subprocess.run(["pgrep", "-g", str(pgid)], capture_output=True, text=True).stdout.split()
    live = []
    for pid in pids:
        out = subprocess.run(["ps", "-o", "stat=,command=", "-p", pid],
                             capture_output=True, text=True).stdout.strip()
        if out and not out.startswith("Z"):
            live.append(f"{pid} {out.split(None, 1)[-1][:120]}")
    return live


def _stop_group(pgid: int) -> None:
    # SIGSTOP first, so nothing in the group can start another process
    # between the listing and the kill; then SIGKILL the whole group.
    for sig in (signal.SIGSTOP, signal.SIGKILL):
        try:
            os.killpg(pgid, sig)
        except (ProcessLookupError, PermissionError):
            return


@pytest.fixture(autouse=True)
def _no_shard_process_outlives_the_test():
    _SHARD_GROUPS.clear()
    yield
    leftovers = {}
    for pgid in list(_SHARD_GROUPS):
        deadline = time.monotonic() + 2.0  # the script's own cleanup may still be landing
        members = _group_members(pgid)
        while members and time.monotonic() < deadline:
            time.sleep(0.1)
            members = _group_members(pgid)
        if members:
            leftovers[pgid] = members
        _stop_group(pgid)
    _SHARD_GROUPS.clear()
    assert not leftovers, f"processes outlived the shard script: {leftovers}"


def _reap_declared_orphan(tmp_path) -> None:
    """Kill the orphan STUB_IGNORE_SIGNALS leaves on purpose (and its sleep).
    It stands for xcodebuild children that outlive the SIGKILL in CI, which
    the runner ends after the step; here the test that made it ends it."""
    marker = tmp_path / "xcodebuild.log.orphan"
    if not marker.exists():
        return
    pid = marker.read_text().strip()
    subprocess.run(["pkill", "-9", "-P", pid], capture_output=True)
    subprocess.run(["kill", "-9", pid], capture_output=True)


def _run(tmp_path, env, shard=0, **extra):
    args = ["bash", str(RUNNER), "Fake.xctestrun", str(tmp_path / "plan.json"),
            str(shard), str(tmp_path / "out")]
    proc = _start_shard(args, {**env, **extra}, stdout=subprocess.PIPE,
                        stderr=subprocess.PIPE, text=True)
    try:
        out, err = proc.communicate(timeout=60)
    except subprocess.TimeoutExpired:
        _stop_group(proc.pid)
        proc.communicate()
        raise
    return subprocess.CompletedProcess(args, proc.returncode, out, err)


def test_clean_shard_passes_and_reports_every_assigned_class(env):
    tmp_path, e = env
    r = _run(tmp_path, e)
    assert r.returncode == 0, r.stdout + r.stderr
    report = json.loads((tmp_path / "out/shard-report.json").read_text())
    assert report["executed"] == ["PalaceTests/A", "PalaceTests/Iso", "TenPrintCoverTests/T"]
    assert report["missing"] == [] and report["foreign"] == []


def test_isolated_classes_go_to_a_serial_pass_and_the_rest_to_the_parallel_one(env):
    tmp_path, e = env
    _run(tmp_path, e)
    calls = (tmp_path / "xcodebuild.log").read_text().splitlines()
    assert len(calls) == 2
    parallel, serial = calls
    assert "-parallel-testing-enabled YES" in parallel
    assert "-maximum-parallel-testing-workers 2" in parallel, "2 clones per shard, not 4"
    assert "-only-testing:PalaceTests/A" in parallel and "-only-testing:TenPrintCoverTests/T" in parallel
    assert "Iso" not in parallel
    assert "-parallel-testing-enabled NO" in serial
    assert serial.count("-only-testing:") == 1 and "-only-testing:PalaceTests/Iso" in serial


def test_both_passes_keep_retry_scoping_and_timeouts(env):
    tmp_path, e = env
    _run(tmp_path, e)
    for call in (tmp_path / "xcodebuild.log").read_text().splitlines():
        assert call.startswith("test-without-building -xctestrun Fake.xctestrun")
        assert "-retry-tests-on-failure -test-iterations 3" in call
        assert "-test-repetition-relaunch-enabled" not in call
        assert "-test-timeouts-enabled YES" in call
        assert "-collect-test-diagnostics on-failure" in call


def test_a_shard_with_no_isolated_classes_runs_one_pass(env):
    tmp_path, e = env
    r = _run(tmp_path, e, shard=1)
    assert r.returncode == 0, r.stdout + r.stderr
    assert len((tmp_path / "xcodebuild.log").read_text().splitlines()) == 1


def test_a_class_missing_from_the_bundle_fails_the_shard(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_DROP="TenPrintCoverTests/T")
    assert r.returncode == 1
    assert "TenPrintCoverTests/T" in r.stdout
    report = json.loads((tmp_path / "out/shard-report.json").read_text())
    assert report["missing"] == ["TenPrintCoverTests/T"]


def test_a_failing_xcodebuild_fails_the_shard_but_still_writes_the_report(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_XCB_EXIT="65")
    assert r.returncode == 1
    assert "parallel=65" in r.stdout
    assert (tmp_path / "out/shard-report.json").exists()


def test_single_pass_iteration_mode_omits_the_retry_flags(env):
    """xcodebuild rejects `-test-iterations 1`; CI_TEST_ITERATIONS=1 must drop both."""
    tmp_path, e = env
    r = _run(tmp_path, e, CI_TEST_ITERATIONS="1")
    assert r.returncode == 0, r.stdout + r.stderr
    for call in (tmp_path / "xcodebuild.log").read_text().splitlines():
        assert "-retry-tests-on-failure" not in call and "-test-iterations" not in call


# --------------------------------------------------------------------------
# The second chance for allowance kills
# --------------------------------------------------------------------------

def test_a_kill_that_passes_alone_passes_the_shard_and_says_so(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_KILL="PalaceTests/A")
    assert r.returncode == 0, r.stdout + r.stderr
    calls = (tmp_path / "xcodebuild.log").read_text().splitlines()
    rerun = calls[-1]
    assert rerun.count("-only-testing:") == 1 and "-only-testing:PalaceTests/A/t" in rerun
    assert "-retry-tests-on-failure" not in rerun, "the second chance runs once"
    assert "-parallel-testing-enabled NO" in rerun
    assert "::warning title=Second chance for allowance kills::" in r.stdout
    assert "passed on the second chance" in r.stdout
    tests = json.dumps(json.loads((tmp_path / "out/tests.json").read_text()))
    assert '"nodeIdentifier": "A/t()", "result": "Passed"' in tests, "the re-run is merged, not hidden"
    assert "rerun.xcresult" not in _partial(tmp_path)


def test_a_kill_that_repeats_fails_the_shard(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_KILL="PalaceTests/A", STUB_KILL_AGAIN="1")
    assert r.returncode == 1
    assert "Allowance kill repeated" in r.stdout


def test_no_second_chance_when_any_failure_is_not_a_kill(env):
    """An assertion failure must never be re-run into a pass, and its presence
    withholds the second chance from the kills beside it too."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_KILL="PalaceTests/A", STUB_FAIL="TenPrintCoverTests/T")
    assert r.returncode == 1
    assert "no second chance" in r.stdout
    assert len((tmp_path / "xcodebuild.log").read_text().splitlines()) == 2


def test_an_ordinary_failure_fails_the_shard_without_a_rerun(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_FAIL="PalaceTests/A")
    assert r.returncode == 1
    assert len((tmp_path / "xcodebuild.log").read_text().splitlines()) == 2


def test_the_shard_prints_its_memory_summary(env):
    tmp_path, e = env
    r = _run(tmp_path, e)
    assert "Shard 0 runner memory over" in r.stdout


# --------------------------------------------------------------------------
# Runner failures: classes a test runner never ran are relaunched once
# --------------------------------------------------------------------------

def _calls(tmp_path):
    return (tmp_path / "xcodebuild.log").read_text().splitlines()


def test_classes_lost_to_a_hung_runner_are_relaunched_once_and_the_shard_passes(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_HANG="PalaceTests/A")
    assert r.returncode == 0, r.stdout + r.stderr
    calls = _calls(tmp_path)
    assert len(calls) == 3
    relaunch = calls[-1]
    assert relaunch.count("-only-testing:") == 1 and "-only-testing:PalaceTests/A" in relaunch
    assert "-parallel-testing-enabled YES" in relaunch
    assert "-retry-tests-on-failure -test-iterations 3" in relaunch
    assert "::warning title=Runner failure" in r.stdout
    assert "The test runner hung before establishing connection." in r.stdout
    report = json.loads((tmp_path / "out/shard-report.json").read_text())
    assert report["missing"] == [] and report["foreign"] == []
    assert "PalaceTests/A" in report["executed"]
    assert report["system_failures"][0]["message"] == "The test runner hung before establishing connection."


def test_a_lost_isolated_class_is_relaunched_serially(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_HANG="PalaceTests/Iso")
    assert r.returncode == 0, r.stdout + r.stderr
    relaunch = _calls(tmp_path)[-1]
    assert relaunch.count("-only-testing:") == 1 and "-only-testing:PalaceTests/Iso" in relaunch
    assert "-parallel-testing-enabled NO" in relaunch


def test_a_runner_failure_that_repeats_on_relaunch_fails_the_shard(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_HANG="PalaceTests/A", STUB_HANG_AGAIN="1")
    assert r.returncode == 1
    assert len(_calls(tmp_path)) == 3, "relaunched once, not again"
    assert "Runner failure not recovered" in r.stdout
    report = json.loads((tmp_path / "out/shard-report.json").read_text())
    assert report["missing"] == ["PalaceTests/A"]


def test_a_relaunch_does_not_excuse_a_test_failure_elsewhere_in_the_shard(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_HANG="PalaceTests/A", STUB_FAIL="TenPrintCoverTests/T")
    assert r.returncode == 1
    assert "-only-testing:PalaceTests/A" in _calls(tmp_path)[2]


def test_a_runner_failure_that_lost_no_class_still_fails_and_says_why(env):
    """Nothing to relaunch, and the bundle cannot say which tests it cost."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_SYSFAIL_ONLY="1")
    assert r.returncode == 1
    assert len(_calls(tmp_path)) == 2
    assert "The test runner hung before establishing connection." in r.stdout
    assert "every assigned class ran" in r.stdout



# --------------------------------------------------------------------------
# xcodebuild's own crash: one retry of the pass, never of a test failure
# --------------------------------------------------------------------------

def _bundle_of(call):
    args = call.split()
    return args[args.index("-resultBundlePath") + 1]


def _selection(call):
    return sorted(a for a in call.split() if a.startswith("-only-testing:"))


def test_an_xcodebuild_internal_error_is_retried_once_and_the_shard_passes(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_CRASH="1")
    assert r.returncode == 0, r.stdout + r.stderr
    calls = _calls(tmp_path)
    assert len(calls) == 3, "crashed parallel pass, its retry, then the serial pass"
    crashed, retry, serial = calls
    assert _selection(retry) == _selection(crashed), "the retry runs the same classes"
    assert "-parallel-testing-enabled YES" in retry
    assert _bundle_of(retry) != _bundle_of(crashed), "the retry writes a fresh bundle"
    assert "-parallel-testing-enabled NO" in serial
    assert "::warning title=xcodebuild crashed; retrying the pass once::" in r.stdout
    assert "exit 134" in r.stdout
    report = json.loads((tmp_path / "out/shard-report.json").read_text())
    assert report["missing"] == []


def test_the_internal_error_marker_alone_triggers_the_retry(env):
    """Same crash, different exit code: the marker is the signal too."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_CRASH="1", STUB_CRASH_EXIT="65")
    assert r.returncode == 0, r.stdout + r.stderr
    assert len(_calls(tmp_path)) == 3


def test_an_internal_error_that_repeats_fails_the_shard(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_CRASH="2")
    assert r.returncode == 1
    assert len(_calls(tmp_path)) == 2, "retried once, not again, and nothing after"
    assert "::error title=xcodebuild crashed again::" in r.stdout
    assert "Shard 0 passed" not in r.stdout


def test_a_test_failure_with_exit_65_is_not_retried(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_FAIL="PalaceTests/A")
    assert r.returncode == 1
    assert len(_calls(tmp_path)) == 2
    assert "xcodebuild crashed" not in r.stdout


def test_a_crash_after_a_test_failed_is_not_retried(env):
    """A retry could turn the failed test green, so the crash is not excused."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_CRASH="1", STUB_CRASH_FAILED="1")
    assert r.returncode == 1
    assert len(_calls(tmp_path)) == 1
    assert "retrying the pass once" not in r.stdout


def test_the_test_in_flight_when_xcodebuild_crashed_does_not_block_the_retry(env):
    """Run 36952741418: Xcode 26.6 logs the in-flight test as failed after the
    crash marker. That failure is the crash's, so the pass is retried."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_CRASH="1", STUB_CRASH_FAILED="after")
    assert r.returncode == 0, r.stdout + r.stderr
    assert len(_calls(tmp_path)) == 3, "crashed parallel pass, its retry, then the serial pass"
    warning = next(l for l in r.stdout.splitlines()
                   if l.startswith("::warning title=xcodebuild crashed; retrying the pass once::"))
    assert "A.t()" in warning, "the annotation names the in-flight test it discounted"


def test_the_in_flight_test_must_still_pass_on_the_retry(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_CRASH="1", STUB_CRASH_FAILED="after", STUB_FAIL="PalaceTests/A")
    assert r.returncode == 1
    assert "retrying the pass once" in r.stdout
    assert "Shard 0 passed" not in r.stdout


def test_a_failure_logged_before_the_crash_marker_is_not_retried(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_CRASH="1", STUB_CRASH_FAILED="before")
    assert r.returncode == 1
    assert len(_calls(tmp_path)) == 1
    assert "::error title=xcodebuild crashed after a test failed::" in r.stdout
    assert "retrying the pass once" not in r.stdout


def test_exit_134_with_a_failure_and_no_crash_marker_is_not_retried(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_CRASH="1", STUB_CRASH_FAILED="nomarker")
    assert r.returncode == 1
    assert len(_calls(tmp_path)) == 1
    assert "::error title=xcodebuild crashed after a test failed::" in r.stdout
    assert "retrying the pass once" not in r.stdout


# --------------------------------------------------------------------------
# A crashed or failed pass keeps its bundle and log for upload (run 36961391002)
# --------------------------------------------------------------------------

def _partial(tmp_path):
    d = tmp_path / "out/partial"
    return sorted(p.name for p in d.iterdir()) if d.is_dir() else []


def test_a_clean_shard_keeps_no_partial_results(env):
    tmp_path, e = env
    r = _run(tmp_path, e)
    assert r.returncode == 0, r.stdout + r.stderr
    assert _partial(tmp_path) == []


def test_a_crash_after_a_test_failed_keeps_the_unmerged_bundle_and_its_log(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_CRASH="1", STUB_CRASH_FAILED="before")
    assert r.returncode == 1
    assert not (tmp_path / "out/TestResults.xcresult").exists()
    assert _partial(tmp_path) == ["parallel.log", "parallel.xcresult"]
    log = (tmp_path / "out/partial/parallel.log").read_text()
    assert "Test case 'A.t()' failed" in log
    assert "** INTERNAL ERROR: Uncaught exception **" in log


def test_a_crash_that_is_retried_keeps_the_crashed_bundle_and_log(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_CRASH="1")
    assert r.returncode == 0, r.stdout + r.stderr
    assert _partial(tmp_path) == ["parallel.log", "parallel.xcresult"]
    assert "** INTERNAL ERROR" in (tmp_path / "out/partial/parallel.log").read_text()


def test_a_crash_that_repeats_keeps_both_crashed_passes(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_CRASH="2")
    assert r.returncode == 1
    assert _partial(tmp_path) == ["parallel-crash-retry.log", "parallel-crash-retry.xcresult",
                                  "parallel.log", "parallel.xcresult"]


def test_a_failed_shard_keeps_its_pass_logs(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_FAIL="PalaceTests/A")
    assert r.returncode == 1
    assert _partial(tmp_path) == ["parallel.log", "serial.log"]
    assert "Test case 'A.t()' failed" in (tmp_path / "out/partial/parallel.log").read_text()


# --------------------------------------------------------------------------
# A pass stopped at the shard budget (runs 37947147417, 37962677753)
# --------------------------------------------------------------------------

def _results_lack_coverage(tmp_path):
    return (tmp_path / "out/TestResults.xcresult/nocoverage").exists()


def test_an_interrupted_pass_with_no_failure_is_set_aside_and_its_classes_rerun(env):
    """The interrupted bundle has no coverage report, so merging it breaks the
    coverage report for the whole run; its classes must run again instead."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_INTERRUPT="serial")
    assert r.returncode == 0, r.stdout + r.stderr
    calls = _calls(tmp_path)
    assert len(calls) == 3, "parallel, interrupted serial, relaunch"
    assert _selection(calls[2]) == ["-only-testing:PalaceTests/Iso"]
    assert "-parallel-testing-enabled NO" in calls[2]
    assert not _results_lack_coverage(tmp_path)
    assert "serial-interrupted.xcresult" in _partial(tmp_path) and "serial.log" in _partial(tmp_path)
    assert "::warning title=Pass interrupted; its classes run again::" in r.stdout
    report = json.loads((tmp_path / "out/shard-report.json").read_text())
    assert report["missing"] == [] and "PalaceTests/Iso" in report["executed"]


def test_classes_that_finished_before_the_interruption_run_again(env):
    """A class that completed in the interrupted pass has no coverage either,
    so it is relaunched too, not only the ones that never started."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_INTERRUPT="parallel", STUB_INTERRUPT_RAN="1")
    assert r.returncode == 0, r.stdout + r.stderr
    relaunch = _calls(tmp_path)[-1]
    assert _selection(relaunch) == ["-only-testing:PalaceTests/A", "-only-testing:TenPrintCoverTests/T"]
    assert "-parallel-testing-enabled YES" in relaunch
    assert not _results_lack_coverage(tmp_path)


def test_a_failure_in_an_interrupted_pass_fails_the_shard_and_stays_in_the_results(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_INTERRUPT="serial", STUB_INTERRUPT_RAN="1", STUB_INTERRUPT_FAILED="1")
    assert r.returncode == 1
    assert "::error title=Interrupted pass recorded a test failure::" in r.stdout
    assert "Shard 0 passed" not in r.stdout
    tests = json.loads((tmp_path / "out/tests.json").read_text())
    assert '"result": "Failed"' in json.dumps(tests), "the failure is still in the shard results"


def test_an_interrupted_kill_is_not_excused_by_the_second_chance(env):
    """A kill would otherwise get a second chance and pass the shard while the
    interrupted bundle, merged, still breaks the coverage report."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_INTERRUPT="serial", STUB_INTERRUPT_RAN="1", STUB_KILL="PalaceTests/Iso")
    assert r.returncode == 1, r.stdout + r.stderr
    assert "interrupted-failure=1" in r.stdout


def test_an_unreadable_interrupted_bundle_fails_the_shard(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_INTERRUPT="serial", STUB_INTERRUPT_UNREADABLE="1")
    assert r.returncode == 1
    assert "::error title=Interrupted pass unreadable::" in r.stdout


def test_a_shard_whose_only_pass_was_interrupted_recovers_on_relaunch(env):
    """With the one bundle set aside there is nothing to merge until the relaunch."""
    tmp_path, e = env
    r = _run(tmp_path, e, shard=1, STUB_INTERRUPT="parallel")
    assert r.returncode == 0, r.stdout + r.stderr
    assert len(_calls(tmp_path)) == 2
    assert (tmp_path / "out/TestResults.xcresult").is_dir()
    assert not _results_lack_coverage(tmp_path)


def test_a_failure_only_in_the_log_of_an_interrupted_pass_fails_the_shard(env):
    """The test running at the interrupt can be logged as failed with no result in the bundle."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_INTERRUPT="serial", STUB_INTERRUPT_LOGGED_FAILURE="1")
    assert r.returncode == 1
    assert "::error title=Interrupted pass recorded a test failure::" in r.stdout


def test_a_crash_retry_that_is_interrupted_is_set_aside_beside_the_crashed_bundle(env):
    """The retry's own log carries the marker, and both bundles stay in partial/."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_CRASH="1", STUB_INTERRUPT="parallel")
    assert r.returncode == 0, r.stdout + r.stderr
    assert not _results_lack_coverage(tmp_path)
    assert {"parallel.xcresult", "parallel-interrupted.xcresult"} <= set(_partial(tmp_path))
    assert _selection(_calls(tmp_path)[-1]) == ["-only-testing:PalaceTests/A",
                                               "-only-testing:TenPrintCoverTests/T"]


def test_an_interrupt_after_the_last_test_is_caught_though_the_pass_reports_success(env):
    """Run 38261917670: the budget fired while coverage was collected; the pass
    printed SUCCEEDED and exited 0, and its bundle had no coverage report."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_INTERRUPT_LATE="serial")
    assert r.returncode == 0, r.stdout + r.stderr
    assert "** TEST EXECUTE SUCCEEDED **" in r.stdout
    assert not _results_lack_coverage(tmp_path)
    assert "serial-interrupted.xcresult" in _partial(tmp_path)
    assert _selection(_calls(tmp_path)[-1]) == ["-only-testing:PalaceTests/Iso"]


def test_a_failure_before_a_late_interrupt_still_fails_the_shard(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_INTERRUPT_LATE="serial", STUB_FAIL="PalaceTests/Iso")
    assert r.returncode == 1
    assert "::error title=Interrupted pass recorded a test failure::" in r.stdout
    assert "Shard 0 passed" not in r.stdout


def test_a_pass_that_starts_after_the_budget_fired_is_merged(env):
    """Only the pass running when the budget fired lost its coverage; the passes
    after it are merged as usual."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_INTERRUPT_LATE="parallel")
    assert r.returncode == 0, r.stdout + r.stderr
    assert _partial(tmp_path) == ["parallel-interrupted.xcresult", "parallel.log"]
    assert not _results_lack_coverage(tmp_path)
    report = json.loads((tmp_path / "out/shard-report.json").read_text())
    assert report["missing"] == [] and "PalaceTests/Iso" in report["executed"]


def test_the_watchdog_marks_the_pass_it_interrupts(env):
    """The shard's own watchdog, not the stub, records that the budget fired. The
    first pass outlasts the budget, so the budget only has to outlast the setup."""
    tmp_path, e = env
    r = _run(tmp_path, e, SHARD_BUDGET_SECONDS="8", STUB_OUTLAST_BUDGET="parallel")
    assert r.returncode == 0, r.stdout + r.stderr
    assert "exceeded 8s; interrupting" in r.stdout
    assert "-INT -f" in (tmp_path / "xcodebuild.log.pkill").read_text()
    assert not _results_lack_coverage(tmp_path)
    assert "parallel-interrupted.xcresult" in _partial(tmp_path)


# --------------------------------------------------------------------------
# The budget and a pass that already finished; the hard stop
# --------------------------------------------------------------------------

def test_a_pass_that_logged_its_last_suite_is_not_interrupted_while_it_saves(env):
    """#1922 shard 2 and #1918: the serial pass logged 'Selected tests' passed,
    then the budget fired while it saved, and every class it ran was set aside.
    Now the budget waits for it, so its bundle keeps its coverage and is merged."""
    tmp_path, e = env
    r = _run(tmp_path, e, SHARD_BUDGET_SECONDS="6", STUB_FINISH_THEN_SAVE="14")
    assert r.returncode == 0, r.stdout + r.stderr
    assert "logged its last suite; giving it up to 120s" in r.stdout, \
        "the budget must have been reached during the save, or this proves nothing"
    assert "interrupting xcodebuild" not in r.stdout
    assert not (tmp_path / "out/budget-exceeded").exists()
    assert len(_calls(tmp_path)) == 2, "parallel and serial; no relaunch"
    assert _partial(tmp_path) == []
    assert not _results_lack_coverage(tmp_path)
    report = json.loads((tmp_path / "out/shard-report.json").read_text())
    assert report["missing"] == [] and "PalaceTests/Iso" in report["executed"]


def test_a_pass_whose_last_suite_failed_fails_the_shard_and_nothing_is_set_aside(env):
    """Waiting for a finished pass must not soften its verdict."""
    tmp_path, e = env
    r = _run(tmp_path, e, SHARD_BUDGET_SECONDS="6", STUB_FINISH_THEN_SAVE="14",
             STUB_FAIL="PalaceTests/Iso")
    assert r.returncode == 1, r.stdout + r.stderr
    assert "logged its last suite" in r.stdout
    assert "interrupting xcodebuild" not in r.stdout
    assert "Shard 0 passed" not in r.stdout
    assert not any(n.endswith("-interrupted.xcresult") for n in _partial(tmp_path))
    tests = json.loads((tmp_path / "out/tests.json").read_text())
    assert '"result": "Failed"' in json.dumps(tests), "the failure is in the shard results"


def test_a_pass_cut_mid_run_still_reports_its_classes_missing_and_fails(env):
    """No last-suite line: the budget interrupts as before. With no time for the
    relaunch, the classes it was given are missing and the shard is red."""
    tmp_path, e = env
    r = _run(tmp_path, e, SHARD_BUDGET_SECONDS="8", STUB_OUTLAST_BUDGET="serial",
             RELAUNCH_NEED_SECONDS="99999")
    assert r.returncode == 1, r.stdout + r.stderr
    assert "exceeded 8s; interrupting" in r.stdout
    assert "logged its last suite" not in r.stdout
    assert "serial-interrupted.xcresult" in _partial(tmp_path)
    report = json.loads((tmp_path / "out/shard-report.json").read_text())
    assert report["missing"] == ["PalaceTests/Iso"]


def test_a_finished_pass_that_does_not_end_within_the_grace_is_interrupted(env):
    """The wait for a finished pass is bounded."""
    tmp_path, e = env
    r = _run(tmp_path, e, SHARD_BUDGET_SECONDS="6", STUB_FINISH_THEN_SAVE="30",
             SHARD_FINISH_GRACE_SECONDS="2")
    assert r.returncode == 0, r.stdout + r.stderr
    assert "giving it up to 2s" in r.stdout and "exceeded 6s; interrupting" in r.stdout
    assert "serial-interrupted.xcresult" in _partial(tmp_path)
    assert _selection(_calls(tmp_path)[-1]) == ["-only-testing:PalaceTests/Iso"]
    assert not _results_lack_coverage(tmp_path)


def test_an_xcodebuild_that_ignores_sigint_and_sigterm_is_killed_and_the_report_lands_in_the_step(env):
    """#1923 shard 2: xcodebuild kept testing after the budget's SIGINT and the
    step timeout took the report with it. Scaled down: a 30 s step with a 10 s
    report reserve and 2 s per escalation step puts the hard stop at 16 s and the
    SIGKILL at 20 s. The script must end, report written, before the step would."""
    import time
    tmp_path, e = env
    step, reserve, grace = 30, 10, 2
    started = time.monotonic()
    t0 = time.time()
    r = _run(tmp_path, e, SHARD_BUDGET_SECONDS="6", STUB_IGNORE_SIGNALS="parallel",
             SHARD_STEP_SECONDS=str(step), SHARD_REPORT_RESERVE_SECONDS=str(reserve),
             SHARD_INT_GRACE_SECONDS=str(grace), SHARD_TERM_GRACE_SECONDS=str(grace))
    elapsed = time.monotonic() - started
    _reap_declared_orphan(tmp_path)
    assert r.returncode == 1, r.stdout + r.stderr
    assert "ignored SIGINT" in r.stdout and "ignored SIGTERM" in r.stdout
    signals = (tmp_path / "xcodebuild.log.pkill").read_text().split("\n")
    assert [l.split()[0] for l in signals if l] == ["-INT", "-INT", "-TERM", "-KILL"]
    at = [float(l.split()[-1]) - t0 for l in signals if l]
    # Each escalation waits its grace after the one before: never early. A
    # loaded machine only makes the sleeps run long, so lateness is bounded by
    # the step, not by a tight window (one run was killed at 22.6 s against a
    # 21.5 s limit at load 95).
    assert at[2] - at[1] >= grace - 0.2 and at[3] - at[2] >= grace - 0.2, f"signal times {at}"
    # ...and no more than its two graces in all: a schedule that waits longer
    # (or adds a step) fails here whatever the load did to the start.
    assert at[3] - at[1] <= 2 * grace + 1.5, f"signal times {at}"
    hard_stop = step - reserve - 2 * grace
    assert f"{hard_stop}s into the {step}s step" in r.stdout, "the hard stop is scheduled from the step"
    # The hard stop waits for an absolute time, so load does not move it much:
    # its SIGINT is not a grace late.
    assert at[1] <= hard_stop + 1.5, f"hard-stop SIGINT at {at[1]:.1f}s, scheduled {hard_stop}s"
    # The escalation's own SIGKILL ended it, not the backstop two seconds later.
    assert "a pass started as the hard stop fell" not in r.stdout
    kill_at = at[3]
    assert kill_at >= step - reserve - 1.5, f"SIGKILL at {kill_at:.1f}s: the hard stop came early"
    # The SIGKILL still lands inside the report reserve, and the script ends
    # before the step would.
    assert kill_at < step - reserve / 2, f"SIGKILL at {kill_at:.1f}s"
    assert elapsed < step, f"{elapsed:.1f}s: the report must land inside the {step}s step"
    report = json.loads((tmp_path / "out/shard-report.json").read_text())
    assert set(report["missing"]) == {"PalaceTests/A", "PalaceTests/Iso", "TenPrintCoverTests/T"}
    assert len(_calls(tmp_path)) == 1, "no pass starts after the hard stop"
    assert "::error title=No time left for another pass::" in r.stdout


def test_the_budget_sigint_reaches_xcodebuild(env):
    """xcodebuild runs in the background, where bash starts it with SIGINT
    ignored. The budget's SIGINT must still stop it at the budget, not leave it
    running to the hard stop."""
    import time
    tmp_path, e = env
    started = time.monotonic()
    r = _run(tmp_path, e, shard=1, SHARD_BUDGET_SECONDS="6", STUB_DEFAULT_SIGINT="parallel",
             RELAUNCH_NEED_SECONDS="5", SHARD_STEP_SECONDS="40", SHARD_REPORT_RESERVE_SECONDS="10",
             SHARD_INT_GRACE_SECONDS="2", SHARD_TERM_GRACE_SECONDS="2")
    elapsed = time.monotonic() - started
    assert r.returncode == 0, r.stdout + r.stderr
    assert "exceeded 6s; interrupting" in r.stdout
    assert "at the hard stop" not in r.stdout, "the SIGINT did not stop the pass"
    assert elapsed < 20, f"{elapsed:.1f}s: the pass outlived the budget's SIGINT"
    assert "parallel-interrupted.xcresult" in _partial(tmp_path)


def test_a_runner_without_perl_refuses_to_run_unbounded(env):
    tmp_path, e = env
    r = _run(tmp_path, e, SHARD_PERL="/nonexistent/perl")
    assert r.returncode == 1
    assert "/nonexistent/perl is missing on this runner" in r.stdout
    assert not (tmp_path / "xcodebuild.log").exists(), "no pass ran"


def test_a_parallel_only_shard_killed_at_the_hard_stop_still_reports_red(env):
    """No serial pass to refuse: the killed pass's unreadable bundle reaches the
    results read, which fails; the report is still written, red, every class missing."""
    tmp_path, e = env
    r = _run(tmp_path, e, shard=1, SHARD_BUDGET_SECONDS="6", STUB_IGNORE_SIGNALS="parallel",
             SHARD_STEP_SECONDS="30", SHARD_REPORT_RESERVE_SECONDS="10",
             SHARD_INT_GRACE_SECONDS="2", SHARD_TERM_GRACE_SECONDS="2")
    _reap_declared_orphan(tmp_path)
    assert r.returncode == 1, r.stdout + r.stderr
    assert "sending SIGKILL" in r.stdout
    report = _report(tmp_path)
    assert report["missing"] == ["PalaceTests/B"]
    assert report["manifest"]["result"] == "failed"


def test_the_hard_stop_cuts_short_the_wait_for_a_finished_pass(env):
    """The grace for a finished pass ends at the hard stop, whatever is left of it."""
    import time
    tmp_path, e = env
    started = time.monotonic()
    r = _run(tmp_path, e, SHARD_BUDGET_SECONDS="6", STUB_FINISH_THEN_SAVE="40",
             SHARD_STEP_SECONDS="30", SHARD_REPORT_RESERVE_SECONDS="10",
             SHARD_INT_GRACE_SECONDS="2", SHARD_TERM_GRACE_SECONDS="2")
    elapsed = time.monotonic() - started
    assert "giving it up to 120s" in r.stdout and "exceeded 6s; interrupting" in r.stdout
    assert elapsed < 25, f"{elapsed:.1f}s: the grace ran past the hard stop"
    assert r.returncode == 1, "no time to relaunch the interrupted pass"


def test_the_budget_escalation_and_report_fit_inside_the_step():
    """The workflow's numbers, end to end: the budget, the wait for a finished
    pass, the SIGINT/SIGTERM/SIGKILL escalation and the report all finish inside
    the step's timeout-minutes, and the job limit leaves the uploads room."""
    import yaml
    text = RUNNER.read_text()
    assert 'SHARD_HARD_STOP=$(( SHARD_DEADLINE - SHARD_INT_GRACE_SECONDS - SHARD_TERM_GRACE_SECONDS ))' in text
    defaults = {k: int(v) for k, v in re.findall(r'^(SHARD_\w+_SECONDS)="\$\{\1:-(\d+)\}"', text, re.M)}
    wf = yaml.safe_load((REPO / ".github/workflows/unit-testing.yml").read_text())
    job = next(j for j in wf["jobs"].values()
               if any(st.get("name") == "Run test shard" for st in j.get("steps", [])))
    step = next(st for st in job["steps"] if st.get("name") == "Run test shard")
    step_s = int(step["env"]["SHARD_STEP_SECONDS"])
    budget = int(step["env"].get("SHARD_BUDGET_SECONDS", defaults["SHARD_BUDGET_SECONDS"]))
    reserve = defaults["SHARD_REPORT_RESERVE_SECONDS"]
    hard_stop = step_s - reserve - defaults["SHARD_INT_GRACE_SECONDS"] - defaults["SHARD_TERM_GRACE_SECONDS"]
    assert step_s == step["timeout-minutes"] * 60
    assert budget == 2100 and step_s == 45 * 60
    # The budget, then the longest wait for a finished pass, come before the hard stop.
    assert budget + defaults["SHARD_FINISH_GRACE_SECONDS"] <= hard_stop
    # SIGKILL lands at step - reserve; the reserve is the report's, inside the step.
    assert hard_stop + defaults["SHARD_INT_GRACE_SECONDS"] + defaults["SHARD_TERM_GRACE_SECONDS"] + reserve == step_s
    # The job outlives the step by enough for the uploads after it (6 min seen).
    assert job["timeout-minutes"] >= step["timeout-minutes"] + 10


def test_a_budget_marker_left_from_an_earlier_run_is_cleared(env):
    """A stale marker would make every pass look as if it started after the budget fired."""
    tmp_path, e = env
    (tmp_path / "out").mkdir()
    (tmp_path / "out/budget-exceeded").touch()
    r = _run(tmp_path, e, STUB_INTERRUPT_LATE="serial")
    assert r.returncode == 0, r.stdout + r.stderr
    assert not _results_lack_coverage(tmp_path)


def test_the_interrupted_line_alone_marks_a_pass_interrupted(env):
    """An interrupt the watchdog did not send still leaves a bundle without coverage."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_INTERRUPT="serial", STUB_INTERRUPT_NO_MARK="1")
    assert r.returncode == 0, r.stdout + r.stderr
    assert not _results_lack_coverage(tmp_path)
    assert "serial-interrupted.xcresult" in _partial(tmp_path)


def test_the_test_cut_off_by_the_interrupt_is_rerun_not_counted_as_a_failure(env):
    """Run 38278109196: the in-flight test is logged failed (0.000 s) after the marker."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_INTERRUPT="parallel", STUB_INTERRUPT_IN_FLIGHT="bundle")
    assert r.returncode == 0, r.stdout + r.stderr
    assert "Discounted the failure of A/t" in r.stdout
    assert not _results_lack_coverage(tmp_path)
    assert "-only-testing:PalaceTests/A" in _selection(_calls(tmp_path)[-1])


def test_the_test_cut_off_by_the_interrupt_must_pass_when_rerun(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_INTERRUPT="parallel", STUB_INTERRUPT_IN_FLIGHT="log",
             STUB_FAIL="PalaceTests/A")
    assert r.returncode == 1
    assert "Shard 0 passed" not in r.stdout


def test_a_failure_before_the_interrupt_is_not_excused_by_a_test_in_flight(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_INTERRUPT="serial", STUB_INTERRUPT_RAN="1",
             STUB_INTERRUPT_FAILED="1", STUB_INTERRUPT_IN_FLIGHT="log")
    assert r.returncode == 1
    assert "::error title=Interrupted pass recorded a test failure::" in r.stdout


def test_a_second_chance_that_passed_but_could_not_save_its_bundle_passes(env):
    """Run 38292451781: both re-run tests passed, then the bundle save failed with exit 73."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_KILL="PalaceTests/A", STUB_RERUN_SAVE_FAIL="1")
    assert r.returncode == 0, r.stdout + r.stderr
    assert "Second-chance pass exit code: 73" in r.stdout
    assert "::warning title=Second chance exited 73 after its tests passed::" in r.stdout
    assert not _results_lack_coverage(tmp_path), "the coverage-less bundle is not merged"
    assert "rerun.xcresult" in _partial(tmp_path)


def test_a_second_chance_failure_is_fatal_whatever_the_exit_code(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_KILL="PalaceTests/A", STUB_KILL_AGAIN="1", STUB_RERUN_SAVE_FAIL="1")
    assert r.returncode == 1
    assert "Allowance kill repeated" in r.stdout


def test_a_second_chance_with_no_readable_result_fails_the_shard(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_KILL="PalaceTests/A", STUB_RERUN_SAVE_FAIL="nobundle")
    assert r.returncode == 1
    assert "Shard 0 passed" not in r.stdout


def test_a_second_chance_failure_in_the_log_is_fatal_even_if_the_bundle_says_passed(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_KILL="PalaceTests/A", STUB_RERUN_SAVE_FAIL="loggedfail")
    assert r.returncode == 1
    assert "Allowance kill repeated" in r.stdout


def test_a_second_chance_that_records_no_result_fails_even_without_a_failure_line(env):
    """A runner that never connects exits non-zero, logs no failed test, and runs nothing."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_KILL="PalaceTests/A", STUB_RERUN_SAVE_FAIL="noresult")
    assert r.returncode == 1
    assert "did not run on the second chance" in r.stdout
    assert "Shard 0 passed" not in r.stdout


# --------------------------------------------------------------------------
# The step deadline: every recovery phase is skipped rather than overrun
# --------------------------------------------------------------------------
#
# The shard budget interrupts one xcodebuild pass; the recovery phases after it
# each add minutes, and together they outlasted the step's timeout-minutes. The
# step was killed with shard-report.json unwritten, and the upload step then
# failed for a missing file (if-no-files-found: error, run 38582762222). The
# phase checks below keep the script inside SHARD_STEP_SECONDS; the trap in
# cleanup() is the backstop for the exits that do not reach the normal report.

NO_TIME = {"SHARD_STEP_SECONDS": "200", "SHARD_REPORT_RESERVE_SECONDS": "180"}


def _report(tmp_path):
    return json.loads((tmp_path / "out/shard-report.json").read_text())


def test_phase_fits_is_a_floor_on_the_seconds_left():
    spec = importlib.util.spec_from_file_location(
        "ci_test_shards", REPO / "scripts" / "ci-test-shards.py")
    shards = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(shards)
    assert shards.phase_fits(now=1000.0, deadline=1500.0, needed=420) == (True, 500)
    assert shards.phase_fits(now=1000.0, deadline=1500.0, needed=500) == (True, 500)
    assert shards.phase_fits(now=1000.0, deadline=1500.0, needed=501) == (False, 500)
    # Past the deadline the time left is negative, so nothing fits — not even a
    # phase that claims to need no time at all.
    assert shards.phase_fits(now=1600.0, deadline=1500.0, needed=0) == (False, -100)


def test_the_step_deadline_matches_the_workflow_step_timeout():
    """The script's default and the step's timeout-minutes are one number in two
    files; a drift either overruns the step or wastes minutes of it."""
    yaml = pytest.importorskip("yaml")
    workflow = yaml.safe_load((REPO / ".github" / "workflows" / "unit-testing.yml").read_text())
    step = next(s for s in workflow["jobs"]["test"]["steps"] if s.get("id") == "tests")
    assert int(step["env"]["SHARD_STEP_SECONDS"]) == step["timeout-minutes"] * 60
    default = re.search(r"SHARD_STEP_SECONDS:-(\d+)", RUNNER.read_text()).group(1)
    assert int(default) == step["timeout-minutes"] * 60


def test_a_relaunch_that_does_not_fit_is_skipped_and_the_shard_still_reports(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_HANG="PalaceTests/A", **NO_TIME)
    assert r.returncode == 1
    assert "Recovery phase skipped at the step deadline" in r.stdout
    assert "the relaunch of the 1 class(es) the runner lost" in r.stdout
    assert "Runner failure not recovered" in r.stdout
    assert _report(tmp_path)["missing"] == ["PalaceTests/A"]
    assert len((tmp_path / "xcodebuild.log").read_text().splitlines()) == 2, \
        "the two original passes only; no relaunch pass"


def test_a_relaunch_that_fits_still_runs(env):
    """The control for the test above: the skip is the deadline's doing, not the
    runner failure's."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_HANG="PalaceTests/A")
    assert r.returncode == 0, r.stdout + r.stderr
    assert "Recovery phase skipped" not in r.stdout
    assert "Runner failure recovered" in r.stdout


def test_a_second_chance_that_does_not_fit_is_skipped_and_the_kill_fails_the_shard(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_KILL="PalaceTests/A", **NO_TIME)
    assert r.returncode == 1
    assert "the second chance for 1 allowance kill(s)" in r.stdout
    assert "Second chance skipped" in r.stdout
    assert "passed on the second chance" not in r.stdout
    assert (tmp_path / "out/shard-report.json").exists()


def test_a_crash_retry_that_does_not_fit_is_skipped_and_the_shard_still_reports(env):
    """The crash paths exit before the normal report; cleanup() owes one anyway."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_CRASH="1", **NO_TIME)
    assert r.returncode == 1
    assert "the retry of the parallel pass after xcodebuild crashed" in r.stdout
    assert "xcodebuild crashed with no time to retry" in r.stdout
    assert "retrying the pass once" not in r.stdout
    assert _report(tmp_path)["missing"] == ["PalaceTests/A", "PalaceTests/Iso",
                                            "TenPrintCoverTests/T"]


def test_a_crash_that_repeats_still_leaves_a_shard_report(env):
    """The second crash exits 1 from inside run_pass, far from the report step."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_CRASH="2")
    assert r.returncode == 1
    assert "crashed again" in r.stdout
    assert (tmp_path / "out/shard-report.json").exists()


def test_a_test_failure_inside_the_deadline_is_not_excused_by_it(env):
    """A skipped phase must not change what an ordinary failure reports: with no
    time left a failing test still fails the shard, and nothing is called lost."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_FAIL="PalaceTests/A", **NO_TIME)
    assert r.returncode == 1
    assert "Recovery phase skipped" not in r.stdout
    assert _report(tmp_path)["missing"] == []


# --------------------------------------------------------------------------
# Pre-booting the simulator template
# --------------------------------------------------------------------------
#
# SIMULATOR_ID was chosen from `simctl list` and never booted, so xcodebuild
# cold-booted each parallel clone itself with a 60 s allowance: "Failed to
# prepare device 'Clone 2 of iPhone 16 Pro' for impending launch. (Underlying
# Error: Timed out trying to boot simulator after waiting 60.00s.)"

def _warm_calls(tmp_path):
    p = tmp_path / "xcodebuild.log.simctl"
    return p.read_text().splitlines() if p.exists() else []


def test_the_simulator_template_is_booted_before_any_test_pass(env):
    tmp_path, e = env
    r = _run(tmp_path, e)
    assert r.returncode == 0, r.stdout + r.stderr
    assert _warm_calls(tmp_path) == \
        ["simctl bootstatus 11111111-2222-3333-4444-555555555555 -b"], \
        "the chosen template, warmed once, with -b so it boots rather than only reporting"
    assert "is booted" in r.stdout


# The shard runs the reference profile's simulator (scripts/reference-toolchain.ini),
# not the first iPhone simctl lists (the stub lists an iPhone 16 first).

def test_the_shard_runs_the_reference_device_and_records_its_toolchain(env):
    tmp_path, e = env
    r = _run(tmp_path, e)
    assert r.returncode == 0, r.stdout + r.stderr
    assert "TOOLCHAIN xcode_version=26.3 xcode_build=17C529 sdk=iphonesimulator26.2 " \
           "runtime=iOS_18.5 device=iPhone_16_Pro" in r.stdout
    for call in (tmp_path / "xcodebuild.log").read_text().splitlines():
        assert "-destination id=11111111-2222-3333-4444-555555555555" in call


def test_a_missing_reference_device_fails_before_any_test_pass(env):
    tmp_path, e = env
    ini = tmp_path / "toolchain.ini"
    ini.write_text(ini.read_text().replace("device = iPhone 16 Pro", "device = iPhone 99"))
    r = _run(tmp_path, e)
    assert r.returncode != 0
    assert "iPhone 99 on iOS 18.5, is not installed" in r.stderr
    assert not (tmp_path / "xcodebuild.log").exists()


def test_a_different_xcode_build_fails_before_any_test_pass(env):
    tmp_path, e = env
    ini = tmp_path / "toolchain.ini"
    ini.write_text(ini.read_text().replace("xcode_build = 17C529", "xcode_build = 17F113"))
    r = _run(tmp_path, e)
    assert r.returncode != 0
    assert "::error title=Toolchain differs from the reference profile::xcode_build is 17C529" in r.stdout
    assert not (tmp_path / "xcodebuild.log").exists()


@pytest.mark.parametrize("mode", ["fail", "hang"])
def test_a_template_that_will_not_warm_does_not_fail_the_shard(env, mode):
    """xcodebuild boots its own clones either way, so warming is best effort."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_BOOTSTATUS=mode, SIM_WARM_SECONDS="2")
    assert r.returncode == 0, r.stdout + r.stderr
    assert "Simulator warm-up did not finish" in r.stdout
    assert _warm_calls(tmp_path), "it still tried"


# --------------------------------------------------------------------------
# The shard budget cutting off a relaunch or the second chance
# --------------------------------------------------------------------------

def test_a_second_chance_cut_off_by_the_budget_names_the_budget_not_the_test(env):
    """Run 38504268058: the budget fired as the second chance started, so the killed
    test never ran again; the error must not report it as having failed again."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_KILL="PalaceTests/A", STUB_INTERRUPT="rerun")
    assert r.returncode == 1, "the shard still fails: it ran out of time"
    assert "Allowance kill repeated" not in r.stdout
    assert "::error title=Second chance cut off by the shard budget::" in r.stdout
    assert "120s shard budget" in r.stdout
    assert "not re-run: PalaceTests/A/t" in r.stdout


def test_the_test_in_flight_when_the_budget_cut_off_the_second_chance_is_not_called_failed(env):
    """Xcode logs the test it cuts off as failed in 0.000 s after the INTERRUPTED line."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_KILL="PalaceTests/A", STUB_INTERRUPT="rerun", STUB_INTERRUPT_IN_FLIGHT="log")
    assert r.returncode == 1
    assert "Allowance kill repeated" not in r.stdout
    assert "::error title=Second chance cut off by the shard budget::" in r.stdout


def test_a_second_chance_failure_before_the_budget_fired_is_still_a_repeated_kill(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_KILL="PalaceTests/A", STUB_INTERRUPT="rerun",
             STUB_INTERRUPT_RAN="1", STUB_INTERRUPT_FAILED="1")
    assert r.returncode == 1
    assert "Allowance kill repeated" in r.stdout
    assert "cut off by the shard budget" not in r.stdout


def test_a_second_chance_that_started_before_the_budget_is_not_cut_off_by_it(env):
    """Runs 38504268058 and 46477362743: the second chance was admitted against
    the step deadline, then the budget fired before it reached a verdict. A
    recovery pass is bounded by the hard stop, not the budget."""
    tmp_path, e = env
    r = _run(tmp_path, e, SHARD_BUDGET_SECONDS="8", STUB_KILL="PalaceTests/A", STUB_RERUN_WAIT="14")
    assert r.returncode == 0, r.stdout + r.stderr
    assert "exceeded 8s; interrupting" not in r.stdout
    assert "a recovery pass is running; leaving it to the hard stop" in r.stdout
    assert "passed on the second chance" in r.stdout


def test_a_budget_that_fires_during_a_main_pass_still_interrupts_it(env):
    """The exemption covers recovery passes only."""
    tmp_path, e = env
    r = _run(tmp_path, e, SHARD_BUDGET_SECONDS="8", STUB_OUTLAST_BUDGET="parallel")
    assert "exceeded 8s; interrupting" in r.stdout
    assert "leaving it to the hard stop" not in r.stdout


def test_a_second_chance_is_still_stopped_at_the_hard_stop(env):
    tmp_path, e = env
    started = time.monotonic()
    # The budget (10 s) falls during the second chance and is ignored there; the
    # hard stop (196 - 180 - 2 - 2 = 12 s) ends it.
    r = _run(tmp_path, e, STUB_KILL="PalaceTests/A", STUB_RERUN_WAIT="40",
             SHARD_BUDGET_SECONDS="10", SHARD_STEP_SECONDS="196", SHARD_REPORT_RESERVE_SECONDS="180",
             SHARD_INT_GRACE_SECONDS="2", SHARD_TERM_GRACE_SECONDS="2",
             SECOND_CHANCE_NEED_SECONDS="1")
    assert time.monotonic() - started < 35, "the hard stop ended the second chance"
    assert r.returncode == 1
    assert "::error title=Second chance cut off at the hard stop::" in r.stdout
    assert "hard stop before the 196s step deadline interrupted the second-chance pass" in r.stdout
    assert "Allowance kill repeated" not in r.stdout


def test_a_relaunch_cut_off_by_the_budget_says_so(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_HANG="PalaceTests/A", STUB_INTERRUPT="relaunch")
    assert r.returncode == 1
    assert "::error title=Runner failure not recovered::" in r.stdout
    assert "120s shard budget interrupted the relaunch" in r.stdout


def _unsaved_relaunch_errors(r):
    return [l for l in r.stdout.splitlines() if "::error title=Relaunch results not saved::" in l]


def test_an_unsaved_relaunch_bundle_is_not_merged_and_the_shard_fails(env):
    """Run 46961702529 shard 1: a kill and lost classes in the parallel pass, a
    relaunch cut off by the budget (exit 73, no coverage), then a second chance
    that passed. The relaunch bundle was merged and the shard went green while
    the report job found no coverage."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_DROP="TenPrintCoverTests/T", STUB_KILL="PalaceTests/A",
             STUB_INTERRUPT="relaunch", STUB_INTERRUPT_RAN="1")
    assert r.returncode == 1, r.stdout
    assert not _results_lack_coverage(tmp_path)
    assert "relaunch-parallel-unsaved.xcresult" in _partial(tmp_path)
    errors = _unsaved_relaunch_errors(r)
    assert len(errors) == 1 and "TenPrintCoverTests/T" in errors[0] and "exit 73" in errors[0]
    assert _report(tmp_path)["missing"] == ["TenPrintCoverTests/T"]
    assert "Shard 0 passed" not in r.stdout


@pytest.mark.parametrize("mode", ["73", "exit0"])
def test_a_relaunch_that_could_not_save_its_bundle_is_not_merged(env, mode):
    """Exit 73 after the tests ran, or a bundle without a coverage report."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_HANG="PalaceTests/A", STUB_RELAUNCH_SAVE_FAIL=mode)
    assert r.returncode == 1, r.stdout
    assert not _results_lack_coverage(tmp_path)
    assert "relaunch-parallel-unsaved.xcresult" in _partial(tmp_path)
    errors = _unsaved_relaunch_errors(r)
    assert len(errors) == 1 and "PalaceTests/A" in errors[0]
    assert ("exit 73" if mode == "73" else "no coverage report") in errors[0]
    assert _report(tmp_path)["missing"] == ["PalaceTests/A"]


def test_a_failure_in_an_unsaved_relaunch_bundle_is_named(env):
    """The bundle is kept out of the results, so its failed tests are reported."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_HANG="PalaceTests/A", STUB_INTERRUPT="relaunch",
             STUB_INTERRUPT_RAN="1", STUB_INTERRUPT_FAILED="1")
    assert r.returncode == 1
    errors = _unsaved_relaunch_errors(r)
    assert len(errors) == 1 and "failed in it: A/t()" in errors[0]
    assert "could not be read" not in errors[0]
    assert "shard 0, relaunch-parallel:" in errors[0]


def test_an_unsaved_serial_relaunch_is_kept_out_too(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_HANG="PalaceTests/Iso", STUB_RELAUNCH_SAVE_FAIL="73")
    assert r.returncode == 1, r.stdout
    assert "relaunch-serial-unsaved.xcresult" in _partial(tmp_path)
    assert not _results_lack_coverage(tmp_path)
    assert _report(tmp_path)["missing"] == ["PalaceTests/Iso"]


def test_an_unreadable_unsaved_relaunch_says_its_results_could_not_be_read(env):
    """Without this a reader cannot tell 'no test failed' from 'unreadable'."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_HANG="PalaceTests/A", STUB_INTERRUPT="relaunch",
             STUB_INTERRUPT_UNREADABLE="1")
    assert r.returncode == 1
    errors = _unsaved_relaunch_errors(r)
    assert len(errors) == 1 and "test results could not be read" in errors[0]


def test_an_unsaved_main_pass_is_set_aside_and_its_classes_relaunched(env):
    """Exit 73 with no interrupt: the bundle has its results but no coverage, so
    merging it would leave the run's coverage unreadable."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_MAIN_SAVE_FAIL="parallel")
    assert r.returncode == 0, r.stdout + r.stderr
    assert not _results_lack_coverage(tmp_path)
    assert "parallel-unsaved.xcresult" in _partial(tmp_path)
    relaunch = _calls(tmp_path)[-1]
    assert _selection(relaunch) == ["-only-testing:PalaceTests/A", "-only-testing:TenPrintCoverTests/T"]
    assert "::warning title=Pass not saved; its classes run again::" in r.stdout


def test_an_unsaved_main_pass_whose_relaunch_is_unsaved_too_fails(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_MAIN_SAVE_FAIL="serial", STUB_RELAUNCH_SAVE_FAIL="73")
    assert r.returncode == 1, r.stdout
    assert not _results_lack_coverage(tmp_path)
    assert _report(tmp_path)["missing"] == ["PalaceTests/Iso"]


def test_a_kill_in_an_unsaved_main_pass_is_not_excused_by_the_second_chance(env):
    """The #1964 shape on the main pass: a kill, a bundle that was not saved, then
    a second chance that passes. The shard must not go green without coverage."""
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_MAIN_SAVE_FAIL="parallel", STUB_KILL="PalaceTests/A")
    assert r.returncode == 1, r.stdout


def test_a_relaunch_that_saved_normally_is_merged(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_HANG="PalaceTests/A")
    assert r.returncode == 0, r.stdout + r.stderr
    assert not _unsaved_relaunch_errors(r)
    assert not _results_lack_coverage(tmp_path)
    assert _partial(tmp_path) == []


def test_a_relaunch_that_was_not_interrupted_does_not_blame_the_budget(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_HANG="PalaceTests/A", STUB_HANG_AGAIN="1")
    assert "::error title=Runner failure not recovered::" in r.stdout
    assert "shard budget" not in r.stdout


# --------------------------------------------------------------------------
# The build-input manifest in shard-report.json (PP-5521)
# --------------------------------------------------------------------------

def _manifest(tmp_path):
    return _report(tmp_path)["manifest"]


def test_a_clean_shard_report_carries_a_passed_manifest(env):
    tmp_path, e = env
    r = _run(tmp_path, e, GITHUB_ACTIONS="true", ImageOS="macos15", ImageVersion="20261103.1.0")
    assert r.returncode == 0, r.stdout + r.stderr
    m = _manifest(tmp_path)
    assert (m["check"], m["result"]) == ("unit-tests shard 0", "passed")
    assert m["toolchain"]["device"] == "iPhone 16 Pro" and m["toolchain"]["xcode_build"] == "17C529"
    assert m["runner"] == {"image_os": "macos15", "image_version": "20261103.1.0"}
    assert "recovered_by" not in m


def test_a_failed_shard_report_carries_a_failed_manifest(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_KILL="PalaceTests/A", STUB_KILL_AGAIN="1")
    assert r.returncode == 1
    assert _manifest(tmp_path)["result"] == "failed"


def test_a_shard_that_passed_only_after_a_relaunch_is_recovered_not_passed(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_HANG="PalaceTests/A")
    assert r.returncode == 0, r.stdout + r.stderr
    m = _manifest(tmp_path)
    assert (m["result"], m["recovered_by"]) == ("recovered", ["relaunch"])


def test_a_shard_that_passed_on_the_second_chance_is_recovered(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_KILL="PalaceTests/A")
    assert r.returncode == 0, r.stdout + r.stderr
    m = _manifest(tmp_path)
    assert (m["result"], m["recovered_by"]) == ("recovered", ["second-chance"])


def test_a_shard_that_passed_after_a_crash_retry_is_recovered(env):
    tmp_path, e = env
    r = _run(tmp_path, e, STUB_CRASH="1")
    assert r.returncode == 0, r.stdout + r.stderr
    m = _manifest(tmp_path)
    assert (m["result"], m["recovered_by"]) == ("recovered", ["crash-retry"])


def test_a_shard_stopped_mid_pass_leaves_no_log_follower_running(env):
    """The follower that echoes the pass log is started per pass. If the script
    ends during the pass (a signal, a set -e abort), cleanup must stop it too,
    or it keeps the step's output open after the script is gone."""
    import signal
    tmp_path, e = env
    log = tmp_path / "out" / "parallel.log"
    proc = _start_shard(["bash", str(RUNNER), "Fake.xctestrun", str(tmp_path / "plan.json"),
                             "0", str(tmp_path / "out")],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                            env={**e, "STUB_PASS_SLEEP": "30"})
    running = tmp_path / "xcodebuild.log.running"
    children: list[str] = []
    try:
        deadline = time.monotonic() + 30
        while not running.exists() and time.monotonic() < deadline:
            time.sleep(0.1)
        assert running.exists(), "the pass never started"
        time.sleep(0.5)
        proc.send_signal(signal.SIGTERM)
        proc.wait(timeout=30)
        time.sleep(0.5)
        left = subprocess.run(["pgrep", "-f", f"tail -n \\+1 -f {log}"],
                              capture_output=True, text=True).stdout.split()
        assert left == [], f"follower still running: {left}"
    finally:
        if proc.poll() is None:
            proc.kill()
        stub = running.read_text().strip() if running.exists() else ""
        if stub:
            # The stub's own children (its sleep) first: killed after the stub,
            # they would be reparented and run on for up to 30 s.
            children = subprocess.run(["pgrep", "-P", stub], capture_output=True,
                                      text=True).stdout.split()
            subprocess.run(["pkill", "-9", "-P", stub], capture_output=True)
            subprocess.run(["kill", "-9", stub], capture_output=True)
        for pid in subprocess.run(["pgrep", "-f", f"tail -n \\+1 -f {log}"],
                                  capture_output=True, text=True).stdout.split():
            subprocess.run(["kill", pid], capture_output=True)
    assert children, "the stub had no child process, so the check below would prove nothing"
    time.sleep(0.2)
    alive = [c for c in children
             if subprocess.run(["kill", "-0", c], capture_output=True).returncode == 0]
    assert alive == [], f"the stub's children outlived the test: {alive}"
