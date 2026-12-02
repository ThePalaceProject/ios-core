"""Tests for scripts/check-a11y-audit-baseline.py."""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

import pytest

_REPO = Path(__file__).resolve().parents[2]
_SCRIPT = _REPO / "scripts" / "check-a11y-audit-baseline.py"
_BASELINE = _REPO / "PalaceUITests" / "AccessibilityAudit" / "baseline.json"

CONTRAST = {"type": "contrast", "description": "Contrast nearly passed", "identifier": "settings.libraryName",
            "label": "Fixture Public Library", "elementType": "staticText"}
CLIPPED = {"type": "textClipped", "description": "Text clipped", "identifier": "",
           "label": "Libraries", "elementType": "button"}


def record(screen="settings", size="default", passes=None, **extra) -> dict:
    data = {"screen": screen, "textSize": size, "anchor": "a", "elementCount": 40, "auditTypes": "all",
            "completed": True, "iosVersion": "26.2", "device": "iPhone17,1",
            "passes": passes if passes is not None else [[CONTRAST]] * 3}
    data.update(extra)
    return data


def baseline(findings=None, expected=None, **extra) -> dict:
    data = {"version": 1, "runtime": {"iosVersion": "26.2", "device": "iPhone17,1"},
            "expected": expected if expected is not None else [{"screen": "settings", "textSize": "default"}],
            "ignore": [], "volatile": [],
            "findings": findings if findings is not None else [
                {"screen": "settings", "textSize": "default", "type": "contrast", "elementType": "staticText",
                 "element": "settings.libraryName", "description": "Contrast nearly passed"}]}
    data.update(extra)
    return data


def run(tmp_path: Path, records: list[dict], base: dict, *args: str) -> subprocess.CompletedProcess:
    d = tmp_path / "records"
    d.mkdir(exist_ok=True)
    for r in records:
        (d / f"{r['screen']}.{r['textSize']}.json").write_text(json.dumps(r))
    b = tmp_path / "baseline.json"
    b.write_text(json.dumps(base))
    return subprocess.run([sys.executable, str(_SCRIPT), "--findings", str(d), "--baseline", str(b), *args],
                          capture_output=True, text=True, timeout=30)


def test_run_matching_the_baseline_passes(tmp_path):
    r = run(tmp_path, [record()], baseline())
    assert r.returncode == 0, r.stdout


def test_reintroduced_finding_fails(tmp_path):
    r = run(tmp_path, [record(passes=[[CONTRAST, CLIPPED]] * 3)], baseline())
    assert r.returncode == 1
    assert "new finding: settings (default text): textClipped on button 'Libraries'" in r.stdout


def test_finding_seen_in_one_pass_of_three_is_not_new(tmp_path):
    r = run(tmp_path, [record(passes=[[CONTRAST, CLIPPED], [CONTRAST], [CONTRAST]])], baseline())
    assert r.returncode == 0, r.stdout


def test_finding_seen_in_two_passes_of_three_is_new(tmp_path):
    r = run(tmp_path, [record(passes=[[CONTRAST, CLIPPED], [CONTRAST, CLIPPED], [CONTRAST]])], baseline())
    assert r.returncode == 1
    assert "new finding" in r.stdout


def test_fixed_finding_must_leave_the_baseline(tmp_path):
    r = run(tmp_path, [record(passes=[[], [], []])], baseline())
    assert r.returncode == 1
    assert "fixed, remove it from the baseline: settings (default text): contrast" in r.stdout


def test_baseline_finding_seen_in_one_pass_is_not_fixed(tmp_path):
    r = run(tmp_path, [record(passes=[[], [CONTRAST], []])], baseline())
    assert r.returncode == 0, r.stdout


def test_missing_record_for_an_expected_screen_fails(tmp_path):
    expected = [{"screen": "settings", "textSize": "default"}, {"screen": "catalog", "textSize": "default"}]
    r = run(tmp_path, [record()], baseline(expected=expected))
    assert r.returncode == 1
    assert "catalog at the default text size: no audit record" in r.stdout


@pytest.mark.parametrize("extra", [{"completed": False}, {"elementCount": 0}, {"passes": []}])
def test_incomplete_record_fails(tmp_path, extra):
    r = run(tmp_path, [record(**extra)], baseline(findings=[]))
    assert r.returncode == 1
    assert "the audit did not run" in r.stdout


def test_baseline_with_no_expected_screens_fails(tmp_path):
    r = run(tmp_path, [record()], baseline(expected=[]))
    assert r.returncode == 1
    assert "lists no expected screens" in r.stdout


