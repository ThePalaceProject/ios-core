"""Tests for scripts/check-fixed-font-size.py."""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

import pytest

_REPO = Path(__file__).resolve().parents[2]
_SCRIPT = _REPO / "scripts" / "check-fixed-font-size.py"

SCALING = """import SwiftUI
import UIKit

struct Scaling: View {
    @ScaledMetric(relativeTo: .body) var iconSize: CGFloat = 18
    let label = UIFont.preferredFont(forTextStyle: .body)
    let scaled = UIFontMetrics.default.scaledFont(for: UIFont.systemFont(ofSize: 14))
    let text = "use .system(size: 12) in a string"
    var body: some View {
        Text("Hi").font(.body) // not .system(size: 12)
            .font(.custom("Georgia", size: 17))
    }
}
"""


def _git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=repo, check=True, capture_output=True,
                          text=True).stdout


def run(root: Path, *args: str) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, str(_SCRIPT), "--root", str(root), *args],
                          cwd=root, capture_output=True, text=True, timeout=60)


def write(root: Path, rel: str, text: str) -> Path:
    p = root / rel
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(text)
    return p


def _repo(tmp_path: Path) -> Path:
    """A repo whose committed tree already holds one fixed size (the baseline)."""
    repo = tmp_path / "repo"
    write(repo, "Palace/Old.swift", "import SwiftUI\nlet old = Font.system(size: 16)\n")
    _git(repo, "init", "-q")
    _git(repo, "add", "-A")
    _git(repo, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "init")
    _git(repo, "branch", "base")
    return repo


def _staged_diff(repo: Path, tmp_path: Path) -> Path:
    _git(repo, "add", "-A")
    diff = tmp_path / "staged.diff"
    diff.write_text(_git(repo, "diff", "--cached"))
    return diff


@pytest.mark.parametrize("line,label", [
    ("Text(\"A\").font(.system(size: 16, weight: .semibold))", ".system(size:)"),
    ("let f = Font.system(size: 12)", ".system(size:)"),
    ("let f = Font.custom(\"Georgia\", fixedSize: 17)", "Font.custom(_:fixedSize:)"),
    ("let f = UIFont(name: \"Georgia\", size: 17)", "UIFont(name:size:)"),
    ("label.font = UIFont.systemFont(ofSize: 14)", "UIFont.systemFont(ofSize:)"),
    ("label.font = .boldSystemFont(ofSize: 14)", "UIFont.systemFont(ofSize:)"),
    ("label.font = .monospacedSystemFont(ofSize: 11, weight: .regular)", "UIFont.systemFont(ofSize:)"),
    ("label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)", "UIFont.systemFont(ofSize:)"),
    ("let f = UIFont(descriptor: d, size: 15)", "UIFont(descriptor:size:)"),
    ("let f = label.font.withSize(15)", "withSize(_:) with a literal size"),
])
def test_base_mode_fails_on_each_added_fixed_size(tmp_path, line, label):
    repo = _repo(tmp_path)
    write(repo, "Palace/CatalogUI/New.swift", f"import UIKit\nfunc f() {{\n    {line}\n}}\n")
    r = run(repo, "--base", "base")
    assert r.returncode == 1, r.stdout
    assert f"Palace/CatalogUI/New.swift:3: fixed font size: {label}" in r.stdout


@pytest.mark.parametrize("line", [
    "label.font = [UIFont systemFontOfSize:14];",
    "label.font = [UIFont boldSystemFontOfSize:14];",
    "label.font = [UIFont fontWithName:@\"Georgia\" size:14];",
    "label.font = [UIFont fontWithDescriptor:d size:14];",
])
def test_objc_fixed_sizes_fail(tmp_path, line):
    repo = _repo(tmp_path)
    write(repo, "Palace/OPDS/Cell.m", f"#import <UIKit/UIKit.h>\nvoid f(UILabel *label) {{\n  {line}\n}}\n")
    r = run(repo, "--base", "base")
    assert r.returncode == 1, r.stdout
    assert "Palace/OPDS/Cell.m:3: fixed font size" in r.stdout


