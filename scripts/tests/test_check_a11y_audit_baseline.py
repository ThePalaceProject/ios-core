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
    assert "not seen" not in r.stdout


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


def test_baseline_finding_seen_in_no_pass_is_reported_not_gated(tmp_path):
    # A missing baseline finding does not make accessibility worse, so it must not turn the run red.
    r = run(tmp_path, [record(passes=[[], [], []])], baseline())
    assert r.returncode == 0, r.stdout
    assert "not seen (not gated): settings (default text): contrast" in r.stdout


def test_new_finding_fails_when_a_baseline_finding_is_also_missing(tmp_path):
    r = run(tmp_path, [record(passes=[[CLIPPED]] * 3)], baseline())
    assert r.returncode == 1
    assert "new finding: settings (default text): textClipped on button 'Libraries'" in r.stdout
    assert "not seen (not gated): settings (default text): contrast" in r.stdout
    assert "check-a11y-audit-baseline: 1 problem(s)" in r.stdout


def test_report_lists_baseline_findings_not_seen(tmp_path):
    r = run(tmp_path, [record(passes=[[], [], []])], baseline(), "--report")
    assert r.returncode == 0
    assert "Baseline findings not seen in this run: 1" in r.stdout
    assert "- settings (default text): contrast on staticText 'settings.libraryName'" in r.stdout


def test_baseline_finding_seen_in_one_pass_is_not_fixed(tmp_path):
    r = run(tmp_path, [record(passes=[[], [CONTRAST], []])], baseline())
    assert r.returncode == 0, r.stdout
    assert "not seen" not in r.stdout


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
    r = run(tmp_path, [record(passes=[[CONTRAST, CLIPPED]] * 3, iosVersion="26.3")], baseline(findings=[]),
            "--update", "--allow-new")
    assert r.returncode == 0, r.stdout
    out = json.loads((tmp_path / "baseline.json").read_text())
    assert {f["element"] for f in out["findings"]} == {"settings.libraryName", "Libraries"}
    assert out["runtime"]["iosVersion"] == "26.3"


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


def _checked_in_baseline_for(screen: str, size: str) -> dict:
    data = json.loads(_BASELINE.read_text())
    data["expected"] = [{"screen": screen, "textSize": size}]
    data["findings"] = [f for f in data["findings"] if (f["screen"], f["textSize"]) == (screen, size)]
    return data


def _book_detail_contrast(label: str) -> dict:
    return {"type": "contrast", "description": "Contrast failed", "identifier": "", "label": label,
            "elementType": "staticText"}


def test_information_rows_behind_the_tab_bar_are_volatile_on_book_detail(tmp_path):
    # Every INFORMATION row the default book detail audit reads behind the tab bar, FORMAT included.
    back = {"type": "dynamicType", "description": "Dynamic Type font sizes are partially unsupported",
            "identifier": "", "label": "Back", "elementType": "staticText"}
    rows = [_book_detail_contrast(label) for label in
            ("FORMAT", "ePub", "LANGUAGE", "English", "PUBLISHED", "January 1, 2026")]
    rec = record(screen="book_detail", passes=[[back, *rows]] * 3, iosVersion="26.5", device="iPhone18,1")

    r = run(tmp_path, [rec], _checked_in_baseline_for("book_detail", "default"))

    assert r.returncode == 0, r.stdout
    assert "new finding:" not in r.stdout
    assert "contrast on staticText 'FORMAT'" in r.stdout


def test_contrast_on_a_book_detail_label_outside_the_information_rows_is_new(tmp_path):
    rec = record(screen="book_detail", passes=[[_book_detail_contrast("Borrow")]] * 3,
                 iosVersion="26.5", device="iPhone18,1")

    r = run(tmp_path, [rec], _checked_in_baseline_for("book_detail", "default"))

    assert r.returncode == 1, r.stdout
    assert "new finding: book_detail (default text): contrast on staticText 'Borrow'" in r.stdout


BOTH_SETTINGS = [{"screen": "settings", "textSize": "default"}, {"screen": "settings", "textSize": "largest"}]


def test_largest_text_size_that_applied_passes(tmp_path):
    records = [record(probeHeight=44.0), record(size="largest", probeHeight=80.0, passes=[[]] * 3)]
    r = run(tmp_path, records, baseline(expected=BOTH_SETTINGS))
    assert r.returncode == 0, r.stdout


def test_missing_probe_height_fails(tmp_path):
    records = [record(probeHeight=44.0), record(size="largest", passes=[[]] * 3)]
    r = run(tmp_path, records, baseline(expected=BOTH_SETTINGS))
    assert r.returncode == 1
    assert "no probe height" in r.stdout


