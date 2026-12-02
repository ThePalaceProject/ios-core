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
# `Foo.swift#L120` (a link anchor), "Foo.swift line 120" or "lines 120, 140".
LINE_CITATION_RE = re.compile(
    r"(?<![A-Za-z0-9_+])[A-Za-z0-9_+]+\.(?:swift|m|mm|h)"
    r"(?::\d+(?:-\d+)?|#L\d+(?:-L\d+)?|`? lines? \d+)")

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


# --- Anchors: claims a doc makes about the Swift tree --------------------------
#
# A doc declares its claims in one block:
#
#   <!-- anchors
#   type: AccountStateStore TPPBookRegistry
#   member: Account.awaitReady
#   cases: Account.LoadState = notLoaded basicInfoLoaded detailsLoading
#   test: AccountStateMachineTests AccountStateMachineTests.testInitialState_freshUUID_isNotLoaded
#   -->
#
# and a Mermaid stateDiagram may declare what it draws with a `%%` comment:
#
#   %% transitions: TPPBookState.allowedTransitions   (edges == the code's table)
#   %% states: Account.LoadState                       (states == the enum's cases)
#
# Only the block and the `%%` lines are claims. Prose names planned, SDK and
# removed types too, and scanning it would be mostly noise.

# The block opens on its own line, so prose that mentions `<!-- anchors -->`
# is not read as a block.
ANCHOR_BLOCK_RE = re.compile(r"^<!--[ \t]*anchors[ \t]*\n(.*?)^-->", re.S | re.M)
MERMAID_RE = re.compile(r"```mermaid[ \t]*\n(.*?)```", re.S)
# Loose forms of the two markers. A doc that matches one of these more often
# than the strict parse finds a block or a diagram holds a claim that would
# otherwise be skipped, so the check reports it instead of passing.
LOOSE_BLOCK_RE = re.compile(r"^[ \t]*<!--[ \t]*anchors\b", re.M)
DIAGRAM_CLAIM_RE = re.compile(r"^\s*%%\s*(transitions|states)\s*:\s*(\S+)\s*$", re.M)
ANCHOR_KINDS = ("type", "member", "cases", "test")

SWIFT_STRIP_RE = re.compile(
    r'//[^\n]*|/\*.*?\*/|#?"""[\s\S]*?"""#?|#?"(?:\\.|[^"\\\n])*"#?', re.S)
DECL_RE = re.compile(
    r"\b(class|struct|enum|actor|protocol|extension)\s+([A-Za-z_][A-Za-z0-9_.]*)")
NOT_A_NAME = {"func", "var", "let", "subscript", "init", "deinit", "typealias",
              "case", "static", "final", "override", "convenience", "required"}
MEMBER_RE = re.compile(
    r"\b(?:func|var|let|init|subscript|typealias|associatedtype|case)\s+"
    r"`?([A-Za-z_][A-Za-z0-9_]*)`?")
TRANSITION_RE = re.compile(
    r"\(\s*from:\s*(?:\w+)?\.(\w+)\s*,\s*to:\s*(?:\w+)?\.(\w+)\s*\)")
IDENT_RE = re.compile(r"`?([A-Za-z_][A-Za-z0-9_]*)`?")


def _blank(m):
    return re.sub(r"[^\n]", " ", m.group(0))


class SwiftDecl:
    def __init__(self, kind, path, file, local):
        self.kind = kind      # class / struct / enum / actor / protocol / extension
        self.path = path      # qualified name parts, e.g. ("Account", "LoadState")
        self.file = file
        self.local = local    # body text at the body's own depth (no nested bodies)
        self.balanced = True  # False when the file's braces did not balance


def scan_swift(text: str, rel: str) -> list:
    """Every type and extension body in one file, with its depth-local text."""
    clean = SWIFT_STRIP_RE.sub(_blank, text)
    tokens = []
    for m in re.finditer(r"[{}]|" + DECL_RE.pattern, clean):
        tokens.append(m)
    decls, stack, pending = [], [], None
    # stack entries: [decl or None, body_start, child_spans]
    for m in tokens:
        tok = m.group(0)
        if tok == "{":
            parent_path = next((e[0].path for e in reversed(stack) if e[0]), ())
            if pending:
                kind, name = pending
                parts = tuple(name.split("."))
                path = parts if kind == "extension" else parent_path + parts
                stack.append([SwiftDecl(kind, path, rel, ""), m.end(), []])
                pending = None
            else:
                stack.append([None, m.end(), []])
        elif tok == "}":
            if not stack:
                continue
            decl, start, children = stack.pop()
            if stack:
                stack[-1][2].append((start - 1, m.end()))
            if decl:
                pieces, pos = [], start
                for a, b in children:
                    pieces.append(clean[pos:a])
                    pos = b
                pieces.append(clean[pos:m.start()])
                decl.local = "".join(pieces)
                decls.append(decl)
        else:
            if m.group(2) in NOT_A_NAME or m.group(2).split(".")[0] in NOT_A_NAME:
                continue
            pending = (m.group(1), m.group(2))
    # The scanner strips comments and plain strings but not every Swift form
    # (a closure inside a string interpolation, a regex literal). When braces do
    # not balance, no case list read from this file is trusted.
    if stack:
        for d in decls:
            d.balanced = False
    return decls


