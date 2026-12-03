#!/usr/bin/env python3
"""
Test quality linter for Palace iOS.

Scans test files for common fluff patterns and reports them.
Run as a pre-commit check or CI gate to prevent low-quality tests.

Usage:
    python3 scripts/lint-test-quality.py [--fix] [--file PATH]
    python3 scripts/lint-test-quality.py --changed [BASE]   # CI diff gate
    python3 scripts/lint-test-quality.py --diff <PATH|->     # diff from file/stdin

    --fix      Show suggested replacements (does not auto-apply)
    --file     Lint a single file instead of all PalaceTests/
    --changed  DIFF-SCOPED gate: flag NEW parallel-clone-starvation
               deadline-poll waits (STARVE-001), raw sleeps (FLAKE-001),
               assertions on a literal or self-comparisons (FLUFF-005/006) and
               XCTSkip built without `throw` (SKIP-001) on lines this PR ADDS
               vs BASE (default origin/develop). Scoped to added lines so it
               never chokes on legacy occurrences. Wired into tooling-checks.yml.
    --diff     Same gate, reading a pre-computed unified diff (file path or `-`
               for stdin) instead of shelling out to git.
    --quiet    Suppress the "no violations" success line (diff modes only).
"""

import re
import os
import sys
from collections import Counter
from dataclasses import dataclass
from typing import List, Optional

@dataclass
class Violation:
    file: str
    line: int
    method: str
    rule: str
    detail: str

FLUFF_PATTERNS = [
    # Pattern: set property then assert it
    (r'(\w+)\.(\w+)\s*=\s*(.+)\n\s*XCTAssert\w+\(\1\.\2',
     "FLUFF-001: Property set-then-assert. Tests Swift's property system, not your code."),

    # Pattern: toggle bool then assert
    (r'(\w+)\.(\w+)\s*=\s*true\n\s*XCTAssertTrue\(\1\.\2\)',
     "FLUFF-002: Bool toggle assertion. Will never fail unless Swift breaks."),

    # Pattern: assert non-nil on constructor
    (r'let \w+ = \w+\([^)]*\)\s*\n\s*XCTAssertNotNil\(',
     "FLUFF-003: Constructor non-nil check. Swift guarantees non-optional init returns non-nil."),

    # Pattern: enum raw value assertion
    (r'XCTAssertEqual\(\w+\.\w+\.rawValue,\s*["\d]',
     "FLUFF-004: Enum raw value assertion. Tests the enum definition, not behavior."),

    # Pattern: an assertion on a literal. `XCTAssertTrue(true)` /
    # `XCTAssertFalse(false)` / `XCTAssertEqual(1, 1)` cannot fail, so the test
    # reports green having proven nothing — and still counts toward coverage.
    #
    # This is the shape that hides behind a `#else` arm or a `guard let ... else`
    # escape: the file looks like coverage in the tree and in the numbers, and is
    # vacuous in that configuration. Found 2026-08-18 in
    # PalaceTests/LCP/LCPAudiobooksTests.swift (34 instances on a DRM path) by a
    # reviewer, while this linter reported the file clean — 76 across 14 files
    # corpus-wide. CLAUDE.md bans assertions "mathematically guaranteed to pass";
    # nothing enforced it until now.
    #
    # A deliberate no-op needs `XCTSkip` (which reports as skipped) or
    # `// lint-ignore: FLUFF-005` with a reason — not a green assertion.
    (r'XCTAssert(?:True\(\s*true\s*[,)]|False\(\s*false\s*[,)])',
     "FLUFF-005: Assertion on a literal. Cannot fail; reports green having proven "
     "nothing. Use XCTSkip for a deliberate no-op, or assert the real behavior."),

    (r'XCTAssertEqual\(\s*(\w+)\s*,\s*\1\s*[,)]',
     "FLUFF-006: Self-comparison (XCTAssertEqual(x, x)). Always passes."),
]

# Methods/calls that act as assertions (raise XCTFail on failure). The linter
# treats any of these the same as a direct XCTAssert call when counting whether
# a test has *any* failable expectations. Keeping this in one place avoids
# false MISSING-001 on tests that fail via helpers (ContractSnapshot, the
# drainMainQueue family) instead of bare XCTAssert calls.
ASSERTION_EQUIVALENT_PATTERN = re.compile(
    r'XCTAssert'                       # All XCTAssert* variants
    r'|XCTFail\b'                      # Direct fail
    r'|wait\(for:'                     # Expectation wait (fails on timeout)
    r'|fulfillment\(of:'               # async-aware expectation wait
    r'|waitForExpectations\('          # fails on timeout like wait(for:)
    r'|ContractSnapshot\.assert'       # CallLog + JSON snapshot (Contract/)
    r'|drainMainQueue\b'               # XCTestCase+drainMainQueue helper
    r'|awaitCondition\b'               # Sync-predicate poll helper
    r'|awaitConditionAsync\b'          # Async-predicate poll helper
    # Custom assertion helpers — any `assert<Word>(` (capitalized first
    # letter after the prefix) or `.assert<Word>(` method call. Catches
    # `assertValidationSuccess(...)`, `f.assertText(...)`,
    # `f.assertContainsText(...)`, etc. without also matching Swift's
    # bare `assert(condition, _:)` (lowercase next char). Misses tests
    # that route through helpers with no `assert` prefix — those should
    # rename their helper to `assertX` or add the helper here.
    r'|(?<![\w])assert[A-Z]\w*\('
    r'|\.assert[A-Z]\w*\('
)

