#!/usr/bin/env python3
"""
Tests for crashlytics-triage-export.py — the bridge that reshapes the sentinel's
normalized Crashlytics issues into the pre-GA crash-triage gate's schema.

The Firebase fetch is not exercised here (that path is the sentinel's, and hits
the network); these tests pin the pure transform + the end-to-end snapshot path
(raw API payload -> sentinel.load_snapshot -> export shape -> the gate can read it).
"""

from __future__ import annotations

import importlib.util
import json
import subprocess
import sys
from pathlib import Path

import pytest

SCRIPTS = Path(__file__).resolve().parents[1]
EXPORT = SCRIPTS / "crashlytics-triage-export.py"
GATE = SCRIPTS / "check-pre-ga-crash-triage.py"


def _load_export_module():
    spec = importlib.util.spec_from_file_location(
        "crashlytics_triage_export", EXPORT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


# --- pure transform -------------------------------------------------------

def test_to_triage_shape_maps_fields():
    mod = _load_export_module()
    normalized = [{
        "issue_id": "8afb1c66",
        "title": "BookRegistrySync.saveSync",
        "first_seen_version": "3.2.0",
        "events_count": 8,
        "impacted_users": 6,
    }]
    out = mod.to_triage_shape(normalized)
    assert out == [{
        "id": "8afb1c66",
        "title": "BookRegistrySync.saveSync",
        "errorType": "FATAL",
        "firstSeenVersion": "3.2.0",
        "eventsCount": 8,
        "impactedUsersCount": 6,
    }]


def test_to_triage_shape_drops_idless_rows():
    mod = _load_export_module()
    out = mod.to_triage_shape([{"title": "no id", "events_count": 3}])
    assert out == []


def test_to_triage_shape_coerces_missing_counts_to_zero():
    mod = _load_export_module()
    out = mod.to_triage_shape([{"issue_id": "x", "first_seen_version": "3.2.0"}])
    assert out[0]["eventsCount"] == 0
    assert out[0]["impactedUsersCount"] == 0
    assert out[0]["errorType"] == "FATAL"


# --- end-to-end: snapshot -> export -> gate reads it ----------------------

def test_snapshot_export_feeds_the_gate(tmp_path: Path):
    """A raw API-shaped snapshot flows through the export into a JSON the gate
    consumes and blocks on (the real 3.2.0 saveSync scenario)."""
    # Raw payload shaped like the Crashlytics report the sentinel normalizes.
    raw = {"issues": [{
        "id": "8afb1c66ce5dde59b8774424240af778",
        "title": "BookRegistrySync.saveSync reentrancy deadlock",
        "firstSeenVersion": "3.2.0",
        "eventsCount": 8,
        "impactedUsers": 6,
    }]}
    snap = tmp_path / "raw.json"
    snap.write_text(json.dumps(raw))

    export = subprocess.run(
        [sys.executable, str(EXPORT), "--snapshot", str(snap)],
        capture_output=True, text=True)
    assert export.returncode == 0, export.stderr
    payload = json.loads(export.stdout)
    assert payload["issues"], "export should carry the FATAL signature"
    assert payload["issues"][0]["firstSeenVersion"] == "3.2.0"

    export_file = tmp_path / "export.json"
    export_file.write_text(export.stdout)

    # Un-triaged -> the gate BLOCKS.
    gate = subprocess.run(
        [sys.executable, str(GATE),
         "--release-version", "3.2.0", "--issues-json", str(export_file)],
        capture_output=True, text=True)
    assert gate.returncode == 1, gate.stderr + gate.stdout
    assert "8afb1c66" in gate.stderr


def test_missing_snapshot_is_marked_unavailable(tmp_path: Path):
    """An unreadable snapshot (the same path a Firebase outage takes) is not an
    empty board: the export says the data could not be read."""
    export = subprocess.run(
        [sys.executable, str(EXPORT), "--snapshot", str(tmp_path / "nope.json")],
        capture_output=True, text=True)
    assert export.returncode == 0, export.stderr
    payload = json.loads(export.stdout)
    assert payload["issues"] == []
    assert payload["fetch"]["status"] == "unavailable"
    assert "nope.json" in payload["fetch"]["reason"]


def test_live_fetch_without_service_account_is_unavailable(tmp_path: Path):
    """No service account: the export marks the fetch unavailable, and the gate
    reports NOT VERIFIED (exit 3) instead of passing on an empty list."""
    env = {"PATH": "/usr/bin:/bin", "HOME": str(tmp_path)}
    export = subprocess.run([sys.executable, str(EXPORT)],
                            capture_output=True, text=True, env=env)
    assert export.returncode == 0, export.stderr
    payload = json.loads(export.stdout)
    assert payload["fetch"]["status"] == "unavailable"
    assert "service account" in payload["fetch"]["reason"]
    export_file = tmp_path / "export.json"
    export_file.write_text(export.stdout)
    gate = subprocess.run(
        [sys.executable, str(GATE),
         "--release-version", "3.2.0", "--issues-json", str(export_file)],
        cwd=tmp_path, capture_output=True, text=True)
    assert gate.returncode == 3, gate.stderr + gate.stdout
    assert "NOT VERIFIED" in gate.stderr


def test_clean_snapshot_is_marked_ok(tmp_path: Path):
    """A board that was read and is empty stays a pass: status ok."""
    snap = tmp_path / "raw.json"
    snap.write_text(json.dumps({"issues": []}))
    export = subprocess.run(
        [sys.executable, str(EXPORT), "--snapshot", str(snap)],
        capture_output=True, text=True)
    assert export.returncode == 0, export.stderr
    assert json.loads(export.stdout)["fetch"] == {"status": "ok"}


if __name__ == "__main__":
    sys.exit(pytest.main([__file__, "-v"]))
