"""Tests for scripts/ci-test-safety-set.txt and its reader in scripts/ci-test-impact.py.

The safety set runs in every selected run. A rule that matches nothing after a
rename drops its suites from every selected run, so each rule must match at
least one test class in the tree.
"""
from __future__ import annotations

import importlib.util
import sys
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("ci_test_impact", REPO / "scripts" / "ci-test-impact.py")
imp = importlib.util.module_from_spec(spec)
sys.modules["ci_test_impact"] = imp
spec.loader.exec_module(imp)

RULES = imp.read_safety_set()
INDEX = imp.build_test_index(REPO)


@pytest.mark.parametrize("rule", RULES, ids=lambda r: f"{r[0]} {r[1]}".strip())
def test_every_rule_matches_a_test_class_in_the_tree(rule):
    hits = imp.safety_classes([rule], INDEX, REPO)
    assert hits, f"safety-set rule {rule} matches no test class; fix or remove it"


def test_the_design_areas_are_all_present():
    """Sign-in, borrow, return, download, DRM fulfillment, audiobook playback,
    migrations, the contract tests, the accessibility audits and the
    source-reading tests."""
    values = {v for _, v in RULES}
    for needed in ("SignIn", "Borrow", "Return", "Download", "DRM", "Adobe", "LCP",
                   "Fulfill", "Audiobook", "Migration", "PalaceTests/Contract/",
                   "^AccessibilityTraversalAuditTests$", "^CriticalScreensVoiceOverAuditTests$"):
        assert needed in values, needed
    assert ("reads-sources", "") in RULES


def test_the_set_names_the_suites_the_design_requires():
    got = imp.safety_classes(RULES, INDEX, REPO)
    for cls in ("AccessibilityTraversalAuditTests", "CriticalScreensVoiceOverAuditTests",
                "LCPStreamingTestPinTests"):
        assert cls in got, cls
    contract = [c for f, cs in INDEX.classes_by_file.items() if f.startswith("PalaceTests/Contract/")
                for c in cs]
    assert contract and all(c in got for c in contract)


def test_reads_sources_finds_the_source_reading_tests():
    got = imp.safety_classes([("reads-sources", "")], INDEX, REPO)
    assert len(got) >= 80


@pytest.mark.parametrize("text,error", [
    ("class (unclosed\n", "bad pattern"),
    ("klass Foo\n", "unknown rule"),
    ("class\n", "unknown rule"),
    ("dir\n", "unknown rule"),
    ("reads-sources extra\n", "unknown rule"),
    ("# only comments\n\n", "no rules"),
])
def test_read_safety_set_RefusesAMalformedFile(tmp_path, text, error):
    p = tmp_path / "set.txt"
    p.write_text(text)
    with pytest.raises(imp.SafetySetError, match=error):
        imp.read_safety_set(p)


def test_safety_classes_NamesTheRuleForEachClass(tmp_path):
    index = imp.TestIndex({"PalaceTests/Contract/X.swift": ["XContractTests"],
                           "PalaceTests/A.swift": ["SignInTests", "OtherTests"]}, set(), {})
    got = imp.safety_classes([("class", "SignIn"), ("dir", "PalaceTests/Contract/")], index, tmp_path)
    assert got == {"SignInTests": "safety set: class SignIn",
                   "XContractTests": "safety set: dir PalaceTests/Contract/"}