# Flake patterns. Hard-blocking in verify-pr.sh. Each entry is
# (regex, rule_text, dotall_flag). Allow-listing is per-line via a
# `// FLAKE-NNN-OK: <reason>` comment on the matched line — keeps rare
# legitimate cases (integration tests, large-corpus loads) explicit instead
# of relying on a global SKIP list.
FLAKE_PATTERNS = [
    # Raw sleep in test bodies. Thread.sleep / usleep / nanosleep / bare sleep().
    # Fixed-delay waits — first thing that breaks under CI contention.
    #
    # KNOWN GAP — Task.sleep(nanoseconds:) and Task.sleep(for:) are the
    # Swift-Concurrency equivalent of Thread.sleep and ARE the same flake
    # pattern, but detecting them without false-flagging the polling helper
    # (XCTestCase+drainMainQueue.swift's `Task.sleep(nanoseconds:
    # UInt64(pollInterval * 1e9))`) and the deliberate timing-simulation
    # mocks under PalaceTests/Mocks/ (CatalogAPIMock, CatalogRepositoryMock,
    # NetworkClientMock — `try await Task.sleep(nanoseconds: UInt64(delay
    # * 1e9))`) requires a separate FLAKE-004 rule with file-scope allow-
    # listing. Not covered by this rule yet.
    (r'\b(Thread\.sleep|usleep|nanosleep)\b|(?<![\w.])sleep\(\s*\d',
     "FLAKE-001: Raw sleep in test. Replace with a deterministic Task-join seam "
     "(retain the fire-and-forget Task under an XCTest gate and await its handle — "
     "e.g. AccountsManager._awaitAllCrawlTasksForTesting) or drainMainQueue / "
     "awaitCondition. Do NOT reach for a fixed-timeout XCTestExpectation — that is "
     "the deadline-poll shape that starves under parallel sim clones (see STARVE-001).",
     False),

    # asyncAfter used as sleep-disguised-as-expectation. Matches an
    # `asyncAfter` whose closure body is *only* `<expectation>.fulfill()`.
    # That's the banned pattern from CLAUDE.md — fixed delay that fails
    # under load. CLAUDE.md: "never use sleep/delay waits, always use
    # XCTestExpectation". XCTestCase+drainMainQueue.swift is the migration.
    # `.*?` (non-greedy) is needed because the deadline arg contains nested
    # parens — `.now() + 0.5` — and `[^)]+` chokes on the inner `.now()`.
    # NOTE: per-line allow-list (FLAKE-002-OK) is NOT supported for this
    # rule because the multi-line DOTALL match resolves to the opening
    # `asyncAfter(` line where a comment is unreliable. Migration is
    # mandatory for any FLAKE-002 hit — there is no legitimate sleep-as-
    # expectation case (that's the whole point of the rule).
    (r'asyncAfter\(deadline:.*?\)\s*\{\s*\w+\.fulfill\(\s*\)\s*\}',
     "FLAKE-002: asyncAfter used as sleep-disguised-as-expectation. Use drainMainQueue or awaitCondition. (No allow-list — migration is mandatory.)",
     True),

    # Timeouts >= 15s. Almost always symptomatic of FLAKE-002 or hidden
    # real-I/O. The 15s floor is empirical: large-corpus tests, integration
    # tests, and a few coldstart paths legitimately need >=15s — allow-list
    # those with `// FLAKE-003-OK: <reason>` on the same line.
    (r'timeout:\s*(\d{2,}\.?\d*)',
     "FLAKE-003: Timeout >= 15s. Symptomatic of FLAKE-002 or real-I/O leak. "
     "Allow with `// FLAKE-003-OK: <reason>` if integration-test scoped.",
     False),
]

# Per-rule allow-list comment regex. A line carrying its rule's comment
# suppresses the violation on that line only (or, for MISSING-001, anywhere
# in the test body). Keep the allow-list comment self-documenting:
#
#     // FLAKE-001-OK: NetworkRetryTests exercises real retry-backoff timing;
#     //               the 50ms Thread.sleep is intentional, not a flake.
#     // MISSING-001-OK: crash-guard — passes if `setProblemDocument(nil:)`
#     //                 doesn't deref-nil. No state to assert on.
ALLOWLIST_COMMENT_RE = {
    'FLAKE-001': re.compile(r'//\s*FLAKE-001-OK'),
    'FLAKE-002': re.compile(r'//\s*FLAKE-002-OK'),
    'FLAKE-003': re.compile(r'//\s*FLAKE-003-OK'),
    'MISSING-001': re.compile(r'//\s*MISSING-001-OK'),
    'STARVE-001': re.compile(r'//\s*STARVE-001-OK'),
}

# ---------------------------------------------------------------------------
# STARVE-001 — parallel-clone deadline-poll starvation (DIFF-SCOPED ONLY).
#
# The recurrence class `parallel-clone-starvation`
# (docs/regressions/recurrence-classes.md): a test that waits on
# fire-and-forget async via a FIXED wall-clock deadline
# (`wait(for:timeout:)`, `fulfillment(of:timeout:)`,
# `waitForExpectations(timeout:)`) loses the CPU race under 2+ parallel sim
# clones on the CI macOS runner and fails all 3 `-retry-tests-on-failure`
# iterations, because the load persists across iterations. Fixed in #1319/#1321
# by replacing the deadline poll with a deterministic Task-join seam (retain the
# fire-and-forget Task under an XCTest gate, expose `_await…ForTesting() async`,
# await the handle). Real seams to model new code on:
#   * AccountsManager._awaitAllCrawlTasksForTesting()
#   * CatalogRepository._awaitAllBackgroundRefreshesForTesting()
#   * TokenRefreshInterceptor._awaitAuthDispatchForTesting()
#
# CRITICAL SCOPING: this rule runs ONLY over ADDED lines in a diff, NEVER over a
# full-tree scan. There are ~675 legacy deadline-poll occurrences in PalaceTests;
# flagging them all would wall the board red and destroy the signal (green-board
# contract). We gate reintroduction on NEW lines only — legacy debt is migrated
# separately, not by this linter.
#
# Per-line escape hatch: `// STARVE-001-OK: <reason>` on the matched line (for a
# genuinely bounded expectation that is NOT waiting on fire-and-forget async —
# e.g. an integration test with a real, cancellable I/O bound).
STARVE_PATTERNS = [
    re.compile(r'\bwait\(for:'),
    re.compile(r'\bfulfillment\(of:'),
    re.compile(r'\bwaitForExpectations\(\s*timeout:'),
]

