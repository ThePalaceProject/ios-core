"""Contract tests for scripts/lint-test-quality.py — with a focus on the
DIFF-SCOPED STARVE-001 rule (recurrence class `parallel-clone-starvation`).

STARVE-001 blocks NEWLY-INTRODUCED fixed-deadline waits on async work
(`fulfillment(of:timeout:)`, `wait(for:timeout:)`, `waitForExpectations(timeout:)`)
because they starve under the 2 parallel sim clones on the CI macOS runner and
fail all 3 `-retry-tests-on-failure` iterations. It runs over ADDED diff lines
ONLY — never the full tree — so it does not wall the board red on the ~675 legacy
occurrences (green-board contract).

The green-board contract (CLAUDE.md "CI/CD reliability" #4) requires BOTH:
  * a violation-path assertion (the rule FIRES on a real violation), AND
  * a CLEAN-DIFF pass assertion (a diff the rule should accept does NOT block).
Both are pinned below, plus scoping guards (context lines, comments, allow-list,
non-test paths) and a regression check that the pre-existing full-scan rules
(MISSING-001 etc.) are untouched and that STARVE-001 never leaks into full-scan.
"""

from __future__ import annotations

import importlib.util
import subprocess
import sys
from pathlib import Path

import pytest

_REPO = Path(__file__).resolve().parents[2]
_SCRIPT = _REPO / "scripts" / "lint-test-quality.py"


# --- module import (hyphenated filename → importlib) ------------------------