def enum_cases(local: str) -> list:
    """Case names declared directly in an enum body (not in nested switches,
    which sit inside nested braces and so are not in `local`)."""
    names, lines, i = [], local.split("\n"), 0
    while i < len(lines):
        line = lines[i]
        m = re.match(r"\s*(?:@\w+(?:\([^)]*\))?\s*)*(?:indirect\s+)?case\s+(.*)$", line)
        if not m:
            i += 1
            continue
        body = m.group(1)
        depth = body.count("(") - body.count(")")
        while (body.rstrip().endswith(",") or depth > 0) and i + 1 < len(lines):
            i += 1
            body += " " + lines[i]
            depth = body.count("(") - body.count(")")
        part, d, items = "", 0, []
        for ch in body:
            if ch in "([":
                d += 1
            elif ch in ")]":
                d -= 1
            if ch == "," and d == 0:
                items.append(part)
                part = ""
            else:
                part += ch
        items.append(part)
        for item in items:
            im = IDENT_RE.match(item.strip())
            if im:
                names.append(im.group(1))
        i += 1
    return names


class SwiftIndex:
    def __init__(self, root: str, tracked: set):
        self.app, self.tests = [], []
        for rel in sorted(tracked):
            if not rel.endswith(".swift"):
                continue
            is_test = rel.startswith("PalaceTests/") or "/Tests/" in rel
            if not (is_test or rel.startswith("Palace/")):
                continue
            try:
                with open(os.path.join(root, rel), encoding="utf-8") as fh:
                    text = fh.read()
            except (OSError, UnicodeDecodeError):
                continue
            (self.tests if is_test else self.app).extend(scan_swift(text, rel))

    @staticmethod
    def _match(decls, name, include_extensions=False):
        parts = tuple(name.split("."))
        return [d for d in decls
                if d.path[-len(parts):] == parts
                and (include_extensions or d.kind != "extension")]

    def types(self, name):
        return self._match(self.app, name)

    def members(self, type_name, tests=False):
        out = set()
        for d in self._match(self.tests if tests else self.app, type_name, True):
            out.update(MEMBER_RE.findall(d.local))
            out.update(d2.path[-1] for d2 in (self.tests if tests else self.app)
                       if d2.path[:-1] == d.path and d2.kind != "extension")
        return out

    def test_types(self, name):
        return self._match(self.tests, name)

    def enum(self, name):
        """(cases, error). Fails closed: missing, ambiguous or empty is an error."""
        found = [d for d in self._match(self.app, name) if d.kind == "enum"]
        if any(not d.balanced for d in found):
            return None, (f"could not parse {found[0].file} reliably (its braces do not "
                          "balance after comments and strings are removed)")
        if not found:
            return None, f"no enum named {name} under Palace/"
        sets = {tuple(sorted(enum_cases(d.local))) for d in found}
        if len(sets) > 1:
            where = ", ".join(sorted({".".join(d.path) + " in " + d.file for d in found}))
            return None, f"{name} matches more than one enum ({where}); qualify it"
        cases = enum_cases(found[0].local)
        if not cases:
            return None, (f"could not read any case of {name} in {found[0].file} "
                          "(cases built by a macro or another file are not supported)")
        return cases, None

    def transitions(self, qualified):
        """(set of (from, to), error) for `Type.staticTable`."""
        type_name, _, table = qualified.rpartition(".")
        if not type_name:
            return None, f"{qualified}: write it as Type.table"
        for d in self._match(self.app, type_name, True):
            m = re.search(r"\bstatic\s+let\s+" + re.escape(table) + r"\b[^=]*=\s*\[", d.local)
            if not m:
                continue
            depth, j = 1, m.end()
            while j < len(d.local) and depth:
                depth += {"[": 1, "]": -1}.get(d.local[j], 0)
                j += 1
            table_text = d.local[m.end():j]
            pairs = set(TRANSITION_RE.findall(table_text))
            if len(re.findall(r"\bfrom:", table_text)) != len(TRANSITION_RE.findall(table_text)):
                return None, (f"{qualified} in {d.file} has a pair this check cannot read "
                              "(write each as (from: .a, to: .b))")
            if not pairs:
                return None, f"{qualified} in {d.file} has no (from: .a, to: .b) pairs"
            return pairs, None
        return None, f"no static table {table} on {type_name} under Palace/"


