"""verify-pr.sh must not count EgressAuditGateCase as a selected test.

The gate appends itself to every PalaceTests bundle run, so an -only-testing
run whose selector matched nothing still executes one test, and the gate alone
sees none of a full run's requests.
"""

import os
import re
import subprocess

HERE = os.path.dirname(os.path.abspath(__file__))
VPR = os.path.join(HERE, "..", "verify-pr.sh")

GATE = "Test Case '-[PalaceTests.EgressAuditGateCase verifyNoUnlistedEgressViolations]'"

GATE_ONLY = f"""\
{GATE} started.
{GATE} passed (0.010 seconds).
Test Suite 'Selected tests' passed at 2026-11-19 09:00:00.010.
\t Executed 1 test, with 0 failures (0 unexpected) in 0.010 (0.011) seconds
"""

SMOKE_AND_GATE = f"""\
Test Case '-[PalaceTests.AudiobookCrossVendorSmokeTests testA]' passed (0.004 seconds).
Test Case '-[PalaceTests.AudiobookCrossVendorSmokeTests testB]' passed (0.004 seconds).
{GATE} passed (0.010 seconds).
Test Suite 'Selected tests' passed at 2026-11-19 09:00:00.010.
\t Executed 3 tests, with 0 failures (0 unexpected) in 0.018 (0.019) seconds
"""


def _functions() -> str:
    text = open(VPR, encoding="utf-8").read()
    const = re.search(r"^PER_RUN_CLASS=.*$", text, re.MULTILINE).group(0)
    bodies = []
    for name in ("executed_excluding_per_run", "isolation_split"):
        start = text.index(f"{name}() {{")
        bodies.append(text[start:text.index("\n}\n", start) + 3])
    return const + "\n" + "".join(bodies)


def _call(expr: str, *args: str) -> str:
    script = "set -uo pipefail\n" + _functions() + f'\n{expr} "$@"\n'
    proc = subprocess.run(["bash", "-c", script, "bash", *args], capture_output=True, text=True)
    assert proc.returncode == 0, proc.stderr
    return proc.stdout.strip()


def test_a_run_of_only_the_gate_case_executed_zero_tests():
    assert _call("executed_excluding_per_run", GATE_ONLY) == "0"


def test_selected_tests_are_counted_without_the_gate_case():
    assert _call("executed_excluding_per_run", SMOKE_AND_GATE) == "2"


def test_the_smoke_leg_uses_the_gate_aware_count():
    text = open(VPR, encoding="utf-8").read()
    assert 'SMOKE_PASS=$(executed_excluding_per_run "$SMOKE_OUTPUT")' in text


def test_a_gate_failure_is_never_called_an_isolation_flake():
    iso = ("Test Suite 'EgressAuditGateCase' passed at 2026-11-19.\n"
           "Test Suite 'FooTests' passed at 2026-11-19.\n")
    assert _call("isolation_split", iso, "EgressAuditGateCase FooTests") == \
        "flakes: FooTests|real: EgressAuditGateCase"
