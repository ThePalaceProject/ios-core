#!/usr/bin/env python3
"""Compare accessibility audit records with the checked-in baseline.

PalaceUITests/AccessibilityAuditTests.swift writes one JSON record per screen
and text size (`<screen>.<textSize>.json`), each holding several audit passes.
This script turns them into findings and compares them with
PalaceUITests/AccessibilityAudit/baseline.json:

  - a finding seen in at least 2 passes and not in the baseline fails (new);
  - a baseline finding seen in no pass is reported, not gated: it may be
    fixed, or the screen may not have shown it this run. A fix leaves the
    baseline with --update;
  - an expected screen with no record, or a record that did not complete,
    fails (the audit did not run);
  - findings that match an `ignore` entry are dropped; findings that match a
    `volatile` entry are reported, never gated.

A finding is (screen, text size, audit type, element type, element), where the
element is its identifier with any `.urn:`/uuid suffix removed, else its label
(a date label reads `<date>`: it follows the time zone), else `<none>`. Presence
is compared, not counts. A reworded label shows as one new finding and one
baseline finding not seen.

  check-a11y-audit-baseline.py --findings DIR                 # gate
  check-a11y-audit-baseline.py --findings DIR --report        # markdown summary
  check-a11y-audit-baseline.py --findings DIR --update [--allow-new]

Exit codes: 0 pass, 1 findings, 2 input error, 3 the records come from a
different iOS version or device than the baseline (no verdict). A missing or
incomplete record is 1 on any runtime.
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
_DATE_LABEL = re.compile(r"^(?:January|February|March|April|May|June|July|August|September|October"
                         r"|November|December) \d{1,2}, \d{4}$")
PROBE_FACTOR = 1.2


def element_name(issue: dict) -> str:
    ident = (issue.get("identifier") or "").strip()
    if ident:
        return _DYNAMIC_SUFFIX.sub(".*", ident)
    label = (issue.get("label") or "").strip()
    if _DATE_LABEL.match(label):
        return "<date>"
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


def observed(records: dict[tuple, dict], ignore: list[dict],
             known: set[tuple] = frozenset()) -> tuple[dict[tuple, dict], Counter]:
    """Findings by key, and in how many passes each key was seen.

    The audit sometimes reports an issue whose element is gone by the time it
    is read, so the finding has no element. In a pass, such findings stand for
    the known findings of the same screen, size and type that the pass did not
    see by element, but only when there are at least as many of them; one
    unresolved finding cannot hide several fixes. An unresolved finding is new
    only when no finding of its type is known."""
    found: dict[tuple, dict] = {}
    seen: Counter = Counter()
    for (screen, size), data in records.items():
        same_type: dict[str, list[tuple]] = {}
        for k in known:
            if k[:2] == (screen, size):
                same_type.setdefault(k[2], []).append(k)
        for issues in data.get("passes") or []:
            keys_this_pass = set()
            unresolved: Counter = Counter()
            for issue in issues:
                f = finding(screen, size, issue)
                if any(matches(r, f) for r in ignore):
                    continue
                if f["element"] == "<none>" and f["elementType"] == "<none>" and same_type.get(f["type"]):
                    unresolved[f["type"]] += 1
                    continue
                found.setdefault(key(f), {**f, "description": issue.get("description", "")})
                keys_this_pass.add(key(f))
            for type_name, count in unresolved.items():
                missing = [k for k in same_type[type_name] if k not in keys_this_pass]
                if len(missing) <= count:
                    keys_this_pass.update(missing)
            seen.update(keys_this_pass)
    return found, seen


def completeness(records: dict[tuple, dict], baseline: dict) -> list[str]:
    """Problems that mean the audit did not run as expected."""
    failures = []
    entries = baseline.get("expected", [])
    if not entries:
        failures.append("the baseline lists no expected screens; nothing would be checked")
    for e in entries:
        screen, size = e["screen"], e["textSize"]
        data = records.get((screen, size))
        if data is None:
            failures.append(f"{screen} at the {size} text size: no audit record (the audit did not run)")
        elif (not data.get("completed") or not data.get("elementCount") or not data.get("passes")
              or not data.get("iosVersion")):
            failures.append(f"{screen} at the {size} text size: the record is incomplete (the audit did not run)")
        elif data["elementCount"] < e.get("minElements", 1):
            failures.append(f"{screen} at the {size} text size: {data['elementCount']} elements, below the "
                            f"{e['minElements']} expected (the screen did not load)")
    sizes = {e["textSize"] for e in entries if e["screen"] == "settings"}
    if {"default", "largest"} <= sizes:
        probes = {size: records.get(("settings", size), {}).get("probeHeight") for size in ("default", "largest")}
        if not all(probes.values()):
            failures.append("the settings records have no probe height; the text size cannot be confirmed")
        elif probes["largest"] < probes["default"] * PROBE_FACTOR:
            failures.append(f"the largest text size did not take effect: settings probe {probes['largest']:.0f}pt "
                            f"vs {probes['default']:.0f}pt at the default size")
    for rule in baseline.get("ignore", []) + baseline.get("volatile", []):
        if not str(rule.get("reason", "")).strip() or not any(k in rule for k in KEY_FIELDS):
            failures.append(f"an ignore or volatile rule needs a reason and at least one key field: {rule}")
    return failures


def expected_records(records: dict[tuple, dict], baseline: dict) -> dict[tuple, dict]:
    want = {(e["screen"], e["textSize"]) for e in baseline.get("expected", [])}
    return {k: v for k, v in records.items() if k in want}


def not_seen(records: dict[tuple, dict], baseline: dict, seen: Counter) -> list[dict]:
    """Baseline findings that no pass saw, on a screen that has a record."""
    volatile = baseline.get("volatile", [])
    return [f for f in baseline.get("findings", [])
            if key(f)[:2] in records and not any(matches(r, f) for r in volatile) and seen[key(f)] == 0]


def check(records: dict[tuple, dict], baseline: dict) -> tuple[list[str], list[str]]:
    """(failures, notes)."""
    notes = []
    failures = completeness(records, baseline)
    expected = list(expected_records(records, baseline))

    known = {key(f) for f in baseline.get("findings", [])}
    found, seen = observed({k: v for k, v in records.items() if k in expected}, baseline.get("ignore", []), known)
    volatile = baseline.get("volatile", [])
    passes = {k: len(v.get("passes") or []) for k, v in records.items()}
    for k, f in sorted(found.items()):
        if any(matches(r, f) for r in volatile):
            notes.append(f"volatile (not gated): {describe(f)}")
            continue
        if k not in known and seen[k] >= min(NEW_MIN_PASSES, passes.get(k[:2], 1)):
            failures.append(f"new finding: {describe(f)}")
    # Not gated: a missing finding does not make accessibility worse, and some
    # findings are present in one run and absent in the next.
    for f in not_seen({k: records[k] for k in expected}, baseline, seen):
        notes.append(f"not seen (not gated): {describe(f)}. If it is fixed, remove it with --update.")
    return failures, notes


def describe(f: dict) -> str:
    return f"{f['screen']} ({f['textSize']} text): {f['type']} on {f['elementType']} '{f['element']}'"


def _major_minor(v) -> str:
    return ".".join(str(v).split(".")[:2])


def runtime_mismatch(records: dict[tuple, dict], baseline: dict) -> str | None:
    # A record with no version is reported as incomplete by completeness().
    have = {str(d["iosVersion"]) for d in expected_records(records, baseline).values() if d.get("iosVersion")}
    if len({_major_minor(h) for h in have}) > 1:
        return f"records are from more than one iOS version: {', '.join(sorted(have))}"
    want = (baseline.get("runtime") or {}).get("iosVersion")
    if want and any(_major_minor(h) != _major_minor(want) for h in have):
        return f"records are from iOS {', '.join(sorted(have))}; the baseline is from iOS {want}"
    # Screen size decides what is on screen, and so what the audit sees.
    devices = {str(d["device"]) for d in expected_records(records, baseline).values() if d.get("device")}
    want_device = (baseline.get("runtime") or {}).get("device")
    if want_device and devices and devices != {want_device}:
        return f"records are from {', '.join(sorted(devices))}; the baseline is from {want_device}"
    return None


def updated(records: dict[tuple, dict], baseline: dict, allow_new: bool) -> tuple[dict, list[str]]:
    """The baseline rewritten from a complete run on the baseline's runtime.
    A known finding stays while any pass sees it, matching the gate's rule
    that only a finding seen in no pass is reported as not seen."""
    problems = completeness(records, baseline)
    mismatch = runtime_mismatch(records, baseline)
    if mismatch and "more than one" in mismatch:
        problems.append(mismatch)
    elif mismatch and not allow_new:
        problems.append(f"{mismatch}; pass --allow-new to record a baseline on a new runtime")
    if problems:
        return baseline, [f"refusing to update: {p}" for p in problems]
    records = expected_records(records, baseline)
    known = {key(f) for f in baseline.get("findings", [])}
    found, seen = observed(records, baseline.get("ignore", []), known)
    volatile = baseline.get("volatile", [])
    keep = [f for k, f in sorted(found.items())
            if not any(matches(r, f) for r in volatile)
            and (seen[k] >= 1 if k in known
                 else seen[k] >= min(NEW_MIN_PASSES, len(records[k[:2]].get("passes") or [1])))]
    # A known finding seen only through an element-less finding is not in `found`.
    keep += [f for f in baseline.get("findings", [])
             if key(f) not in found and seen[key(f)] >= 1 and key(f)[:2] in records]
    keep.sort(key=key)
    added = [describe(f) for f in keep if key(f) not in known]
    if added and not allow_new:
        return baseline, [f"refusing to add to the baseline without --allow-new: {a}" for a in added]
    out = dict(baseline)
    out["findings"] = [{k: f.get(k, "") for k in (*KEY_FIELDS, "description")} for f in keep]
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
    timeouts = sum(int(d.get("auditTimeouts") or 0) for d in records.values())
    lines.append(f"\nAudit passes repeated after a timeout: {timeouts}")
    expected = expected_records(records, baseline)
    _, seen_known = observed(expected, baseline.get("ignore", []), {key(f) for f in baseline.get("findings", [])})
    missing = not_seen(expected, baseline, seen_known)
    lines.append(f"\nBaseline findings not seen in this run: {len(missing)}")
    lines += [f"- {describe(f)}" for f in missing]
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

    # A screen the audit did not reach fails on any runtime.
    missing = completeness(records, baseline)
    mismatch = runtime_mismatch(records, baseline)
    if mismatch and not missing:
        print(f"check-a11y-audit-baseline: no verdict: {mismatch}. Record a new baseline on that runtime.")
        return 3
    if mismatch:
        for m in missing:
            print(m)
        print(f"check-a11y-audit-baseline: {len(missing)} problem(s); the audit did not run as expected.")
        return 1
    failures, notes = check(records, baseline)
    for n in notes:
        print(n)
    for f in failures:
        print(f)
    if failures:
        print(f"check-a11y-audit-baseline: {len(failures)} problem(s). A new finding needs a fix.")
        return 1
    print("check-a11y-audit-baseline: no new findings")
    return 0


if __name__ == "__main__":
    sys.exit(main())