def parse_anchor_block(body: str) -> tuple[list, list]:
    """(anchors, errors). Each anchor is (kind, name, expected_cases_or_None)."""
    anchors, errors = [], []
    for raw in body.split("\n"):
        line = raw.strip()
        if not line:
            continue
        kind, sep, rest = line.partition(":")
        kind = kind.strip()
        if not sep or kind not in ANCHOR_KINDS:
            errors.append(f"unreadable anchor line '{line}' (kinds: {', '.join(ANCHOR_KINDS)})")
            continue
        if kind == "cases":
            name, eq, listed = rest.partition("=")
            if not eq or not name.strip() or not listed.split():
                errors.append(f"unreadable cases anchor '{line}' (write: cases: Enum = a b c)")
                continue
            anchors.append(("cases", name.strip(), listed.split()))
        else:
            names = rest.split()
            if not names:
                errors.append(f"empty anchor line '{line}'")
            anchors.extend((kind, n, None) for n in names)
    return anchors, errors


def mermaid_states_and_edges(diagram: str) -> tuple[set, set]:
    states, edges = set(), set()
    for line in diagram.split("\n"):
        line = line.split("%%")[0].strip()
        m = re.match(r"([\w\[\]*]+)\s*-->\s*([\w\[\]*]+)", line)
        if m:
            a, b = m.group(1), m.group(2)
            for s in (a, b):
                if s != "[*]":
                    states.add(s)
            if "[*]" not in (a, b):
                edges.add((a, b))
            continue
        m = re.match(r"state\s+(?:\"[^\"]*\"\s+as\s+)?(\w+)", line)
        if m:
            states.add(m.group(1))
    return states, edges


def check_anchors(root: str, tracked: set, index=None) -> list[str]:
    """Every anchor claim that does not hold, as 'doc: message' lines."""
    docs = anchored_docs(root)
    if not docs:
        return []
    index = index or SwiftIndex(root, tracked)
    problems = []
    for rel, text in docs:
        if len(LOOSE_BLOCK_RE.findall(text)) != len(ANCHOR_BLOCK_RE.findall(text)):
            problems.append(f"{rel}: an anchors block could not be read; open it with a "
                            "line `<!-- anchors` and close it with a line `-->`")
        inside = sum(len(DIAGRAM_CLAIM_RE.findall(d.group(1))) for d in MERMAID_RE.finditer(text))
        if inside != len(DIAGRAM_CLAIM_RE.findall(text)):
            problems.append(f"{rel}: a `%%` diagram claim is not inside a ```mermaid block")
        if ANCHOR_BLOCK_RE.search(text) or LOOSE_BLOCK_RE.search(text):
            problems += [f"{rel}: {e}" for e in check_front_matter(root, rel, text)]
        for block in ANCHOR_BLOCK_RE.finditer(text):
            anchors, errors = parse_anchor_block(block.group(1))
            problems += [f"{rel}: {e}" for e in errors]
            for kind, name, listed in anchors:
                problems += [f"{rel}: {e}" for e in
                             verify_anchor(index, kind, name, listed)]
        for diagram in MERMAID_RE.finditer(text):
            body = diagram.group(1)
            for claim in DIAGRAM_CLAIM_RE.finditer(body):
                problems += [f"{rel}: {e}" for e in
                             verify_diagram(index, claim.group(1), claim.group(2), body)]
    return problems


def verify_anchor(index, kind, name, listed) -> list[str]:
    if kind == "type":
        found = {".".join(d.path): d.file for d in index.types(name)}
        if name in found:
            found = {name: found[name]}  # the exact path wins over nested namesakes
        if not found:
            return [f"type {name} is not declared under Palace/"]
        if len(found) > 1:
            where = ", ".join(f"{q} in {f}" for q, f in sorted(found.items()))
            return [f"type {name} matches more than one declaration ({where}); qualify it"]
        return []
    if kind == "member":
        type_name, _, member = name.rpartition(".")
        if not type_name:
            return [f"member {name}: write it as Type.member"]
        if not index._match(index.app, type_name, True):
            return [f"member {name}: type {type_name} is not declared under Palace/"]
        if member not in index.members(type_name):
            return [f"member {name}: {type_name} declares no {member}"]
        return []
    if kind == "test":
        cls, _, method = name.partition(".")
        if not index.test_types(cls):
            return [f"test class {cls} is not declared under PalaceTests/ or a package's Tests/"]
        if method and method not in index.members(cls, tests=True):
            return [f"test {name}: {cls} declares no {method}"]
        return []
    if kind == "cases":
        cases, err = index.enum(name)
        if err:
            return [f"cases {name}: {err}"]
        missing = [c for c in cases if c not in listed]
        extra = [c for c in listed if c not in cases]
        if missing or extra:
            msg = f"cases {name} differ from the code:"
            if missing:
                msg += f" the doc lacks {' '.join(missing)};"
            if extra:
                msg += f" the code has no {' '.join(extra)};"
            return [msg + f" code order: {' '.join(cases)}"]
        return []
    return [f"unknown anchor kind {kind}"]