def test_record_below_its_minimum_element_count_fails(tmp_path):
    expected = [{"screen": "settings", "textSize": "default", "minElements": 41}]
    r = run(tmp_path, [record()], baseline(expected=expected))
    assert r.returncode == 1
    assert "40 elements, below the 41 expected" in r.stdout


def test_record_without_an_ios_version_is_incomplete(tmp_path):
    rec = record()
    del rec["iosVersion"]
    r = run(tmp_path, [rec], baseline())
    assert r.returncode == 1
    assert "the record is incomplete" in r.stdout


def test_records_for_screens_not_expected_are_ignored(tmp_path):
    r = run(tmp_path, [record(), record(screen="foo", passes=[[CLIPPED]] * 3, iosVersion="27.0")], baseline())
    assert r.returncode == 0, r.stdout


def test_one_pass_record_with_a_new_finding_fails(tmp_path):
    r = run(tmp_path, [record(passes=[[CONTRAST, CLIPPED]])], baseline())
    assert r.returncode == 1
    assert "new finding" in r.stdout


def test_volatile_baseline_finding_seen_in_no_pass_is_not_fixed(tmp_path):
    base = baseline(volatile=[{"type": "contrast", "reason": "depends on the cover image"}])
    r = run(tmp_path, [record(passes=[[]] * 3)], base)
    assert r.returncode == 0, r.stdout
    assert "not seen" not in r.stdout


def test_patch_version_difference_still_gives_a_verdict(tmp_path):
    r = run(tmp_path, [record(iosVersion="26.2.1")], baseline())
    assert r.returncode == 0, r.stdout


def test_mixed_ios_versions_give_no_verdict(tmp_path):
    expected = [{"screen": "settings", "textSize": "default"}, {"screen": "catalog", "textSize": "default"}]
    records = [record(), record(screen="catalog", iosVersion="27.0", passes=[[]] * 3)]
    r = run(tmp_path, records, baseline(expected=expected))
    assert r.returncode == 3
    assert "more than one iOS version" in r.stdout


def test_rule_without_a_reason_or_without_key_fields_fails(tmp_path):
    for rule in ({"type": "contrast"}, {"reason": "drops everything"}):
        r = run(tmp_path, [record()], baseline(ignore=[rule]))
        assert r.returncode == 1, rule
        assert "needs a reason and at least one key field" in r.stdout


def test_rule_values_match_the_whole_field(tmp_path):
    base = baseline(ignore=[{"element": "Lib", "reason": "partial value must not match"}])
    r = run(tmp_path, [record(passes=[[CONTRAST, CLIPPED]] * 3)], base)
    assert r.returncode == 1
    assert "new finding" in r.stdout


def test_bare_uuid_suffix_is_normalized(tmp_path):
    row = {**CONTRAST, "identifier": "libraries.row.7f1d8a52-3b0e-4c86-9a5e-1f2a3b4c5d6e"}
    base = baseline(findings=[{"screen": "settings", "textSize": "default", "type": "contrast",
                               "elementType": "staticText", "element": "libraries.row.*"}])
    r = run(tmp_path, [record(passes=[[row]] * 3)], base)
    assert r.returncode == 0, r.stdout


def test_date_label_is_normalized(tmp_path):
    dated = {**CONTRAST, "identifier": "", "label": "December 31, 2025"}
    base = baseline(findings=[{"screen": "settings", "textSize": "default", "type": "contrast",
                               "elementType": "staticText", "element": "<date>"}])
    r = run(tmp_path, [record(passes=[[{**dated, "label": "January 1, 2026"}]] * 3)], base)
    assert r.returncode == 0, r.stdout


def test_malformed_record_is_an_input_error(tmp_path):
    d = tmp_path / "records"
    d.mkdir()
    (d / "settings.default.json").write_text("{not json")
    b = tmp_path / "baseline.json"
    b.write_text(json.dumps(baseline()))
    r = subprocess.run([sys.executable, str(_SCRIPT), "--findings", str(d), "--baseline", str(b)],
                       capture_output=True, text=True)
    assert r.returncode == 2


def test_missing_baseline_is_an_input_error(tmp_path):
    (tmp_path / "records").mkdir()
    r = subprocess.run([sys.executable, str(_SCRIPT), "--findings", str(tmp_path / "records"),
                        "--baseline", str(tmp_path / "nope.json")], capture_output=True, text=True)
    assert r.returncode == 2