STARVE_DETAIL = (
    "STARVE-001: NEW fixed-deadline wait on async work — starves under parallel "
    "sim clones and fails all 3 CI retries (recurrence class "
    "`parallel-clone-starvation`, docs/regressions/recurrence-classes.md). Replace "
    "the wall-clock deadline with a deterministic Task-join seam: retain the "
    "fire-and-forget Task in an XCTest-gated array (guard on "
    "ProcessInfo.processInfo.environment[\"XCTestConfigurationFilePath\"] != nil), "
    "expose `_await…ForTesting() async`, and await THAT. Model on "
    "AccountsManager._awaitAllCrawlTasksForTesting / "
    "CatalogRepository._awaitAllBackgroundRefreshesForTesting / "
    "TokenRefreshInterceptor._awaitAuthDispatchForTesting. If this wait is on a "
    "genuinely bounded/cancellable dependency (not fire-and-forget), annotate the "
    "line with `// STARVE-001-OK: <reason>`."
)


def _is_test_swift(path: str) -> bool:
    """True for a Swift file under the test target. Scoped to `PalaceTests/`
    (where all XCTest lives) so the diff gate never trips on production code
    that happens to contain a matching token."""
    return path.endswith('.swift') and (
        path.startswith('PalaceTests/') or '/PalaceTests/' in path
    )


class _AddedLine:
    __slots__ = ('path', 'line_no', 'text')

    def __init__(self, path: str, line_no: int, text: str):
        self.path = path
        self.line_no = line_no
        self.text = text


def parse_added_lines(diff_text: str) -> List["_AddedLine"]:
    """Parse a unified diff and return the ADDED lines (post-image `+` lines,
    excluding the `+++` file header) with their post-image line numbers.

    Self-contained (no dependency on the detector-lib hunk parser) so
    lint-test-quality.py stays a standalone script. Context (` `) and removed
    (`-`) lines are intentionally ignored — STARVE-001 fires only on genuinely
    NEW code, so a pre-existing deadline-poll appearing as diff context never
    trips it.
    """
    added: List[_AddedLine] = []
    cur_path = None
    new_lineno = 0
    hunk_re = re.compile(r'^@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@')
    for raw in diff_text.split('\n'):
        if raw.startswith('+++ '):
            # `+++ b/path` (or `+++ path`, or `/dev/null` for a deletion).
            p = raw[4:].strip()
            if p == '/dev/null':
                cur_path = None
            else:
                if p.startswith('b/'):
                    p = p[2:]
                cur_path = p
            continue
        if raw.startswith('--- '):
            continue
        m = hunk_re.match(raw)
        if m:
            new_lineno = int(m.group(1))
            continue
        if raw.startswith('+'):
            if cur_path is not None:
                added.append(_AddedLine(cur_path, new_lineno, raw[1:]))
            new_lineno += 1
        elif raw.startswith('-'):
            # Removed line: does not advance the post-image counter.
            continue
        elif raw.startswith(' '):
            new_lineno += 1
        # Any other line (diff/index/@@-less) leaves the counter alone.
    return added


# A deadline wait reduced to the pair that identifies it: the expectations it
# waits on and the timeout it allows. `wait(for:timeout:)` and
# `fulfillment(of:timeout:)` are the same wait spelled for a sync and an async
# caller, so they normalize to the same signature; `waitForExpectations` names
# no expectations and gets a placeholder, which deliberately matches only
# another `waitForExpectations`.
_WAIT_SIGNATURE_RE = re.compile(
    r'\bwait\(for:\s*(?P<exps_sync>\[[^\]]*\])\s*,\s*timeout:\s*(?P<to_sync>[\w.]+)'
    r'|\bfulfillment\(of:\s*(?P<exps_async>\[[^\]]*\])\s*,\s*timeout:\s*(?P<to_async>[\w.]+)'
    r'|\bwaitForExpectations\(\s*timeout:\s*(?P<to_bare>[\w.]+)'
)


def _wait_signature(text: str):
    """The (expectations, timeout) pair a deadline wait is waiting on, or None."""
    m = _WAIT_SIGNATURE_RE.search(text)
    if not m:
        return None
    exps = m.group('exps_sync') or m.group('exps_async') or '<unnamed>'
    timeout = m.group('to_sync') or m.group('to_async') or m.group('to_bare')
    return (re.sub(r'\s+', '', exps), timeout)