def verify_diagram(index, claim, name, body) -> list[str]:
    states, edges = mermaid_states_and_edges(body)
    if claim == "states":
        cases, err = index.enum(name)
        if err:
            return [f"diagram states {name}: {err}"]
        missing, extra = set(cases) - states, states - set(cases)
        if missing or extra:
            return [f"diagram states {name} differ from the enum:"
                    f" missing {' '.join(sorted(missing)) or '-'};"
                    f" not in code {' '.join(sorted(extra)) or '-'}"]
        return []
    pairs, err = index.transitions(name)
    if err:
        return [f"diagram transitions {name}: {err}"]
    missing, extra = pairs - edges, edges - pairs
    if missing or extra:
        fmt = lambda s: ", ".join(f"{a} --> {b}" for a, b in sorted(s)) or "-"
        return [f"diagram transitions {name} differ from the code: missing {fmt(missing)};"
                f" not in code {fmt(extra)}"]
    return []


# A doc with anchors also carries its reader levels in front matter:
#   purpose:   one line, what the doc is for (the index line, level 0)
#   read_when: one line, when to read it
#   related:   [other.md, ...], each must resolve next to the doc
FRONT_MATTER_RE = re.compile(r"\A---\n(.*?)\n---\n", re.S)
REQUIRED_LEVEL_KEYS = ("purpose", "read_when")


def front_matter(text: str) -> dict:
    m = FRONT_MATTER_RE.match(text)
    out = {}
    if m:
        for line in m.group(1).split("\n"):
            k, sep, v = line.partition(":")
            if sep and not line.startswith((" ", "\t")):
                out[k.strip()] = v.strip()
    return out


def check_front_matter(root: str, rel: str, text: str) -> list[str]:
    meta, problems = front_matter(text), []
    for k in REQUIRED_LEVEL_KEYS:
        if not meta.get(k):
            problems.append(f"front matter lacks `{k}:` (a doc with anchors states "
                            "its purpose and when to read it)")
    if "related" in meta and not meta["related"]:
        problems.append("front matter `related:` is empty; write it on one line as "
                        "[a.md, b.md]")
    related = meta.get("related", "").strip("[] ")
    for name in filter(None, (r.strip() for r in related.split(","))):
        if not os.path.exists(os.path.normpath(os.path.join(root, os.path.dirname(rel), name))):
            problems.append(f"front matter `related:` names {name}, which does not exist")
    return problems


def anchored_docs(root: str) -> list:
    docs = []
    for rel in tracked_docs(root):
        if not rel.endswith(".md"):
            continue
        try:
            with open(os.path.join(root, rel), encoding="utf-8") as fh:
                text = fh.read()
        except (OSError, UnicodeDecodeError):
            continue
        text = text.replace("\r\n", "\n")
        if (ANCHOR_BLOCK_RE.search(text) or LOOSE_BLOCK_RE.search(text)
                or DIAGRAM_CLAIM_RE.search(text)):
            docs.append((rel, text))
    return docs


def fix_doc_text(index, text: str) -> str:
    """Rewrite what follows from the code: `cases:` lists and the arrows of a
    diagram that declares `%% transitions:`. Anything else is left alone."""
    def fix_block(block):
        lines = []
        for line in block.group(0).split("\n"):
            m = re.match(r"(\s*cases:\s*)([^=]+?)(\s*=\s*)(.*)$", line)
            if m:
                cases, err = index.enum(m.group(2).strip())
                if not err:
                    line = f"{m.group(1)}{m.group(2)}{m.group(3)}{' '.join(cases)}"
            lines.append(line)
        return "\n".join(lines)
    text = ANCHOR_BLOCK_RE.sub(fix_block, text)

    def fix_diagram(diagram):
        body = diagram.group(1)
        claim = re.search(r"^\s*%%\s*transitions\s*:\s*(\S+)\s*$", body, re.M)
        if not claim:
            return diagram.group(0)
        pairs, err = index.transitions(claim.group(1))
        cases, _ = index.enum(claim.group(1).rpartition(".")[0])
        if err or not cases:
            return diagram.group(0)
        order = {c: i for i, c in enumerate(cases)}
        lines, seen, last_edge, indent = [], set(), None, "    "
        for line in body.rstrip("\n").split("\n"):
            m = re.match(r"(\s*)(\w+)\s*-->\s*(\w+)", line)
            if m:
                indent = m.group(1) or indent
                if (m.group(2), m.group(3)) not in pairs:
                    continue  # an edge the code no longer allows
                seen.add((m.group(2), m.group(3)))
                last_edge = len(lines)
            lines.append(line)  # labels, notes and state lines stay where they were
        missing = [f"{indent}{a} --> {b}" for a, b in
                   sorted(pairs - seen, key=lambda p: (order.get(p[0], 99), order.get(p[1], 99)))]
        at = len(lines) if last_edge is None else last_edge + 1
        lines[at:at] = missing
        return "```mermaid\n" + "\n".join(lines) + "\n```"
    return MERMAID_RE.sub(fix_diagram, text)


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


# --- Coverage: every model type is named in the domain model --------------
#
# A reducer, or a state enum on a critical path, that domain-model.md does not
# anchor is a model nobody has described. Types that predate this rule are in
# the baseline under `unmodelled_types`; a new one fails, and `--fix` adds a
# stub entry for it that CI rejects until someone writes the description.