def _load_module():
    spec = importlib.util.spec_from_file_location("lint_test_quality", _SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


_LTQ = _load_module()


# --- diff fixtures ----------------------------------------------------------

def _new_file_diff(path: str, added_lines: list[str]) -> str:
    """A unified diff that ADDS `path` as a new file with `added_lines`."""
    body = "".join(f"+{l}\n" for l in added_lines)
    return (
        f"diff --git a/{path} b/{path}\n"
        "new file mode 100644\n"
        "index 0000000..1111111\n"
        "--- /dev/null\n"
        f"+++ b/{path}\n"
        f"@@ -0,0 +1,{len(added_lines)} @@\n"
        f"{body}"
    )


# A fire-and-forget async test that waits on a fixed deadline — the violation.
_VIOLATION_LINES = [
    "import XCTest",
    "final class BarTests: XCTestCase {",
    "  func testAsync() async {",
    "    let e = XCTestExpectation(description: \"load\")",
    "    viewModel.$isLoaded.filter { $0 }.sink { _ in e.fulfill() }.store(in: &bag)",
    "    await viewModel.load()",
    "    await fulfillment(of: [e], timeout: 5)",
    "  }",
    "}",
]

# The corrected form — joins the real work via a Task-join seam. Clean.
_CLEAN_LINES = [
    "import XCTest",
    "final class BarTests: XCTestCase {",
    "  func testAsync() async {",
    "    await viewModel.load()",
    "    await viewModel._awaitTrackedWorkForTesting()",
    "    XCTAssertTrue(viewModel.isLoaded)",
    "  }",
    "}",
]


def _run_diff(diff_text: str) -> subprocess.CompletedProcess:
    """Invoke the linter's diff gate, feeding the diff on stdin (`--diff -`)."""
    # --quiet suppresses only the "no violations" success line; a real
    # violation still prints, so the clean path emits nothing and the
    # `"STARVE-001" not in stdout` assertion is unambiguous.
    return subprocess.run(
        [sys.executable, str(_SCRIPT), "--diff", "-", "--quiet"],
        input=diff_text, capture_output=True, text=True, cwd=_REPO,
    )


# --- (i) violation-path: STARVE-001 FIRES ----------------------------------

def test_starve001_flags_fulfillment_deadline_on_added_line():
    diff = _new_file_diff("PalaceTests/Foo/BarTests.swift", _VIOLATION_LINES)
    r = _run_diff(diff)
    assert r.returncode == 1, r.stdout + r.stderr
    assert "STARVE-001" in r.stdout
    assert "PalaceTests/Foo/BarTests.swift" in r.stdout


@pytest.mark.parametrize("wait_line", [
    "    await fulfillment(of: [e], timeout: 5)",
    "    wait(for: [e], timeout: 5.0)",
    "    waitForExpectations(timeout: 3)",
])
def test_starve001_flags_each_deadline_shape(wait_line):
    diff = _new_file_diff(
        "PalaceTests/X/YTests.swift",
        ["func testX() {", wait_line, "}"],
    )
    r = _run_diff(diff)
    assert r.returncode == 1, r.stdout
    assert "STARVE-001" in r.stdout


# --- (ii) CLEAN-DIFF pass: the mandatory green-board assertion --------------

def test_starve001_clean_taskjoin_diff_passes():
    """A changed test file that joins the real work via a Task-join seam (no
    fixed deadline) must NOT trip the rule — the clean-diff pass the green-board
    contract requires so an accepted interface never blocks."""
    diff = _new_file_diff("PalaceTests/Foo/BarTests.swift", _CLEAN_LINES)
    r = _run_diff(diff)
    assert r.returncode == 0, r.stdout + r.stderr
    assert "STARVE-001" not in r.stdout


def test_starve001_pure_sync_assertions_diff_passes():
    diff = _new_file_diff(
        "PalaceTests/Foo/SyncTests.swift",
        ["func testTotal() {", "  XCTAssertEqual(cart.total, 15.99)", "}"],
    )
    r = _run_diff(diff)
    assert r.returncode == 0, r.stdout


# --- scoping guards (no false positives) -----------------------------------

def test_starve001_allowlist_comment_suppresses():
    diff = _new_file_diff(
        "PalaceTests/Foo/IntegrationTests.swift",
        ["func testIO() {",
         "  wait(for: [e], timeout: 5) // STARVE-001-OK: real bounded I/O op",
         "}"],
    )
    r = _run_diff(diff)
    assert r.returncode == 0, r.stdout


def test_starve001_ignores_commented_out_line():
    diff = _new_file_diff(
        "PalaceTests/Foo/CommentTests.swift",
        ["func testX() {",
         "  // await fulfillment(of: [e], timeout: 5)  <- migrated away",
         "  await sut._awaitTrackedWorkForTesting()",
         "}"],
    )
    r = _run_diff(diff)
    assert r.returncode == 0, r.stdout


def test_starve001_scoped_to_test_files_not_production():
    """A `wait(for:` added in a production Palace/ file is out of scope — the
    rule is about test-side deadline polls, not production code."""
    diff = _new_file_diff("Palace/Foo/Bar.swift",
                          ["func f() { wait(for: [e], timeout: 5) }"])
    r = _run_diff(diff)
    assert r.returncode == 0, r.stdout


def test_starve001_ignores_preexisting_context_line():
    """A legacy deadline-poll that appears only as diff CONTEXT (space-prefixed,
    unchanged) must NOT flag — the rule fires on genuinely NEW lines only, so a
    PR editing a neighbor of a legacy poll is not blocked on it."""
    diff = (
        "diff --git a/PalaceTests/Foo/BarTests.swift b/PalaceTests/Foo/BarTests.swift\n"
        "--- a/PalaceTests/Foo/BarTests.swift\n"
        "+++ b/PalaceTests/Foo/BarTests.swift\n"
        "@@ -10,3 +10,4 @@ final class BarTests {\n"
        "   await fulfillment(of: [e], timeout: 5)\n"   # context (space) — legacy
        "+  XCTAssertTrue(sut.isLoaded)\n"              # the only ADDED line
        "   }\n"
        " }\n"
    )
    r = _run_diff(diff)
    assert r.returncode == 0, r.stdout


# --- unit level: parser + detector -----------------------------------------

def test_parse_added_lines_tracks_only_plus_lines_with_line_numbers():
    diff = (
        "diff --git a/PalaceTests/A.swift b/PalaceTests/A.swift\n"
        "--- a/PalaceTests/A.swift\n"
        "+++ b/PalaceTests/A.swift\n"
        "@@ -5,2 +5,3 @@\n"
        " context\n"          # line 5
        "-removed\n"          # does not advance post-image counter
        "+added-one\n"        # line 6
        "+added-two\n"        # line 7
    )
    added = _LTQ.parse_added_lines(diff)
    texts = [(a.path, a.line_no, a.text) for a in added]
    assert ("PalaceTests/A.swift", 6, "added-one") in texts
    assert ("PalaceTests/A.swift", 7, "added-two") in texts
    assert all(a.text not in ("context", "removed") for a in added)


def test_lint_starvation_diff_returns_violation_objects():
    diff = _new_file_diff("PalaceTests/Foo/BarTests.swift", _VIOLATION_LINES)
    findings = _LTQ.lint_starvation_diff(diff)
    assert len(findings) == 1
    assert findings[0].rule == "STARVE-001"
    assert findings[0].file == "PalaceTests/Foo/BarTests.swift"


# --- (iii) existing rules untouched ----------------------------------------

def test_full_scan_missing001_still_fires(tmp_path):
    """A pre-existing rule (MISSING-001) still blocks in the default --file scan,
    proving the STARVE additions didn't disturb the established gate."""
    f = tmp_path / "NoAssertTests.swift"
    f.write_text(
        "import XCTest\n"
        "final class NoAssertTests: XCTestCase {\n"
        "  func testDoesNothing() {\n"
        "    let x = Foo()\n"
        "    x.doWork()\n"
        "  }\n"
        "}\n"
    )
    r = subprocess.run(
        [sys.executable, str(_SCRIPT), "--file", str(f)],
        capture_output=True, text=True, cwd=_REPO,
    )
    assert r.returncode == 1, r.stdout
    assert "MISSING-001" in r.stdout


def test_full_scan_never_emits_starve001(tmp_path):
    """STARVE-001 is diff-only: a full-tree/--file scan of a file FULL of
    deadline polls must NOT emit it (that is exactly the 675-legacy wall the
    scoping avoids)."""
    f = tmp_path / "LegacyPollTests.swift"
    f.write_text(
        "import XCTest\n"
        "final class LegacyPollTests: XCTestCase {\n"
        "  func testA() async {\n"
        "    let e = XCTestExpectation(description: \"x\")\n"
        "    await fulfillment(of: [e], timeout: 5)\n"
        "    XCTAssertTrue(true)\n"
        "  }\n"
        "}\n"
    )
    r = subprocess.run(
        [sys.executable, str(_SCRIPT), "--file", str(f)],
        capture_output=True, text=True, cwd=_REPO,
    )
    assert "STARVE-001" not in r.stdout


# --- --changed git entry point (the actual CI invocation) ------------------

def _git(repo: Path, *args: str) -> None:
    subprocess.run(["git", *args], cwd=repo, check=True, capture_output=True, text=True)


def test_changed_mode_end_to_end_flags_new_poll(tmp_path):
    """Exercise the real CI entry point: a throwaway git repo with a base commit
    and a branch that ADDS a deadline-poll test file. `--changed <base>` must
    diff against base and block."""
    repo = tmp_path / "repo"
    (repo / "PalaceTests" / "Foo").mkdir(parents=True)
    _git(repo, "init", "-q", "-b", "main")
    _git(repo, "config", "user.email", "t@t.io")
    _git(repo, "config", "user.name", "t")
    # Base commit: a clean test file.
    tf = repo / "PalaceTests" / "Foo" / "BarTests.swift"
    tf.write_text("\n".join(_CLEAN_LINES) + "\n")
    _git(repo, "add", "-A")
    _git(repo, "commit", "-qm", "base")
    base_sha = subprocess.run(
        ["git", "rev-parse", "HEAD"], cwd=repo, capture_output=True, text=True
    ).stdout.strip()
    # Change: introduce a deadline poll.
    tf.write_text("\n".join(_VIOLATION_LINES) + "\n")
    _git(repo, "add", "-A")
    _git(repo, "commit", "-qm", "add poll")

    r = subprocess.run(
        [sys.executable, str(_SCRIPT), "--changed", base_sha],
        capture_output=True, text=True, cwd=repo,
    )
    assert r.returncode == 1, r.stdout + r.stderr
    assert "STARVE-001" in r.stdout


def test_changed_mode_end_to_end_clean_passes(tmp_path):
    repo = tmp_path / "repo"
    (repo / "PalaceTests" / "Foo").mkdir(parents=True)
    _git(repo, "init", "-q", "-b", "main")
    _git(repo, "config", "user.email", "t@t.io")
    _git(repo, "config", "user.name", "t")
    tf = repo / "PalaceTests" / "Foo" / "BarTests.swift"
    tf.write_text("// baseline\n")
    _git(repo, "add", "-A")
    _git(repo, "commit", "-qm", "base")
    base_sha = subprocess.run(
        ["git", "rev-parse", "HEAD"], cwd=repo, capture_output=True, text=True
    ).stdout.strip()
    tf.write_text("\n".join(_CLEAN_LINES) + "\n")
    _git(repo, "add", "-A")
    _git(repo, "commit", "-qm", "add clean test")

    r = subprocess.run(
        [sys.executable, str(_SCRIPT), "--changed", base_sha],
        capture_output=True, text=True, cwd=repo,
    )
    assert r.returncode == 0, r.stdout + r.stderr


# --- FLUFF-005 / FLUFF-006: assertions that cannot fail ---------------------
#
# Added 2026-08-18. A reviewer found 34 `XCTAssertTrue(true, ...)` in
# PalaceTests/LCP/LCPAudiobooksTests.swift — a DRM path — while this linter
# reported the file clean. 76 across 14 files corpus-wide. CLAUDE.md bans
# assertions "mathematically guaranteed to pass"; nothing enforced it.

def _lint_source(tmp_path, body: str) -> list:
    """Run the file-level linter over a synthetic test file."""
    f = tmp_path / "SomeTests.swift"
    f.write_text(body)
    return _LTQ.lint_file(str(f))


def _codes(violations) -> str:
    return " ".join(str(getattr(v, "message", v)) for v in violations)


def test_fluff005_flags_assert_true_on_literal(tmp_path):
    v = _lint_source(tmp_path, """
import XCTest
final class SomeTests: XCTestCase {
    func testThing() {
        XCTAssertTrue(true, "LCP not enabled - test skipped")
    }
}
""")
    assert "FLUFF-005" in _codes(v), "an assertion on a literal must be flagged"


def test_fluff005_flags_assert_false_on_literal(tmp_path):
    v = _lint_source(tmp_path, """
import XCTest
final class SomeTests: XCTestCase {
    func testThing() {
        XCTAssertFalse(false)
    }
}
""")
    assert "FLUFF-005" in _codes(v)


def test_fluff006_flags_self_comparison(tmp_path):
    v = _lint_source(tmp_path, """
import XCTest
final class SomeTests: XCTestCase {
    func testThing() {
        let total = compute()
        XCTAssertEqual(total, total)
    }
}
""")
    assert "FLUFF-006" in _codes(v)


def test_fluff005_does_not_flag_a_real_assertion(tmp_path):
    """The clean path must pass — a detector that flags real assertions is worse
    than none. Guards the obvious false positives: a variable named `true`-ish,
    and an assertion whose ARGUMENT is a call returning Bool."""
    v = _lint_source(tmp_path, """
import XCTest
final class SomeTests: XCTestCase {
    func testThing() {
        XCTAssertTrue(cart.isEmpty)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(cart.total, 15.99)
        XCTAssertTrue(audiobook.supportsStreaming())
    }
}
""")
    assert "FLUFF-005" not in _codes(v), "must not flag assertions on real expressions"
    assert "FLUFF-006" not in _codes(v), "must not flag comparisons of distinct operands"


def test_fluff005_skip_is_the_sanctioned_no_op(tmp_path):
    """`XCTSkip` reports as skipped rather than green, so it is the correct way
    to express 'not applicable here' and must not be flagged."""
    v = _lint_source(tmp_path, """
import XCTest
final class SomeTests: XCTestCase {
    func testThing() throws {
        throw XCTSkip("LCP not enabled in this configuration")
    }
}
""")
    assert "FLUFF-005" not in _codes(v)


# ---------------------------------------------------------------------------
# The HEAD-blind scan must say what it could not see.
#
# `--changed` runs `git diff <base>...HEAD`, so uncommitted work is invisible to
# it. Before this, the gate printed an unqualified "no new deadline-poll waits"
# over a working tree it had never read — a verdict about bytes nobody scanned.
# Measured cost: three consecutive edit-and-recheck rounds on 2026-09-29, each
# reporting the same stale finding while every fix sat uncommitted.
#
# The exit code deliberately does NOT change. CI runs on a clean tree, and
# failing here would redden the board for an ordinary local edit. What changes is
# what the pass line CLAIMS.

def test_clean_tree_pass_line_is_unqualified(capsys):
    rc = _LTQ.run_diff_gate("", quiet=False, uncommitted=[])
    out = capsys.readouterr().out
    assert rc == 0
    assert "no new deadline-poll waits in changed test files." in out
    assert "NOT scanned" not in out


def test_dirty_tree_pass_line_names_what_was_not_scanned(capsys):
    rc = _LTQ.run_diff_gate("", quiet=False,
                            uncommitted=["PalaceTests/A.swift", "PalaceTests/B.swift"])
    out = capsys.readouterr().out
    assert rc == 0, "a dirty tree must not redden the gate"
    assert "COMMITTED" in out, "the pass must say WHICH files it covers"
    assert "2 uncommitted file(s) were NOT scanned" in out
    assert "PalaceTests/A.swift" in out and "PalaceTests/B.swift" in out
    assert "Commit, then re-run." in out


def test_dirty_tree_with_findings_warns_the_lines_are_stale(capsys):
    diff = _new_file_diff("PalaceTests/X.swift",
                          ["func testX() {", "    wait(for: [e], timeout: 5)", "}"])
    rc = _LTQ.run_diff_gate(diff, quiet=False, uncommitted=["PalaceTests/X.swift"])
    out = capsys.readouterr().out
    assert rc == 1
    assert "NOT scanned" in out
    assert "HEAD's, not your working tree's" in out, (
        "a finding list from HEAD over a dirty tree must say the lines are stale — "
        "that is what sent an author editing the same line three times"
    )


def test_dirty_tree_does_not_change_the_exit_code_either_way():
    assert _LTQ.run_diff_gate("", quiet=True, uncommitted=[]) == 0
    assert _LTQ.run_diff_gate("", quiet=True, uncommitted=["PalaceTests/A.swift"]) == 0


def test_uncommitted_test_files_parses_porcelain_shapes(monkeypatch):
    import subprocess as _sp

    # `--porcelain -z`: NUL-separated, never quoted, and a rename emits TWO
    # records in the order `XY new`, `orig` — the reverse of the v1 arrow form.
    class _R:
        stdout = (
            " M PalaceTests/Modified.swift\0"
            "?? PalaceTests/Untracked.swift\0"
            "?? PalaceTests/Spaced Probe.swift\0"
            "R  PalaceTests/New.swift\0PalaceTests/Old.swift\0"
            " M PalaceTests/NotSwift.md\0"
        )

    monkeypatch.setattr(_sp, "run", lambda *a, **k: _R())
    files = _LTQ.uncommitted_test_files()
    assert "PalaceTests/Modified.swift" in files
    assert "PalaceTests/Untracked.swift" in files
    assert "PalaceTests/Spaced Probe.swift" in files, (
        "porcelain v1 QUOTES a spaced path; -z does not. Dropping it would "
        "omit a file from an announcement whose whole job is naming omissions"
    )
    assert "PalaceTests/New.swift" in files, "a rename must report the NEW path — that is what a scan would read"
    assert "PalaceTests/Old.swift" not in files
    assert not any(f.endswith(".md") for f in files)


def test_uncommitted_test_files_survives_a_missing_git(monkeypatch):
    import subprocess as _sp

    def _boom(*a, **k):
        raise FileNotFoundError("git")

    monkeypatch.setattr(_sp, "run", _boom)
    assert _LTQ.uncommitted_test_files() is None, (
        "no git must degrade to None ('could not determine'), never to [] "
        "('clean'). This arm previously asserted [], which pinned a refusal "
        "that renders as the good outcome — the exact shape the gate exists "
        "to close. It must still not crash the gate, and it does not."
    )


# --- end-to-end wiring: main() --changed actually CALLS the helper ----------
#
# Every other arm here injects `uncommitted=` straight into `run_diff_gate`,
# which tests the renderer and says nothing about whether main() ever asks git.
# A reviewer proved the gap mechanically: mutating the call site to
# `uncommitted=[]` SURVIVED all 27 arms. The announcement would vanish and
# every run would read clean — which is precisely the failure this change
# exists to close, reappearing inside the change itself.
#
# CLAUDE.md CI rule #4(b) requires a gate's WIRING to be exercised end to end,
# including the clean path. These three arms run the real script in a real
# git repo via subprocess, so they fail if the call site stops asking.


def _git(repo, *args):
    subprocess.run(['git', *args], cwd=repo, check=True,
                   capture_output=True, text=True)


def _seed_repo(tmp_path):
    """A git repo with a committed baseline commit on `origin/develop`."""
    repo = tmp_path / "repo"
    (repo / "PalaceTests").mkdir(parents=True)
    _git(repo.parent, 'init', '-q', str(repo))
    _git(repo, 'config', 'user.email', 't@t.io')
    _git(repo, 'config', 'user.name', 't')
    (repo / "PalaceTests" / "BaseTests.swift").write_text(
        "import XCTest\nfinal class BaseTests: XCTestCase {}\n")
    _git(repo, 'add', '-A')
    _git(repo, 'commit', '-qm', 'base')
    # `--changed` defaults to origin/develop; give it one that resolves.
    _git(repo, 'branch', '-f', 'origin/develop')
    return repo


def _run_changed(repo):
    return subprocess.run(
        [sys.executable, str(_SCRIPT), '--changed', 'origin/develop'],
        cwd=repo, capture_output=True, text=True)


def test_e2e_changed_announces_an_uncommitted_file_by_name(tmp_path):
    """The wiring arm. Kills the `uncommitted=[]` call-site mutant."""
    repo = _seed_repo(tmp_path)
    (repo / "PalaceTests" / "NewProbe.swift").write_text(
        "import XCTest\nfinal class NewProbe: XCTestCase {}\n")
    out = _run_changed(repo).stdout
    assert "NOT scanned" in out, out
    assert "NewProbe.swift" in out, out
    assert "COMMITTED test files" in out, out


def test_e2e_changed_announces_a_path_containing_a_space(tmp_path):
    """Porcelain v1 QUOTES spaced paths; `-z` does not.

    Without `-z` this file is dropped from BOTH the list and the count — an
    announcement of an omission that silently omits a file. The spaced name is
    the whole point of the arm, so it must not be 'tidied' to an ordinary one.
    """
    repo = _seed_repo(tmp_path)
    (repo / "PalaceTests" / "Spaced Probe.swift").write_text(
        "import XCTest\nfinal class SpacedProbe: XCTestCase {}\n")
    out = _run_changed(repo).stdout
    assert "Spaced Probe.swift" in out, out
    assert "1 uncommitted file(s)" in out, out


def test_e2e_changed_on_a_clean_tree_says_nothing_about_uncommitted(tmp_path):
    """The clean-path arm CLAUDE.md #4(b) requires.

    A detector that only ever sees a violation cannot tell you it stays quiet
    when it should. Without this, 'announce the omission' could fire always.
    """
    repo = _seed_repo(tmp_path)
    out = _run_changed(repo).stdout
    assert "NOT scanned" not in out, out
    assert "no new deadline-poll waits in changed test files" in out, out


def test_uncommitted_test_files_returns_None_when_git_cannot_answer(tmp_path):
    """`None` (unknown) must not render as `[]` (clean).

    Pins the §7 rule from the guard-refusal wall entry: name the observable
    that distinguishes a refusal from the healthy path. The previous arm
    pinned the indistinguishable behavior as intended, which was wrong.
    """
    mod = _load_module()
    import os
    cwd = os.getcwd()
    try:
        os.chdir(tmp_path)            # not a git repo
        assert mod.uncommitted_test_files() is None
    finally:
        os.chdir(cwd)


# --- (v) a respelled wait is not a new wait --------------------------------
#
# Making an enclosing test `async` forces `wait(for:)` to become
# `await fulfillment(of:)` — `wait(for:)` blocks the main executor and is
# unavailable there. The line is new text for a wait that already existed, so
# flagging it would report an exposure the diff did not add. These pin that the
# narrowing is scoped to real conversions and does not become a blanket excuse.

def _conversion_diff(path: str, removed: list[str], added: list[str]) -> str:
    """A unified diff over one hunk that removes `removed` and adds `added`."""
    body = "".join(f"-{l}\n" for l in removed) + "".join(f"+{l}\n" for l in added)
    return (
        f"diff --git a/{path} b/{path}\n"
        "index 1111111..2222222 100644\n"
        f"--- a/{path}\n"
        f"+++ b/{path}\n"
        f"@@ -10,{len(removed)} +10,{len(added)} @@\n"
        f"{body}"
    )


def test_wait_for_to_fulfillment_conversion_is_not_flagged():
    diff = _conversion_diff(
        "PalaceTests/Foo/BarTests.swift",
        ["        wait(for: [exp], timeout: 5.0)"],
        ["        await fulfillment(of: [exp], timeout: 5.0)"],
    )
    assert _LTQ.lint_starvation_diff(diff) == []


def test_conversion_with_an_identifier_timeout_is_not_flagged():
    diff = _conversion_diff(
        "PalaceTests/Foo/BarTests.swift",
        ["        wait(for: [exp], timeout: timeout)"],
        ["        await fulfillment(of: [exp], timeout: timeout)"],
    )
    assert _LTQ.lint_starvation_diff(diff) == []


def test_waitforexpectations_to_fulfillment_conversion_is_not_flagged():
    diff = _conversion_diff(
        "PalaceTests/Foo/BarTests.swift",
        ["        waitForExpectations(timeout: 5.0)"],
        ["        await fulfillment(of: [exp], timeout: 5.0)"],
    )
    assert _LTQ.lint_starvation_diff(diff) == []


def test_a_genuinely_new_wait_beside_a_conversion_is_still_flagged():
    """One removal excuses one addition. The second is new and must fire."""
    diff = _conversion_diff(
        "PalaceTests/Foo/BarTests.swift",
        ["        wait(for: [exp], timeout: 5.0)"],
        ["        await fulfillment(of: [exp], timeout: 5.0)",
         "        await fulfillment(of: [exp], timeout: 5.0)"],
    )
    findings = _LTQ.lint_starvation_diff(diff)
    assert len(findings) == 1, findings


def test_a_new_wait_with_a_different_timeout_is_still_flagged():
    """Same expectations, longer deadline — a change in exposure, not a respelling."""
    diff = _conversion_diff(
        "PalaceTests/Foo/BarTests.swift",
        ["        wait(for: [exp], timeout: 5.0)"],
        ["        await fulfillment(of: [exp], timeout: 30.0)"],
    )
    assert len(_LTQ.lint_starvation_diff(diff)) == 1


def test_a_new_wait_on_other_expectations_is_still_flagged():
    diff = _conversion_diff(
        "PalaceTests/Foo/BarTests.swift",
        ["        wait(for: [exp], timeout: 5.0)"],
        ["        await fulfillment(of: [somethingElse], timeout: 5.0)"],
    )
    assert len(_LTQ.lint_starvation_diff(diff)) == 1


def test_a_wait_removed_in_another_hunk_does_not_excuse_an_addition():
    """Matching is per hunk; a removal far away is unrelated work."""
    path = "PalaceTests/Foo/BarTests.swift"
    diff = (
        f"diff --git a/{path} b/{path}\n"
        "index 1111111..2222222 100644\n"
        f"--- a/{path}\n"
        f"+++ b/{path}\n"
        "@@ -10,1 +10,0 @@\n"
        "-        wait(for: [exp], timeout: 5.0)\n"
        "@@ -90,0 +90,1 @@\n"
        "+        await fulfillment(of: [exp], timeout: 5.0)\n"
    )
    assert len(_LTQ.lint_starvation_diff(diff)) == 1


# ---------------------------------------------------------------------------
# The diff gate (`--changed`, the flake-lint check) also applies FLAKE-001,
# FLUFF-005, FLUFF-006 and SKIP-001 to added lines of test files. Before this
# a raw sleep, an assertion on a literal and a bare `XCTSkip(...)` reached the
# base branch: the per-file scan that knows these rules runs only locally.

def _added_rules(lines: list[str], path: str = "PalaceTests/Foo/BarTests.swift") -> list:
    return [v.rule for v in _LTQ.lint_added_line_rules(_new_file_diff(path, lines))]


@pytest.mark.parametrize("line,rule", [
    ("        Thread.sleep(forTimeInterval: 0.5)", "FLAKE-001"),
    ("        usleep(50_000)", "FLAKE-001"),
    ("        XCTAssertTrue(true, \"skipped\")", "FLUFF-005"),
    ("        XCTAssertFalse(false)", "FLUFF-005"),
    ("        XCTAssertEqual(total, total)", "FLUFF-006"),
    ("        XCTSkip(\"LCP is off in this build\")", "SKIP-001"),
    ("        _ = XCTSkip(\"not applicable\")", "SKIP-001"),
])
def test_diff_gate_flags_each_new_rule_on_an_added_line(line, rule):
    assert _added_rules(["    func testThing() throws {", line, "    }"]) == [rule]


@pytest.mark.parametrize("line", [
    "        throw XCTSkip(\"LCP is off in this build\")",
    "        try XCTSkipIf(isNoDRM, \"needs DRM\")",
    "        try XCTSkipUnless(hasNetwork)",
    "        XCTAssertTrue(cart.isEmpty)",
    "        XCTAssertEqual(cart.total, 15.99)",
    "        await viewModel._awaitTrackedWorkForTesting()",
    "        // Thread.sleep here would race the parser; join the Task instead.",
    "        Thread.sleep(forTimeInterval: 0.05) // FLAKE-001-OK: measures real backoff",
    "        XCTAssertTrue(true) // lint-ignore: FLUFF-005 documents the no-op arm",
])
def test_diff_gate_passes_clean_and_escaped_lines(line):
    assert _added_rules(["    func testThing() throws {", line, "    }"]) == []


def test_diff_gate_honours_a_lint_ignore_on_the_line_above():
    assert _added_rules([
        "    func testThing() {",
        "        // lint-ignore: FLUFF-006 pins Equatable reflexivity for the model",
        "        XCTAssertEqual(model, model)",
        "    }",
    ]) == []


def test_diff_gate_new_rules_skip_production_files():
    assert _added_rules(["Thread.sleep(forTimeInterval: 1)"], path="Palace/Foo/Bar.swift") == []


def test_diff_gate_new_rules_ignore_context_and_removed_lines():
    path = "PalaceTests/Foo/BarTests.swift"
    diff = (
        f"diff --git a/{path} b/{path}\n--- a/{path}\n+++ b/{path}\n"
        "@@ -10,2 +10,2 @@\n"
        "         Thread.sleep(forTimeInterval: 0.5)\n"
        "-        XCTAssertTrue(true)\n"
        "+        XCTAssertTrue(parser.didFinish)\n"
    )
    assert _LTQ.lint_added_line_rules(diff) == []


def test_diff_gate_reports_the_post_image_line_number():
    path = "PalaceTests/Foo/BarTests.swift"
    diff = (
        f"diff --git a/{path} b/{path}\n--- a/{path}\n+++ b/{path}\n"
        "@@ -40,1 +40,2 @@\n"
        "     func testThing() throws {\n"
        "+        XCTSkip(\"off\")\n"
    )
    (v,) = _LTQ.lint_added_line_rules(diff)
    assert (v.file, v.line, v.rule) == (path, 41, "SKIP-001")


def test_run_diff_gate_fails_and_names_a_new_rule(capsys):
    diff = _new_file_diff("PalaceTests/X.swift",
                          ["func testX() {", "    Thread.sleep(forTimeInterval: 1)", "}"])
    rc = _LTQ.run_diff_gate(diff, quiet=False, uncommitted=[])
    out = capsys.readouterr().out
    assert rc == 1
    assert "PalaceTests/X.swift:2 — FLAKE-001" in out
    assert "STARVE-001" not in out.split("PalaceTests/X.swift:2")[0]


def test_changed_mode_end_to_end_flags_a_bare_xctskip(tmp_path):
    repo = _seed_repo(tmp_path)
    (repo / "PalaceTests" / "SkipTests.swift").write_text(
        "import XCTest\nfinal class SkipTests: XCTestCase {\n"
        "    func testOff() throws {\n        XCTSkip(\"off\")\n    }\n}\n")
    import os
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t",
           "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"}
    subprocess.run(["git", "add", "-A"], cwd=repo, check=True, env=env)
    subprocess.run(["git", "commit", "-qm", "skip"], cwd=repo, check=True, env=env)
    r = _run_changed(repo)
    assert r.returncode == 1, r.stdout
    assert "PalaceTests/SkipTests.swift:4 — SKIP-001" in r.stdout


