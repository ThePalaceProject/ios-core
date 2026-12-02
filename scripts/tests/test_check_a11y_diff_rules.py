"""Tests for the screen-title and reduce-motion rules in scripts/check-fixed-font-size.py."""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

import pytest

_REPO = Path(__file__).resolve().parents[2]
_SCRIPT = _REPO / "scripts" / "check-fixed-font-size.py"

HOST = """import SwiftUI
struct Host: View {
    var body: some View {
        NavigationStack {
            Text("Root")
                .navigationTitle("Root")
                .navigationDestination(for: Int.self) { _ in
                    PushedView()
                }
        }
    }
}
"""

OLD_UNGUARDED = """import SwiftUI
struct Old: View {
    @State var on = false
    var body: some View {
        Text("Old").onTapGesture { withAnimation { on.toggle() } }
    }
}
"""


def _git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=repo, check=True, capture_output=True,
                          text=True).stdout


def run(root: Path, *args: str) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, str(_SCRIPT), "--root", str(root), *args],
                          cwd=root, capture_output=True, text=True, timeout=60)


def write(root: Path, rel: str, text: str) -> None:
    p = root / rel
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(text)


def _repo(tmp_path: Path) -> Path:
    """A repo whose base commit holds one unguarded animation and a navigation host."""
    repo = tmp_path / "repo"
    write(repo, "Palace/Old.swift", OLD_UNGUARDED)
    write(repo, "Palace/Host.swift", HOST)
    _git(repo, "init", "-q")
    _git(repo, "add", "-A")
    _git(repo, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "init")
    _git(repo, "branch", "base")
    return repo


def check(repo: Path) -> subprocess.CompletedProcess:
    return run(repo, "--base", "base")


def view(name: str, body: str = 'Text("Hi")', above: str = "", extra: str = "") -> str:
    return (f"import SwiftUI\n{above}struct {name}: View {{\n{extra}"
            f"    var body: some View {{\n        {body}\n    }}\n}}\n")


# --- screen title: SwiftUI ------------------------------------------------------

def test_new_pushed_view_without_a_title_fails_on_its_declaration(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/PushedView.swift", view("PushedView"))
    r = check(repo)
    assert r.returncode == 1, r.stdout
    assert ("Palace/PushedView.swift:2: screen title: SwiftUI view PushedView is shown in a "
            "navigation stack and sets no .navigationTitle") in r.stdout


@pytest.mark.parametrize("body", [
    'Text("Hi").navigationTitle("Pushed")',
    'Text("Hi").navigationBarTitle(Text("Pushed"))',
    'Text("Hi").toolbar { ToolbarItem(placement: .principal) { Text("Pushed") } }',
    'Text("Hi").toolbar(.hidden, for: .navigationBar)',
    'Text("Hi").navigationBarHidden(true)',
])
def test_new_pushed_view_with_a_title_or_no_bar_passes(tmp_path, body):
    repo = _repo(tmp_path)
    write(repo, "Palace/PushedView.swift", view("PushedView", body))
    r = check(repo)
    assert r.returncode == 0, r.stdout


def test_a_title_set_at_the_push_site_passes(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Host.swift", HOST.replace(
        "PushedView()", 'PushedView()\n                        .navigationTitle("Pushed")'))
    write(repo, "Palace/PushedView.swift", view("PushedView"))
    r = check(repo)
    assert r.returncode == 0, r.stdout