def test_update_refuses_when_an_expected_screen_has_no_record(tmp_path):
    expected = [{"screen": "settings", "textSize": "default"}, {"screen": "catalog", "textSize": "default"}]
    r = run(tmp_path, [record(passes=[[], [], []])], baseline(expected=expected), "--update")
    assert r.returncode == 1
    assert "refusing to update" in r.stdout
    assert json.loads((tmp_path / "baseline.json").read_text())["findings"], "the baseline was rewritten"


def test_update_refuses_records_from_another_runtime(tmp_path):
    r = run(tmp_path, [record(iosVersion="27.0", passes=[[], [], []])], baseline(), "--update")
    assert r.returncode == 1
    assert "pass --allow-new to record a baseline on a new runtime" in r.stdout


def test_update_keeps_a_known_finding_seen_in_one_pass(tmp_path):
    r = run(tmp_path, [record(passes=[[CONTRAST], [], []])], baseline(), "--update")
    assert r.returncode == 0, r.stdout
    assert len(json.loads((tmp_path / "baseline.json").read_text())["findings"]) == 1


def test_update_leaves_volatile_findings_out(tmp_path):
    base = baseline(findings=[], volatile=[{"type": "textClipped", "reason": "layout timing"}])
    r = run(tmp_path, [record(passes=[[CONTRAST, CLIPPED]] * 3)], base, "--update", "--allow-new")
    assert r.returncode == 0, r.stdout
    out = json.loads((tmp_path / "baseline.json").read_text())
    assert [f["type"] for f in out["findings"]] == ["contrast"]


def test_report_has_a_total_row(tmp_path):
    r = run(tmp_path, [record(passes=[[CONTRAST, CLIPPED]] * 3)], baseline(), "--report")
    assert "| **All** | contrast 1, textClipped 1 |" in r.stdout


def test_update_refuses_mixed_runtimes_even_with_allow_new(tmp_path):
    expected = [{"screen": "settings", "textSize": "default"}, {"screen": "catalog", "textSize": "default"}]
    records = [record(), record(screen="catalog", iosVersion="27.0", passes=[[]] * 3)]
    r = run(tmp_path, records, baseline(expected=expected), "--update", "--allow-new")
    assert r.returncode == 1
    assert "more than one iOS version" in r.stdout


def test_update_ignores_records_for_screens_not_expected(tmp_path):
    records = [record(), record(screen="foo", passes=[[CLIPPED]] * 3)]
    r = run(tmp_path, records, baseline(), "--update", "--allow-new")
    assert r.returncode == 0, r.stdout
    assert all(f["screen"] != "foo" for f in json.loads((tmp_path / "baseline.json").read_text())["findings"])


def test_element_count_equal_to_the_minimum_passes(tmp_path):
    expected = [{"screen": "settings", "textSize": "default", "minElements": 40}]
    r = run(tmp_path, [record()], baseline(expected=expected))
    assert r.returncode == 0, r.stdout


def test_update_records_a_new_finding_from_a_one_pass_record(tmp_path):
    r = run(tmp_path, [record(passes=[[CONTRAST, CLIPPED]])], baseline(), "--update", "--allow-new")
    assert r.returncode == 0, r.stdout
    out = json.loads((tmp_path / "baseline.json").read_text())
    assert "Libraries" in {f["element"] for f in out["findings"]}


UNRESOLVED_CONTRAST = {"type": "contrast", "description": "Contrast nearly passed", "identifier": "",
                       "label": "", "elementType": ""}


def test_finding_whose_element_is_gone_counts_for_a_known_finding_of_its_type(tmp_path):
    r = run(tmp_path, [record(passes=[[UNRESOLVED_CONTRAST]] * 3)], baseline())
    assert r.returncode == 0, r.stdout
    assert "not seen" not in r.stdout


def test_finding_whose_element_is_gone_is_new_when_no_finding_of_its_type_is_known(tmp_path):
    r = run(tmp_path, [record(passes=[[CONTRAST, {**UNRESOLVED_CONTRAST, "type": "hitRegion"}]] * 3)], baseline())
    assert r.returncode == 1
    assert "new finding: settings (default text): hitRegion on <none> '<none>'" in r.stdout


def test_one_unresolved_finding_cannot_hide_a_fix_among_several(tmp_path):
    def contrast(name):
        return {**CONTRAST, "identifier": name}
    known = [{"screen": "settings", "textSize": "default", "type": "contrast", "elementType": "staticText",
              "element": n} for n in ("a", "b", "c")]
    passes = [[contrast("a"), contrast("b"), UNRESOLVED_CONTRAST]] * 3
    r = run(tmp_path, [record(passes=passes)], baseline(findings=known))
    assert r.returncode == 0, r.stdout
    assert "not seen" not in r.stdout
    passes = [[contrast("a"), UNRESOLVED_CONTRAST]] * 3
    r = run(tmp_path, [record(passes=passes)], baseline(findings=known))
    assert r.returncode == 0, r.stdout
    assert "not seen (not gated)" in r.stdout