# MISSING-001 exempts a test only when it actually throws XCTSkip. A bare
# `XCTSkip(...)` builds the error and drops it, so the test runs on and passes.

def test_missing001_flags_a_test_whose_only_skip_is_not_thrown(tmp_path):
    v = _lint_source(tmp_path, """
import XCTest
final class SomeTests: XCTestCase {
    func testThing() throws {
        XCTSkip("LCP not enabled in this configuration")
    }
}
""")
    assert "MISSING-001" in [x.rule for x in v]


def test_missing001_still_exempts_a_thrown_skip(tmp_path):
    v = _lint_source(tmp_path, """
import XCTest
final class SomeTests: XCTestCase {
    func testThing() throws {
        throw XCTSkip("LCP not enabled in this configuration")
    }
}
""")
    assert "MISSING-001" not in [x.rule for x in v]


def test_missing001_counts_wait_for_expectations_as_an_assertion(tmp_path):
    """`waitForExpectations(timeout:)` fails the test on timeout, like `wait(for:)`;
    a test guarded by `try XCTSkipUnless` that ends in it is not assertion-free."""
    v = _lint_source(tmp_path, """
import XCTest
final class SomeTests: XCTestCase {
    func testThing() throws {
        try XCTSkipUnless(manager.hasLoaded)
        let e = expectation(description: "done")
        manager.reload { e.fulfill() }
        waitForExpectations(timeout: 5.0)
    }
}
""")
    assert "MISSING-001" not in [x.rule for x in v]


