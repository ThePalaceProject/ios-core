"""ui-journeys.yml must run the accessibility audit and gate on its baseline.

The audit tests only record findings; scripts/check-a11y-audit-baseline.py is
the gate. These tests pin the wiring between them: the journeys step passes the
output directory to the test runner and does not skip the audit, the gate step
reads that directory even when the journeys failed, an iOS or device mismatch is
a warning rather than a pass or a failure, and the records are uploaded. The
gate step's own `run:` body is executed against prepared records.
Also pins the AccessLint download in ledger.yml to its SHA-256.
"""

from __future__ import annotations

import json
import os
import re
import shlex
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

yaml = pytest.importorskip("yaml")

_REPO = Path(__file__).resolve().parents[2]
_WORKFLOW = _REPO / ".github/workflows/ui-journeys.yml"
_LEDGER = _REPO / ".github/workflows/ledger.yml"
_CHECKER = "scripts/check-a11y-audit-baseline.py"

sys.path.insert(0, str(_REPO / "scripts"))
from workflow_effective_runs import effective_runs  # noqa: E402


def _workflow() -> dict:
    return yaml.safe_load(_WORKFLOW.read_text())


def _steps() -> list[dict]:
    return _workflow()["jobs"]["journeys"]["steps"]


def _step(name: str) -> dict:
    hits = [s for s in _steps() if s.get("name") == name]
    assert len(hits) == 1, f"expected one step named {name!r}"
    return hits[0]


def test_gate_step_runs_the_checker_on_the_audit_directory_even_after_a_failed_run():
    gate = _step("Accessibility audit compared with the baseline")
    assert f'python3 {_CHECKER} --findings "$A11Y_AUDIT_DIR"' in gate["run"]
    assert "cancelled()" in str(gate.get("if", "")) and "always" not in str(gate.get("if", ""))
    assert gate["env"]["A11Y_AUDIT_DIR"] == "${{ runner.temp }}/a11y-audit"
    assert any(_CHECKER in line for line in effective_runs(_WORKFLOW.read_text()))


def test_journeys_step_hands_the_runner_the_same_directory_and_runs_the_audit():
    run = _step("Build and run the journeys")
    assert run["env"]["A11Y_AUDIT_DIR"] == _step("Accessibility audit compared with the baseline")["env"]["A11Y_AUDIT_DIR"]
    body = run["run"]
    assert 'export TEST_RUNNER_A11Y_AUDIT_OUTPUT="$A11Y_AUDIT_DIR"' in body
    assert body.index('rm -rf "$A11Y_AUDIT_DIR"') < body.index("xcodebuild test")
    assert "-skip-testing:PalaceUITests/AccessibilityAuditTests" not in body
    assert "-skip-testing:PalaceUITests/AccessibilityAuditLargestTextTests" not in body
    steps = _steps()
    assert steps.index(run) < steps.index(_step("Accessibility audit compared with the baseline"))


def test_records_are_uploaded_and_colour_changes_start_the_workflow():
    upload = _step("Upload journey results")
    assert "${{ runner.temp }}/a11y-audit" in upload["with"]["path"]
    paths = _workflow()[True]["pull_request"]["paths"]  # YAML 1.1 reads `on:` as True
    assert "PalaceConfig/**" in paths
    assert _CHECKER in paths


def _run_gate(tmp_path: Path, baseline: dict, records: list[dict]) -> subprocess.CompletedProcess:
    repo = tmp_path / "repo"
    (repo / "scripts").mkdir(parents=True)
    shutil.copy(_REPO / _CHECKER, repo / _CHECKER)
    (repo / "PalaceUITests/AccessibilityAudit").mkdir(parents=True)
    (repo / "PalaceUITests/AccessibilityAudit/baseline.json").write_text(json.dumps(baseline))
    audit = tmp_path / "a11y-audit"
    audit.mkdir()
    for r in records:
        (audit / f"{r['screen']}.{r['textSize']}.json").write_text(json.dumps(r))
    summary = tmp_path / "summary.md"
    env = {**os.environ, "A11Y_AUDIT_DIR": str(audit), "GITHUB_STEP_SUMMARY": str(summary)}
    return subprocess.run(["bash", "-c", _step("Accessibility audit compared with the baseline")["run"]],
                          cwd=repo, env=env, capture_output=True, text=True)


ISSUE = {"type": "hitRegion", "description": "Hit area is too small", "identifier": "myBooks.sortButton",
         "label": "Sort", "elementType": "button"}


