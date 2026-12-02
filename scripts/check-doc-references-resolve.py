#!/usr/bin/env python3
"""
check-doc-references-resolve.py — fail when a tracked doc names a script,
workflow, or SOURCE FILE that does not exist.

WHY THIS EXISTS. A maintainer-tooling extraction removed a pile of scripts and
workflows from this repository and left the documentation pointing at them. That
is not cosmetic: the coverage summary told every reviewer "the excluded paths are
covered by simdrive E2E journeys (see `chaos-replay-on-pr.yml`)" when that
workflow did not exist and nothing replayed a journey in CI. A reviewer was being
told the remainder was covered when it was covered by nothing.

Three separate reviewers blocked that change, and the author's own audit went
green twice while the defect was live — once because it scanned one file and the
claim was repo-wide, once because it was re-run against the branch it had already
left. A check that has to be remembered, aimed by hand, is the failure mode. This
one is mechanical, runs over every tracked doc, and fails closed.

THE SOURCE ARM. The same rot reaches source paths, and from a second direction:
the decomposition waves moved whole files into `Palace/Packages/*`, and the docs
kept pointing at `Palace/Book/Models/TPPBookRegistry.swift` long after it became
`Palace/Packages/PalaceBookRegistry/Sources/...`. A reader who follows one of
those lands nowhere, which is strictly worse than no pointer — a doc that names
a path is making a claim about the tree, and 37 of those claims were false when
this arm was added. Same baseline discipline: pre-existing entries tolerated,
nothing new.

Three things are NOT dangling and are exempt by construction rather than by
baseline, so the baseline keeps meaning "drift to fix":
  * an ellipsis path (`Palace/Reader2/.../LicensesService.swift`) — a deliberate
    abbreviation, not a claim about a real path;
  * a DELIBERATELY-UNTRACKED file (`APIKeys.swift`, `TPPSecrets.swift`) — the repo
    rule is that these are never committed, so absence is compliance;
  * a documented placeholder in a usage example (`Palace/Path/ChangedFile.swift`)
    — it is teaching the shape of a command, not naming a file.

BASELINE. A pre-existing backlog of dangling references is recorded in
`doc-references-baseline.json` next to this script. Those are tolerated so the
gate can land without a doc-rewrite marathon, but NOTHING NEW may be added — a
reference not in the baseline fails the run. Fixing a baselined entry and pruning
it from the file is always welcome; the gate verifies the baseline itself does
not go stale by failing on entries that now resolve.

LINE CITATIONS. A `File.swift:NNN` citation goes stale on the next edit above
the cited line, and nothing re-reads it: in a sample of 63 such citations, 14
still landed on the cited code. A doc names the type or member instead. The
baseline records how many citations each Markdown doc holds today; a count above
the baseline fails (a new citation), and a count below it fails until the
baseline is lowered, so the counts only go down. The baseline is a count, not a
list: a change that removes one citation and adds another in the same doc
passes, and review catches that case.

Usage:
    check-doc-references-resolve.py                 # scan every tracked doc
    check-doc-references-resolve.py --fix            # apply the mechanical repairs
    check-doc-references-resolve.py --update-baseline
    check-doc-references-resolve.py --root <path>   # for tests

--fix repairs only what follows from the tree: it removes baseline entries that
now resolve and lowers citation counts. It never grows the baseline and never
edits prose; what it cannot repair is printed with the doc and line to edit.

Exit codes: 0 clean, 1 new dangling reference or line citation (or a stale
baseline entry or citation count).
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys

BASELINE_NAME = "doc-references-baseline.json"

# `scripts/foo.py`, optionally prefixed by the maintainer-local harness root.
# The harness prefix means "deliberately not in this repo" and is never dangling.
SCRIPT_RE = re.compile(r"(?P<harness>~/harness/[A-Za-z0-9_./-]*?)?(?P<path>scripts/[A-Za-z0-9_.-]+\.(?:py|sh|rb))")
# A .yml OR .yaml reference, with the same harness escape the script arm has.
# Matching only `.yml` left every `.yaml` reference invisible — including a pile
# of `.simdrive/journeys/*.yaml` paths that have not existed since the QA
# harness was extracted. A detector blind to half its own file extension reports
# clean for the wrong reason.
WORKFLOW_RE = re.compile(
    r"(?P<harness>~/harness/[A-Za-z0-9_./-]*?)?"
    r"(?P<dir>(?:[A-Za-z0-9_.-]+/)+)?"
    r"(?<![A-Za-z0-9_.-])(?P<wf>[A-Za-z0-9_-]+\.ya?ml)")

# A source path under one of the app's real top-level source roots. Bounded to
# those roots so prose like "the models/Book.swift pattern" is not scanned as a
# claim about this tree.
SOURCE_RE = re.compile(
    r"(?<![A-Za-z0-9_./-])"
    r"(?P<path>(?:Palace|PalaceTests|PalaceUIKit|PalaceConfig)/"
    r"[A-Za-z0-9_./+-]+\.(?:swift|m|h|mm))")

# A source line cited by number: `Foo.swift:120`, `Foo.swift:120-140`,
# `Foo.swift#L120` (a link anchor) or "Foo.swift line 120".
LINE_CITATION_RE = re.compile(
    r"(?<![A-Za-z0-9_+])[A-Za-z0-9_+]+\.(?:swift|m|mm|h)"
    r"(?::\d+(?:-\d+)?|#L\d+(?:-L\d+)?|`? line \d+)")

# Never committed by repo rule (see CLAUDE.md "Secrets"). Absence is the rule
# working, not a broken reference.
DELIBERATELY_UNTRACKED = (
    "APIKeys.swift",
    "TPPSecrets.swift",
)


# Written at RUN TIME into `.forgeos/swarms/`, which .gitignore denies, so no
# tracked file can ever satisfy a reference to one. Same category as the secrets
# above: absence is the rule working, not a broken pointer.
#
# DELIBERATELY A PREFIX, NOT A `git check-ignore` QUERY. "Is it gitignored" is the
# wrong question and answering it switches this detector off: the scripts that
# were extracted to the maintainer-local harness — regression-report.sh,
# generate-regression-report.py, tools/ledger/codeatlas.yml — are ALSO gitignored,
# and a doc still pointing at those is precisely the rot this gate was built to
# catch. Ignored means "not tracked here", which covers both the artifact written
# tomorrow and the script deleted yesterday. Only the first is compliance.
RUNTIME_ARTIFACT_PREFIXES = (".forgeos/swarms/",)

# The same artifacts named without their directory, as an ASCII layout diagram
# names them. Kept literal and small: "exempt any bare name" would re-open the
# hole this detector closes, since `unit-testing.yml` is a bare name too.
IGNORED_RUNTIME_ARTIFACTS = frozenset({
    "manifest.yaml",   # .forgeos/swarms/<id>/ — written by the swarm skill
})

# Placeholders in usage examples. Literal, small, and reviewable on purpose — a
# heuristic ("skip anything under a segment called Path") would silently swallow
# a real directory someone adds later.
PLACEHOLDER_PATHS = frozenset({
    "Palace/Path.swift",
    "Palace/Path/Changed.swift",
    "Palace/Path/ChangedFile.swift",
    "Palace/SomeFile.swift",
    "Palace/Foo/Bar.swift",
    "PalaceTests/Foo/BarTests.swift",
})


# Directories whose contents are archival records of what was true at the time,
# not live instructions. Rewriting history to keep a linter quiet is worse than
# the dangling link.
# `.forgeos/` holds intent files and swarm transcripts — records of what was
# true at the time. It is no longer tracked here (the maintainer harness keeps
# it, and .gitignore denies it), so this only matters on a branch that predates
# the move. Rewriting history to keep a linter quiet is worse than the dangling
# link. `.claude/` is NOT archival — skills and agents are live
# instructions — so it is scanned. (Verified against the real tree: unskipping
# adds zero findings.) `.claude/worktrees/` is excluded separately: those are
# sibling checkouts, not this repo's content.
SKIP_PREFIXES = (".forgeos/", ".claude/worktrees/", "tools/ledger/vendor/",
                 # Detector INPUT fixtures: deliberately-fake paths are the point.
                 "scripts/_fixtures/")

# A .yml named in prose is not necessarily a WORKFLOW: this repo also tracks
# dependabot.yml, orchestrator configs, and atlas manifests, none of which live
# under .github/workflows/. Resolving only against that directory reported all of
# them as dangling. So a yaml reference is satisfied by a file of that basename
# ANYWHERE in the tree, and only a name that exists nowhere is a finding.


def tracked_docs(root: str) -> list[str]:
    out = subprocess.run(
        ["git", "-C", root, "ls-files", "*.md", "*.yml", "*.json"],
        capture_output=True, text=True, check=True,
    ).stdout.split("\n")
    # The baseline records the very strings this detector looks for, so scanning
    # it would report every baselined entry a second time, attributed to the
    # baseline itself. (Caught by test_baselined_reference_is_tolerated, which
    # went red the moment the baseline became a tracked file.)
    skip_self = f"scripts/{BASELINE_NAME}"
    return [
        f for f in out
        if f and not f.startswith(SKIP_PREFIXES) and f != skip_self
    ]


def tracked_paths(root: str) -> set:
    """Every tracked path. Both arms resolve against this rather than the
    filesystem: an untracked local file satisfies a reference on the author's
    machine and not in CI, which is the same class of defect as a gate that
    passes only where it was written."""
    out = subprocess.run(
        ["git", "-C", root, "ls-files"],
        capture_output=True, text=True, check=True,
    ).stdout.split("\n")
    return {f for f in out if f}


def find_dangling(root: str) -> list[dict]:
    findings: list[dict] = []
    tracked = tracked_paths(root)
    yaml_basenames = {os.path.basename(f) for f in tracked
                      if f.endswith((".yml", ".yaml"))}
    for rel in tracked_docs(root):
        full = os.path.join(root, rel)
        try:
            with open(full, encoding="utf-8") as fh:
                text = fh.read()
        except (OSError, UnicodeDecodeError):
            continue

        for m in SCRIPT_RE.finditer(text):
            if m.group("harness"):
                continue  # maintainer-local by construction
            path = m.group("path")
            if path not in tracked:
                findings.append({"doc": rel, "kind": "script", "target": path})

        for m in SOURCE_RE.finditer(text):
            path = m.group("path")
            if path in tracked:
                continue
            # "Palace/Reader2/.../Foo.swift" abbreviates a path rather than
            # naming one. Checked on the matched text, not the basename, so an
            # ellipsis anywhere in the path exempts it.
            if "..." in path:
                continue
            if path in PLACEHOLDER_PATHS:
                continue
            if path.endswith(DELIBERATELY_UNTRACKED):
                continue
            findings.append({"doc": rel, "kind": "source", "target": path})

        for m in WORKFLOW_RE.finditer(text):
            if m.group("harness"):
                continue  # maintainer-local by construction
            # A reference carrying a directory component names a SPECIFIC file
            # and must resolve as written: basename-only matching let
            # `.github/workflows/test-matrix.yml` pass because an unrelated
            # `test-matrix.yml` existed under tools/. Bare names still resolve by
            # basename, since prose usually names a workflow without its path.
            wf = m.group("wf")
            full = (m.group("dir") or "") + wf
            # NOT `.lstrip("./")` — lstrip takes a character SET, so it eats the
            # leading dot of `.github/` too and every workflow reference in the
            # repo reads as missing. Strip the prefix, not the characters.
            while full.startswith("./"):
                full = full[2:]
            # A URL names a file on a server, not a path in this checkout, so it
            # resolves by name. (`github.com/org/repo/actions/workflows/x.yml`.)
            looks_like_url = any(tok in (m.group("dir") or "")
                                 for tok in ("://", "github.com", "www."))
            if "/" in full and not looks_like_url:
                if full not in tracked and not full.startswith(RUNTIME_ARTIFACT_PREFIXES):
                    findings.append({"doc": rel, "kind": "workflow", "target": full})
            elif wf not in yaml_basenames and wf not in IGNORED_RUNTIME_ARTIFACTS:
                findings.append({"doc": rel, "kind": "workflow", "target": wf})

    # Stable, de-duplicated.
    seen, unique = set(), []
    for f in sorted(findings, key=lambda x: (x["doc"], x["kind"], x["target"])):
        key = (f["doc"], f["kind"], f["target"])
        if key not in seen:
            seen.add(key)
            unique.append(f)
    return unique


def find_line_citations(root: str) -> dict[str, list[tuple[int, str]]]:
    """Per Markdown doc, every `File.swift:NNN` citation as (doc line, text)."""
    found: dict[str, list[tuple[int, str]]] = {}
    for rel in tracked_docs(root):
        if not rel.endswith(".md"):
            continue
        try:
            with open(os.path.join(root, rel), encoding="utf-8") as fh:
                lines = fh.read().split("\n")
        except (OSError, UnicodeDecodeError):
            continue
        hits = [(n, m.group(0))
                for n, line in enumerate(lines, 1)
                for m in LINE_CITATION_RE.finditer(line)]
        if hits:
            found[rel] = hits
    return found


def read_baseline_file(root: str) -> dict:
    path = os.path.join(root, "scripts", BASELINE_NAME)
    if not os.path.exists(path):
        return {}
    with open(path, encoding="utf-8") as fh:
        return json.load(fh)


def load_baseline(root: str) -> list[dict]:
    return read_baseline_file(root).get("known_dangling", [])


def load_citation_baseline(root: str) -> dict[str, int]:
    return read_baseline_file(root).get("line_citations", {})


def compare_citations(found: dict, baseline: dict[str, int]) -> tuple[list, list]:
    """(grown, shrunk): docs whose citation count is above / below the baseline."""
    grown, shrunk = [], []
    for doc in sorted(set(found) | set(baseline)):
        now, allowed = len(found.get(doc, [])), baseline.get(doc, 0)
        if now > allowed:
            grown.append((doc, allowed, now))
        elif now < allowed:
            shrunk.append((doc, allowed, now))
    return grown, shrunk


def key(f: dict) -> tuple:
    return (f["doc"], f["kind"], f["target"])


BASELINE_COMMENT = (
    "Pre-existing dangling doc references and line citations, tolerated so the gate "
    "could land. Nothing new may be added. Fix an entry and delete its line, or run "
    "the check with --fix; the gate fails on entries that now resolve and on counts "
    "that went down, so this cannot go stale."
)
FIX_HINT = "python3 scripts/check-doc-references-resolve.py --fix"


def write_baseline(root: str, dangling: list, counts: dict) -> None:
    out = os.path.join(root, "scripts", BASELINE_NAME)
    with open(out, "w", encoding="utf-8") as fh:
        json.dump(
            {
                "_comment": BASELINE_COMMENT,
                "known_dangling": dangling,
                "line_citations": dict(sorted((d, n) for d, n in counts.items() if n)),
            },
            fh, indent=2, sort_keys=True,
        )
        fh.write("\n")


def fix_baseline(root: str, found: list, citation_counts: dict) -> list[str]:
    """Shrink-only baseline repair. Returns a line per change made."""
    baseline = load_baseline(root)
    found_keys = {key(f) for f in found}
    kept = [f for f in baseline if key(f) in found_keys]
    changes = [f"removed resolved entry {f['doc']} -> {f['target']}"
               for f in baseline if key(f) not in found_keys]
    old_counts = load_citation_baseline(root)
    new_counts = {}
    for doc, allowed in old_counts.items():
        now = min(allowed, citation_counts.get(doc, 0))
        if now:
            new_counts[doc] = now
        if now < allowed:
            changes.append(f"lowered {doc} line citations {allowed} -> {now}")
    if changes:
        write_baseline(root, kept, new_counts)
    return changes


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
    ap.add_argument("--update-baseline", action="store_true")
    ap.add_argument("--fix", action="store_true",
                    help="apply the mechanical repairs (shrink-only), then run "
                         "the check; with --update-baseline the shrink is "
                         "written even when the update then refuses")
    ap.add_argument("--accept-new", action="store_true",
                    help="allow --update-baseline to ADD entries (it refuses by default)")
    args = ap.parse_args()
    root = os.path.abspath(args.root)

    found = find_dangling(root)
    citations = find_line_citations(root)
    citation_counts = {doc: len(hits) for doc, hits in citations.items()}

    if args.fix:
        for change in fix_baseline(root, found, citation_counts):
            print(f"fixed: {change}")

    if args.update_baseline:
        # Regenerating silently absorbs any NEW dangling reference, which would
        # make the gate self-defeating: the fix for a red run must never be to
        # re-run it with a flag. Report the delta so the change is visible in
        # the diff AND in the console, and require --accept-new to grow it.
        existing = {key(f) for f in load_baseline(root)}
        added = [f for f in found if key(f) not in existing]
        removed = [f for f in load_baseline(root) if key(f) not in {key(x) for x in found}]
        for f in added:
            print(f"  + {f['doc']} -> {f['kind']} '{f['target']}'")
        for f in removed:
            print(f"  - {f['doc']} -> {f['kind']} '{f['target']}' (now resolves)")
        grown, shrunk = compare_citations(citations, load_citation_baseline(root))
        for doc, was, now in grown:
            print(f"  + {doc}: {was} -> {now} line citation(s)")
        for doc, was, now in shrunk:
            print(f"  - {doc}: {was} -> {now} line citation(s)")
        if (added or grown) and not args.accept_new:
            print(f"\nRefusing to grow the baseline ({len(added)} reference(s), "
                  f"{len(grown)} doc(s) with more line citations).\n"
                  "Fix the reference, or pass --accept-new if it is genuinely "
                  "pre-existing and you intend to record it.")
            return 1
        write_baseline(root, found, citation_counts)
        print(f"baseline written: {len(found)} known dangling reference(s), "
              f"{sum(citation_counts.values())} line citation(s)")
        return 0

    baseline = load_baseline(root)
    baseline_keys = {key(f) for f in baseline}
    found_keys = {key(f) for f in found}

    new = [f for f in found if key(f) not in baseline_keys]
    stale = [f for f in baseline if key(f) not in found_keys]

    if new:
        print("A tracked doc names a script, workflow, or source file that does not exist:\n")
        for f in new:
            print(f"  {f['doc']}  ->  {f['kind']} '{f['target']}' (missing)")
        print(
            "\nEither restore the target, correct the reference, or — if it moved to the\n"
            "maintainer-local harness — write it as ~/harness/... so it reads as\n"
            "deliberately-not-here rather than as a broken link. For a source path that\n"
            "MOVED (the decomposition waves relocated files into Palace/Packages/*),\n"
            "repoint it; `git log --diff-filter=D --name-only -- <old path>` finds it."
        )
    if stale:
        print("\nBaseline entries that now resolve. Run `" + FIX_HINT + "` to drop "
              f"them from scripts/{BASELINE_NAME}:\n")
        for f in stale:
            print(f"  {f['doc']}  ->  {f['kind']} '{f['target']}'")

    grown, shrunk = compare_citations(citations, load_citation_baseline(root))
    if grown:
        print("\nA doc cites a source line by number. Name the type or member "
              "instead; a line number goes stale on the next edit above it:\n")
        for doc, was, now in grown:
            print(f"  {doc}  ->  {now} line citation(s), baseline {was}")
            for line_no, text in citations.get(doc, []):
                print(f"      {doc}:{line_no}: {text}")
    if shrunk:
        print("\nLine citations went down. Run `" + FIX_HINT + "` to lower "
              "the baseline:\n")
        for doc, was, now in shrunk:
            print(f"  {doc}  ->  {now} line citation(s), baseline {was}")

    if new or grown:
        print("\nThe lines above need an edit by hand; `--fix` does not write prose.")
    if new or stale or grown or shrunk:
        return 1
    print(f"doc references resolve ({len(baseline)} baselined, 0 new; "
          f"{sum(citation_counts.values())} line citations, 0 new)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