def test_a_view_that_wraps_a_self_titled_view_passes(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Inner.swift", view("Inner", 'Text("In").navigationTitle("Pushed")'))
    write(repo, "Palace/PushedView.swift", view("PushedView", "Inner()"))
    r = check(repo)
    assert r.returncode == 0, r.stdout


def test_a_new_view_that_owns_a_navigation_stack_needs_a_title(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Sheet.swift", view("Sheet", 'NavigationStack { Text("Sheet") }'))
    r = check(repo)
    assert r.returncode == 1, r.stdout
    assert "Palace/Sheet.swift:2: screen title: SwiftUI view Sheet" in r.stdout
    write(repo, "Palace/Sheet.swift",
          view("Sheet", 'NavigationStack { Text("Sheet").navigationTitle("Sheet") }'))
    assert check(repo).returncode == 0


def test_a_child_component_is_not_a_screen(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/PushedView.swift",
          view("PushedView", 'VStack { BadgeRow() }.navigationTitle("Pushed")'))
    write(repo, "Palace/BadgeRow.swift", view("BadgeRow"))
    r = check(repo)
    assert r.returncode == 0, r.stdout


def test_navigation_link_label_is_not_a_screen_but_its_destination_is(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/List.swift", view(
        "ListScreen",
        "List {\n"
        "            NavigationLink(destination: DetailScreen(id: 1), label: { RowLabel() })\n"
        "            NavigationLink { OtherScreen() } label: { OtherLabel() }\n"
        '        }.navigationTitle("List")'))
    for name in ("DetailScreen", "RowLabel", "OtherScreen", "OtherLabel"):
        write(repo, f"Palace/{name}.swift", view(name))
    r = check(repo)
    assert r.returncode == 1, r.stdout
    assert "SwiftUI view DetailScreen" in r.stdout
    assert "SwiftUI view OtherScreen" in r.stdout
    assert "RowLabel" not in r.stdout and "OtherLabel" not in r.stdout


def test_a_destination_given_as_a_property_is_followed(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Settings.swift", view(
        "SettingsScreen", 'NavigationLink(destination: aboutView) { Text("About") }',
        extra='    var aboutView: some View { AboutScreen() }\n'))
    write(repo, "Palace/AboutScreen.swift", view("AboutScreen"))
    r = check(repo)
    assert r.returncode == 1, r.stdout
    assert "SwiftUI view AboutScreen" in r.stdout


def test_screen_title_escape_with_a_reason_passes_through_attributes(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/PushedView.swift", view(
        "PushedView", above="// a11y-check: screen-title: full-screen reader, no bar\n@MainActor\n"))
    r = check(repo)
    assert r.returncode == 0, r.stdout