def test_ignored_finding_is_dropped(tmp_path):
    base = baseline(ignore=[{"elementType": "button", "element": "Libraries", "reason": "system control"}])
    r = run(tmp_path, [record(passes=[[CONTRAST, CLIPPED]] * 3)], base)
    assert r.returncode == 0, r.stdout


def test_volatile_finding_is_reported_not_gated(tmp_path):
    base = baseline(volatile=[{"type": "textClipped", "reason": "comes and goes with layout timing"}])
    r = run(tmp_path, [record(passes=[[CONTRAST, CLIPPED]] * 3)], base)
    assert r.returncode == 0, r.stdout
    assert "volatile (not gated)" in r.stdout


def test_dynamic_identifier_suffix_is_normalized(tmp_path):
    row = {**CONTRAST, "identifier": "libraries.row.urn:uuid:7f1d8a52-3b0e-4c86-9a5e-1f2a3b4c5d6e"}
    base = baseline(findings=[{"screen": "settings", "textSize": "default", "type": "contrast",
                               "elementType": "staticText", "element": "libraries.row.*"}])
    r = run(tmp_path, [record(passes=[[row]] * 3)], base)
    assert r.returncode == 0, r.stdout


def test_element_without_identifier_or_label_is_none(tmp_path):
    bare = {"type": "hitRegion", "description": "x", "identifier": "", "label": "", "elementType": ""}
    r = run(tmp_path, [record(passes=[[CONTRAST, bare]] * 3)], baseline())
    assert r.returncode == 1
    assert "hitRegion on <none> '<none>'" in r.stdout


def test_other_ios_version_gives_no_verdict(tmp_path):
    r = run(tmp_path, [record(iosVersion="27.0")], baseline())
    assert r.returncode == 3
    assert "no verdict" in r.stdout


def test_largest_text_size_that_did_not_apply_fails(tmp_path):
    expected = [{"screen": "settings", "textSize": "default"}, {"screen": "settings", "textSize": "largest"}]
    records = [record(probeHeight=44.0), record(size="largest", probeHeight=45.0, passes=[[]] * 3)]
    r = run(tmp_path, records, baseline(expected=expected))
    assert r.returncode == 1
    assert "largest text size did not take effect" in r.stdout


def test_update_refuses_to_add_without_allow_new(tmp_path):
    r = run(tmp_path, [record(passes=[[CONTRAST, CLIPPED]] * 3)], baseline(), "--update")
    assert r.returncode == 1
    assert "refusing to add" in r.stdout
    assert "Libraries" not in (tmp_path / "baseline.json").read_text()


def test_update_removes_fixed_findings(tmp_path):
    r = run(tmp_path, [record(passes=[[], [], []])], baseline(), "--update")
    assert r.returncode == 0, r.stdout
    assert json.loads((tmp_path / "baseline.json").read_text())["findings"] == []


def test_update_with_allow_new_records_the_run(tmp_path):
    r = run(tmp_path, [record(passes=[[CONTRAST, CLIPPED]] * 3)], baseline(findings=[]), "--update", "--allow-new")
    assert r.returncode == 0, r.stdout
    out = json.loads((tmp_path / "baseline.json").read_text())
    assert {f["element"] for f in out["findings"]} == {"settings.libraryName", "Libraries"}
    assert out["runtime"]["iosVersion"] == "26.2"


def test_report_groups_findings_by_screen_and_type(tmp_path):
    r = run(tmp_path, [record(passes=[[CONTRAST, CLIPPED]] * 3)], baseline(), "--report")
    assert r.returncode == 0
    assert "| settings (default text) | contrast 1, textClipped 1 |" in r.stdout


def test_missing_findings_directory_is_an_input_error(tmp_path):
    b = tmp_path / "baseline.json"
    b.write_text(json.dumps(baseline()))
    r = subprocess.run([sys.executable, str(_SCRIPT), "--findings", str(tmp_path / "nope"), "--baseline", str(b)],
                       capture_output=True, text=True)
    assert r.returncode == 2


def test_checked_in_baseline_is_well_formed():
    data = json.loads(_BASELINE.read_text())
    assert data["expected"], "the baseline names no screens"
    keys = [tuple(f[k] for k in ("screen", "textSize", "type", "elementType", "element")) for f in data["findings"]]
    assert len(keys) == len(set(keys)), "the baseline repeats a finding"
    screens = {(e["screen"], e["textSize"]) for e in data["expected"]}
    assert all((f["screen"], f["textSize"]) in screens for f in data["findings"])
    for rule in data.get("ignore", []) + data.get("volatile", []):
        assert rule.get("reason"), f"rule without a reason: {rule}"
