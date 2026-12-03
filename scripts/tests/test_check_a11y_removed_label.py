"""Tests for the removed-accessibility rule in scripts/check-fixed-font-size.py.

A diff that deletes an accessibility label, hint or identifier and does not set
the same kind again (in that file, or with the same value in another file of the
diff) fails in --base and --diff modes, so VoiceOver does not lose a control's
name at PR time.
"""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

import pytest

_REPO = Path(__file__).resolve().parents[2]
_SCRIPT = _REPO / "scripts" / "check-fixed-font-size.py"

LABELED = """import SwiftUI
struct CoverView: View {
    var body: some View {
        Image("cover")
            .accessibilityLabel(Text("Book cover"))
            .accessibilityHint("Opens the book")
            .accessibilityIdentifier("book.cover")
            .navigationTitle("Cover")
    }
}
"""

UIKIT = """import UIKit
final class CoverCell: UITableViewCell {
    func configure() {
        title = "Cover"
        coverView.accessibilityLabel = book.title
    }
}
"""


def _git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=repo, check=True, capture_output=True,
                          text=True).stdout


def write(root: Path, rel: str, text: str) -> None:
    p = root / rel
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(text)


def _repo(tmp_path: Path) -> Path:
    repo = tmp_path / "repo"
    write(repo, "Palace/CatalogUI/CoverView.swift", LABELED)
    write(repo, "Palace/MyBooks/CoverCell.swift", UIKIT)
    _git(repo, "init", "-q")
    _git(repo, "add", "-A")
    _git(repo, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "init")
    _git(repo, "branch", "base")
    return repo


def check(repo: Path) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, str(_SCRIPT), "--root", str(repo), "--base", "base"],
                          cwd=repo, capture_output=True, text=True, timeout=60)


@pytest.mark.parametrize("line,kind,ln", [
    ('            .accessibilityLabel(Text("Book cover"))\n', "label", 5),
    ('            .accessibilityHint("Opens the book")\n', "hint", 6),
    ('            .accessibilityIdentifier("book.cover")\n', "identifier", 7),
])
def test_a_deleted_swiftui_modifier_fails(tmp_path, line, kind, ln):
    repo = _repo(tmp_path)
    write(repo, "Palace/CatalogUI/CoverView.swift", LABELED.replace(line, ""))
    r = check(repo)
    assert r.returncode == 1, r.stdout
    assert f"Palace/CatalogUI/CoverView.swift:{ln}: removed accessibility {kind}:" in r.stdout


def test_a_deleted_uikit_label_fails(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/MyBooks/CoverCell.swift",
          UIKIT.replace("        coverView.accessibilityLabel = book.title\n", ""))
    r = check(repo)
    assert r.returncode == 1, r.stdout
    assert "Palace/MyBooks/CoverCell.swift:5: removed accessibility label:" in r.stdout


def test_a_reworded_label_passes(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/CatalogUI/CoverView.swift",
          LABELED.replace('Text("Book cover")', 'Text("Cover of \\(book.title)")'))
    r = check(repo)
    assert r.returncode == 0, r.stdout


def test_a_modifier_moved_within_the_file_passes(tmp_path):
    repo = _repo(tmp_path)
    moved = LABELED.replace('            .accessibilityHint("Opens the book")\n', "").replace(
        '            .navigationTitle("Cover")\n',
        '            .navigationTitle("Cover")\n            .accessibilityHint("Opens the book")\n')
    write(repo, "Palace/CatalogUI/CoverView.swift", moved)
    r = check(repo)
    assert r.returncode == 0, r.stdout


def test_a_label_moved_to_another_file_with_the_same_value_passes(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/CatalogUI/CoverView.swift",
          LABELED.replace('            .accessibilityLabel(Text("Book cover"))\n', ""))
    write(repo, "Palace/CatalogUI/CoverImage.swift",
          'import SwiftUI\nextension Image {\n    func coverLabel() -> some View {\n'
          '        accessibilityLabel(Text("Book cover"))\n    }\n}\n')
    r = check(repo)
    assert r.returncode == 0, r.stdout


def test_a_label_moved_with_a_different_value_still_fails(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/CatalogUI/CoverView.swift",
          LABELED.replace('            .accessibilityLabel(Text("Book cover"))\n', ""))
    write(repo, "Palace/CatalogUI/Other.swift",
          'import SwiftUI\nlet other = Image("x").accessibilityLabel(Text("Settings"))\n')
    r = check(repo)
    assert r.returncode == 1, r.stdout
    assert "CoverView.swift:5: removed accessibility label" in r.stdout


def test_an_escape_comment_in_the_file_passes(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/CatalogUI/CoverView.swift", LABELED.replace(
        '            .accessibilityIdentifier("book.cover")\n',
        '            // a11y-check: removed-label: UI tests find the cover by its label now\n'))
    r = check(repo)
    assert r.returncode == 0, r.stdout


def test_one_hidden_element_covers_both_its_label_and_hint(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/CatalogUI/CoverView.swift", LABELED.replace(
        '            .accessibilityLabel(Text("Book cover"))\n'
        '            .accessibilityHint("Opens the book")\n',
        '            .accessibilityHidden(true)\n'))
    r = check(repo)
    assert r.returncode == 0, r.stdout