def lint_starvation_diff(diff_text: str) -> List[Violation]:
    """DIFF-SCOPED STARVE-001 scan: flag NEW deadline-poll waits on added lines
    of changed test files. Never scans the full tree (see the module note).

    A wait that the same hunk also REMOVES, on the same expectations and the
    same timeout, is not new — it is the pre-existing wait respelled, which is
    what making an enclosing test `async` forces (`wait(for:)` is unavailable
    there, so it becomes `await fulfillment(of:)`). Flagging that would report
    a starvation exposure the diff did not add, against the rule's own scoping
    note: STARVE-001 fires on genuinely NEW code. Matching is per hunk and
    consumes one removal per added line, so converting one wait does not excuse
    four new ones beside it.
    """
    findings: List[Violation] = []
    for path, added, removed in _parse_hunks(diff_text):
        if not _is_test_swift(path):
            continue
        converted = Counter(
            sig for sig in (_wait_signature(t) for t in removed) if sig
        )
        for al in added:
            stripped = al.text.strip()
            if stripped.startswith('//'):
                continue
            if ALLOWLIST_COMMENT_RE['STARVE-001'].search(al.text):
                continue
            if not any(pat.search(al.text) for pat in STARVE_PATTERNS):
                continue
            sig = _wait_signature(al.text)
            # `waitForExpectations` names no expectations, so a conversion from
            # it is matched on the timeout alone.
            bare = ('<unnamed>', sig[1]) if sig else None
            if sig and converted[sig] > 0:
                converted[sig] -= 1
                continue
            if bare and converted[bare] > 0:
                converted[bare] -= 1
                continue
            findings.append(Violation(
                file=al.path,
                line=al.line_no,
                method='<added line>',
                rule='STARVE-001',
                detail=STARVE_DETAIL,
            ))
    return findings


def _parse_hunks(diff_text: str):
    """Yield `(path, added, removed)` per diff hunk.

    `added` holds `_AddedLine`s with post-image line numbers, `removed` the raw
    text of the `-` lines. Per-hunk grouping is what lets an added line be
    matched against the removal it replaced.
    """
    hunk_re = re.compile(r'^@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@')
    cur_path = None
    new_lineno = 0
    added: List[_AddedLine] = []
    removed: List[str] = []

    def flush():
        if cur_path is not None and (added or removed):
            yield_value = (cur_path, list(added), list(removed))
            added.clear()
            removed.clear()
            return yield_value
        added.clear()
        removed.clear()
        return None

    for raw in diff_text.split('\n'):
        if raw.startswith('+++ '):
            out = flush()
            if out:
                yield out
            p = raw[4:].strip()
            if p == '/dev/null':
                cur_path = None
            else:
                cur_path = p[2:] if p.startswith('b/') else p
            continue
        if raw.startswith('--- '):
            continue
        m = hunk_re.match(raw)
        if m:
            out = flush()
            if out:
                yield out
            new_lineno = int(m.group(1))
            continue
        if raw.startswith('+'):
            if cur_path is not None:
                added.append(_AddedLine(cur_path, new_lineno, raw[1:]))
            new_lineno += 1
        elif raw.startswith('-'):
            removed.append(raw[1:])
        elif raw.startswith(' '):
            new_lineno += 1
    out = flush()
    if out:
        yield out


# ---------------------------------------------------------------------------
# Added-line rules for the diff gate. The whole-tree scan below knows FLAKE-001,
# FLUFF-005 and FLUFF-006 too, but only verify-pr.sh runs it; the diff gate is
# what CI runs (flake-lint), so these rules apply there to ADDED lines of test
# files, with the same escapes: `// FLAKE-001-OK: <reason>` on the line, and
# `// lint-ignore: <RULE>` on the line or the line above.
#
# SKIP-001: `XCTSkip(...)` is an Error. Built without `throw`, it is discarded
# and the test runs on and passes, so a "skip" reads as green coverage.
SKIP_001_CALL_RE = re.compile(r'(?<![\w.])XCTSkip\(')
SKIP_001_THROWN_RE = re.compile(r'\bthrow\s+$')
SKIP_001_DETAIL = (
    "SKIP-001: `XCTSkip(...)` built without `throw`. The error is discarded and the "
    "test runs on and passes. Write `throw XCTSkip(...)`, or `try XCTSkipIf(...)`."
)


def _rule_pattern(table, rule_id: str):
    for entry in table:
        if entry[1].startswith(rule_id + ':'):
            return re.compile(entry[0]), entry[1]
    raise KeyError(rule_id)


_ADDED_LINE_RULES = [
    ('FLAKE-001',) + _rule_pattern(FLAKE_PATTERNS, 'FLAKE-001'),
    ('FLUFF-005',) + _rule_pattern(FLUFF_PATTERNS, 'FLUFF-005'),
    ('FLUFF-006',) + _rule_pattern(FLUFF_PATTERNS, 'FLUFF-006'),
]


def _added_lines_with_previous(diff_text: str):
    """Yield `(path, post-image line number, text, previous line text)` for each
    added line. The previous line is the one above it in the new file (added or
    context), which is where a `// lint-ignore:` marker may sit."""
    hunk_re = re.compile(r'^@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@')
    path, line_no, previous = None, 0, ''
    for raw in diff_text.split('\n'):
        if raw.startswith('+++ '):
            p = raw[4:].strip()
            path = None if p == '/dev/null' else (p[2:] if p.startswith('b/') else p)
            previous = ''
            continue
        if raw.startswith('--- '):
            continue
        m = hunk_re.match(raw)
        if m:
            line_no, previous = int(m.group(1)), ''
            continue
        if raw.startswith('+'):
            if path is not None:
                yield path, line_no, raw[1:], previous
            previous, line_no = raw[1:], line_no + 1
        elif raw.startswith(' '):
            previous, line_no = raw[1:], line_no + 1


def lint_added_line_rules(diff_text: str) -> List[Violation]:
    """FLAKE-001, FLUFF-005, FLUFF-006 and SKIP-001 on added test-file lines."""
    findings: List[Violation] = []
    for path, line_no, text, previous in _added_lines_with_previous(diff_text):
        if not _is_test_swift(path) or text.strip().startswith('//'):
            continue
        code = text.split('//', 1)[0]
        hits = []
        for rule_id, rx, detail in _ADDED_LINE_RULES:
            if rx.search(code):
                hits.append((rule_id, detail))
        for m in SKIP_001_CALL_RE.finditer(code):
            if not SKIP_001_THROWN_RE.search(code[:m.start()]):
                hits.append(('SKIP-001', SKIP_001_DETAIL))
                break
        for rule_id, detail in hits:
            if rule_id in ALLOWLIST_COMMENT_RE and ALLOWLIST_COMMENT_RE[rule_id].search(text):
                continue
            if line_has_lint_ignore([previous, text], 2, rule_id):
                continue
            findings.append(Violation(file=path, line=line_no, method='<added line>',
                                      rule=rule_id, detail=detail))
    return findings