def test_scaling_fonts_strings_and_comments_pass(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Scaling.swift", SCALING)
    r = run(repo, "--base", "base")
    assert r.returncode == 0, r.stdout


@pytest.mark.parametrize("text", [
    "let f = UIFont(name: name, size: size) // fixed-font-size: reader font sized in reader settings\n",
    "// fixed-font-size: font availability probe, never drawn\nlet ok = UIFont(name: name, size: 12) != nil\n",
])
def test_escape_comment_with_a_reason_passes(tmp_path, text):
    repo = _repo(tmp_path)
    write(repo, "Palace/Reader2/Probe.swift", "import UIKit\n" + text)
    r = run(repo, "--base", "base")
    assert r.returncode == 0, r.stdout


def test_escape_comment_without_a_reason_still_fails(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Reader2/Probe.swift", "import UIKit\nlet f = UIFont.systemFont(ofSize: 9) // fixed-font-size:\n")
    r = run(repo, "--base", "base")
    assert r.returncode == 1, r.stdout


def test_baselined_fixed_size_does_not_fail_an_unrelated_change(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Old.swift", "import SwiftUI\nlet old = Font.system(size: 16)\nlet body = Font.body\n")
    diff = _staged_diff(repo, tmp_path)
    r = run(repo, "--diff", str(diff))
    assert r.returncode == 0, r.stdout


def test_diff_mode_reports_only_the_added_line(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Old.swift",
          "import SwiftUI\nlet old = Font.system(size: 16)\nlet new = Font.system(size: 20)\n")
    diff = _staged_diff(repo, tmp_path)
    r = run(repo, "--diff", str(diff))
    assert r.returncode == 1
    assert "Palace/Old.swift:3: fixed font size" in r.stdout
    assert "Old.swift:2:" not in r.stdout


def test_files_outside_app_code_are_ignored(tmp_path):
    repo = _repo(tmp_path)
    for rel in ("PalaceTests/FontTests.swift", "PalaceUITests/Journey.swift",
                "Palace/Packages/PalaceUtilities/Tests/FontTests.swift",
                "scripts/Tool.swift", "Palace/notes.md"):
        write(repo, rel, "let f = UIFont.systemFont(ofSize: 12)\n")
    r = run(repo, "--base", "base")
    assert r.returncode == 0, r.stdout


def test_tree_mode_lists_the_baseline_and_exits_zero(tmp_path):
    repo = _repo(tmp_path)
    r = run(repo)
    assert r.returncode == 0
    assert "Palace/Old.swift:2: fixed font size: .system(size:)" in r.stdout
    assert "1 fixed font size(s), 0 untitled screen(s), 0 unguarded animation(s) in the tree" in r.stdout


def test_missing_diff_file_is_an_input_error(tmp_path):
    r = run(tmp_path, "--diff", str(tmp_path / "nope.diff"))
    assert r.returncode == 2


def test_unknown_base_is_an_input_error_not_a_pass(tmp_path):
    repo = _repo(tmp_path)
    r = run(repo, "--base", "no-such-ref")
    assert r.returncode == 2


def _hook_repo(tmp_path: Path, line: str) -> Path:
    """A throwaway repo whose scripts/ is the real one, with a critical-path
    file staged so the tracked pre-commit hook runs in block mode."""
    repo = tmp_path / "hookrepo"
    repo.mkdir()
    (repo / "scripts").symlink_to(_REPO / "scripts")
    write(repo, "CLAUDE.md", "")
    _git(repo, "init", "-q")
    _git(repo, "add", "CLAUDE.md")
    _git(repo, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "init")
    write(repo, "Palace/SignInLogic/Title.swift", f"import SwiftUI\n{line}\n")
    _git(repo, "add", "Palace")
    return repo


def _run_hook(repo: Path) -> subprocess.CompletedProcess:
    return subprocess.run(["bash", str(repo / "scripts" / "git-hooks" / "pre-commit")],
                          cwd=repo, capture_output=True, text=True, timeout=120)


def test_tracked_pre_commit_hook_blocks_a_new_fixed_size(tmp_path):
    r = _run_hook(_hook_repo(tmp_path, "let title = Font.system(size: 22)"))
    assert r.returncode != 0
    assert "fixed_font_size FAIL" in r.stderr, r.stderr


def test_tracked_pre_commit_hook_passes_a_text_style(tmp_path):
    r = _run_hook(_hook_repo(tmp_path, "let title = Font.title2"))
    assert "fixed_font_size" not in r.stderr, r.stderr


def test_a_same_line_escape_does_not_cover_the_next_line(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Reader2/Probe.swift",
          "import UIKit\n"
          "let a = UIFont(name: n, size: 12) // fixed-font-size: reader font sized in reader settings\n"
          "let b = UIFont.systemFont(ofSize: 13)\n")
    r = run(repo, "--base", "base")
    assert r.returncode == 1, r.stdout
    assert "Palace/Reader2/Probe.swift:3: fixed font size" in r.stdout
    assert "Probe.swift:2:" not in r.stdout


def test_added_line_that_looks_like_a_file_header_is_still_scanned(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Old.swift",
          "import SwiftUI\nlet old = Font.system(size: 16)\n++ let x = 1\nlet y = Font.system(size: 9)\n")
    diff = _staged_diff(repo, tmp_path)
    r = run(repo, "--diff", str(diff))
    assert r.returncode == 1
    assert "Palace/Old.swift:4: fixed font size" in r.stdout


def test_base_mode_reports_a_committed_change(tmp_path):
    # CI's case: every change is committed, so findings come from `git diff`.
    repo = _repo(tmp_path)
    write(repo, "Palace/Old.swift", "import SwiftUI\nlet old = Font.system(size: 16)\nlet t = Font.system(size: 20)\n")
    write(repo, "Palace/New.swift", "import UIKit\nlet f = UIFont.systemFont(ofSize: 9)\n")
    _git(repo, "add", "-A")
    _git(repo, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "pr")
    r = run(repo, "--base", "base")
    assert r.returncode == 1, r.stdout
    assert "Palace/Old.swift:3: fixed font size" in r.stdout
    assert "Palace/New.swift:2: fixed font size" in r.stdout
    assert "Old.swift:2:" not in r.stdout


def test_removed_lines_do_not_shift_the_reported_line(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Old.swift", "import SwiftUI\nlet t = Font.system(size: 20)\n")
    diff = _staged_diff(repo, tmp_path)
    r = run(repo, "--diff", str(diff))
    assert r.returncode == 1
    assert "Palace/Old.swift:2: fixed font size" in r.stdout


def test_a_deleted_file_is_not_scanned(tmp_path):
    repo = _repo(tmp_path)
    (repo / "Palace/Old.swift").unlink()
    diff = _staged_diff(repo, tmp_path)
    assert "+++ /dev/null" in diff.read_text()
    r = run(repo, "--diff", str(diff))
    assert r.returncode == 0, r.stdout


def test_doc_comment_lines_are_not_code(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Doc.swift", "/**\n * Avoid .system(size: 12) here.\n */\nlet x = 1\n")
    r = run(repo, "--base", "base")
    assert r.returncode == 0, r.stdout


def test_an_escape_on_the_last_line_does_not_cover_line_one(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Wrap.swift", "let f = UIFont.systemFont(ofSize: 9)\n// fixed-font-size: unrelated note\n")
    r = run(repo, "--base", "base")
    assert r.returncode == 1, r.stdout
    assert "Palace/Wrap.swift:1: fixed font size" in r.stdout


def test_preview_content_is_ignored(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Preview Content/Sample.swift", "let f = UIFont.systemFont(ofSize: 12)\n")
    r = run(repo, "--base", "base")
    assert r.returncode == 0, r.stdout


def test_diff_mode_ignores_paths_outside_palace(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Other/Tool.swift", "let f = UIFont.systemFont(ofSize: 12)\n")
    diff = _staged_diff(repo, tmp_path)
    r = run(repo, "--diff", str(diff))
    assert r.returncode == 0, r.stdout


def test_app_code_has_no_fixed_font_size_without_a_reason():
    """The fixed-font-size baseline is zero: every font under Palace/ scales or
    carries a `// fixed-font-size: <reason>` escape, so an old site that loses
    its reason fails here, not only a new line in a diff."""
    result = run(_REPO, "--quiet")
    assert result.returncode == 0, result.stderr
    fixed = [line for line in result.stdout.splitlines() if ": fixed font size: " in line]
    assert fixed == [], "fixed font sizes with no reason:\n" + "\n".join(fixed)
