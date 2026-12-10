#!/bin/bash
# SUMMARY
#   Run one CI test shard against products built by `build-for-testing`.
#
# USAGE (CI only; the Unit Tests workflow calls this from each matrix job)
#   scripts/ci-run-test-shard.sh <xctestrun> <plan.json> <shard-index> <out-dir>
#
#   Writes <out-dir>/TestResults.xcresult, <out-dir>/tests.json (the xcresult
#   test tree), <out-dir>/shard-report.json (what verify-union reads, plus the
#   phase timestamps and overhead share; see mark below) and
#   <out-dir>/memory-samples.txt (runner memory every 15 s). After a crashed
#   pass, and whenever the shard fails, the bundles that were never merged and
#   the per-pass xcodebuild logs are kept in <out-dir>/partial/ for upload.
#   Exits non-zero when a test failed after its retries, when a pass produced
#   no result bundle, or when the bundle does not contain exactly the classes
#   the plan assigned to this shard.
#
# The flags follow the CI branch of scripts/xcode-test-optimized.sh, which is
# the single-job path this replaces in CI and is still the local CI-parity
# runner: the same retry scoping (no -test-repetition-relaunch-enabled; see
# scripts/tests/test_xcode_test_retry_scoping.py), a parallel pass followed by
# a serial pass for scripts/ci-isolated-serial-tests.txt, the same os_log
# suppression (PP-5273), and the same per-test allowances. These things differ:
#
#   * 2 parallel workers per shard, not 4. The 2026-09 hang census traced the
#     allowance kills to memory pressure on the 3-CPU / 7 GB runner (compressor
#     and swap active, 11-35 processes page-faulting in lck_rw_sleep). Each
#     clone is a whole simulated device; a shard runs a third of the suite, so
#     it no longer needs 4 of them. CI_TEST_WORKERS overrides.
#   * One second chance for allowance kills (see second_chance below).
#   * One relaunch for classes a test runner never ran (see relaunch below).
#   * A pass stopped at the shard budget with no test failure is set aside and
#     its classes relaunched, because its bundle has no coverage report (see
#     interrupted below).
#   * One retry of a pass that xcodebuild itself crashed with no test failure
#     recorded (see run_pass below).
#   * One wall-clock deadline for all of the above, from SHARD_STEP_SECONDS
#     (the step's timeout-minutes). A recovery phase that would not finish
#     before it is skipped, so the shard reaches its report (see phase_fits).
#     Before it, a hard stop ends any xcodebuild still running, escalating to
#     SIGKILL, and no pass starts after it (see the watchdog).
#   * The budget does not interrupt a pass that has logged its last suite and
#     is only saving its results (see the watchdog).
#   * The simulator template is booted before the first pass. With one worker
#     (the workflow's setting) every pass runs on it; with more, xcodebuild
#     clones it.
#
# Why not xcode-test-optimized.sh: it builds and tests in one `xcodebuild test`
# and cannot run against prebuilt products or a class subset.

set -euo pipefail

XCTESTRUN="$1"
PLAN="$2"
SHARD="$3"
OUT="$4"

# The step's clock, read before anything that can take minutes (the simulator
# warm-up below is the first); see SHARD_DEADLINE.
SHARD_START=$(date +%s)