def _record(passes, **extra):
    data = {"screen": "my_books", "textSize": "default", "anchor": "a", "elementCount": 50, "auditTypes": "all",
            "completed": True, "iosVersion": "26.5", "device": "iPhone18,1", "passes": passes}
    data.update(extra)
    return data


def _baseline(findings):
    return {"version": 1, "runtime": {"iosVersion": "26.5", "device": "iPhone18,1"},
            "expected": [{"screen": "my_books", "textSize": "default"}], "ignore": [], "volatile": [],
            "findings": findings}


KNOWN = [{"screen": "my_books", "textSize": "default", "type": "hitRegion", "elementType": "button",
          "element": "myBooks.sortButton", "description": "Hit area is too small"}]


def test_gate_passes_a_run_that_matches_the_baseline(tmp_path):
    r = _run_gate(tmp_path, _baseline(KNOWN), [_record([[ISSUE]] * 3)])
    assert r.returncode == 0, r.stdout + r.stderr


def test_gate_fails_a_new_finding(tmp_path):
    r = _run_gate(tmp_path, _baseline([]), [_record([[ISSUE]] * 3)])
    assert r.returncode == 1
    assert "new finding" in r.stdout


def test_gate_fails_when_the_audit_wrote_nothing(tmp_path):
    r = _run_gate(tmp_path, _baseline(KNOWN), [])
    assert r.returncode == 1
    assert "the audit did not run" in r.stdout


def test_gate_warns_without_a_verdict_on_another_device(tmp_path):
    r = _run_gate(tmp_path, _baseline(KNOWN), [_record([[]] * 3, device="iPhone18,2")])
    assert r.returncode == 0, r.stdout
    assert "::warning title=Accessibility audit::no verdict" in r.stdout


def test_accesslint_download_is_pinned_to_its_checksum():
    text = _LEDGER.read_text()
    assert "88dc0d8587df03036d7f3d3e90f7e689b4332ff97577b78d8a8d84499aeb9e7c  ./tools/bin/accesslint" in text
    assert "shasum -a 256 -c -" in text


def _code_lines(text: str) -> str:
    return "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))


def test_no_skip_testing_argument_names_an_audit_class():
    body = _code_lines(_step("Build and run the journeys")["run"]).replace("\\\n", " ")
    tokens = shlex.split(body, comments=True)
    skipped = [tokens[i + 1] if t == "-skip-testing" else t.split(":", 1)[1]
               for i, t in enumerate(tokens) if t == "-skip-testing" or t.startswith("-skip-testing:")]
    assert not [s for s in skipped if s.endswith(("AccessibilityAuditTests", "AccessibilityAuditLargestTextTests"))]


def test_export_is_on_a_live_line():
    body = _step("Build and run the journeys")["run"]
    assert re.search(r'^\s*export TEST_RUNNER_A11Y_AUDIT_OUTPUT="\$A11Y_AUDIT_DIR"', body, re.M)


def test_accesslint_checksum_and_cleanup_are_one_live_chain():
    code = _code_lines(_LEDGER.read_text()).replace("\\\n", " ")
    chain = next(line for line in code.splitlines() if "accesslint-macos-arm64" in line)
    assert "shasum -a 256 -c -" in chain.split("||")[0]
    assert "rm -f ./tools/bin/accesslint" in chain.split("||", 1)[1]


def test_gate_fails_without_a_warning_when_the_audit_directory_is_missing(tmp_path):
    repo = tmp_path / "repo"
    (repo / "scripts").mkdir(parents=True)
    shutil.copy(_REPO / _CHECKER, repo / _CHECKER)
    (repo / "PalaceUITests/AccessibilityAudit").mkdir(parents=True)
    (repo / "PalaceUITests/AccessibilityAudit/baseline.json").write_text(json.dumps(_baseline(KNOWN)))
    env = {**os.environ, "A11Y_AUDIT_DIR": str(tmp_path / "missing"), "GITHUB_STEP_SUMMARY": str(tmp_path / "s.md")}
    r = subprocess.run(["bash", "-c", _step("Accessibility audit compared with the baseline")["run"]],
                       cwd=repo, env=env, capture_output=True, text=True)
    assert r.returncode == 2
    assert "::warning" not in r.stdout


def test_gate_fails_a_partial_run_on_another_device(tmp_path):
    base = _baseline(KNOWN)
    base["expected"].append({"screen": "catalog", "textSize": "default"})
    r = _run_gate(tmp_path, base, [_record([[ISSUE]] * 3, device="iPhone18,2")])
    assert r.returncode == 1
    assert "the audit did not run" in r.stdout
    assert "::warning" not in r.stdout