def test_screen_title_escape_without_a_reason_still_fails(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/PushedView.swift", view("PushedView", above="// a11y-check: screen-title:\n"))
    assert check(repo).returncode == 1


def test_an_escape_for_the_other_rule_does_not_cover_a_screen(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/PushedView.swift",
          view("PushedView", above="// a11y-check: reduce-motion: not this rule\n"))
    assert check(repo).returncode == 1


def test_a_baselined_untitled_screen_does_not_fail_an_unrelated_change(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/PushedView.swift", view("PushedView"))
    _git(repo, "add", "-A")
    _git(repo, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "old screen")
    _git(repo, "branch", "-f", "base")
    write(repo, "Palace/PushedView.swift", view("PushedView", 'Text("Changed")'))
    r = check(repo)
    assert r.returncode == 0, r.stdout


# --- screen title: UIKit --------------------------------------------------------

def vc(name: str, body: str = "", superclass: str = "UIViewController") -> str:
    return (f"import UIKit\nfinal class {name}: {superclass} {{\n"
            f"    override func viewDidLoad() {{\n        super.viewDidLoad()\n{body}    }}\n}}\n")


@pytest.mark.parametrize("superclass", ["UIViewController", "UITableViewController",
                                        "UICollectionViewController"])
def test_new_view_controller_without_a_title_fails(tmp_path, superclass):
    repo = _repo(tmp_path)
    write(repo, "Palace/NewVC.swift", vc("NewVC", superclass=superclass))
    r = check(repo)
    assert r.returncode == 1, r.stdout
    assert ("Palace/NewVC.swift:2: screen title: view controller NewVC never sets title "
            "or navigationItem.title") in r.stdout


@pytest.mark.parametrize("line", [
    '        title = "New"\n',
    '        self.title = "New"\n',
    '        navigationItem.title = "New"\n',
    "        navigationItem.titleView = UILabel()\n",
    "        navigationController?.setNavigationBarHidden(true, animated: false)\n",
])
def test_new_view_controller_with_a_title_passes(tmp_path, line):
    repo = _repo(tmp_path)
    write(repo, "Palace/NewVC.swift", vc("NewVC", line))
    r = check(repo)
    assert r.returncode == 0, r.stdout


def test_a_local_named_title_is_not_a_screen_title(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/NewVC.swift", vc("NewVC", '        let title = "x"\n        print(title)\n'))
    assert check(repo).returncode == 1


def test_a_title_set_by_the_code_that_creates_it_passes(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/NewVC.swift", vc("NewVC"))
    write(repo, "Palace/Presenter.swift",
          'import UIKit\nfunc show(_ nav: UINavigationController) {\n'
          '    let screen = NewVC()\n    screen.title = "New"\n    nav.pushViewController(screen, animated: true)\n}\n')
    r = check(repo)
    assert r.returncode == 0, r.stdout


@pytest.mark.parametrize("superclass", ["UINavigationController", "BaseScreenVC", "UIView"])
def test_containers_custom_bases_and_views_are_not_checked(tmp_path, superclass):
    repo = _repo(tmp_path)
    write(repo, "Palace/NewVC.swift", vc("NewVC", superclass=superclass))
    r = check(repo)
    assert r.returncode == 0, r.stdout


# --- reduce motion --------------------------------------------------------------

def motion_view(line: str, extra: str = "", name: str = "Spinner") -> str:
    return (f"import SwiftUI\nstruct {name}: View {{\n    @State var on = false\n{extra}"
            f"    var body: some View {{\n        Text(\"x\")\n{line}\n    }}\n}}\n")


@pytest.mark.parametrize("line,label", [
    ("            .onTapGesture { withAnimation(.easeIn) { on.toggle() } }", "withAnimation"),
    ("            .onTapGesture { withAnimation { on.toggle() } }", "withAnimation"),
    ("            .animation(.easeInOut(duration: 0.2), value: on)", ".animation(_:)"),
    ("            .onAppear { UIView.animate(withDuration: 0.2) { } }", "UIView.animate"),
    ("            .onAppear { UIView.animateKeyframes(withDuration: 1, delay: 0) { } }", "UIView.animate"),
    ("            .onAppear { UIView.transition(with: v, duration: 0.3, options: []) { } }",
     "UIView.transition(with:)"),
])
def test_new_unguarded_animation_fails(tmp_path, line, label):
    repo = _repo(tmp_path)
    write(repo, "Palace/Spinner.swift", motion_view(line))
    r = check(repo)
    assert r.returncode == 1, r.stdout
    assert (f"Palace/Spinner.swift:6: reduce motion: {label} with no Reduce Motion check "
            "in Spinner") in r.stdout


@pytest.mark.parametrize("line,extra", [
    ("            .animation(.easeIn, value: on)",
     "    @Environment(\\.accessibilityReduceMotion) private var reduceMotion\n"),
    ("            .onTapGesture { withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .default)"
     " { on.toggle() } }", ""),
    ("            .animation(PalaceMotion.resolved(.easeIn, reduceMotion: motionOff), value: on)",
     "    let motionOff = false\n"),
    ("            .animation(nil, value: on)", ""),
    ("            .animation(.none, value: on)", ""),
    ("            .accessibleAnimation(.easeIn, value: on)", ""),
    ("            .onTapGesture { withAccessibleAnimation { on.toggle() } }", ""),
    ('            .accessibilityHint("withAnimation(.easeIn) in a string")', ""),
    ("            // .animation(.easeIn, value: on) in a comment", ""),
])
def test_guarded_helper_nil_string_and_comment_animations_pass(tmp_path, line, extra):
    repo = _repo(tmp_path)
    write(repo, "Palace/Spinner.swift", motion_view(line, extra))
    r = check(repo)
    assert r.returncode == 0, r.stdout


def test_a_guard_in_an_extension_of_the_same_type_counts(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Spinner.swift",
          motion_view("            .animation(motion, value: on)") +
          "extension Spinner {\n    var motion: Animation? { UIAccessibility.isReduceMotionEnabled"
          " ? nil : .easeIn }\n}\n")
    r = check(repo)
    assert r.returncode == 0, r.stdout


def test_a_guard_in_another_type_does_not_count(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Spinner.swift",
          motion_view("            .animation(.easeIn, value: on)") +
          "struct Other {\n    let off = UIAccessibility.isReduceMotionEnabled\n}\n")
    r = check(repo)
    assert r.returncode == 1, r.stdout


def test_a_guard_in_the_outer_type_covers_a_nested_view(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Spinner.swift",
          "import SwiftUI\nenum Panel {\n    static var off: Bool { UIAccessibility.isReduceMotionEnabled }\n"
          "    struct Row: View {\n        @State var on = false\n        var body: some View {\n"
          "            Text(\"x\").animation(Panel.off ? nil : .easeIn, value: on)\n        }\n    }\n}\n")
    r = check(repo)
    assert r.returncode == 0, r.stdout


@pytest.mark.parametrize("line", [
    "            .animation(.easeIn, value: on) // a11y-check: reduce-motion: progress bar fill",
    "            // a11y-check: reduce-motion: progress bar fill only\n"
    "            .animation(.easeIn, value: on)",
])
def test_reduce_motion_escape_with_a_reason_passes(tmp_path, line):
    repo = _repo(tmp_path)
    write(repo, "Palace/Spinner.swift", motion_view(line))
    r = check(repo)
    assert r.returncode == 0, r.stdout


def test_reduce_motion_escape_without_a_reason_still_fails(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Spinner.swift",
          motion_view("            .animation(.easeIn, value: on) // a11y-check: reduce-motion:"))
    assert check(repo).returncode == 1


def test_baselined_animation_passes_and_only_the_new_one_is_reported(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Old.swift", OLD_UNGUARDED.replace(
        "    }\n}\n", "    }\n    func f() { withAnimation { on = false } }\n}\n"))
    r = check(repo)
    assert r.returncode == 1, r.stdout
    assert "Palace/Old.swift:7: reduce motion" in r.stdout
    assert "Old.swift:5:" not in r.stdout
    write(repo, "Palace/Old.swift", OLD_UNGUARDED + "// unrelated\n")
    assert check(repo).returncode == 0


def test_objc_animation_needs_the_c_function_guard(tmp_path):
    repo = _repo(tmp_path)
    body = "void f(UIView *v) {\n  [UIView animateWithDuration:0.2 animations:^{ v.alpha = 0; }];\n}\n"
    write(repo, "Palace/Fade.m", "#import <UIKit/UIKit.h>\n" + body)
    r = check(repo)
    assert r.returncode == 1, r.stdout
    assert "Palace/Fade.m:3: reduce motion: [UIView animate...]" in r.stdout
    write(repo, "Palace/Fade.m",
          "#import <UIKit/UIKit.h>\nstatic BOOL off(void) { return UIAccessibilityIsReduceMotionEnabled(); }\n"
          + body)
    assert check(repo).returncode == 0


def test_test_targets_are_not_checked(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "PalaceTests/SpinnerTests.swift", motion_view("            .animation(.easeIn, value: on)"))
    write(repo, "Palace/Packages/Kit/Tests/T.swift", vc("TestVC"))
    r = check(repo)
    assert r.returncode == 0, r.stdout


def test_tree_mode_counts_each_rule(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/PushedView.swift", view("PushedView"))
    r = run(repo)
    assert r.returncode == 0
    assert "Palace/Old.swift:5: reduce motion: withAnimation" in r.stdout
    assert "0 fixed font size(s), 1 untitled screen(s), 1 unguarded animation(s) in the tree" in r.stdout


# --- the tracked pre-commit hook ------------------------------------------------

def _hook_repo(tmp_path: Path, rel: str, text: str) -> Path:
    repo = tmp_path / "hookrepo"
    repo.mkdir()
    (repo / "scripts").symlink_to(_REPO / "scripts")
    write(repo, "CLAUDE.md", "")
    _git(repo, "init", "-q")
    _git(repo, "add", "CLAUDE.md")
    _git(repo, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "init")
    write(repo, rel, text)
    _git(repo, "add", "Palace")
    return repo


def _run_hook(repo: Path) -> subprocess.CompletedProcess:
    return subprocess.run(["bash", str(repo / "scripts" / "git-hooks" / "pre-commit")],
                          cwd=repo, capture_output=True, text=True, timeout=120)


def test_tracked_pre_commit_hook_blocks_an_unguarded_animation(tmp_path):
    r = _run_hook(_hook_repo(tmp_path, "Palace/SignInLogic/Spin.swift",
                             motion_view("            .animation(.easeIn, value: on)")))
    assert r.returncode != 0
    assert "fixed_font_size FAIL" in r.stderr, r.stderr


def test_tracked_pre_commit_hook_blocks_an_untitled_view_controller(tmp_path):
    r = _run_hook(_hook_repo(tmp_path, "Palace/SignInLogic/NewVC.swift", vc("NewVC")))
    assert r.returncode != 0
    assert "fixed_font_size FAIL" in r.stderr, r.stderr


# --- precision and parsing edges --------------------------------------------------

def test_children_of_a_titled_destination_container_are_not_screens(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Settings.swift", view(
        "SettingsScreen",
        'NavigationLink {\n            VStack { SettingsHeader(); SettingsDetail() }\n'
        '                .navigationTitle("Detail")\n        } label: { Text("Open") }\n'
        '        .navigationTitle("Settings")'))
    write(repo, "Palace/SettingsHeader.swift", view("SettingsHeader"))
    write(repo, "Palace/SettingsDetail.swift", view("SettingsDetail"))
    r = check(repo)
    assert r.returncode == 0, r.stdout


def test_a_title_three_views_down_titles_the_screen(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Leaf.swift", view("Leaf", 'Text("x").navigationTitle("Pushed")'))
    write(repo, "Palace/Inner.swift", view("Inner", "Leaf()"))
    write(repo, "Palace/Middle.swift", view("Middle", "Inner()"))
    write(repo, "Palace/PushedView.swift", view("PushedView", "Middle()"))
    r = check(repo)
    assert r.returncode == 0, r.stdout


def test_a_title_inside_a_presented_sheet_does_not_title_the_screen(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/PushedView.swift", view(
        "PushedView", 'Text("x").sheet(isPresented: .constant(true)) { Text("s").navigationTitle("Sheet") }'))
    r = check(repo)
    assert r.returncode == 1, r.stdout
    assert "SwiftUI view PushedView" in r.stdout


def test_an_empty_navigation_title_is_not_a_title(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/PushedView.swift", view("PushedView", 'Text("x").navigationTitle("")'))
    assert check(repo).returncode == 1


def test_a_generic_stack_container_is_not_a_screen(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Container.swift",
          "import SwiftUI\nstruct SheetContainer<Content: View>: View {\n"
          "    let content: () -> Content\n    var body: some View {\n"
          "        NavigationStack { content() }\n    }\n}\n")
    r = check(repo)
    assert r.returncode == 0, r.stdout


@pytest.mark.parametrize("decl", ["struct PushedView: SwiftUI.View {",
                                  "struct PushedView: View, Equatable {"])
def test_qualified_and_multiple_conformances_are_views(tmp_path, decl):
    repo = _repo(tmp_path)
    write(repo, "Palace/PushedView.swift", view("PushedView").replace("struct PushedView: View {", decl))
    assert check(repo).returncode == 1


def test_navigation_link_with_a_title_and_trailing_destination(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/List.swift", view(
        "ListScreen", 'NavigationLink("Open") { DetailScreen() }.navigationTitle("List")'))
    write(repo, "Palace/DetailScreen.swift", view("DetailScreen"))
    r = check(repo)
    assert r.returncode == 1, r.stdout
    assert "SwiftUI view DetailScreen" in r.stdout


def test_a_generic_view_controller_is_checked(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/NewVC.swift", vc("NewVC<T>"))
    assert check(repo).returncode == 1


def test_a_brace_or_slashes_inside_string_interpolation_do_not_break_scopes(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Badge.swift",
          'import SwiftUI\nstruct Badge: View {\n    let open = true\n    let u = "\\(open ? "{" : "-")"\n'
          '    let link = "\\(open ? "https://a.org" : "")"\n    var body: some View { Text("b") }\n}\n'
          "struct Spinner: View {\n    @State var on = false\n"
          "    var body: some View { Text(\"x\").animation(.easeIn, value: on) }\n}\n"
          "struct Guarded {\n    let off = UIAccessibility.isReduceMotionEnabled\n}\n")
    r = check(repo)
    assert r.returncode == 1, r.stdout
    assert "Palace/Badge.swift:10: reduce motion: .animation(_:) with no Reduce Motion check in Spinner" in r.stdout


def test_a_value_navigation_link_label_is_not_a_screen(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/List.swift", view(
        "ShelfScreen", 'List { NavigationLink(value: 1) { ShelfRow(id: 1) } }.navigationTitle("Shelf")'))
    write(repo, "Palace/ShelfRow.swift", view("ShelfRow"))
    r = check(repo)
    assert r.returncode == 0, r.stdout


def test_a_raw_string_with_a_literal_interpolation_marker_does_not_hide_code(tmp_path):
    repo = _repo(tmp_path)
    write(repo, "Palace/Fade.swift",
          'import SwiftUI\nlet pattern = #"\\("#\n'
          "struct Fade: View {\n    @State var on = false\n"
          "    var body: some View { Text(\"x\").animation(.easeIn, value: on) }\n}\n")
    r = check(repo)
    assert r.returncode == 1, r.stdout
    assert "Palace/Fade.swift:5: reduce motion" in r.stdout