HERE="$(cd "$(dirname "$0")" && pwd)"
SHARDS_PY="$HERE/ci-test-shards.py"
DIAG_PY="$HERE/ci-runner-diagnostics.py"
mkdir -p "$OUT"
rm -rf "$OUT/parallel.xcresult" "$OUT/serial.xcresult" "$OUT/rerun.xcresult" "$OUT/budget-exceeded" "$OUT/recovery" \
       "$OUT/relaunch-parallel.xcresult" "$OUT/relaunch-serial.xcresult" \
       "$OUT/TestResults.xcresult" "$OUT/merged.xcresult" "$OUT/memory-samples.txt" \
       "$OUT"/*-crash-retry.xcresult "$OUT"/*.log "$OUT/partial" "$OUT/phases.txt"

# Phase timestamps, one "<name> <epoch seconds>" line each, which the report
# turns into the shard's overhead share (ci-test-shards.py phases). The test
# bodies of a shard take minutes; the warm-up, xcodebuild's start-up before the
# first test, the serial pass and the merge are fixed cost per shard, and these
# lines are what measures it. Each xcodebuild pass adds its own start, end, and
# first and last test result line (see STAMP_FOLLOW).
PHASES="$OUT/phases.txt"
now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }
mark() { echo "$1 $(now)" >> "$PHASES"; }
echo "shard_start $SHARD_START" >> "$PHASES"

# The reference profile's device on its runtime (scripts/reference-toolchain.ini),
# so every shard runs the same simulator and records the same toolchain.
if ! SIMULATOR_ID=$(python3 "$HERE/reference_toolchain.py" select-sim --profile reference); then
    echo "🔴 ERROR: the reference simulator is not installed on this runner"
    exit 1
fi
python3 "$HERE/reference_toolchain.py" report --profile reference \
    --udid "$SIMULATOR_ID" --configuration Debug --strict
# xcodebuild starts in the background (see run_xcodebuild), where a
# non-interactive bash leaves SIGINT ignored; perl restores the default so the
# budget's SIGINT reaches it. No perl, no interrupt: refuse to run blind.
PERL="${SHARD_PERL:-/usr/bin/perl}"   # by absolute path; the override is for this script's tests
if [ ! -x "$PERL" ]; then
    echo "🔴 ERROR: $PERL is missing on this runner; the shard budget could not interrupt xcodebuild"
    exit 1
fi
WORKERS="${CI_TEST_WORKERS:-2}"
echo "Shard $SHARD on simulator $SIMULATOR_ID, $WORKERS parallel worker(s)"
# The main pass's flags. With one worker it runs on the warmed template itself,
# with parallel testing off. Parallel testing with one worker still clones the
# template: xcodebuild shuts the warmed device down to copy it, the clone pays
# its own start-up, and the serial pass after it boots the template again (run
# 47399757979: 4.4 min on average from xcodebuild start to the first test in
# a cloned pass, against 3.1 min in a pass on the template).
if [ "$WORKERS" -gt 1 ]; then
    MAIN_PASS_ARGS=(-parallel-testing-enabled YES -maximum-parallel-testing-workers "$WORKERS")
else
    MAIN_PASS_ARGS=(-parallel-testing-enabled NO)
fi

bounded() {  # $1 = seconds, rest = command. `timeout` is coreutils; macOS has
             # it as gtimeout from brew, and the runner image may have neither.
    local secs="$1"; shift
    if command -v timeout >/dev/null 2>&1; then timeout "$secs" "$@"
    elif command -v gtimeout >/dev/null 2>&1; then gtimeout "$secs" "$@"
    else perl -e 'alarm shift; exec @ARGV' "$secs" "$@"
    fi
}

# Warm the template before the first pass. With one worker every pass runs on
# it, so this boot is the shard's only one. With more workers xcodebuild clones
# it, and each clone is a whole simulated device that xcodebuild cold-boots
# with a 60 s allowance the 3-CPU runner has missed: "Failed to prepare device
# 'Clone 2 of iPhone 16 Pro' for impending launch. (Underlying Error: Timed out
# trying to boot simulator after waiting 60.00s.)", and three runs where a
# runner "hung before establishing connection". A clone of a booted template
# inherits a warm runtime, so its own boot is the short one. Best effort: a
# template that will not boot still runs the shard, because xcodebuild boots
# its destination (or its clones) itself.
SIM_WARM_SECONDS="${SIM_WARM_SECONDS:-180}"
echo "Shard $SHARD: warming simulator $SIMULATOR_ID (up to ${SIM_WARM_SECONDS}s)"
mark warmup_start
if bounded "$SIM_WARM_SECONDS" xcrun simctl bootstatus "$SIMULATOR_ID" -b; then
    echo "Shard $SHARD: simulator $SIMULATOR_ID is booted"
else
    echo "::warning title=Simulator warm-up did not finish::shard $SHARD: 'simctl bootstatus -b' on $SIMULATOR_ID did not report a booted device within ${SIM_WARM_SECONDS}s. Continuing, because xcodebuild boots the device itself; a boot timeout later in this log is the thing this was meant to avoid."
fi
mark warmup_end

export SIMCTL_CHILD_GITHUB_ACTIONS="${GITHUB_ACTIONS:-true}"
export SIMCTL_CHILD_CI="${CI:-true}"
export SIMCTL_CHILD_BUILD_CONTEXT="ci"
if [ "${PALACE_CI_APP_LOGS:-0}" != "1" ]; then
    export TEST_RUNNER_OS_ACTIVITY_MODE=disable
fi

RETRY_ITER_ARGS=()
if [ "${CI_TEST_ITERATIONS:-3}" -gt 1 ]; then
    RETRY_ITER_ARGS=(-retry-tests-on-failure -test-iterations "${CI_TEST_ITERATIONS:-3}")
fi

# 120 s default / 300 s maximum, unchanged from the single-job workflow. XCTest
# rounds an allowance UP to whole minutes, so 60 s is the smallest value it
# honours. Measured over 35 runs (318,611 passing executions): p99 is 1.25 s
# and p99.9 is 10 s, but 21 passing executions took 60-151 s — almost all of
# them stalls in tests whose median is under 0.3 s. At 60 s those 21 would
# have been kills, and a kill is not retried, so the lower value would have
# traded one minute per hang for more red runs.
TIMEOUT_ARGS=(
    -test-timeouts-enabled YES
    -default-test-execution-time-allowance 120
    -maximum-test-execution-time-allowance 300
    -collect-test-diagnostics on-failure
)

# Runner memory, sampled for the whole shard; summarized at the end so the
# per-shard peak is in the log next to the verdict.
python3 "$DIAG_PY" sample "$OUT/memory-samples.txt" --interval 15 &
SAMPLER=$!

# Bound the whole shard below the step's timeout-minutes, with SIGINT rather
# than the runner's SIGKILL: xcodebuild finalizes the result bundle on SIGINT,
# so a wedged run still uploads its spindumps and the tests that did finish.
SHARD_BUDGET_SECONDS="${SHARD_BUDGET_SECONDS:-2100}"
BUDGET_MARK="$OUT/budget-exceeded"  # written before the interrupt; see interrupted below

# One wall-clock deadline for the whole script, derived from the step's
# timeout-minutes. The budget above bounds a single xcodebuild pass; the
# recovery phases after it (a lost-class relaunch, a second chance, a crash
# retry) each add minutes, and together they have outlasted the step. GitHub
# then kills the step, which takes shard-report.json with it, and the upload
# step fails for a file that was never written (run 38582762222). Before each
# phase the script asks whether it still fits; a phase that does not is skipped
# with a warning, and the shard reports what it has. SHARD_STEP_SECONDS is the
# step's timeout-minutes in seconds, and the reserve is what the report, the
# memory summary and the uploads after the step need. SHARD_START is read at
# the top of the script, so the simulator warm-up spends this budget too.
SHARD_STEP_SECONDS="${SHARD_STEP_SECONDS:-2700}"
SHARD_REPORT_RESERVE_SECONDS="${SHARD_REPORT_RESERVE_SECONDS:-180}"
SHARD_DEADLINE=$(( SHARD_START + SHARD_STEP_SECONDS - SHARD_REPORT_RESERVE_SECONDS ))
# Observed phase costs, from the runs each recovery path came from: a relaunch
# of the lost classes took about 6 minutes, a second chance runs a handful of
# tests serially, and a crash retry re-runs a whole pass.
RELAUNCH_NEED_SECONDS="${RELAUNCH_NEED_SECONDS:-420}"
SECOND_CHANCE_NEED_SECONDS="${SECOND_CHANCE_NEED_SECONDS:-300}"
CRASH_RETRY_NEED_SECONDS="${CRASH_RETRY_NEED_SECONDS:-600}"
phase_fits() {  # $1 = seconds the phase needs, $2 = what it is -> 0 when it fits
    local needed="$1" what="$2" remaining status=0
    remaining=$(python3 "$SHARDS_PY" phase-fits --deadline "$SHARD_DEADLINE" --needed "$needed") \
        || status=$?
    [ "$status" -eq 0 ] && return 0
    echo "::warning title=Recovery phase skipped at the step deadline::shard $SHARD: $what needs about ${needed}s and ${remaining}s of the ${SHARD_STEP_SECONDS}s step budget remain. Skipping it so the shard writes its report instead of being killed mid-flight; re-run the shard."
    return 1
}
# The watchdog, in two stages.
#
# At the budget it interrupts the pass that is running, unless that pass has
# already logged its last test suite ("Test Suite 'Selected tests' passed|failed",
# which only a pass with parallel testing off prints): it is saving its bundle
# and coverage, and an interrupt then sets aside a pass whose every test ran
# (#1922: 11 s after the line; #1918: 17 s). Such a pass gets up to
# SHARD_FINISH_GRACE_SECONDS to end on its own. With one worker the main pass
# has parallel testing off too, and it runs two test bundles; if the line comes
# once per bundle, a pass still running its second bundle can get this grace
# as well, which the hard stop below still bounds. A pass with no such line is
# interrupted at the budget as before.
#
# At the hard stop it ends whatever xcodebuild still runs: SIGINT, then SIGTERM,
# then SIGKILL, each only if one is still alive. On #1923 shard 2, xcodebuild
# kept testing for 5 minutes after the budget's SIGINT, and GitHub's step timeout
# killed the step with no shard-report.json. The hard stop is placed so the
# SIGKILL lands at SHARD_DEADLINE, which leaves SHARD_REPORT_RESERVE_SECONDS for
# the report; no pass starts after it (see run_xcodebuild).
SHARD_FINISH_GRACE_SECONDS="${SHARD_FINISH_GRACE_SECONDS:-120}"
SHARD_INT_GRACE_SECONDS="${SHARD_INT_GRACE_SECONDS:-60}"
SHARD_TERM_GRACE_SECONDS="${SHARD_TERM_GRACE_SECONDS:-30}"
SHARD_HARD_STOP=$(( SHARD_DEADLINE - SHARD_INT_GRACE_SECONDS - SHARD_TERM_GRACE_SECONDS ))
HARD_STOP_MARK="$OUT/hard-stop"     # written before the hard stop's first signal
# Why a planned class has no result, for the shard report: the budget or the
# hard stop cut the shard short, or else a test runner failed.
missing_reason() {
    if [ -e "$BUDGET_MARK" ] || [ -e "$HARD_STOP_MARK" ]; then echo time-limit; else echo runner-failure; fi
}
CURRENT_PASS="$OUT/current-pass"    # the running pass's log path; absent between passes
RECOVERY_MARK="$OUT/recovery"      # written once the main passes are over; see below
XCB_PATTERN="xcodebuild test-without-building"
XCB_RUN_FINISHED="^Test Suite '(Selected tests|All tests)' (passed|failed) at "
( trap 'kill "$sleeper" 2>/dev/null; exit 0' TERM
  nap() { sleep "$1" & sleeper=$!; wait "$sleeper"; }
  until_epoch() { local left=$(( $1 - $(date +%s) )); if [ "$left" -gt 0 ]; then nap "$left"; fi; }
  running_log() { cat "$CURRENT_PASS" 2>/dev/null || true; }

  until_epoch $(( SHARD_START + SHARD_BUDGET_SECONDS ))
  pass=$(running_log)
  if [ -n "$pass" ] && grep -qE "$XCB_RUN_FINISHED" "$pass" 2>/dev/null; then
      echo "⏳ shard $SHARD reached ${SHARD_BUDGET_SECONDS}s after the running pass logged its last suite; giving it up to ${SHARD_FINISH_GRACE_SECONDS}s to save its results"
      waited=0
      while [ "$(running_log)" = "$pass" ] && [ "$waited" -lt "$SHARD_FINISH_GRACE_SECONDS" ] \
            && [ "$(date +%s)" -lt "$SHARD_HARD_STOP" ]; do
          nap 1; waited=$(( waited + 1 ))
      done
      [ "$(running_log)" = "$pass" ] || pass=""
  fi
  # A recovery pass (a relaunch or the second chance) started only after
  # phase_fits found room for it before the step deadline, so the hard stop
  # bounds it, not the budget. The budget interrupting it leaves it with no
  # verdict (run 38504268058: one second before testing started; run
  # 46477362743: 105 s in, with 25 minutes of the step left).
  if [ -n "$pass" ] && [ -e "$RECOVERY_MARK" ]; then
      echo "⏳ shard $SHARD reached ${SHARD_BUDGET_SECONDS}s while a recovery pass is running; leaving it to the hard stop"
      pass=""
  fi
  if [ -n "$pass" ]; then
      echo "🔴 shard $SHARD exceeded ${SHARD_BUDGET_SECONDS}s; interrupting xcodebuild so the result bundle is written"
      : > "$BUDGET_MARK"
      pkill -INT -f "$XCB_PATTERN" || true
  fi

  until_epoch "$SHARD_HARD_STOP"
  : > "$HARD_STOP_MARK"
  if pgrep -f "$XCB_PATTERN" >/dev/null 2>&1; then
      echo "🔴 shard $SHARD: xcodebuild still running at the hard stop, $(( SHARD_STEP_SECONDS - SHARD_REPORT_RESERVE_SECONDS - SHARD_INT_GRACE_SECONDS - SHARD_TERM_GRACE_SECONDS ))s into the ${SHARD_STEP_SECONDS}s step; stopping it so the shard can write its report"
      pkill -INT -f "$XCB_PATTERN" || true
      nap "$SHARD_INT_GRACE_SECONDS"
      if pgrep -f "$XCB_PATTERN" >/dev/null 2>&1; then
          echo "🔴 shard $SHARD: xcodebuild ignored SIGINT for ${SHARD_INT_GRACE_SECONDS}s; sending SIGTERM"
          pkill -TERM -f "$XCB_PATTERN" || true
          nap "$SHARD_TERM_GRACE_SECONDS"
      fi
      if pgrep -f "$XCB_PATTERN" >/dev/null 2>&1; then
          echo "🔴 shard $SHARD: xcodebuild ignored SIGTERM for ${SHARD_TERM_GRACE_SECONDS}s; sending SIGKILL"
          pkill -KILL -f "$XCB_PATTERN" || true
      fi
  fi
  # A pass that checked for the mark just before it was written can start just
  # after it; it is already past the hard stop, so a second look kills it.
  nap 2
  if pgrep -f "$XCB_PATTERN" >/dev/null 2>&1; then
      echo "🔴 shard $SHARD: a pass started as the hard stop fell; sending SIGKILL"
      pkill -KILL -f "$XCB_PATTERN" || true
  fi ) &
WATCHDOG=$!
# A crashed pass leaves a bundle that may not be finalized, and a failing shard
# exits before its bundles are merged into TestResults.xcresult. Either way the
# failure text would otherwise be lost, so the bundle (readable or not) and the
# raw log of each pass are moved to $OUT/partial, which the workflow uploads.
PARTIAL="$OUT/partial"
keep_partial() {  # paths... -> moved (bundles) or copied (logs) into $PARTIAL
    local p
    for p in "$@"; do
        [ -e "$p" ] || continue
        mkdir -p "$PARTIAL"
        rm -rf "${PARTIAL:?}/$(basename "$p")"
        case "$p" in
            *.xcresult) mv "$p" "$PARTIAL/" ;;
            *) cp "$p" "$PARTIAL/" ;;
        esac
    done
}
cleanup() {
    # Only the passing verdict at the end sets SHARD_PASSED. Anything else that
    # ends the script is a failure: /bin/bash 3.2 reports an unbound-variable
    # abort under `set -u` as status 0, even to this trap.
    local rc=$?
    if [ "$rc" -eq 0 ] && [ "${SHARD_PASSED:-0}" != 1 ]; then
        echo "🔴 shard $SHARD: the script stopped before reaching a verdict"
        rc=1
    fi
    kill "$WATCHDOG" "$SAMPLER" 2>/dev/null || true
    if [ "$rc" -ne 0 ]; then
        local b
        for b in "$OUT"/*.xcresult; do
            [ "$b" = "$OUT/TestResults.xcresult" ] || keep_partial "$b"
        done
        keep_partial "$OUT"/*.log
    fi
    # Every path that ends the script early still owes the gate a report. Without
    # one the upload step fails for a missing file (if-no-files-found: error),
    # which hides the shard's own failure behind a second red, and the gate
    # cannot tell a shard that lost classes from one that was never asked for
    # them. Written from whatever results exist: with no tests.json the report
    # lists every assigned class as missing, which is what happened.
    if [ ! -f "$OUT/shard-report.json" ]; then
        # A bundle SIGKILLed at the hard stop cannot be read, and the read that
        # failed may have left tests.json empty: that is no results, not a
        # reason to write no report.
        if ! python3 -c 'import json, sys; json.load(open(sys.argv[1]))' "$OUT/tests.json" 2>/dev/null; then
            echo '{"testNodes": []}' > "$OUT/tests.json"
        fi
        python3 "$SHARDS_PY" verify-shard --plan "$PLAN" --shard "$SHARD" --missing-reason time-limit \
            --tests-json "$OUT/tests.json" --out "$OUT/shard-report.json" || true
        if [ -f "$OUT/shard-report.json" ]; then
            echo "Shard $SHARD: wrote shard-report.json from the results it had when it stopped"
        else
            echo "🔴 shard $SHARD: could not write shard-report.json"
        fi
    fi
    mark report || true
    python3 "$SHARDS_PY" phases --marks "$PHASES" --into "$OUT/shard-report.json" \
        | sed "s/^/Shard $SHARD overhead: /" \
        || echo "::warning title=No phase timestamps::shard $SHARD: shard-report.json has no phase timestamps; see the error above."
    # The build-input manifest (scripts/build_manifest.py) ties the report to
    # the commit, pinned inputs, toolchain and runner image it ran on. A pass
    # reached only through a crash retry, relaunch or second chance is recorded
    # as recovered, not passed.
    local result=failed
    if [ "$rc" -eq 0 ]; then
        result=passed
        if [ -n "${RECOVERED_BY:-}" ]; then result=recovered; fi
    fi
    python3 "$HERE/build_manifest.py" write --check "unit-tests shard $SHARD" --result "$result" \
        --recovered-by "${RECOVERED_BY:-}" --into "$OUT/shard-report.json" \
        --udid "${SIMULATOR_ID:-}" --configuration Debug \
        || echo "::warning title=No build-input manifest::shard $SHARD: shard-report.json has no manifest; see the error above."
    python3 "$DIAG_PY" sample "$OUT/memory-samples.txt" --once >/dev/null 2>&1 || true
    python3 "$DIAG_PY" memory-summary "$OUT/memory-samples.txt" | sed "s/^/Shard $SHARD /" || true
    exit "$rc"
}
trap cleanup EXIT

read_args() {  # $1 = parallel|serial -> one -only-testing arg per line
    python3 "$SHARDS_PY" args --plan "$PLAN" --shard "$SHARD" --kind "$1"
}

PARALLEL_ARGS=()
while IFS= read -r a; do PARALLEL_ARGS+=("$a"); done < <(read_args parallel)
SERIAL_ARGS=()
while IFS= read -r a; do SERIAL_ARGS+=("$a"); done < <(read_args serial)
echo "Shard $SHARD: ${#PARALLEL_ARGS[@]} parallel class(es), ${#SERIAL_ARGS[@]} serial class(es)"
if [ ${#PARALLEL_ARGS[@]} -eq 0 ] && [ ${#SERIAL_ARGS[@]} -eq 0 ]; then
    echo "🔴 ERROR: the plan gives shard $SHARD no classes"
    exit 1
fi

# $1 = bundle path, $2 = retry|once, rest = extra xcodebuild args. Sets
# PASS_EXIT to xcodebuild's exit code.
#
# One retry for xcodebuild's own crash. On Xcode 26.3, XCTHarness sometimes
# aborts mid-pass with "** INTERNAL ERROR: Uncaught exception **" /
# "Unexpected operation <IDERunOperation ...>" and exit 134 (PRs #1562 and
# #1565), leaving a result bundle with no Info.plist that nothing downstream
# can read. When the log has that marker or exit 134 and no test-failure line,
# the same pass (same classes, same flags) runs once more into a fresh bundle.
# A crash after a test failed is not retried, because a retry could turn that
# failure green; a second crash fails the shard. Only failures logged before the
# first marker count: Xcode 26.6 logs the test in flight as failed after the
# marker when it gives up on it (run 36952741418), and that test must pass on the
# retry anyway. Exit 134 with no marker counts every failure in the log.
XCB_INTERNAL_ERROR_TEXT='** INTERNAL ERROR: Uncaught exception **'
XCB_INTERNAL_ERROR='\*\* INTERNAL ERROR: Uncaught exception \*\*'
XCB_TEST_FAILED="Test [Cc]ase '[^']+' failed"
XCB_INTERRUPTED='** TEST EXECUTE INTERRUPTED **'
PASS_EXIT=0
PASS_INTERRUPTED=0
RECOVERED_BY=""  # each recovery that turned a failure into a pass, for the manifest
# Echoes the pass log as xcodebuild writes it, and appends
# "<pass>.first_test <epoch>" when the first test result line goes by and
# "<pass>.last_test <epoch>" for the last one when it stops. On SIGTERM it
# reads to the end of the log (for at most 5 s, in case a leftover child keeps
# writing) before it stops, so the last line and the last_test mark are written
# before `wait` returns. The parallel log has no
# "started" lines, so a result line is the first sign that tests are running.
# The pattern matches both forms Xcode prints: "Test case 'C.m()' passed on
# 'Clone 1 ...'" and "Test Case '-[B.C m]' passed (0.001 seconds).".
# A simple command, not a function, so that $! is perl itself and the kill in
# run_xcodebuild reaches it rather than a subshell that would leave it running.
# Run as: STAMP_PASS=<pass> STAMP_FILE=<phases> [STAMP_READY=<file>] "$PERL" -MTime::HiRes=time,sleep -e "$STAMP_FOLLOW" <log>
STAMP_FOLLOW='
        $| = 1;
        my $stop = 0; $SIG{TERM} = sub { $stop = time + 5 };
        open(my $in, "<", $ARGV[0]) or die "open $ARGV[0]: $!\n";
        if ($ENV{STAMP_READY} && open(my $r, ">", $ENV{STAMP_READY})) { close $r }
        my ($first, $last, $buf) = (undef, undef, "");
        sub stamp {
            my ($k, $t) = @_;
            if (open(my $f, ">>", $ENV{STAMP_FILE})) {
                printf $f "%s.%s %.3f\n", $ENV{STAMP_PASS}, $k, $t; close $f;
            }
        }
        sub take {
            my ($line) = @_;
            print $line;
            if ($line =~ /Test [Cc]ase \x27[^\x27]+\x27 (?:passed|failed|skipped)/) {
                $last = time;
                if (!defined $first) { $first = $last; stamp("first_test", $first); }
            }
        }
        while (!$stop || time < $stop) {
            my $got = <$in>;
            if (defined $got) {
                $buf .= $got;
                if ($buf =~ /\n\z/) { take($buf); $buf = ""; }
                next;
            }
            last if $stop;
            sleep 0.2;
            seek($in, 0, 1);
        }
        take($buf) if length $buf;
        stamp("last_test", $last) if defined $last;
'
run_xcodebuild() {  # $1 = bundle, $2 = log, rest = xcodebuild args
    local bundle="$1" log="$2" fired_before=0 xcb follower name; shift 2
    name="$(basename "$bundle" .xcresult)"
    if [ -e "$HARD_STOP_MARK" ]; then
        echo "::error title=No time left for another pass::shard $SHARD: the hard stop has passed, so $(basename "$bundle" .xcresult) does not start. The shard report records the classes it would have run as missing; re-run the shard."
        exit 1
    fi
    if [ -e "$BUDGET_MARK" ]; then fired_before=1; fi
    rm -rf "$bundle"
    : > "$log"
    echo "$log" > "$CURRENT_PASS"
    mark "$name.start"
    # Into the log file, with a follower echoing it, rather than through a pipe
    # to tee: a SIGKILLed xcodebuild can leave children holding a pipe open,
    # and the pipeline would then never end. The script waits on xcodebuild only.
    # Started in the background, it would inherit SIGINT (and SIGQUIT) ignored,
    # and the budget's interrupt would do nothing; perl resets both to the
    # default before it execs xcodebuild, in the same process.
    set +e
    "$PERL" -e '$SIG{INT} = $SIG{QUIT} = "DEFAULT"; exec { $ARGV[0] } @ARGV or die "exec $ARGV[0]: $!\n"' \
        xcodebuild test-without-building \
        -xctestrun "$XCTESTRUN" \
        -destination "id=$SIMULATOR_ID" \
        -resultBundlePath "$bundle" \
        -enableCodeCoverage YES \
        "$@" > "$log" 2>&1 &
    xcb=$!
    rm -f "$log.ready"
    STAMP_PASS="$name" STAMP_FILE="$PHASES" STAMP_READY="$log.ready" \
        "$PERL" -MTime::HiRes=time,sleep -e "$STAMP_FOLLOW" "$log" & follower=$!
    wait "$xcb"
    PASS_EXIT=$?
    set -e
    # The follower drains the log to its end on SIGTERM, but only once its
    # handler is set; before that, SIGTERM kills it with lines unread. It
    # writes the ready file after setting the handler (bounded wait, 5 s).
    for _ in $(seq 50); do [ -e "$log.ready" ] && break; sleep 0.1; done
    kill "$follower" 2>/dev/null || true
    wait "$follower" 2>/dev/null || true
    rm -f "$log.ready"
    rm -f "$CURRENT_PASS"
    mark "$name.end"
    PASS_INTERRUPTED=0
    if [ "$fired_before" -eq 0 ] && [ -e "$BUDGET_MARK" ]; then PASS_INTERRUPTED=1; fi
    if [ -e "$HARD_STOP_MARK" ]; then PASS_INTERRUPTED=1; fi
    if grep -qF "$XCB_INTERRUPTED" "$log"; then PASS_INTERRUPTED=1; fi
}
xcodebuild_crashed() {  # $1 = log; exit status of the pass in PASS_EXIT
    [ "$PASS_EXIT" -ne 0 ] || return 1
    [ "$PASS_EXIT" -eq 134 ] || grep -qE "$XCB_INTERNAL_ERROR" "$1"
}
failures_before_crash() {  # $1 = log; failed-test lines before the first marker
    awk -v m="$XCB_INTERNAL_ERROR_TEXT" 'index($0, m) { exit } { print }' "$1" \
        | grep -E "$XCB_TEST_FAILED" || true
}
failures_before_interrupt() {  # $1 = log; failed-test lines before the INTERRUPTED marker
    awk -v m="$XCB_INTERRUPTED" 'index($0, m) { exit } { print }' "$1" \
        | grep -E "$XCB_TEST_FAILED" || true
}
tests_in_flight_at_crash() {  # $1 = log; names of tests failed after the first marker
    awk -v m="$XCB_INTERNAL_ERROR_TEXT" 'seen { print } index($0, m) { seen = 1 }' "$1" \
        | grep -oE "$XCB_TEST_FAILED" | sed -E "s/^Test [Cc]ase '([^']+)' failed$/\1/" \
        | sort -u | paste -sd, - || true
}
run_pass() {
    local bundle="$1" mode="$2"; shift 2
    local retry=()
    if [ "$mode" = "retry" ]; then retry=(${RETRY_ITER_ARGS[@]+"${RETRY_ITER_ARGS[@]}"}); fi
    local args=(${retry[@]+"${retry[@]}"} "${TIMEOUT_ARGS[@]}" "$@")
    local name; name="$(basename "$bundle" .xcresult)"
    local log="$OUT/$name.log"
    PASS_LOG="$log"
    run_xcodebuild "$bundle" "$log" "${args[@]}"
    xcodebuild_crashed "$log" || return 0
    if [ -n "$(failures_before_crash "$log")" ]; then
        echo "::error title=xcodebuild crashed after a test failed::shard $SHARD, $name pass: xcodebuild exited $PASS_EXIT after recording a test failure. Not retrying, because a retry could hide that failure."
        exit 1
    fi
    local in_flight; in_flight="$(tests_in_flight_at_crash "$log")"
    local discounted=""
    if [ -n "$in_flight" ]; then
        discounted=" Discounted the failure of $in_flight, logged after the crash marker: it was the test in flight when xcodebuild crashed, and it must pass on the retry."
    fi
    if ! phase_fits "$CRASH_RETRY_NEED_SECONDS" "the retry of the $name pass after xcodebuild crashed"; then
        echo "::error title=xcodebuild crashed with no time to retry::shard $SHARD, $name pass: xcodebuild exited $PASS_EXIT with no test failure recorded, and the retry does not fit before the step deadline. Failing the shard; its report records the classes this pass did not run."
        exit 1
    fi
    echo "::warning title=xcodebuild crashed; retrying the pass once::shard $SHARD, $name pass: xcodebuild exited $PASS_EXIT with no test failure recorded before the crash (exit 134 or '** INTERNAL ERROR: Uncaught exception **', an XCTHarness crash). Its result bundle is unreadable, so the same classes run once more into a fresh bundle.$discounted"
    local fresh="$OUT/$name-crash-retry.xcresult"
    keep_partial "$bundle" "$log"
    run_xcodebuild "$fresh" "$OUT/$name-crash-retry.log" "${args[@]}"
    if xcodebuild_crashed "$OUT/$name-crash-retry.log"; then
        echo "::error title=xcodebuild crashed again::shard $SHARD, $name pass: the retry also crashed (exit $PASS_EXIT). Failing the shard."
        exit 1
    fi
    if [ -d "$fresh" ]; then mv "$fresh" "$bundle"; fi
    PASS_LOG="$OUT/$name-crash-retry.log"
    RECOVERED_BY="$RECOVERED_BY crash-retry"
    echo "Shard $SHARD, $name pass: the retry after the crash exited $PASS_EXIT"
}

merge_into_results() {  # bundles... -> $OUT/TestResults.xcresult; absent paths are skipped
    local b present=()
    for b in "$@"; do
        if [ -d "$b" ]; then present+=("$b"); fi
    done
    set -- ${present[@]+"${present[@]}"}
    [ $# -gt 0 ] || return 0
    if [ $# -eq 1 ]; then
        mv "$1" "$OUT/TestResults.xcresult"
        return
    fi
    xcrun xcresulttool merge --output-path "$OUT/merged.xcresult" "$@"
    rm -rf "$@"
    mv "$OUT/merged.xcresult" "$OUT/TestResults.xcresult"
}

# interrupted: when the shard budget above stops a pass, xcodebuild finalizes
# its bundle with the test results it has but without a coverage report, and
# `xccov view --report` cannot read a merged bundle that contains one ("Failed
# to load coverage report ... action.xccovreport", runs 37947147417 and
# 37962677753), so the coverage gate reads the run as incomplete. A pass counts
# as interrupted when the budget fired while it ran, not only when xcodebuild
# says so: an interrupt that lands after the last test, while coverage is being
# collected, ends in "** TEST EXECUTE SUCCEEDED **" and exit 0 with the same
# coverage-less bundle (run 38261917670). When such a
# pass recorded no test failure in its bundle or its log, its bundle is set
# aside instead of merged. The test running at the interrupt, logged as failed
# after the INTERRUPTED marker, does not count (see interrupted_pass_failures in
# ci-test-shards.py): it runs again with the rest of the pass's classes.
# every class it was given is then absent from TestResults.xcresult, and the
# relaunch below runs all of them again, coverage included. When it recorded a
# test failure, or its results cannot be read, it is merged as before and the
# shard fails, so a failure is never dropped with the bundle.
# The same holds for a pass that was not interrupted but whose bundle xcodebuild
# did not finish saving (exit 73, "Could not write the 1_Test action log", run
# 46961702529), or that has no coverage report for another reason: it is set
# aside the same way, and in its message "unsaved" replaces "interrupted".
INTERRUPTED_FAILED=0
set_aside_if_interrupted() {  # $1 = bundle, $2 = log, $3 = 1 if interrupted, $4 = exit code
    local bundle="$1" log="$2" interrupted="$3" rc="${4:-0}" name status=0 unsaved=""
    name="$(basename "$bundle" .xcresult)"
    [ -d "$bundle" ] || return 0
    if [ "$interrupted" -ne 1 ]; then
        if [ "$rc" -eq 73 ]; then unsaved="xcodebuild exit 73: it did not finish saving the bundle"
        elif ! xcrun xccov view --report --only-targets "$bundle" >/dev/null 2>&1; then unsaved="its bundle has no coverage report"
        fi
        [ -n "$unsaved" ] || return 0
    fi
    if ! xcrun xcresulttool get test-results tests --path "$bundle" > "$OUT/$name-tests.json"; then
        INTERRUPTED_FAILED=1
        if [ -n "$unsaved" ]; then
            echo "::error title=Unsaved pass unreadable::shard $SHARD, $name pass: ${unsaved}, and its result bundle cannot be read, so whether a test failed is unknown. Failing the shard."
        else
            echo "::error title=Interrupted pass unreadable::shard $SHARD, $name pass: xcodebuild was interrupted and its result bundle cannot be read, so whether a test failed is unknown. Failing the shard."
        fi
        return 0
    fi
    local verdict in_flight retried failed discounted=""
    verdict=$(python3 "$SHARDS_PY" interrupted-failures --tests-json "$OUT/$name-tests.json" --log "$log") || status=$?
    if [ "$status" -ne 0 ]; then
        INTERRUPTED_FAILED=1
        failed=$(printf '%s\n' "$verdict" | sed -n 's/^failed //p' | paste -sd, -)
        if [ -n "$unsaved" ]; then
            echo "::error title=Unsaved pass recorded a test failure::shard $SHARD, $name pass: ${unsaved}, after a test failed (${failed:-unreadable verdict, status $status}). Its bundle stays in the results, so the shard's coverage is incomplete, and the shard fails."
        else
            echo "::error title=Interrupted pass recorded a test failure::shard $SHARD, $name pass: xcodebuild was interrupted after a test failed (${failed:-unreadable verdict, status $status}). Its bundle stays in the results, and the shard fails."
        fi
        return 0
    fi
    if [ -n "$unsaved" ]; then
        echo "::warning title=Pass not saved; its classes run again::shard $SHARD, $name pass: ${unsaved}, with no test failure recorded. A bundle without a coverage report would leave the run's coverage unreadable, so it is kept in partial/ instead of the shard results, and every class it was given is relaunched below."
        mv "$bundle" "$OUT/$name-unsaved.xcresult"
        keep_partial "$OUT/$name-unsaved.xcresult" "$log"
        return 0
    fi
    in_flight=$(printf '%s\n' "$verdict" | sed -n 's/^in-flight //p' | paste -sd, -)
    if [ -n "$in_flight" ]; then
        discounted=" Discounted the failure of $in_flight: it was the test in flight at the interrupt, and it must pass when its class runs again."
    fi
    retried=$(printf '%s\n' "$verdict" | sed -n 's/^retry-passed //p' | paste -sd, -)
    if [ -n "$retried" ]; then
        discounted="$discounted Failed, then passed on a retry before the interrupt: $retried."
    fi
    echo "::warning title=Pass interrupted; its classes run again::shard $SHARD, $name pass: xcodebuild was interrupted at the shard budget with no test failure recorded. An interrupted bundle has no coverage report, so it is kept in partial/ instead of the shard results, and every class it was given is relaunched below.$discounted"
    # Its own name in partial/, so it does not replace a crashed bundle of the same pass.
    mv "$bundle" "$OUT/$name-interrupted.xcresult"
    keep_partial "$OUT/$name-interrupted.xcresult" "$log"
}

PASS_LOG=""
PARALLEL_EXIT=0
if [ ${#PARALLEL_ARGS[@]} -gt 0 ]; then
    run_pass "$OUT/parallel.xcresult" retry "${MAIN_PASS_ARGS[@]}" "${PARALLEL_ARGS[@]}"
    PARALLEL_EXIT=$PASS_EXIT
    echo "Parallel pass exit code: $PARALLEL_EXIT"
    [ -d "$OUT/parallel.xcresult" ] || { echo "🔴 ERROR: parallel pass wrote no result bundle"; exit 1; }
    PARALLEL_LOG="$PASS_LOG"
    PARALLEL_INTERRUPTED=$PASS_INTERRUPTED
fi

SERIAL_EXIT=0
if [ ${#SERIAL_ARGS[@]} -gt 0 ]; then
    echo "🧵 Serial isolated pass: ${SERIAL_ARGS[*]}"
    run_pass "$OUT/serial.xcresult" retry -parallel-testing-enabled NO "${SERIAL_ARGS[@]}"
    SERIAL_EXIT=$PASS_EXIT
    echo "Serial pass exit code: $SERIAL_EXIT"
    [ -d "$OUT/serial.xcresult" ] || { echo "🔴 ERROR: serial pass wrote no result bundle"; exit 1; }
    SERIAL_LOG="$PASS_LOG"
    SERIAL_INTERRUPTED=$PASS_INTERRUPTED
fi
if [ ${#PARALLEL_ARGS[@]} -gt 0 ]; then set_aside_if_interrupted "$OUT/parallel.xcresult" "$PARALLEL_LOG" "$PARALLEL_INTERRUPTED" "$PARALLEL_EXIT"; fi
if [ ${#SERIAL_ARGS[@]} -gt 0 ]; then set_aside_if_interrupted "$OUT/serial.xcresult" "$SERIAL_LOG" "$SERIAL_INTERRUPTED" "$SERIAL_EXIT"; fi

mark merge_start
merge_into_results "$OUT/parallel.xcresult" "$OUT/serial.xcresult"
if [ -d "$OUT/TestResults.xcresult" ]; then
    xcrun xcresulttool get test-results tests --path "$OUT/TestResults.xcresult" > "$OUT/tests.json"
else
    echo '{"testNodes": []}' > "$OUT/tests.json"
fi
mark merge_end

TEST_EXIT=0
if [ "$PARALLEL_EXIT" -ne 0 ] || [ "$SERIAL_EXIT" -ne 0 ]; then TEST_EXIT=1; fi
# From here on every pass is a recovery pass, which the watchdog leaves to the
# hard stop rather than the budget.
: > "$RECOVERY_MARK"

# A relaunch bundle that xcodebuild did not finish saving (exit 73, "Could not
# write the 1_Test action log", run 46961702529) has its results but no coverage
# report, and merging it leaves the whole run's coverage unreadable. Such a
# bundle is kept in partial/ instead of merged, so its classes stay missing from
# the shard results and verify-shard fails the shard; this names them first,
# with any test that failed in it.
keep_relaunch_if_saved() {  # $1 = bundle, $2 = log, $3 = exit, rest = its -only-testing args
    local bundle="$1" log="$2" rc="$3" pass name why="" failed=""
    shift 3
    [ -d "$bundle" ] || return 0
    if [ "$rc" -eq 73 ]; then why="xcodebuild exit 73: it did not finish saving the bundle"
    elif ! xcrun xccov view --report --only-targets "$bundle" >/dev/null 2>&1; then why="its bundle has no coverage report"
    fi
    if [ -z "$why" ]; then RELAUNCH_BUNDLES+=("$bundle"); return 0; fi
    # Its own name in partial/, so it does not replace a crashed bundle of the same pass.
    pass="$(basename "$bundle" .xcresult)"
    name="$pass-unsaved"
    mv "$bundle" "$OUT/$name.xcresult"
    bundle="$OUT/$name.xcresult"
    local results="Its test results could not be read."
    if xcrun xcresulttool get test-results tests --path "$bundle" > "$OUT/$name-tests.json" 2>/dev/null; then
        results=""
        failed=$(python3 -c 'import json,sys
def walk(n):
    if n.get("nodeType") == "Test Case" and n.get("result") == "Failed":
        yield n.get("nodeIdentifier") or n.get("name")
    for c in n.get("children", []): yield from walk(c)
d = json.load(open(sys.argv[1]))
print(",".join(f for t in d.get("testNodes", []) for f in walk(t)))' "$OUT/$name-tests.json" 2>/dev/null)
    fi
    local classes="${*#-only-testing:}"
    echo "::error title=Relaunch results not saved::shard $SHARD, $pass: ${why}. Its results are kept in partial/$name.xcresult, not merged, so these classes count as not run: ${classes// /, }.${failed:+ Tests failed in it: $failed.}${results:+ $results}"
    keep_partial "$bundle" "$log"
}

# relaunch: a test runner that never connects or dies ("The test runner hung
# before establishing connection", "(ipc/mig) server died") takes the classes it
# was given with it, and xcodebuild does not hand them to another runner (run
# 36799592179: 162 of 516 classes; run 36797084975). Relaunch exactly the
# shard's classes that are absent from the bundle, once, with the pass settings
# they had. The only tests it re-runs are those of a pass set aside above,
# which recorded no failure, so it cannot turn a failure into a pass; whether
# the original non-zero exit is then explained is decided below from the
# merged bundle.
read_lost() {  # $1 = parallel|serial
    python3 "$SHARDS_PY" lost --plan "$PLAN" --shard "$SHARD" --tests-json "$OUT/tests.json" --kind "$1"
}
RUNNER_FAILURES=$(python3 "$SHARDS_PY" runner-failures --tests-json "$OUT/tests.json")
LOST_PARALLEL=()
while IFS= read -r a; do LOST_PARALLEL+=("$a"); done < <(read_lost parallel)
LOST_SERIAL=()
while IFS= read -r a; do LOST_SERIAL+=("$a"); done < <(read_lost serial)
LOST_COUNT=$(( ${#LOST_PARALLEL[@]} + ${#LOST_SERIAL[@]} ))
RUNNER_RECOVERED=0
RELAUNCH_SKIPPED=0
if [ "$LOST_COUNT" -gt 0 ] && ! phase_fits "$RELAUNCH_NEED_SECONDS" "the relaunch of the $LOST_COUNT class(es) the runner lost"; then
    RELAUNCH_SKIPPED=1
    if [ "$(missing_reason)" = time-limit ]; then
        echo "::error title=Shard hit its time limit::shard $SHARD: $LOST_COUNT class(es) did not run because the shard hit its ${SHARD_BUDGET_SECONDS}s time limit, and running them again does not fit before the step deadline. The shard report records them as missing, so the gate sees the loss rather than a coverage drop."
    else
        echo "::error title=Runner failure not recovered::shard $SHARD: $LOST_COUNT class(es) never ran, and the relaunch does not fit before the step deadline. The shard report records them as missing, so the gate sees the loss rather than a coverage drop."
    fi
fi
if [ "$LOST_COUNT" -gt 0 ] && [ "$RELAUNCH_SKIPPED" -eq 0 ]; then
    REASON="${RUNNER_FAILURES:-no runner failure is recorded in the result bundle}"
    echo "::warning title=Runner failure: relaunching classes that never ran::shard $SHARD: $LOST_COUNT class(es) never ran, which is a runner failure, not a test failure. Recorded: ${REASON//$'\n'/ | }. Relaunching them once."
    echo "Relaunching:" ${LOST_PARALLEL[@]+"${LOST_PARALLEL[@]}"} ${LOST_SERIAL[@]+"${LOST_SERIAL[@]}"}
    RELAUNCH_EXIT=0
    RELAUNCH_INTERRUPTED=0
    RELAUNCH_BUNDLES=()
    if [ ${#LOST_PARALLEL[@]} -gt 0 ]; then
        run_pass "$OUT/relaunch-parallel.xcresult" retry "${MAIN_PASS_ARGS[@]}" "${LOST_PARALLEL[@]}"
        e=$PASS_EXIT
        if [ "$e" -ne 0 ]; then RELAUNCH_EXIT=$e; fi
        if [ "$PASS_INTERRUPTED" -eq 1 ]; then RELAUNCH_INTERRUPTED=1; fi
        keep_relaunch_if_saved "$OUT/relaunch-parallel.xcresult" "$PASS_LOG" "$e" "${LOST_PARALLEL[@]}"
    fi
    if [ ${#LOST_SERIAL[@]} -gt 0 ]; then
        run_pass "$OUT/relaunch-serial.xcresult" retry -parallel-testing-enabled NO "${LOST_SERIAL[@]}"
        e=$PASS_EXIT
        if [ "$e" -ne 0 ]; then RELAUNCH_EXIT=$e; fi
        if [ "$PASS_INTERRUPTED" -eq 1 ]; then RELAUNCH_INTERRUPTED=1; fi
        keep_relaunch_if_saved "$OUT/relaunch-serial.xcresult" "$PASS_LOG" "$e" "${LOST_SERIAL[@]}"
    fi
    echo "Relaunch exit code: $RELAUNCH_EXIT"
    if [ ${#RELAUNCH_BUNDLES[@]} -gt 0 ]; then
        merge_into_results "$OUT/TestResults.xcresult" "${RELAUNCH_BUNDLES[@]}"
        xcrun xcresulttool get test-results tests --path "$OUT/TestResults.xcresult" > "$OUT/tests.json"
    fi
    STILL_LOST=$( { read_lost parallel; read_lost serial; } | wc -l | tr -d ' ')
    if [ "$RELAUNCH_EXIT" -eq 0 ] && [ "$STILL_LOST" -eq 0 ]; then
        RUNNER_RECOVERED=1
        RECOVERED_BY="$RECOVERED_BY relaunch"
        echo "::warning title=Runner failure recovered::shard $SHARD: the $LOST_COUNT class(es) the runner lost ran on relaunch and passed."
    else
        CUT_SHORT=""
        if [ "$RELAUNCH_INTERRUPTED" -eq 1 ]; then
            LIMIT="${SHARD_BUDGET_SECONDS}s shard budget"; [ -e "$HARD_STOP_MARK" ] && LIMIT="hard stop before the ${SHARD_STEP_SECONDS}s step deadline"
            CUT_SHORT=" The $LIMIT interrupted the relaunch, so the classes it had not reached are not test failures; re-run the shard."
        fi
        echo "::error title=Runner failure not recovered::shard $SHARD: after one relaunch, $STILL_LOST class(es) still did not run (relaunch exit $RELAUNCH_EXIT).$CUT_SHORT"
    fi
fi

# second_chance: `-retry-tests-on-failure` never retries a test XCTest killed at
# its execution-time allowance (0 of 28 in the 2026-09 census), so one runner
# stall fails the shard. When EVERY failure in the shard is such a kill, re-run
# just those tests, once, serially, in a fresh test process. An assertion
# failure anywhere in the shard means no second chance for anything. The
# re-run is in the log as ordinary test lines (ci-test-history.py --scan shows
# "#1 killed, #2 passed") and merged into the result bundle, where the test
# reads "passed after 1 retry" — it is never hidden.
if [ "$TEST_EXIT" -ne 0 ]; then
    KILL_ARGS=()
    KILL_STATUS=0
    KILL_OUT=$(python3 "$SHARDS_PY" kills --tests-json "$OUT/tests.json") || KILL_STATUS=$?
    while IFS= read -r a; do if [ -n "$a" ]; then KILL_ARGS+=("$a"); fi; done <<< "$KILL_OUT"
    case "$KILL_STATUS" in
        0)
            IDS=()
            for a in "${KILL_ARGS[@]}"; do IDS+=("${a#-only-testing:}"); done
            if ! phase_fits "$SECOND_CHANCE_NEED_SECONDS" "the second chance for ${#IDS[@]} allowance kill(s)"; then
                echo "::error title=Second chance skipped::shard $SHARD: ${#IDS[@]} test(s) were killed at the execution-time allowance and the second chance does not fit before the step deadline. The shard fails on the kills: ${IDS[*]}"
            else
                echo "::warning title=Second chance for allowance kills::shard $SHARD: ${#IDS[@]} test(s) were killed at the execution-time allowance, which -retry-tests-on-failure does not retry. Re-running only those, once, in a fresh test process: ${IDS[*]}"
                run_pass "$OUT/rerun.xcresult" once -parallel-testing-enabled NO "${KILL_ARGS[@]}"
                RERUN_EXIT=$PASS_EXIT
                RERUN_LOG="$PASS_LOG"
                RERUN_INTERRUPTED=$PASS_INTERRUPTED
                echo "Second-chance pass exit code: $RERUN_EXIT"
                # The verdict is what the re-run tests did, read from the bundle and
                # the log, not xcodebuild's exit code: after every test passed and
                # "** TEST EXECUTE SUCCEEDED **", xcodebuild can still exit 73 because it
                # could not finish saving the bundle ("Could not write the 1_Test
                # action log because the log hasn't finished recording", run
                # 38292451781), while the bundle still holds the results. A bundle
                # that cannot be read stops the script, which fails the shard.
                if [ -d "$OUT/rerun.xcresult" ]; then
                    xcrun xcresulttool get test-results tests --path "$OUT/rerun.xcresult" > "$OUT/rerun-tests.json"
                    if python3 "$SHARDS_PY" check-rerun --tests-json "$OUT/rerun-tests.json" "${IDS[@]}" \
                            && ! grep -qE "$XCB_TEST_FAILED" "$RERUN_LOG"; then
                        TEST_EXIT=0
                        RECOVERED_BY="$RECOVERED_BY second-chance"
                        if [ "$RERUN_EXIT" -ne 0 ]; then
                            echo "::warning title=Second chance exited $RERUN_EXIT after its tests passed::shard $SHARD: xcodebuild exited $RERUN_EXIT, but the bundle records every re-run test as passed and the log has no failed test. Judged by the test results."
                        fi
                        echo "::warning title=Allowance kills passed on the second chance::shard $SHARD: ${IDS[*]} — each was killed once at the allowance and passed when re-run alone. Read the spindump summary below before treating this as the test's defect or as noise."
                    elif [ "$RERUN_INTERRUPTED" -eq 1 ] && [ -z "$(failures_before_interrupt "$RERUN_LOG")" ]; then
                        # The budget stopped the re-run before any test in it failed
                        # (run 38504268058: it fired one second before testing
                        # started). A test Xcode logs as failed after the marker is
                        # the one it cut off, so none of these has a verdict.
                        if [ -e "$HARD_STOP_MARK" ]; then
                            echo "::error title=Second chance cut off at the hard stop::shard $SHARD: the hard stop before the ${SHARD_STEP_SECONDS}s step deadline interrupted the second-chance pass, so it reached no verdict. In flight or not re-run: ${IDS[*]}. None of them failed again; the shard fails because it ran out of time. Re-run the shard."
                        else
                            echo "::error title=Second chance cut off by the shard budget::shard $SHARD: the ${SHARD_BUDGET_SECONDS}s shard budget interrupted the second-chance pass, so it reached no verdict. In flight or not re-run: ${IDS[*]}. None of them failed again; the shard fails because it ran out of time. Re-run the shard."
                        fi
                    else
                        echo "::error title=Allowance kill repeated::shard $SHARD: the second chance did not pass for ${IDS[*]}"
                    fi
                    # A bundle that failed to save has its results but no coverage
                    # report (run 38292451781), and merging it would leave the
                    # shard's coverage unreadable. It is kept in partial/ instead;
                    # TestResults keeps the killed run, and the verdict above stands.
                    # A bundle that saved normally carries coverage (run 37978496787).
                    if xcrun xccov view --report --only-targets "$OUT/rerun.xcresult" >/dev/null 2>&1; then
                        merge_into_results "$OUT/TestResults.xcresult" "$OUT/rerun.xcresult"
                        xcrun xcresulttool get test-results tests --path "$OUT/TestResults.xcresult" > "$OUT/tests.json"
                    else
                        echo "::warning title=Second-chance bundle has no coverage report::shard $SHARD: it is kept in partial/ rather than merged, so the shard results show the killed run of ${IDS[*]}; the second chance's own results are in partial/rerun.xcresult and the log above."
                        keep_partial "$OUT/rerun.xcresult" "$RERUN_LOG"
                    fi
                else
                    echo "::error::the second-chance pass wrote no result bundle"
                fi
            fi
            ;;
        3) echo "Not every failure in shard $SHARD was an allowance kill; no second chance." ;;
        4)
            if [ "$RUNNER_RECOVERED" -eq 1 ]; then
                TEST_EXIT=0
                echo "Shard $SHARD: the only failure was the runner failure, and every class it lost passed on relaunch."
            elif [ -n "$RUNNER_FAILURES" ] && [ "$LOST_COUNT" -eq 0 ]; then
                echo "::error title=Runner failure::shard $SHARD: ${RUNNER_FAILURES//$'\n'/ | }. It lost no class (every assigned class ran), so nothing was relaunched, but which tests the failure cost cannot be read from the bundle; re-run the shard."
            else
                echo "xcodebuild failed but the bundle names no failed test (a crash or an infrastructure failure); no second chance."
            fi
            ;;
        *) echo "xcodebuild failed but the failed tests could not be read from the bundle; no second chance." ;;
    esac
fi

VERIFY_EXIT=0
python3 "$SHARDS_PY" verify-shard --plan "$PLAN" --shard "$SHARD" --missing-reason "$(missing_reason)" \
    --tests-json "$OUT/tests.json" --out "$OUT/shard-report.json" || VERIFY_EXIT=$?

if [ "$TEST_EXIT" -ne 0 ] || [ "$VERIFY_EXIT" -ne 0 ] || [ "$INTERRUPTED_FAILED" -ne 0 ]; then
    echo "🔴 Shard $SHARD failed (parallel=$PARALLEL_EXIT serial=$SERIAL_EXIT verify=$VERIFY_EXIT interrupted-failure=$INTERRUPTED_FAILED)"
    exit 1
fi
SHARD_PASSED=1
echo "✅ Shard $SHARD passed"