def _git_diff(base: str) -> str:
    """Compute the unified diff of the current checkout vs `base`, scoped to the
    test target. Tries three-dot (merge-base, correct for PRs) first, falling
    back to two-dot for shallow/edge checkouts where the merge-base is absent."""
    import subprocess
    for spec in (f'{base}...HEAD', base):
        try:
            out = subprocess.run(
                ['git', 'diff', spec, '--', 'PalaceTests'],
                capture_output=True, text=True, check=True,
            )
            return out.stdout
        except subprocess.CalledProcessError:
            continue
    return ''


def uncommitted_test_files() -> Optional[List[str]]:
    """Test files modified or untracked in the working tree.

    Returns `[]` for a clean tree and `None` when the question could not be
    answered (git missing, locked index, non-zero exit). Those two are NOT the
    same and must not render the same: `[]` means "nothing unscanned", `None`
    means "unknown whether anything is unscanned", and collapsing them is the
    §7 refusal-renders-as-success shape this function exists to close.

    `_git_diff` is HEAD-based, so anything not committed is invisible to it and
    the gate reports a clean scan over work it never read. The pass is true for
    what was scanned and false for what the author is actually holding.

    Measured cost of not saying so: three consecutive edit-and-recheck rounds on
    2026-09-29, each reporting the same stale finding, because every fix was in
    the working tree while the scan read HEAD. The same idiom is in
    `verify-pr.sh` and `check-doc-hygiene.sh`.

    Parsing uses `--porcelain -z`. Porcelain v1 QUOTES any path containing a
    space or non-ASCII byte (`"PalaceTests/Spaced Probe.swift"`), so newline
    parsing drops exactly the paths hardest to notice missing. `-z` never
    quotes. Note the rename field order flips under `-z`: `XY new\0orig\0`,
    so the record itself is already the new path.
    """
    import subprocess
    try:
        out = subprocess.run(
            ['git', 'status', '--porcelain', '-z', '--', 'PalaceTests'],
            capture_output=True, text=True, check=True,
        )
    except (subprocess.CalledProcessError, FileNotFoundError, OSError):
        return None
    files = []
    records = [r for r in out.stdout.split('\0') if r]
    skip_next = False
    for rec in records:
        if skip_next:                    # the `orig` half of a -z rename pair
            skip_next = False
            continue
        if len(rec) < 4:
            continue
        status, path = rec[:2], rec[3:]
        if status[0] in ('R', 'C'):      # `XY new\0orig\0` — consume the orig
            skip_next = True
        if path.endswith('.swift'):
            files.append(path)
    return files


_UNCOMMITTED_SENTINEL_CHECKED = False


def run_diff_gate(diff_text: str, quiet: bool = False,
                  uncommitted=None) -> int:
    """Run the diff-scoped gate (STARVE-001 plus the added-line rules) over
    `diff_text`; print findings and return the process exit code (1 on any hit,
    else 0)."""
    findings = lint_starvation_diff(diff_text)
    other = lint_added_line_rules(diff_text)
    # Three states, deliberately distinct: a list of names (dirty), an empty
    # list (clean), and None (could not determine). Rendering the third as the
    # second is the failure this gate is about.
    undetermined = uncommitted is None and _UNCOMMITTED_SENTINEL_CHECKED
    pending = list(uncommitted) if uncommitted else []
    if not findings and not other:
        if not quiet:
            if pending:
                print("STARVE-001: no new deadline-poll waits in COMMITTED test "
                      f"files — {len(pending)} uncommitted file(s) were NOT scanned:")
                for f in pending[:10]:
                    print(f"    {f}")
                if len(pending) > 10:
                    print(f"    ... and {len(pending) - 10} more")
                print("  The scan reads `git diff <base>...HEAD`. Commit, then re-run.")
            elif undetermined:
                print("STARVE-001: no new deadline-poll waits in COMMITTED test "
                      "files — could NOT determine whether uncommitted test "
                      "files exist (`git status` failed).")
                print("  This is not a clean tree; it is an unanswered question.")
            else:
                print("STARVE-001: no new deadline-poll waits in changed test files.")
            print("FLAKE-001, FLUFF-005, FLUFF-006, SKIP-001: no new findings on "
                  "added test lines.")
        return 0
    if pending:
        print(f"  NOTE: {len(pending)} uncommitted test file(s) were NOT scanned; "
              "the lines below are HEAD's, not your working tree's.")
    elif undetermined:
        print("  NOTE: could NOT determine whether uncommitted test files exist "
              "(`git status` failed); the lines below are HEAD's.")
    if findings:
        print(f"STARVE-001: {len(findings)} new deadline-poll wait(s) in changed test files:")
        print("=" * 70)
        for v in findings:
            print(f"  {v.file}:{v.line} — {v.rule}")
        print()
        print(findings[0].detail)
    by_rule = {}
    for v in other:
        by_rule.setdefault(v.rule, []).append(v)
    for rule, hits in by_rule.items():
        print(f"{rule}: {len(hits)} new finding(s) on added test lines:")
        for v in hits:
            print(f"  {v.file}:{v.line} — {v.rule}")
        print(f"  {hits[0].detail}")
    return 1