def test_report_counts_repeated_audit_passes(tmp_path):
    r = run(tmp_path, [record(auditTimeouts=2)], baseline(), "--report")
    assert "Audit passes repeated after a timeout: 2" in r.stdout


@pytest.mark.parametrize("issue", [
    {**UNRESOLVED_CONTRAST, "label": "X"},
    {**UNRESOLVED_CONTRAST, "elementType": "button"},
])
def test_finding_with_only_part_of_its_element_is_not_element_less(tmp_path, issue):
    r = run(tmp_path, [record(passes=[[CONTRAST, issue]] * 3)], baseline())
    assert r.returncode == 1
    assert "new finding" in r.stdout


def test_element_less_finding_stands_only_for_its_own_screen(tmp_path):
    expected = [{"screen": "settings", "textSize": "default"}, {"screen": "catalog", "textSize": "default"}]
    known = [{"screen": "catalog", "textSize": "default", "type": "contrast", "elementType": "staticText",
              "element": "settings.libraryName"}]
    records = [record(passes=[[UNRESOLVED_CONTRAST]] * 3), record(screen="catalog")]
    r = run(tmp_path, records, baseline(expected=expected, findings=known))
    assert r.returncode == 1
    assert "new finding: settings (default text): contrast on <none> '<none>'" in r.stdout


def test_update_keeps_a_known_finding_an_element_less_one_stands_for(tmp_path):
    r = run(tmp_path, [record(passes=[[UNRESOLVED_CONTRAST]] * 3)], baseline(), "--update")
    assert r.returncode == 0, r.stdout
    out = json.loads((tmp_path / "baseline.json").read_text())
    assert [f["element"] for f in out["findings"]] == ["settings.libraryName"]


def test_two_element_less_findings_stand_for_two_known_ones(tmp_path):
    known = [{"screen": "settings", "textSize": "default", "type": "contrast", "elementType": "staticText",
              "element": n} for n in ("a", "b")]
    r = run(tmp_path, [record(passes=[[UNRESOLVED_CONTRAST, UNRESOLVED_CONTRAST]] * 3)], baseline(findings=known))
    assert r.returncode == 0, r.stdout
    assert "not seen" not in r.stdout


def test_records_from_another_device_give_no_verdict(tmp_path):
    r = run(tmp_path, [record(device="iPhone18,2")], baseline())
    assert r.returncode == 3
    assert "the baseline is from iPhone17,1" in r.stdout


def test_records_from_two_devices_give_no_verdict(tmp_path):
    expected = [{"screen": "settings", "textSize": "default"}, {"screen": "catalog", "textSize": "default"}]
    records = [record(), record(screen="catalog", device="iPhone18,2", passes=[[]] * 3)]
    r = run(tmp_path, records, baseline(expected=expected))
    assert r.returncode == 3


def test_device_of_a_screen_not_expected_is_ignored(tmp_path):
    r = run(tmp_path, [record(), record(screen="foo", device="iPhone18,2")], baseline())
    assert r.returncode == 0, r.stdout


def test_records_without_a_device_still_get_a_verdict(tmp_path):
    rec = record(passes=[[CONTRAST, CLIPPED]] * 3)
    del rec["device"]
    r = run(tmp_path, [rec], baseline())
    assert r.returncode == 1
    assert "new finding" in r.stdout


def test_missing_record_on_another_runtime_reports_only_that_the_audit_did_not_run(tmp_path):
    # Findings from another runtime are not compared, so a missing screen is the only problem reported.
    expected = [{"screen": "settings", "textSize": "default"}, {"screen": "catalog", "textSize": "default"}]
    r = run(tmp_path, [record(iosVersion="27.0", passes=[[CONTRAST, CLIPPED]] * 3)], baseline(expected=expected))
    assert r.returncode == 1
    assert "catalog at the default text size: no audit record" in r.stdout
    assert "the audit did not run as expected" in r.stdout
    assert "new finding" not in r.stdout


def _checked_in_volatile_rules() -> list[dict]:
    return json.loads(_BASELINE.read_text()).get("volatile", [])


