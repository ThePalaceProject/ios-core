"""The regression test matrix names only tests, scripts and journeys that exist.

docs/Testing/REGRESSION_TEST_MATRIX.md is the list a release regression signs
off against. A row whose Automation column names a test class, a script or a
simdrive journey that is not there reads as covered when nothing runs it.

Test classes and repository paths are checked in every checkout. simdrive
journeys are maintainer-local tooling and not in this repository; they are
checked when PALACE_SIMDRIVE_JOURNEYS_DIR points at the journey directory, and
skipped with that reason otherwise.

The P0 rule matches the matrix's "How to Use": a row is P0 when the nearest
`###` heading names P0, or, if that heading names no tier, the nearest `##`
heading does.
"""

from __future__ import annotations

import os
import re
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]
MATRIX = REPO / "docs" / "Testing" / "REGRESSION_TEST_MATRIX.md"
JOURNEYS_ENV = "PALACE_SIMDRIVE_JOURNEYS_DIR"

JOURNEY_RE = re.compile(r"^(?:PP-\d+-)?[a-z0-9]+(?:-[a-z0-9]+)+(?:\.yaml)?$")
TEST_CLASS_RE = re.compile(r"^[A-Z][A-Za-z0-9]*Tests$")
TEST_TARGETS = {"PalaceTests", "PalaceUITests"}
REPO_PATH_RE = re.compile(r"^(?:scripts|PalaceTests|PalaceUITests)/[^\s]*$")


def _cells(line: str) -> list[str]:
    return [c.strip() for c in line.strip().strip("|").split("|")]


def _is_separator(line: str) -> bool:
    return bool(re.match(r"^\s*\|[\s:|-]+\|\s*$", line))


def _tier(text: str) -> str | None:
    m = re.search(r"\bP([0-2])\b", text)
    return f"P{m.group(1)}" if m else None


def matrix_rows(text: str) -> list[dict]:
    """Rows of every table headed `ID` (or `#`), with tier and Automation cell."""
    rows: list[dict] = []
    heads: dict[int, str] = {}
    lines = text.splitlines()
    i = 0
    while i < len(lines):
        line = lines[i]
        m = re.match(r"^(#{1,6})\s+(.*)$", line)
        if m:
            level = len(m.group(1))
            heads = {k: v for k, v in heads.items() if k < level}
            heads[level] = m.group(2)
            i += 1
            continue
        if line.lstrip().startswith("|") and i + 1 < len(lines) and _is_separator(lines[i + 1]):
            header = _cells(line)
            j = i + 2
            body = []
            while j < len(lines) and lines[j].lstrip().startswith("|"):
                body.append(_cells(lines[j]))
                j += 1
            first = header[0].strip("*` ") if header else ""
            if first in ("ID", "#"):
                tier = _tier(heads.get(3, "")) or _tier(heads.get(2, "")) or "P1"
                auto = header.index("Automation") if "Automation" in header else None
                for cells in body:
                    rid = cells[0].strip("*` ")
                    if not rid:
                        continue
                    rows.append({
                        "id": f"AxD-{rid}" if first == "#" else rid,
                        "tier": tier,
                        "automation": cells[auto] if auto is not None and auto < len(cells) else "",
                    })
            i = j
            continue
        i += 1
    return rows


def references(rows: list[dict]) -> dict[str, set[str]]:
    refs: dict[str, set[str]] = {"journeys": set(), "classes": set(), "paths": set()}
    for r in rows:
        for token in re.findall(r"`([^`]+)`", r["automation"]):
            token = token.strip()
            if token in TEST_TARGETS:
                continue
            if TEST_CLASS_RE.match(token):
                refs["classes"].add(token)
            elif REPO_PATH_RE.match(token):
                refs["paths"].add(token.split()[0])
            elif JOURNEY_RE.match(token):
                refs["journeys"].add(token[:-5] if token.endswith(".yaml") else token)
    return refs


def missing_journeys(names: set[str], journeys_dir: Path) -> list[str]:
    return sorted(n for n in names if not (journeys_dir / f"{n}.yaml").is_file())


def declared_test_classes() -> set[str]:
    found: set[str] = set()
    pat = re.compile(r"\bclass\s+([A-Z][A-Za-z0-9]*Tests)\b")
    for root in ("PalaceTests", "PalaceUITests"):
        for path in (REPO / root).rglob("*.swift"):
            found.update(pat.findall(path.read_text(encoding="utf-8", errors="replace")))
    return found


@pytest.fixture(scope="module")
def rows() -> list[dict]:
    return matrix_rows(MATRIX.read_text(encoding="utf-8"))


def test_row_ids_are_unique(rows):
    seen: dict[str, int] = {}
    for r in rows:
        seen[r["id"]] = seen.get(r["id"], 0) + 1
    assert sorted(k for k, n in seen.items() if n > 1) == []


def test_p0_rows_are_the_critical_path_and_the_upgrade(rows):
    p0 = {r["id"] for r in rows if r["tier"] == "P0"}
    for rid in ("A1", "A8", "B1", "B9", "UP1", "MDM1", "AxD-1", "AxD-9",
                "RG1", "RG17", "FV8", "FV10"):
        assert rid in p0, f"{rid} must be P0"
    # Deltas of earlier releases are kept for reference, not signed off again.
    assert "FV1" not in p0 and "PR1" not in p0


def test_rows_for_oauth_through_an_intermediary_are_gone(rows):
    # No library offers this sign-in type, so neither row can be run.
    ids = {r["id"] for r in rows}
    assert "A3-OAuth" not in ids and "AxD-8" not in ids


def test_the_parser_finds_references(rows):
    # Guards against a parser change that finds nothing and so checks nothing.
    refs = references(rows)
    assert "SignInAndBorrowJourneyTests" in refs["classes"]
    assert "tab-bar-tour" in refs["journeys"]


def test_every_named_test_class_exists(rows):
    missing = sorted(references(rows)["classes"] - declared_test_classes())
    assert missing == []


def test_every_named_repository_path_exists(rows):
    missing = sorted(p for p in references(rows)["paths"] if not (REPO / p).exists())
    assert missing == []


def test_every_named_simdrive_journey_exists(rows):
    configured = os.environ.get(JOURNEYS_ENV, "")
    if not configured:
        pytest.skip(f"simdrive journeys are not in this repository; set {JOURNEYS_ENV} "
                    "to the journey directory to check them")
    journeys_dir = Path(configured).expanduser()
    assert journeys_dir.is_dir(), f"{JOURNEYS_ENV}={configured} is not a directory"
    assert missing_journeys(references(rows)["journeys"], journeys_dir) == []


def test_missing_journey_check_reports_an_absent_name(tmp_path):
    (tmp_path / "present.yaml").write_text("scenario: {}\n")
    assert missing_journeys({"present", "absent-one"}, tmp_path) == ["absent-one"]