# Generic line-level lint-ignore marker. A line carrying
#   // lint-ignore: FLUFF-003
# (or the line immediately above it carrying the same marker) suppresses the
# named FLUFF rule on that line. Designed for the case where the pattern is
# intentional — e.g. `XCTAssertNotNil(TPPBook(dictionary: brokenDict))` IS
# the assertion: it pins the salvage contract on the failable initializer.
LINT_IGNORE_MARKER_RE = re.compile(r'//\s*lint-ignore:\s*([A-Z]+-\d+(?:\s*,\s*[A-Z]+-\d+)*)')

def line_has_lint_ignore(file_lines: List[str], line_no: int, rule_id: str) -> bool:
    """
    True if `line_no` (1-indexed) or the line immediately above it carries
    a `// lint-ignore: <rule_id>` marker. Multiple rules can be listed
    comma-separated on the same marker.
    """
    if line_no < 1 or line_no > len(file_lines):
        return False
    candidates = [file_lines[line_no - 1]]
    if line_no >= 2:
        candidates.append(file_lines[line_no - 2])
    for line in candidates:
        m = LINT_IGNORE_MARKER_RE.search(line)
        if not m:
            continue
        rules = [r.strip() for r in m.group(1).split(',')]
        if rule_id in rules:
            return True
    return False

# File-level patterns — scanned across the whole file, not just inside
# `func test*` bodies. Helper functions (private) live outside test
# methods but harbor structural test-infrastructure bugs that show up as
# misleading assertion failures inside the tests that call them.

# Files exempt from TIMEOUT-001. Each entry needs a written reason so a
# future reader understands WHY this file is allowlisted instead of
# silently filtering it out.
#
# Keep this list small. Prefer fixing the rule's heuristic (below) to
# catch a loud-via-X pattern over hardcoding an allowlist entry.
# CatalogDomain helpers used to live here — removed once the
# `is_loud_via_xctfail` heuristic was confirmed to catch them.
SILENT_TIMEOUT_ALLOWLIST = {
    "PalaceTests/XCTestCase+drainMainQueue.swift":
        "Canonical implementation — `awaitConditionAsync` is the helper this rule recommends.",
    "PalaceTests/Logging/LogTests.swift":
        "pollForLog returns the polled value; caller asserts on its contents — informative downstream failure.",
    "PalaceTests/Accounts/AccountsManagerStateMachineWiringTests.swift":
        "Wiring suite exercises AccountsManager() instances whose background `loadCatalogs` Task outlives the synchronous test scope. XCTestExpectation `wait(for:)` deadlocks @MainActor async (see feedback_wiring_suite_test_isolation). The `while Date() < deadline` poll in Test 7 (redrive-stale-marker) is the documented escape — exits early on the desired state and the surrounding XCTestExpectation marks pass/fail loudly.",
}

def lint_silent_timeout(content: str, filepath: str) -> List["Violation"]:
    """
    TIMEOUT-001: silent `while Date() < deadline` polling loops in tests.

    The disease: a polling helper that silently `return`s on timeout
    causes the next assertion to read stale values and surface as a
    misleading downstream-assertion failure ("0 != 1") instead of a
    clear "the poll timed out" message. See PR #983 for the rationale +
    PalaceTests/XCTestCase+drainMainQueue.swift `awaitConditionAsync`
    for the recommended replacement.

    Heuristic: flag any `while Date() < deadline` whose enclosing
    function neither (a) ends with an explicit `XCTFail`, nor
    (b) returns Bool back to a loud caller, nor (c) is in the
    allowlist above with a documented reason.
    """
    if filepath in SILENT_TIMEOUT_ALLOWLIST:
        return []

    findings: List[Violation] = []
    # Use a multi-line regex anchored to line start (with optional
    # leading whitespace) to skip the same pattern appearing inside
    # `///` doc comments that describe the anti-pattern. Skipping doc-
    # comments via a separate strip pass risks shifting line numbers in
    # the reported violation — anchoring is simpler.
    for m in re.finditer(r'^\s*while Date\(\) < deadline', content, re.MULTILINE):
        # Look at the surrounding window for indicators of "this helper
        # is actually loud." The pre-window (~300 chars before the
        # match) catches the function signature + any `expectation`
        # declarations that precede the while loop; the post-window
        # (~600 chars after) catches XCTFail/return-condition at the
        # end of the helper body.
        window_start = max(0, m.start() - 300)
        window_end = min(len(content), m.end() + 600)
        window = content[window_start:window_end]

        is_loud_via_xctfail = 'XCTFail(' in window
        # Bool-returning helpers end with `return condition()` or
        # `return predicate()` — caller checks the bool to surface the
        # timeout (XCTAssertTrue(waitForCondition...)) so the loop
        # itself doesn't need XCTFail.
        is_loud_via_bool_return = bool(re.search(r'return\s+(?:condition|predicate)\(\)', window))
        # An outer XCTestExpectation + wait(for:) makes the surrounding
        # test loud even if the inline loop is silent — the expectation
        # never fulfills and the outer wait fires.
        is_loud_via_expectation = ('XCTestExpectation' in window or 'expectation(description:' in window) and 'wait(for:' in window

        if is_loud_via_xctfail or is_loud_via_bool_return or is_loud_via_expectation:
            continue

        line_no = content[:m.start()].count('\n') + 1
        findings.append(Violation(
            file=filepath,
            line=line_no,
            method='<file scope>',
            rule="TIMEOUT-001",
            detail="TIMEOUT-001: silent `while Date() < deadline` polling loop. "
                   "Use `awaitConditionAsync` from PalaceTests/XCTestCase+drainMainQueue.swift — "
                   "fails the test loudly on timeout with accurate file/line attribution. "
                   "If this loop IS intentionally silent, add the file to "
                   "SILENT_TIMEOUT_ALLOWLIST in scripts/lint-test-quality.py with a written reason.",
        ))
    return findings