def test_a_matching_label_added_in_a_test_file_is_not_a_move(tmp_path):
    # --diff mode, as the commit hook runs it on `git diff --cached`: the staged
    # diff spans PalaceTests/ too, while --base mode reads Palace/ only.
    diff = (
        "diff --git a/Palace/CatalogUI/CoverView.swift b/Palace/CatalogUI/CoverView.swift\n"
        "--- a/Palace/CatalogUI/CoverView.swift\n"
        "+++ b/Palace/CatalogUI/CoverView.swift\n"
        "@@ -4,3 +4,2 @@\n"
        '         Image("cover")\n'
        '-            .accessibilityLabel(Text("Book cover"))\n'
        '             .accessibilityHint("Opens the book")\n'
        "diff --git a/PalaceTests/CoverTests.swift b/PalaceTests/CoverTests.swift\n"
        "--- /dev/null\n"
        "+++ b/PalaceTests/CoverTests.swift\n"
        "@@ -0,0 +1 @@\n"
        '+let v = Image("c").accessibilityLabel(Text("Book cover"))\n'
    )
    f = tmp_path / "staged.diff"
    f.write_text(diff)
    r = subprocess.run([sys.executable, str(_SCRIPT), "--root", str(tmp_path), "--diff", str(f)],
                       capture_output=True, text=True, timeout=60)
    assert r.returncode == 1, r.stdout
    assert "Palace/CatalogUI/CoverView.swift:5: removed accessibility label" in r.stdout


def test_a_deleted_file_is_not_flagged(tmp_path):
    repo = _repo(tmp_path)
    (repo / "Palace/CatalogUI/CoverView.swift").unlink()
    r = check(repo)
    assert r.returncode == 0, r.stdout


def test_a_deleted_comment_that_names_a_modifier_passes(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/CatalogUI/Note.swift", "// Set .accessibilityLabel(...) on covers.\nlet x = 1\n")
    _git(repo, "add", "-A")
    _git(repo, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "note")
    _git(repo, "branch", "-f", "base")
    write(repo, "Palace/CatalogUI/Note.swift", "let x = 1\n")
    r = check(repo)
    assert r.returncode == 0, r.stdout


def test_test_targets_are_out_of_scope(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Packages/Foo/Tests/FooTests.swift", 'let v = x.accessibilityLabel("y")\n')
    _git(repo, "add", "-A")
    _git(repo, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "pkg")
    _git(repo, "branch", "-f", "base")
    write(repo, "Palace/Packages/Foo/Tests/FooTests.swift", "let v = 1\n")
    r = check(repo)
    assert r.returncode == 0, r.stdout


def test_diff_mode_reads_a_staged_style_diff(tmp_path):
    diff = (
        "diff --git a/Palace/CatalogUI/CoverView.swift b/Palace/CatalogUI/CoverView.swift\n"
        "--- a/Palace/CatalogUI/CoverView.swift\n"
        "+++ b/Palace/CatalogUI/CoverView.swift\n"
        "@@ -4,3 +4,2 @@\n"
        '         Image("cover")\n'
        '-            .accessibilityLabel(Text("Book cover"))\n'
        '             .accessibilityHint("Opens the book")\n'
    )
    f = tmp_path / "staged.diff"
    f.write_text(diff)
    r = subprocess.run([sys.executable, str(_SCRIPT), "--root", str(tmp_path), "--diff", str(f)],
                       capture_output=True, text=True, timeout=60)
    assert r.returncode == 1, r.stdout
    assert "Palace/CatalogUI/CoverView.swift:5: removed accessibility label" in r.stdout


def test_a_label_replaced_by_hiding_the_element_passes(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/CatalogUI/CoverView.swift", LABELED.replace(
        '            .accessibilityLabel(Text("Book cover"))\n',
        '            .accessibilityHidden(true)\n'))
    r = check(repo)
    assert r.returncode == 0, r.stdout


def test_hiding_does_not_excuse_a_removed_identifier(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/CatalogUI/CoverView.swift", LABELED.replace(
        '            .accessibilityIdentifier("book.cover")\n',
        '            .accessibilityHidden(true)\n'))
    r = check(repo)
    assert r.returncode == 1, r.stdout
    assert "CoverView.swift:7: removed accessibility identifier" in r.stdout


def test_a_label_moved_to_another_file_with_the_same_qualified_name_passes(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/AppInfrastructure/Player.swift",
          'import SwiftUI\nlet t = Text(e).accessibilityLabel(Strings.Generic.timeElapsedLabel(chapterElapsed))\n')
    _git(repo, "add", "-A")
    _git(repo, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "player")
    _git(repo, "branch", "-f", "base")
    write(repo, "Palace/AppInfrastructure/Player.swift", "import SwiftUI\nlet t = Text(e)\n")
    write(repo, "Palace/AppInfrastructure/Progress.swift",
          'import SwiftUI\nlet p = Text(e).accessibilityLabel(Strings.Generic.timeElapsedLabel(elapsed))\n')
    r = check(repo)
    assert r.returncode == 0, r.stdout