# The flake-lint step itself, run from its own `run:` body in a clone shaped
# like a GitHub pull_request checkout (HEAD merges the PR into a moved base).

def _flake_lint_step():
    yaml = pytest.importorskip("yaml")
    wf = yaml.safe_load((_REPO / ".github/workflows/tooling-checks.yml").read_text())
    steps = [s for s in wf["jobs"]["flake-lint"]["steps"]
             if "scripts/lint-test-quality.py --changed" in str(s.get("run", ""))]
    assert len(steps) == 1, steps
    assert not steps[0].get("continue-on-error")
    return steps[0]


def _pr_clone(tmp_path, test_body: str):
    import shutil
    seed = tmp_path / "seed"
    (seed / "scripts").mkdir(parents=True)
    (seed / "PalaceTests").mkdir()
    shutil.copy(_SCRIPT, seed / "scripts/lint-test-quality.py")
    (seed / "PalaceTests/OldTests.swift").write_text("func testOld() { Thread.sleep(forTimeInterval: 1) }\n")
    _git(tmp_path, "init", "-q", "-b", "develop", str(seed))
    _git(seed, "config", "user.email", "t@t.io")
    _git(seed, "config", "user.name", "t")
    _git(seed, "add", "-A")
    _git(seed, "commit", "-qm", "base")
    _git(seed, "checkout", "-q", "-b", "feature")
    (seed / "PalaceTests/NewTests.swift").write_text(test_body)
    _git(seed, "add", "-A")
    _git(seed, "commit", "-qm", "pr")
    _git(seed, "checkout", "-q", "develop")
    (seed / "later.md").write_text("base moved\n")
    _git(seed, "add", "later.md")
    _git(seed, "commit", "-qm", "base moves on")
    clone = tmp_path / "clone"
    _git(tmp_path, "clone", "-q", f"file://{seed}", str(clone))
    _git(clone, "config", "user.email", "t@t.io")
    _git(clone, "config", "user.name", "t")
    _git(clone, "fetch", "-q", "origin", "+refs/heads/feature:refs/remotes/origin/feature")
    _git(clone, "checkout", "-q", "--detach", "origin/develop")
    _git(clone, "merge", "-q", "--no-ff", "-m", "merge pr", "origin/feature")
    return clone


def _run_flake_lint_step(clone):
    import os
    return subprocess.run(["bash", "-c", _flake_lint_step()["run"]], cwd=clone,
                          env={**os.environ, "BASE": "develop"}, capture_output=True, text=True)


def test_flake_lint_step_fails_on_a_new_raw_sleep(tmp_path):
    clone = _pr_clone(tmp_path, "func testNew() {\n    usleep(1000)\n}\n")
    r = _run_flake_lint_step(clone)
    assert r.returncode == 1, r.stdout + r.stderr
    assert "PalaceTests/NewTests.swift:2 — FLAKE-001" in r.stdout
    assert "OldTests.swift" not in r.stdout


def test_flake_lint_step_passes_a_clean_test(tmp_path):
    clone = _pr_clone(tmp_path, "func testNew() throws {\n    throw XCTSkip(\"off\")\n}\n")
    r = _run_flake_lint_step(clone)
    assert r.returncode == 0, r.stdout + r.stderr