def find_test_methods(content: str) -> List[dict]:
    """Extract test methods with their bodies and line numbers."""
    methods = []
    for m in re.finditer(r'(func (test\w+)\([^)]*\)[^{]*\{)', content):
        name = m.group(2)
        start_line = content[:m.start()].count('\n') + 1
        start = m.end()

        depth = 1
        i = start
        while i < len(content) and depth > 0:
            if content[i] == '{': depth += 1
            elif content[i] == '}': depth -= 1
            i += 1
        body = content[start:i-1]

        lines = [l.strip() for l in body.split('\n') if l.strip() and not l.strip().startswith('//')]
        # Count assertion-equivalents — XCTAssert*, XCTFail, wait/fulfillment,
        # ContractSnapshot.assert, drainMainQueue, awaitCondition*. Routed
        # through ASSERTION_EQUIVALENT_PATTERN (top of file) so the helper set
        # lives in one place; missing any of these used to flag legitimate
        # helper-based tests as MISSING-001.
        asserts = len(ASSERTION_EQUIVALENT_PATTERN.findall(body))
        has_mock = bool(re.search(r'Mock|mock|stub|Stub', body))
        has_async = bool(re.search(r'await |expectation|fulfillment', body))

        methods.append({
            'name': name,
            'body': body,
            'line': start_line,
            'lines_count': len(lines),
            'assert_count': asserts,
            'has_mock': has_mock,
            'has_async': has_async,
        })
    return methods

def lint_flake_patterns(content: str, filepath: str) -> List[Violation]:
    """
    Scan whole file for FLAKE-* patterns. File-scope (not method-scope) so
    private setup helpers, fixture builders, and async closures captured by
    `Task { ... }` blocks are caught alongside test bodies. The matched-line
    text is checked for the per-rule allow-list comment.
    """
    findings: List[Violation] = []
    file_lines = content.split('\n')
    for pattern, rule_text, dotall in FLAKE_PATTERNS:
        flags = re.MULTILINE | (re.DOTALL if dotall else 0)
        for m in re.finditer(pattern, content, flags):
            rule_id = rule_text.split(':')[0]
            line_no = content[:m.start()].count('\n') + 1
            # Skip if the matched line carries the allow-list comment.
            matched_line = file_lines[line_no - 1] if 1 <= line_no <= len(file_lines) else ''
            if ALLOWLIST_COMMENT_RE[rule_id].search(matched_line):
                continue
            # FLAKE-003 floor: rule fires only at >= 15s. The regex grabs
            # 2+ digit timeouts (10..); filter the 10..14 second cases out
            # here. Below 10s legitimately means tight expectation, no flake.
            if rule_id == 'FLAKE-003':
                try:
                    val = float(m.group(1))
                    if val < 15.0:
                        continue
                except (IndexError, ValueError):
                    continue
            findings.append(Violation(
                file=filepath,
                line=line_no,
                method='<file scope>',
                rule=rule_id,
                detail=rule_text,
            ))
    return findings

def lint_file(filepath: str) -> List[Violation]:
    """Lint a single test file for quality violations."""
    violations = []

    with open(filepath) as f:
        content = f.read()

    file_lines = content.split('\n')

    # File-level checks (scan the whole file body, not just inside test
    # methods — covers private helpers + inline patterns).
    violations.extend(lint_silent_timeout(content, filepath))
    violations.extend(lint_flake_patterns(content, filepath))

    methods = find_test_methods(content)

    for method in methods:
        body = method['body']

        # Check fluff patterns. Each match's actual line is computed so the
        # `// lint-ignore: FLUFF-NNN` marker can suppress the finding at
        # the exact site (or on the line immediately above). Without this,
        # patterns like `XCTAssertNotNil(TPPBook(dictionary: ...))` that
        # ARE the assertion (registry-salvage guards) can't be exempted.
        for pattern, rule in FLUFF_PATTERNS:
            rule_id = rule.split(':')[0]
            for m in re.finditer(pattern, body):
                # method['line'] is the line of the func declaration; the
                # method body starts on the line immediately below it. Add
                # 1 to convert the body-offset back to a file line. (Off-by-
                # one risk is acceptable — the marker check inspects this
                # line AND the line above, so a 1-line slip is absorbed.)
                body_line_offset = body[:m.start()].count('\n')
                file_line_no = method['line'] + body_line_offset + 1
                if line_has_lint_ignore(file_lines, file_line_no, rule_id):
                    continue
                violations.append(Violation(
                    file=filepath,
                    line=file_line_no,
                    method=method['name'],
                    rule=rule_id,
                    detail=rule,
                ))

        # Check: test with only 1 assertion and < 4 lines of real code
        if method['assert_count'] <= 1 and method['lines_count'] <= 4:
            if not method['has_mock'] and not method['has_async']:
                violations.append(Violation(
                    file=filepath,
                    line=method['line'],
                    method=method['name'],
                    rule="SHALLOW-001",
                    detail="SHALLOW-001: Test has 1 assertion, <4 lines, no mocks/async. Likely too shallow to catch regressions.",
                ))

        # Check: no assertions at all. Authors can opt-out with a
        # `// MISSING-001-OK: <reason>` comment in the test body for
        # legitimate crash-guard tests (where the assertion IS "did not
        # crash"). Forces the reason to be documented inline rather than
        # silently allowed. Only a THROWN XCTSkip exempts the test: a bare
        # `XCTSkip(...)` is discarded and the test passes (SKIP-001).
        if method['assert_count'] == 0 and not re.search(r'\bthrow\s+XCTSkip\(', body):
            if not ALLOWLIST_COMMENT_RE['MISSING-001'].search(body):
                violations.append(Violation(
                    file=filepath,
                    line=method['line'],
                    method=method['name'],
                    rule="MISSING-001",
                    detail="MISSING-001: Test has no assertions. It can never fail.",
                ))

    return violations