DOMAIN_MODEL_DOC = "docs/architecture/domain-model.md"
CRITICAL_STATE_DIRS = (
    "Palace/Accounts/", "Palace/Audiobooks/", "Palace/Book/", "Palace/Holds/",
    "Palace/MyBooks/", "Palace/Network/", "Palace/Reader2/", "Palace/SignInLogic/",
    "Palace/Packages/PalaceAuth/", "Palace/Packages/PalaceBookModel/",
    "Palace/Packages/PalaceBookRegistry/", "Palace/Packages/PalaceDownloads/",
)
STUB_MARKER = "STUB:"


def model_types(index) -> set:
    """Qualified names of every reducer under Palace/ and every `*State` or
    `*Phase` enum declared in a critical-path directory."""
    out = set()
    for d in index.app:
        if d.kind == "extension":
            continue
        name = d.path[-1]
        if "Reducer" in name and d.kind in ("enum", "struct", "class", "actor"):
            out.add(".".join(d.path))
        elif (d.kind == "enum" and re.search(r"(State|Phase)$", name)
              and d.file.startswith(CRITICAL_STATE_DIRS)):
            out.add(".".join(d.path))
    return out


def anchored_names(text: str) -> set:
    names = set()
    for block in ANCHOR_BLOCK_RE.finditer(text):
        anchors, _ = parse_anchor_block(block.group(1))
        for kind, name, _ in anchors:
            if kind == "member":
                name = name.rpartition(".")[0]
            if kind != "test" and name:
                names.add(name)
    return names


def is_anchored(qualified: str, names: set) -> bool:
    parts = qualified.split(".")
    return any(parts[-len(n.split(".")):] == n.split(".") for n in names)


def load_unmodelled_baseline(root: str) -> list:
    return read_baseline_file(root).get("unmodelled_types", [])


def check_coverage(root: str, index) -> tuple[list, list]:
    """(new, stale): model types not anchored in the domain model and not
    baselined; baselined types that are now anchored or gone."""
    path = os.path.join(root, DOMAIN_MODEL_DOC)
    if not os.path.exists(path):
        return [], []
    with open(path, encoding="utf-8") as fh:
        text = fh.read()
    names = anchored_names(text)
    # An anchor alone is not a description: the type must also be named in the
    # page's text, so deleting a stub line but keeping its anchor still fails.
    prose = ANCHOR_BLOCK_RE.sub("", text)
    described = set(re.findall(r"`[^`\n]*?([A-Za-z_][A-Za-z0-9_]*)[^`\n]*`", prose))
    described |= {w for span in re.findall(r"`([^`\n]+)`", prose)
                  for w in re.findall(r"[A-Za-z_][A-Za-z0-9_]*", span)}
    unanchored = {t for t in model_types(index)
                  if not (is_anchored(t, names) and t.split(".")[-1] in described)}
    baseline = set(load_unmodelled_baseline(root))
    return sorted(unanchored - baseline), sorted(baseline - unanchored)


def stub_lines(root: str) -> list[str]:
    """`doc:line` for every stub entry left in a doc under docs/."""
    out = []
    for rel in tracked_docs(root):
        if not (rel.startswith("docs/") and rel.endswith(".md")):
            continue
        try:
            with open(os.path.join(root, rel), encoding="utf-8") as fh:
                for n, line in enumerate(fh, 1):
                    if STUB_MARKER in line:
                        out.append(f"{rel}:{n}")
        except (OSError, UnicodeDecodeError):
            continue
    return out


def add_model_stubs(root: str, index, types: list) -> list[str]:
    """Anchor each new model type in the domain model with a stub entry."""
    path = os.path.join(root, DOMAIN_MODEL_DOC)
    with open(path, encoding="utf-8") as fh:
        text = fh.read()
    blocks = list(ANCHOR_BLOCK_RE.finditer(text))
    if not blocks:
        return []
    files = {".".join(d.path): d.file for d in index.app if d.kind != "extension"}
    entries = "".join(
        f"- {STUB_MARKER} `{t}` in `{files.get(t, '?')}`: say what it decides, name "
        "its test, and move this line to its section.\n" for t in types)
    heading = "## Awaiting description\n\n"
    block = blocks[-1]
    anchor_lines = "".join(f"type: {t}\n" for t in types)
    end = block.end(1)
    text = text[:end] + anchor_lines + text[end:]
    if heading in text:
        at = text.index(heading) + len(heading)
        text = text[:at] + entries + text[at:]
    else:
        text = text[:block.start()] + heading + entries + "\n" + text[block.start():]
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(text)
    return [f"added a stub for {t} to {DOMAIN_MODEL_DOC}" for t in types]


# --- Index rows for new docs -------------------------------------------------


