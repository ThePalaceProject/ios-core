#!/usr/bin/env python3
"""Decide how much of the unit-test suite a pull request runs, and check the plan obeyed it.

The Unit Tests workflow runs in one of four modes:

  full       every enumerated class, every shard, every extra leg
  selected   the classes a selector named, on as few shards as they need
  lint-only  the source-reading and lint classes, for a change that only edits comments
  none       nothing; no changed path can affect the tests (ci-unit-test-relevance.py)

`decide` runs in the `changes` job. It writes selection.json and the job
outputs. Every path that is not a proven, switched-on selection ends in `full`:
a selector that is off, missing, unreadable or wrong costs minutes, never
coverage. The guards, in order:

  1. not a pull request (nightly, dispatch, merge queue),
     the changed files could not be listed, or 3,000 or
     more of them (the API's cap; the list may be cut)      -> full
  2. nothing relevant changed                               -> none
  3. base is not develop, or the head is a feature branch   -> full
  4. the `full-ci` label, or the labels cannot be read      -> full
  5. CI_TEST_SELECTION is unset, `off`, or unknown          -> full
  6. the post-nightly selection audit is not `ok` (red,
     stale or missing; scripts/ci-test-selection-audit.py)  -> full
  7. no proposal, or every proposal is invalid, `full`,
     or from a stage the switch has not reached             -> full
  8. otherwise                                              -> the first allowed proposal

A proposal is a JSON file that a selector step writes before `decide` runs:

  {"stage": "lint-only" | "package" | "impact",
   "mode": "selected" | "lint-only" | "full",
   "classes": {"PalaceTests/SomeTests": "why it runs", ...},
   "extras": ["packages", "streaming-on"],        # optional; default none
   "reasons": ["..."]}

CI_TEST_SELECTION is a ladder, in the order the stages are validated:
`off` < `lint-only` < `package` < `impact`. A value allows its own stage and
every stage before it.

`check-plan` runs in the required `build-and-test` check. It proves the shard
plan holds exactly what was selected: in `selected` and `lint-only` mode the
planned classes equal the selection; in `full` mode the plan holds every
enumerated class. The planner's own fallback to `full` (a selected class not in
the built bundles, or more than 60% of the classes selected) is accepted,
because it runs more.

    python3 scripts/ci-test-selection.py decide --changed FILE --event E \\
        --base-ref B --head-ref H [--switch V] [--labels FILE] \\
        [--proposal FILE ...] --out selection.json [--github-output]
    python3 scripts/ci-test-selection.py check-plan --selection selection.json --plan shard-plan.json
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import os
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
SCHEMA = 1

MODES = ("full", "selected", "lint-only", "none")
# The switch ladder. Index order is the order the stages are validated in.
STAGES = ("off", "lint-only", "package", "impact")
# Legs that are not test classes; the same names as ci-test-shards.py EXTRAS.
EXTRAS = ("streaming-on", "packages")
SELECTION_BASE = "develop"
MAX_CHANGED_FILES = 3000
FULL_CI_LABEL = "full-ci"
CLASS_NAME = re.compile(r"^(PalaceTests|TenPrintCoverTests)/[A-Za-z_][A-Za-z0-9_]*$")
# Runs in every test process whatever the filter, so the planner never plans
# it; the same set as ci-test-shards.py PER_RUN_CLASSES.
PER_RUN_CLASSES = frozenset({"PalaceTests/EgressAuditGateCase"})


def _load_relevance():
    spec = importlib.util.spec_from_file_location(
        "ci_unit_test_relevance", REPO / "scripts" / "ci-unit-test-relevance.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


# --------------------------------------------------------------------------
# decide
# --------------------------------------------------------------------------

def full(reasons: list[str], **extra) -> dict:
    return {"schema": SCHEMA, "mode": "full", "reasons": reasons, "classes": None,
            "extras": list(EXTRAS), **extra}


def read_proposal(path: str) -> tuple[dict | None, str]:
    """-> (proposal, problem). A proposal with any problem is not used."""
    try:
        doc = json.loads(Path(path).read_text(encoding="utf-8"))
    except FileNotFoundError:
        return None, f"proposal {path} was not written"
    except (OSError, ValueError) as exc:
        return None, f"proposal {path} cannot be read: {exc}"
    if not isinstance(doc, dict):
        return None, f"proposal {path} is not a JSON object"
    stage, mode = doc.get("stage"), doc.get("mode")
    if stage not in STAGES[1:]:
        return None, f"proposal {path} names an unknown stage {stage!r}"
    if mode == "full":
        why = "; ".join(str(r) for r in doc.get("reasons") or []) or "no reason given"
        return None, f"{stage} selector chose the full suite: {why}"
    if mode not in ("selected", "lint-only"):
        return None, f"proposal {path} names mode {mode!r}"
    classes = doc.get("classes")
    if not isinstance(classes, dict) or not classes:
        return None, f"{stage} selector proposed no classes; an empty selection is never run"
    bad = sorted(str(c) for c in classes if not isinstance(c, str) or not CLASS_NAME.match(c))
    if bad:
        return None, f"proposal {path} has malformed class names: {bad[:5]}"
    per_run = sorted(set(classes) & PER_RUN_CLASSES)
    if per_run:
        return None, f"proposal {path} names {per_run[0]}, which runs in every test process and is never planned"
    extras = doc.get("extras", [])
    if not isinstance(extras, list) or set(extras) - set(EXTRAS):
        return None, f"proposal {path} names unknown extras: {extras!r}"
    return doc, ""


def decide(changed: list[str] | None, *, event: str, base_ref: str, head_ref: str,
           switch: str | None, labels: list[str] | None, proposals: list[str],
           relevant: set[str] | None = None, audit_state: str | None = None) -> dict:
    """-> the selection document. The module docstring lists the guards in order."""
    paths = [p.strip() for p in changed or [] if p.strip()]
    switch_value = (switch or "").strip().lower() or "off"
    common = {"switch": switch_value, "changed_files": len(paths)}

    if event != "pull_request":
        return full([f"not a pull request ({event or 'unknown event'}); every class runs"], **common)
    if changed is None:
        return full(["the changed files could not be listed"], **common)
    # Before the relevance check: a list at the API's cap may be truncated, and
    # a truncated list of skippable paths proves nothing about the rest.
    if len(paths) >= MAX_CHANGED_FILES:
        return full([f"{len(paths)} changed files; the file list may be truncated"], **common)
    rel = _load_relevance()
    if relevant is None:
        relevant = rel.relevant_scripts(REPO)
    run, _ = rel.classify(paths, relevant)
    if not run:
        return {"schema": SCHEMA, "mode": "none", "classes": None, "extras": [],
                "reasons": ["every changed path is on the skippable list"], **common}
    if base_ref != SELECTION_BASE:
        return full([f"base branch {base_ref!r} is not {SELECTION_BASE}"], **common)
    if head_ref.startswith("feature/"):
        return full([f"{head_ref} is a feature branch; its pull request into "
                     f"{SELECTION_BASE} runs the full suite"], **common)
    if labels is None:
        return full(["the pull request's labels could not be read"], **common)
    if FULL_CI_LABEL in labels:
        return full([f"the pull request has the {FULL_CI_LABEL} label"], **common)
    if switch_value not in STAGES:
        return full([f"CI_TEST_SELECTION={switch_value!r} is not one of {', '.join(STAGES)}"],
                    **common)
    if switch_value == "off":
        return full(["CI_TEST_SELECTION is off"], **common)
    if audit_state != "ok":
        return full([f"the selection audit is {audit_state or 'unknown'}; "
                     "scripts/ci-test-selection-audit.py state says why"], **common)

    allowed = STAGES[1:STAGES.index(switch_value) + 1]
    reasons = []
    for path in proposals:
        doc, problem = read_proposal(path)
        if doc is None:
            reasons.append(problem)
            continue
        if doc["stage"] not in allowed:
            reasons.append(f"{doc['stage']} selection is not switched on "
                           f"(CI_TEST_SELECTION={switch_value})")
            continue
        return {"schema": SCHEMA, "mode": doc["mode"], "stage": doc["stage"],
                "classes": dict(sorted(doc["classes"].items())),
                "extras": sorted(set(doc.get("extras", []))),
                "reasons": [str(r) for r in doc.get("reasons") or []],
                "map_commit": doc.get("map_commit"), **common}
    if not proposals:
        reasons.append(f"no selector ran for CI_TEST_SELECTION={switch_value}")
    return full(reasons, **common)


def read_labels(path: str | None) -> list[str] | None:
    """-> label names, one per line; None when the file is absent (the read failed)."""
    if path is None:
        return None
    try:
        return [ln.strip() for ln in Path(path).read_text(encoding="utf-8").splitlines() if ln.strip()]
    except OSError:
        return None


# --------------------------------------------------------------------------
# check-plan
# --------------------------------------------------------------------------

def check_plan(selection: dict, plan: dict) -> list[str]:
    """-> problems; empty means the plan holds what the selection asked for, or more."""
    smode, pmode = selection.get("mode"), plan.get("mode", "full")
    if smode not in MODES or smode == "none":
        return [f"selection mode {smode!r} cannot have a shard plan"]
    planned = set(plan.get("classes", {}))
    extras = plan.get("extras", {})
    if pmode == "full":
        problems = []
        enumerated = plan.get("enumerated")
        if not isinstance(enumerated, int) or enumerated != len(planned):
            problems.append(f"full plan holds {len(planned)} classes but the bundles "
                            f"enumerated {enumerated!r}")
        if smode != "full" and not plan.get("fallback"):
            problems.append(f"selection asked for {smode} but the plan ran full without a reason")
        missing = [e for e in EXTRAS if extras.get(e) is None]
        if missing:
            problems.append(f"full plan does not run {', '.join(missing)}")
        return problems
    if smode == "full":
        return [f"selection asked for the full suite but the plan is {pmode}"]
    problems = []
    if pmode != smode:
        problems.append(f"selection mode {smode} but plan mode {pmode}")
    wanted = set(selection.get("classes") or {})
    lost, added = sorted(wanted - planned), sorted(planned - wanted)
    if lost:
        problems.append(f"{len(lost)} selected class(es) not planned: {', '.join(lost[:20])}")
    if added:
        problems.append(f"{len(added)} planned class(es) not selected: {', '.join(added[:20])}")
    for e in EXTRAS:
        want = e in (selection.get("extras") or [])
        have = extras.get(e) is not None
        if want != have:
            problems.append(f"extra {e}: the selection {'runs' if want else 'skips'} it, "
                            f"the plan {'runs' if have else 'skips'} it")
    return problems


# --------------------------------------------------------------------------
# main
# --------------------------------------------------------------------------

def summary(sel: dict) -> list[str]:
    lines = [f"mode={sel['mode']}"]
    if sel.get("classes"):
        lines.append(f"  {len(sel['classes'])} class(es) selected by the {sel.get('stage')} stage")
    for r in sel.get("reasons", [])[:20]:
        lines.append(f"  {r}")
    return lines


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    d = sub.add_parser("decide")
    d.add_argument("--changed", help="one changed path per line; on a pull request, a missing "
                   "or unreadable list runs the full suite")
    d.add_argument("--event", required=True)
    d.add_argument("--base-ref", default="")
    d.add_argument("--head-ref", default="")
    d.add_argument("--switch", default=None, help="the CI_TEST_SELECTION value")
    d.add_argument("--labels", help="one label per line; a path that does not exist "
                   "means the labels could not be read")
    d.add_argument("--proposal", action="append", default=[])
    d.add_argument("--audit-state", default=None,
                   help="first word of `ci-test-selection-audit.py state`; anything but ok runs full")
    d.add_argument("--out", required=True)
    d.add_argument("--github-output", action="store_true")
    c = sub.add_parser("check-plan")
    c.add_argument("--selection", required=True)
    c.add_argument("--plan", required=True)
    args = ap.parse_args(argv[1:])

    if args.cmd == "check-plan":
        try:
            selection = json.loads(Path(args.selection).read_text(encoding="utf-8"))
            plan = json.loads(Path(args.plan).read_text(encoding="utf-8"))
        except (OSError, ValueError) as exc:
            print(f"::error::cannot read the selection or the plan: {exc}")
            return 1
        problems = check_plan(selection, plan)
        for p in problems:
            print(f"::error::{p}")
        if problems:
            return 1
        print(f"plan matches the selection: mode {plan.get('mode', 'full')}, "
              f"{len(plan.get('classes', {}))} classes on {plan.get('shards')} shard(s)")
        return 0

    changed: list[str] | None = None
    if args.changed:
        try:
            changed = Path(args.changed).read_text(encoding="utf-8").splitlines()
        except OSError as exc:
            print(f"::warning::cannot read the changed-file list: {exc}")
    try:
        sel = decide(changed, event=args.event, base_ref=args.base_ref, head_ref=args.head_ref,
                     switch=args.switch, labels=read_labels(args.labels), proposals=args.proposal,
                     audit_state=args.audit_state)
    except Exception as exc:  # a selector defect costs minutes, not coverage
        sel = full([f"the selection step failed: {type(exc).__name__}: {exc}"],
                   switch=(args.switch or "off"), changed_files=len(changed or []))
    Path(args.out).write_text(json.dumps(sel, indent=1, sort_keys=True) + "\n", encoding="utf-8")
    for line in summary(sel):
        print(line)
    if args.github_output:
        out = os.environ.get("GITHUB_OUTPUT")
        if not out:
            print("::error::--github-output given but GITHUB_OUTPUT is not set")
            return 1
        with open(out, "a", encoding="utf-8") as fh:
            fh.write(f"mode={sel['mode']}\n")
            fh.write(f"run={'false' if sel['mode'] == 'none' else 'true'}\n")
            fh.write(f"selected={len(sel.get('classes') or {})}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