def main():
    # DIFF-SCOPED STARVE-001 gate. Runs ONLY the parallel-clone-starvation rule
    # over ADDED lines of changed test files — the CI gate wired into
    # .github/workflows/tooling-checks.yml. Kept as a separate, early-return code
    # path so it never touches the full-tree scan below (which would drown on the
    # ~675 legacy deadline-poll occurrences). Two entry points:
    #   --diff <path|->   parse a unified diff from a file (or `-`/stdin)
    #   --changed [BASE]  compute `git diff BASE...HEAD` (default origin/develop)
    quiet = '--quiet' in sys.argv
    if '--diff' in sys.argv:
        idx = sys.argv.index('--diff')
        src = sys.argv[idx + 1] if idx + 1 < len(sys.argv) else '-'
        diff_text = sys.stdin.read() if src == '-' else open(src).read()
        sys.exit(run_diff_gate(diff_text, quiet=quiet))
    if '--changed' in sys.argv:
        idx = sys.argv.index('--changed')
        nxt = sys.argv[idx + 1] if idx + 1 < len(sys.argv) else ''
        base = nxt if (nxt and not nxt.startswith('-')) else 'origin/develop'
        globals()['_UNCOMMITTED_SENTINEL_CHECKED'] = True
        sys.exit(run_diff_gate(_git_diff(base), quiet=quiet,
                               uncommitted=uncommitted_test_files()))

    fix_mode = '--fix' in sys.argv
    # `--per-file` emits one line per violation: <relpath>:<line>:<rule>
    # That gives verify-pr.sh a machine-parseable per-file view so it can
    # distinguish blocking rules (FLAKE/FLUFF/MISSING/TIMEOUT) from
    # advisory (SHALLOW) when deciding whether to fail this PR.
    per_file_mode = '--per-file' in sys.argv
    single_file = None
    if '--file' in sys.argv:
        idx = sys.argv.index('--file')
        if idx + 1 < len(sys.argv):
            single_file = sys.argv[idx + 1]

    if single_file:
        files = [single_file]
    else:
        files = []
        for root, dirs, fnames in os.walk('PalaceTests'):
            dirs[:] = [d for d in dirs if d not in ('__Snapshots__', '.build')]
            for f in fnames:
                if f.endswith('.swift'):
                    files.append(os.path.join(root, f))

    all_violations = []
    for filepath in sorted(files):
        violations = lint_file(filepath)
        all_violations.extend(violations)

    if per_file_mode:
        # One line per violation. Format: `<relpath>:<line>:<rule>`
        # Designed for `grep` in CI — verify-pr.sh greps for blocking
        # rule prefixes within the changed-file list.
        for v in all_violations:
            print(f"{os.path.relpath(v.file)}:{v.line}:{v.rule}")
        # Exit code mirrors the human-mode exit code so callers can use
        # both modes interchangeably for the pass/fail signal.
        missing = sum(1 for v in all_violations if v.rule.startswith('MISSING'))
        timeout = sum(1 for v in all_violations if v.rule.startswith('TIMEOUT'))
        flake = sum(1 for v in all_violations if v.rule.startswith('FLAKE'))
        sys.exit(1 if (missing or timeout or flake) else 0)

    # Group by rule
    by_rule = {}
    for v in all_violations:
        by_rule.setdefault(v.rule, []).append(v)

    # Report
    if not all_violations:
        print("No test quality violations found.")
        sys.exit(0)

    print(f"Test Quality Report: {len(all_violations)} violations in {len(files)} files")
    print("=" * 70)

    for rule, violations in sorted(by_rule.items()):
        print(f"\n{violations[0].detail}")
        print(f"  Count: {len(violations)}")
        for v in violations[:5]:
            rel_path = os.path.relpath(v.file)
            print(f"    {rel_path}:{v.line} — {v.method}")
        if len(violations) > 5:
            print(f"    ... and {len(violations) - 5} more")

    print(f"\n{'=' * 70}")
    print(f"Total: {len(all_violations)} violations across {len(set(v.file for v in all_violations))} files")

    # Summary by family
    fluff = sum(1 for v in all_violations if v.rule.startswith('FLUFF'))
    shallow = sum(1 for v in all_violations if v.rule.startswith('SHALLOW'))
    missing = sum(1 for v in all_violations if v.rule.startswith('MISSING'))
    timeout = sum(1 for v in all_violations if v.rule.startswith('TIMEOUT'))
    flake = sum(1 for v in all_violations if v.rule.startswith('FLAKE'))
    print(f"  Flake   (blocking — CI-fragile):   {flake}")
    print(f"  Fluff   (should replace):          {fluff}")
    print(f"  Shallow (should deepen):           {shallow}")
    print(f"  Missing (broken — no assertion):   {missing}")
    print(f"  Silent timeouts (CI-flake fuel):   {timeout}")

    if fix_mode:
        print("\n--fix mode: review violations above and replace manually.")
        print("Each fluff test should be replaced 1:1 with a test that exercises")
        print("real logic in the same class (edge case, error path, state transition).")

    # Exit with error on MISSING (broken tests that can never fail), TIMEOUT
    # (silent-timeout polling — PR #983), and FLAKE (raw sleep / asyncAfter
    # as expectation / pathological >=15s timeouts — the actual flake driver
    # behind the CI-flake pandemic this sweep addresses). All three are
    # structural CI-fragility patterns gated against reintroduction.
    if missing > 0 or timeout > 0 or flake > 0:
        sys.exit(1)

    sys.exit(0)

if __name__ == '__main__':
    main()