def _index_module():
    import importlib.util
    spec = importlib.util.spec_from_file_location(
        "doc_index", os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                  "check-doc-index-complete.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def fix_index_rows(root: str) -> list[str]:
    """Add an index row for each doc its directory index does not name, using
    the doc's `purpose:` line, or a stub when it has none."""
    mod, changes = _index_module(), []
    for prefix, index_rel in sorted(mod.INDEXED.items()):
        if not os.path.isdir(os.path.join(root, prefix)):
            continue
        missing = [p.split(" does not name ", 1)[1]
                   for p in mod.check_dir(root, prefix, index_rel)
                   if " does not name " in p]
        if not missing:
            continue
        index_path = os.path.join(root, index_rel)
        with open(index_path, encoding="utf-8") as fh:
            text = fh.read()
        heading = "## Newly added\n\nMove each row to its section above.\n\n| Doc | What it covers |\n|---|---|\n"
        rows = ""
        for doc in missing:
            with open(os.path.join(root, doc), encoding="utf-8") as fh:
                purpose = front_matter(fh.read()).get("purpose") or (
                    f"{STUB_MARKER} say what this doc covers and when to read it.")
            rel = os.path.relpath(doc, os.path.dirname(index_rel))
            rows += f"| [`{rel}`](./{rel}) | {purpose} |\n"
            changes.append(f"indexed {doc} in {index_rel}")
        if heading in text:
            at = text.index(heading) + len(heading)
            text = text[:at] + rows + text[at:]
        else:
            text = text.rstrip("\n") + "\n\n" + heading + rows
        with open(index_path, "w", encoding="utf-8") as fh:
            fh.write(text)
    return changes


# --- Renames -----------------------------------------------------------------
#
# A clear rename is mechanical: the symbol's declaring file at the base commit
# lost the old name and gained exactly one new name of the same kind. `--fix`
# rewrites the doc for that case only; anything less certain is left to a
# person, with the failure naming the anchor.


def _git(root, *args):
    return subprocess.run(["git", "-C", root, *args], capture_output=True, text=True)


def _decl_names(decls, tests_only=False):
    return {(d.kind, d.path[-1]) for d in decls if d.kind != "extension"}


MEMBER_KIND_RE = re.compile(
    r"\b(func|var|let|init|subscript|typealias|associatedtype|case)\s+"
    r"`?([A-Za-z_][A-Za-z0-9_]*)`?")


def _members_of(decls, type_name):
    """(keyword, name) pairs, so a removed func is only matched to an added func."""
    out = set()
    for d in decls:
        if d.path[-1] == type_name:
            out.update(MEMBER_KIND_RE.findall(d.local))
    return out


def _changed_swift(root: str, base: str) -> list:
    """Swift files that differ between `base` and the working tree. A rename
    can only come from one of these, so nothing else is read."""
    out = _git(root, "diff", "--name-only", base, "--", "*.swift").stdout.split()
    return [f for f in out if os.path.exists(os.path.join(root, f))]


def find_rename(root: str, base: str, kind: str, name: str, changed: list):
    """The new name for `name` when the rename is clear, else None. Clear means
    one changed file lost exactly this name and gained exactly one other name of
    the same kind (for a member: in the same owner type), and no other file
    disagrees."""
    if kind == "member":
        owner, _, leaf = name.rpartition(".")
    elif kind == "test":
        owner, _, method = name.partition(".")
        owner, leaf = (owner, method) if method else ("", owner)
    else:
        owner, leaf = "", name
    owner_simple, leaf_simple = owner.split(".")[-1], leaf.split(".")[-1]
    candidates = set()
    for rel in changed:
        old_text = _git(root, "show", f"{base}:{rel}").stdout
        if not re.search(r"(?<![A-Za-z0-9_])" + re.escape(leaf_simple) + r"(?![A-Za-z0-9_])", old_text):
            continue
        with open(os.path.join(root, rel), encoding="utf-8") as fh:
            new_text = fh.read()
        old_decls, new_decls = scan_swift(old_text, rel), scan_swift(new_text, rel)
        if owner:
            before = _members_of(old_decls, owner_simple)
            after = _members_of(new_decls, owner_simple)
            removed, added = before - after, after - before
            if ({n for _, n in removed} == {leaf_simple} and len(removed) == 1
                    and len(added) == 1 and next(iter(added))[0] == next(iter(removed))[0]):
                candidates.add(next(iter(added))[1])
        else:
            before, after = _decl_names(old_decls), _decl_names(new_decls)
            gone = [k for k, n in before - after if n == leaf_simple]
            removed = [n for k, n in before - after if gone and k == gone[0]]
            added = [n for k, n in after - before if gone and k == gone[0]]
            if gone and removed == [leaf_simple] and len(added) == 1:
                candidates.add(added[0])
    return next(iter(candidates)) if len(candidates) == 1 else None


def _rename_in_doc(text: str, old: str, new: str, owner: str) -> str:
    """Rewrite a renamed symbol only where the doc names code: anchor-block
    lines and backticked spans. Prose and front matter stay as written, so a
    member called `book` does not rewrite the word "book"."""
    word = r"(?<![A-Za-z0-9_])" + re.escape(old) + r"(?![A-Za-z0-9_])"
    if owner:
        word = r"(?<![A-Za-z0-9_])" + re.escape(owner) + r"\." + re.escape(old) + r"(?![A-Za-z0-9_])"
        repl = f"{owner}.{new}"
    else:
        repl = new

    def in_block(block):
        return re.sub(word, repl, block.group(0))

    def in_span(span):
        # A bare `member` span may name something else (a server field, a
        # variable), so only `Owner.member` is rewritten; the caller lists the
        # bare ones for a person to check.
        return "`" + re.sub(word, repl, span.group(1)) + "`"

    text = ANCHOR_BLOCK_RE.sub(in_block, text)
    parts = re.split(r"(```.*?```)", text, flags=re.S)
    for i in range(0, len(parts), 2):  # outside fenced blocks only
        parts[i] = re.sub(r"`([^`\n]+)`", in_span, parts[i])
    return "".join(parts)


def fix_renames(root: str, base: str, index) -> list[str]:
    if _git(root, "rev-parse", "--verify", "-q", base).returncode != 0:
        return []
    docs = anchored_docs(root)
    changed = _changed_swift(root, base) if docs else []
    if not changed:
        return []
    changes = []
    for rel, text in docs:
        fixed = text
        for block in ANCHOR_BLOCK_RE.finditer(text):
            anchors, _ = parse_anchor_block(block.group(1))
            for kind, name, listed in anchors:
                if kind == "cases" or not verify_anchor(index, kind, name, listed):
                    continue
                new = find_rename(root, base, kind, name, changed)
                if kind == "member":
                    owner, _, old = name.rpartition(".")
                elif kind == "test" and "." in name:
                    owner, _, old = name.partition(".")
                else:
                    owner, old = "", name.split(".")[-1]
                if new and new != old:
                    fixed = _rename_in_doc(fixed, old, new, owner)
                    changes.append(f"renamed {name} to {new} in {rel}")
                    if owner and f"`{old}`" in ANCHOR_BLOCK_RE.sub("", fixed):
                        changes.append(f"left `{old}` in {rel} unchanged: check whether "
                                       f"it means {owner}.{old} and edit it by hand")
        if fixed != text:
            with open(os.path.join(root, rel), "w", encoding="utf-8") as fh:
                fh.write(fixed)
    return changes


def write_baseline(root: str, dangling: list, counts: dict, unmodelled=None) -> None:
    if unmodelled is None:
        unmodelled = load_unmodelled_baseline(root)
    out = os.path.join(root, "scripts", BASELINE_NAME)
    with open(out, "w", encoding="utf-8") as fh:
        json.dump(
            {
                "_comment": BASELINE_COMMENT,
                "known_dangling": dangling,
                "line_citations": dict(sorted((d, n) for d, n in counts.items() if n)),
                "unmodelled_types": sorted(unmodelled),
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


def fix_unmodelled_baseline(root: str, stale: list) -> list[str]:
    if not stale:
        return []
    keep = [t for t in load_unmodelled_baseline(root) if t not in stale]
    write_baseline(root, load_baseline(root), load_citation_baseline(root), keep)
    return [f"removed {t} from unmodelled_types (now anchored or gone)" for t in stale]


def fix_anchored_docs(root: str, index) -> list[str]:
    docs = anchored_docs(root)
    if not docs:
        return []
    changes = []
    for rel, text in docs:
        fixed = fix_doc_text(index, text)
        if fixed != text:
            with open(os.path.join(root, rel), "w", encoding="utf-8") as fh:
                fh.write(fixed)
            changes.append(f"rewrote state lists or diagram arrows in {rel} from the code")
    return changes


def _snapshot(root: str, paths) -> dict:
    out = {}
    for rel in paths:
        try:
            with open(os.path.join(root, rel), "rb") as fh:
                out[rel] = fh.read()
        except OSError:
            out[rel] = None
    return out


def stage_fixes(root: str, before: dict, dirty_before: set) -> bool:
    """`git add` each file --fix changed. A file that already had unstaged
    edits is left unstaged, so a commit never takes edits the author did not
    stage; returns False when that happens."""
    after = _snapshot(root, before)
    ok = True
    changed = sorted(p for p in before if before[p] != after[p])
    # `git commit <paths>` runs the hook against a temporary index; staging
    # there would leave the real index holding the old doc, and the next
    # commit would revert the repair.
    index_file = os.environ.get("GIT_INDEX_FILE", "")
    if changed and os.path.basename(index_file).startswith("next-index"):
        print("not staged: this commit names paths, so it uses a temporary index. "
              "Add these files and commit again:")
        for rel in changed:
            print(f"  {rel}")
        return False
    for rel in sorted(p for p in before if before[p] != after[p]):
        if rel in dirty_before:
            print(f"not staged: {rel} had unstaged edits before --fix; review and stage it")
            ok = False
        else:
            _git(root, "add", "--", rel)
            print(f"staged: {rel}")
    return ok


def _baseline_is_inside(root: str) -> bool:
    real_root = os.path.realpath(root)
    real_baseline = os.path.realpath(os.path.join(root, "scripts", BASELINE_NAME))
    return real_baseline.startswith(real_root + os.sep)


def run_fixes(root: str, base: str, index) -> list[str]:
    # The Swift tree does not change during a run, so one index serves every step.
    changes = fix_renames(root, base, index)
    changes += fix_anchored_docs(root, index)
    new_types, stale_types = check_coverage(root, index)
    if new_types:
        changes += add_model_stubs(root, index, new_types)
    changes += fix_unmodelled_baseline(root, stale_types)
    changes += fix_index_rows(root)
    found = find_dangling(root)
    counts = {d: len(h) for d, h in find_line_citations(root).items()}
    changes += fix_baseline(root, found, counts)
    return changes


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
    ap.add_argument("--update-baseline", action="store_true")
    ap.add_argument("--fix", action="store_true",
                    help="apply the mechanical repairs, then run the check; it only "
                         "shrinks baselines, and with --update-baseline the shrink "
                         "is written even when the update then refuses")
    ap.add_argument("--allow-stubs", action="store_true",
                    help="accept stub entries left by --fix (local commits; CI omits it)")
    ap.add_argument("--stage", action="store_true",
                    help="with --fix, git-add the files it changed (the pre-commit hook)")
    ap.add_argument("--base", default="HEAD",
                    help="commit to compare against when --fix looks for renames")
    ap.add_argument("--accept-new", action="store_true",
                    help="allow --update-baseline to ADD entries (it refuses by default)")
    args = ap.parse_args()
    root = os.path.abspath(args.root)

    index = SwiftIndex(root, tracked_paths(root))
    staged_ok = True
    unstaged_swift = (_git(root, "diff", "--name-only", "--", "*.swift").stdout.split()
                      if args.stage else [])
    if args.fix and unstaged_swift:
        # The repairs read the working tree; with unstaged Swift edits they
        # could stage a doc that matches code this commit does not contain.
        print("doc repair skipped: these Swift files have unstaged edits, so the "
              "docs cannot be repaired for this commit alone:")
        for f in unstaged_swift:
            print(f"  {f}")
    elif args.fix and not _baseline_is_inside(root):
        # A fixture that links scripts/ to another checkout would otherwise
        # rewrite that checkout's baseline from the fixture's few docs.
        print("doc repair skipped: scripts/ resolves outside this tree, so --fix "
              "would write another checkout's baseline")
    elif args.fix:
        watched = [p for p in tracked_paths(root)
                   if p.endswith(".md") or p == f"scripts/{BASELINE_NAME}"]
        dirty = set(_git(root, "diff", "--name-only").stdout.split())
        before = _snapshot(root, watched)
        for change in run_fixes(root, args.base, index):
            print(f"fixed: {change}")
        if args.stage:
            staged_ok = stage_fixes(root, before, dirty)

    found = find_dangling(root)
    citations = find_line_citations(root)
    citation_counts = {doc: len(hits) for doc, hits in citations.items()}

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
        unmodelled = None
        if args.accept_new:
            new_types, stale_types = check_coverage(root, index)
            unmodelled = sorted((set(load_unmodelled_baseline(root)) | set(new_types))
                                - set(stale_types))
        write_baseline(root, found, citation_counts, unmodelled)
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

    tracked = tracked_paths(root)
    anchor_problems = check_anchors(root, tracked, index)
    if anchor_problems:
        print("\nA doc's anchors do not match the code. `" + FIX_HINT + "` rewrites "
              "`cases:` lists and `%% transitions:` diagrams from the code and follows "
              "clear renames; edit the rest by hand (a removed type, a test, front matter):\n")
        for problem in anchor_problems:
            print(f"  {problem}")

    new_types, stale_types = check_coverage(root, index)
    if new_types:
        print(f"\nA reducer or critical-path state enum is not anchored in {DOMAIN_MODEL_DOC}. "
              "`" + FIX_HINT + "` adds a stub entry; then describe it:\n")
        for t in new_types:
            print(f"  {t}")
    if stale_types:
        print("\nThese types are anchored or gone; run `" + FIX_HINT + "` to drop them "
              f"from unmodelled_types in scripts/{BASELINE_NAME}:\n")
        for t in stale_types:
            print(f"  {t}")

    stubs = [] if args.allow_stubs else stub_lines(root)
    if stubs:
        print(f"\nStub entries left by --fix need a description before merge "
              f"(replace each `{STUB_MARKER}` line):\n")
        for where in stubs:
            print(f"  {where}")

    failed = bool(new or stale or grown or shrunk or anchor_problems
                  or new_types or stale_types or stubs or not staged_ok)
    if failed:
        print("\nMechanical repairs: `" + FIX_HINT + "`. It does not write prose; "
              "anything it leaves is listed above with the doc to edit.")
        return 1
    print(f"doc references resolve ({len(baseline)} baselined, 0 new; "
          f"{sum(citation_counts.values())} line citations, 0 new; anchors hold; "
          f"{len(load_unmodelled_baseline(root))} model types baselined, 0 new)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
