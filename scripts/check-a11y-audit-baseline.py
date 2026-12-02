#!/usr/bin/env python3
"""Compare accessibility audit records with the checked-in baseline.

PalaceUITests/AccessibilityAuditTests.swift writes one JSON record per screen
and text size (`<screen>.<textSize>.json`), each holding several audit passes.
This script turns them into findings and compares them with
PalaceUITests/AccessibilityAudit/baseline.json:

  - a finding seen in at least 2 passes and not in the baseline fails (new);
  - a baseline finding seen in no pass fails (fixed: remove it, so the
    baseline only shrinks);
  - an expected screen with no record, or a record that did not complete,
    fails (the audit did not run);
  - findings that match an `ignore` entry are dropped; findings that match a
    `volatile` entry are reported, never gated.

A finding is (screen, text size, audit type, element type, element), where the
element is its identifier with any `.urn:`/uuid suffix removed, else its label,
else `<none>`. Presence is compared, not counts.

  check-a11y-audit-baseline.py --findings DIR                 # gate
  check-a11y-audit-baseline.py --findings DIR --report        # markdown summary
  check-a11y-audit-baseline.py --findings DIR --update [--allow-new]

Exit codes: 0 pass, 1 findings, 2 input error, 3 the records come from a
different iOS version than the baseline (no verdict).
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from collections import Counter, defaultdict
from pathlib import Path

DEFAULT_BASELINE = Path("PalaceUITests/AccessibilityAudit/baseline.json")
KEY_FIELDS = ("screen", "textSize", "type", "elementType", "element")
NEW_MIN_PASSES = 2
_DYNAMIC_SUFFIX = re.compile(r"\.(?:urn:.*|[0-9a-fA-F]{8}-[0-9a-fA-F-]{27,})$")


def element_name(issue: dict) -> str:
    ident = (issue.get("identifier") or "").strip()
    if ident:
        return _DYNAMIC_SUFFIX.sub(".*", ident)
    label = (issue.get("label") or "").strip()
    return label or "<none>"


def finding(screen: str, size: str, issue: dict) -> dict:
    return {"screen": screen, "textSize": size, "type": issue.get("type", ""),
            "elementType": issue.get("elementType") or "<none>", "element": element_name(issue)}


def key(f: dict) -> tuple:
    return tuple(f.get(k, "") for k in KEY_FIELDS)


def matches(rule: dict, f: dict) -> bool:
    """A rule matches when every field it names matches; values are regexes."""
    fields = {k: v for k, v in rule.items() if k in KEY_FIELDS}
    return bool(fields) and all(re.fullmatch(v, f.get(k, "")) for k, v in fields.items())


def load_records(findings_dir: Path) -> dict[tuple, dict]:
    records = {}
    for path in sorted(findings_dir.glob("*.json")):
        data = json.loads(path.read_text())
        records[(data.get("screen"), data.get("textSize"))] = data
    return records


def observed(records: dict[tuple, dict], ignore: list[dict]) -> tuple[dict[tuple, dict], Counter]:
    """Findings by key, and in how many passes each key was seen."""
    found: dict[tuple, dict] = {}
    seen: Counter = Counter()
    for (screen, size), data in records.items():
        for issues in data.get("passes") or []:
            keys_this_pass = set()
            for issue in issues:
                f = finding(screen, size, issue)
                if any(matches(r, f) for r in ignore):
                    continue
                found.setdefault(key(f), {**f, "description": issue.get("description", "")})
                keys_this_pass.add(key(f))
            seen.update(keys_this_pass)
    return found, seen


def check(records: dict[tuple, dict], baseline: dict) -> tuple[list[str], list[str]]:
    """(failures, notes)."""
    failures, notes = [], []
    expected = [(e["screen"], e["textSize"]) for e in baseline.get("expected", [])]
    if not expected:
        failures.append("the baseline lists no expected screens; nothing would be checked")
    for screen, size in expected:
        data = records.get((screen, size))
        if data is None:
            failures.append(f"{screen} at the {size} text size: no audit record (the audit did not run)")
        elif not data.get("completed") or not data.get("elementCount") or not data.get("passes"):
            failures.append(f"{screen} at the {size} text size: the record is incomplete (the audit did not run)")
    probes = {size: records.get(("settings", size), {}).get("probeHeight") for size in ("default", "largest")}
    if all(probes.values()) and probes["largest"] < probes["default"] * 1.2:
        failures.append(f"the largest text size did not take effect: settings probe {probes['largest']:.0f}pt "
                        f"vs {probes['default']:.0f}pt at the default size")

    found, seen = observed({k: v for k, v in records.items() if k in expected}, baseline.get("ignore", []))
    volatile = baseline.get("volatile", [])
    known = {key(f) for f in baseline.get("findings", [])}
    passes = {k: len(v.get("passes") or []) for k, v in records.items()}
    for k, f in sorted(found.items()):
        if any(matches(r, f) for r in volatile):
            notes.append(f"volatile (not gated): {describe(f)}")
            continue
        if k not in known and seen[k] >= min(NEW_MIN_PASSES, passes.get(k[:2], 1)):
            failures.append(f"new finding: {describe(f)}")
    for f in baseline.get("findings", []):
        k = key(f)
        if k[:2] not in records or any(matches(r, f) for r in volatile):
            continue
        if seen[k] == 0:
            failures.append(f"fixed, remove it from the baseline: {describe(f)}")
    return failures, notes


def describe(f: dict) -> str:
    return f"{f['screen']} ({f['textSize']} text): {f['type']} on {f['elementType']} '{f['element']}'"


def runtime_mismatch(records: dict[tuple, dict], baseline: dict) -> str | None:
    want = (baseline.get("runtime") or {}).get("iosVersion")
    if not want:
        return None
    have = {d.get("iosVersion") for d in records.values()}
    major_minor = lambda v: ".".join(str(v).split(".")[:2])
    if any(major_minor(h) != major_minor(want) for h in have):
        return f"records are from iOS {', '.join(sorted(map(str, have)))}; the baseline is from iOS {want}"
    return None


def updated(records: dict[tuple, dict], baseline: dict, allow_new: bool) -> tuple[dict, list[str]]:
    found, seen = observed(records, baseline.get("ignore", []))
    known = {key(f) for f in baseline.get("findings", [])}
    keep = [f for k, f in sorted(found.items())
            if seen[k] >= min(NEW_MIN_PASSES, len(records[k[:2]].get("passes") or [1]))
            and not any(matches(r, f) for r in baseline.get("volatile", []))]
    added = [describe(f) for f in keep if key(f) not in known]
    if added and not allow_new:
        return baseline, [f"refusing to add to the baseline without --allow-new: {a}" for a in added]
    out = dict(baseline)
    out["findings"] = [{k: f[k] for k in (*KEY_FIELDS, "description")} for f in keep]
    versions = sorted({str(d.get("iosVersion")) for d in records.values()})
    devices = sorted({str(d.get("device")) for d in records.values()})
    out["runtime"] = {"iosVersion": versions[0] if versions else "", "device": devices[0] if devices else ""}
    return out, []


def report(records: dict[tuple, dict], baseline: dict) -> str:
    found, seen = observed(records, baseline.get("ignore", []))
    by_screen: dict[str, Counter] = defaultdict(Counter)
    for k, f in found.items():
        by_screen[f"{f['screen']} ({f['textSize']} text)"][f["type"]] += 1
    lines = ["| Screen | Findings by type |", "|---|---|"]
    for screen in sorted(by_screen):
        types = ", ".join(f"{t} {n}" for t, n in sorted(by_screen[screen].items()))
        lines.append(f"| {screen} | {types} |")
    total = Counter(f["type"] for f in found.values())
    lines.append(f"| **All** | {', '.join(f'{t} {n}' for t, n in sorted(total.items()))} |")
    return "\n".join(lines)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--findings", required=True, help="directory of <screen>.<textSize>.json records")
    ap.add_argument("--baseline", default=str(DEFAULT_BASELINE))
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--report", action="store_true", help="print a markdown summary and exit 0")
    mode.add_argument("--update", action="store_true", help="rewrite the baseline from the records")
    ap.add_argument("--allow-new", action="store_true", help="with --update, allow adding findings")
    args = ap.parse_args(argv)

    try:
        baseline = json.loads(Path(args.baseline).read_text())
        findings_dir = Path(args.findings)
        if not findings_dir.is_dir():
            raise OSError(f"{findings_dir} is not a directory")
        records = load_records(findings_dir)
    except (OSError, json.JSONDecodeError) as e:
        print(f"check-a11y-audit-baseline: {e}", file=sys.stderr)
        return 2

    if args.report:
        print(report(records, baseline))
        return 0
    if args.update:
        out, refused = updated(records, baseline, args.allow_new)
        for r in refused:
            print(r)
        if refused:
            return 1
        Path(args.baseline).write_text(json.dumps(out, indent=2, sort_keys=True) + "\n")
        print(f"check-a11y-audit-baseline: wrote {len(out['findings'])} finding(s) to {args.baseline}")
        return 0

    mismatch = runtime_mismatch(records, baseline)
    if mismatch:
        print(f"check-a11y-audit-baseline: no verdict: {mismatch}. Record a new baseline on that runtime.")
        return 3
    failures, notes = check(records, baseline)
    for n in notes:
        print(n)
    for f in failures:
        print(f)
    if failures:
        print(f"check-a11y-audit-baseline: {len(failures)} problem(s). A new finding needs a fix; a fixed one "
              f"comes out of the baseline with --update.")
        return 1
    print("check-a11y-audit-baseline: no new or fixed findings")
    return 0


if __name__ == "__main__":
    sys.exit(main())