@pytest.mark.parametrize("label", ["ePub", "LANGUAGE", "English", "PUBLISHED", "<date>", ""])
def test_book_detail_information_rows_behind_the_tab_bar_are_volatile_in_the_checked_in_baseline(tmp_path, label):
    # These rows sit behind the tab bar at the first screenful, so the audit reads them against the bar.
    row = {"type": "contrast", "description": "Contrast failed", "identifier": "",
           "label": label, "elementType": "staticText"}
    base = baseline(findings=[], expected=[{"screen": "book_detail", "textSize": "default"}],
                    volatile=_checked_in_volatile_rules())
    r = run(tmp_path, [record(screen="book_detail", passes=[[row]] * 3)], base)
    assert r.returncode == 0, r.stdout
    assert "volatile (not gated): book_detail (default text): contrast on staticText" in r.stdout


def test_book_detail_description_heading_at_largest_text_is_volatile_in_the_checked_in_baseline(tmp_path):
    # At the largest text size the heading sits behind the tab bar at the first screenful.
    heading = {"type": "contrast", "description": "Contrast failed", "identifier": "",
               "label": "DESCRIPTION", "elementType": "staticText"}
    base = baseline(findings=[], expected=[{"screen": "book_detail", "textSize": "largest"}],
                    volatile=_checked_in_volatile_rules())
    r = run(tmp_path, [record(screen="book_detail", textSize="largest", passes=[[heading]] * 3)], base)
    assert r.returncode == 0, r.stdout
    assert "volatile (not gated): book_detail (largest text): contrast on staticText" in r.stdout


def test_my_books_due_date_line_at_largest_text_is_volatile_in_the_checked_in_baseline(tmp_path):
    # At the largest text size the due-date line sits behind the tab bar at the first screenful.
    due = {"type": "contrast", "description": "Contrast failed", "identifier": "",
           "label": "Due January 1, 2099", "elementType": "staticText"}
    base = baseline(findings=[], expected=[{"screen": "my_books", "textSize": "largest"}],
                    volatile=_checked_in_volatile_rules())
    r = run(tmp_path, [record(screen="my_books", textSize="largest", passes=[[due]] * 3)], base)
    assert r.returncode == 0, r.stdout
    assert "volatile (not gated): my_books (largest text): contrast on staticText" in r.stdout


def test_settings_unreadable_row_behind_the_tab_bar_is_volatile_in_the_checked_in_baseline(tmp_path):
    # The bottom Settings rows sit behind the tab bar; one of them is sometimes read back with no element.
    row = {"type": "contrast", "description": "Contrast failed", "identifier": "", "label": "", "elementType": ""}
    base = baseline(findings=[], expected=[{"screen": "settings", "textSize": "default"}],
                    volatile=_checked_in_volatile_rules())
    r = run(tmp_path, [record(screen="settings", passes=[[row]] * 3)], base)
    assert r.returncode == 0, r.stdout
    assert "volatile (not gated): settings (default text): contrast on" in r.stdout


@pytest.mark.parametrize("identifier,label,element_type", [
    ("bookDetail.author", "June Calloway", "staticText"),
    ("bookDetail.getButton", "Borrow", "button"),
])
def test_book_detail_header_contrast_is_gated_in_the_checked_in_baseline(tmp_path, identifier, label, element_type):
    # The header text and Borrow button are on screen above the tab bar; a contrast finding there is new.
    finding = {"type": "contrast", "description": "Contrast failed", "identifier": identifier,
               "label": label, "elementType": element_type}
    base = baseline(findings=[], expected=[{"screen": "book_detail", "textSize": "default"}],
                    volatile=_checked_in_volatile_rules())
    r = run(tmp_path, [record(screen="book_detail", passes=[[finding]] * 3)], base)
    assert r.returncode == 1, r.stdout
    assert "new finding: book_detail (default text): contrast on " + element_type in r.stdout


def test_baseline_finding_on_a_screen_not_expected_is_not_listed_as_not_seen(tmp_path):
    catalog_finding = {"screen": "catalog", "textSize": "default", "type": "contrast", "elementType": "staticText",
                       "element": "catalog.title", "description": ""}
    base = baseline(findings=baseline()["findings"] + [catalog_finding])
    records = [record(), record(screen="catalog", passes=[[]] * 3)]
    r = run(tmp_path, records, base)
    assert r.returncode == 0, r.stdout
    assert "not seen" not in r.stdout
    r = run(tmp_path, records, base, "--report")
    assert "Baseline findings not seen in this run: 0" in r.stdout


def test_report_counts_a_known_finding_an_element_less_one_stands_for_as_seen(tmp_path):
    r = run(tmp_path, [record(passes=[[UNRESOLVED_CONTRAST]] * 3)], baseline(), "--report")
    assert "Baseline findings not seen in this run: 0" in r.stdout
