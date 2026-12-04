"""Tests for pbxproj_replay.py, the merge driver's fallback.

The replay takes their project file and re-applies our source-file and
build-setting changes. Each case builds real projects with the xcodeproj gem
and edits them with the repo's own add and remove scripts, because the merge
shapes that failed by hand (one side deleting files, both sides adding) only
exist in a parsed object graph, not in a hand-written fragment.
"""

import importlib.util
import json
import pathlib
import shutil
import subprocess
import sys
import textwrap

import pytest

SCRIPTS = pathlib.Path(__file__).resolve().parent.parent
_spec = importlib.util.spec_from_file_location(
    "pbxproj_replay", SCRIPTS / "pbxproj_replay.py"
)
replay = importlib.util.module_from_spec(_spec)
# dataclasses looks the module up by name while the class is built.
sys.modules.setdefault("pbxproj_replay", replay)
_spec.loader.exec_module(replay)

PROJECT = "Palace.xcodeproj/project.pbxproj"
PROD = "Palace,Palace-noDRM"

MAKE_BASE = textwrap.dedent(
    """
    require 'fileutils'
    require 'xcodeproj'
    root = ARGV[0]
    proj = Xcodeproj::Project.new(File.join(root, 'Palace.xcodeproj'))
    proj.new_target(:application, 'Palace', :ios, '17.0')
    proj.new_target(:application, 'Palace-noDRM', :ios, '17.0')
    proj.new_target(:unit_test_bundle, 'PalaceTests', :ios, '17.0')
    proj.save
    """
)


def _require_gem():
    assert shutil.which("ruby"), "ruby is required (tooling-checks installs it)"
    probe = subprocess.run(["ruby", "-e", "require 'xcodeproj'"], capture_output=True)
    assert probe.returncode == 0, "the xcodeproj gem is required"


class Repo:
    """A scratch checkout holding one project file and the sources it names."""

    def __init__(self, root: pathlib.Path):
        self.root = root

    @property
    def project(self) -> pathlib.Path:
        return self.root / PROJECT

    def text(self) -> str:
        return self.project.read_text()

    def copy(self, name: str) -> "Repo":
        dest = self.root.parent / name
        shutil.copytree(self.root, dest)
        return Repo(dest)

    def add(self, targets: str, *paths: str) -> "Repo":
        for p in paths:
            (self.root / p).parent.mkdir(parents=True, exist_ok=True)
            (self.root / p).touch()
        subprocess.run(
            ["ruby", str(SCRIPTS / "pbxproj_add_swift.rb"),
             "--project", str(self.project.parent), "--repo-root", str(self.root),
             "--targets", targets, "--force-targets", *paths],
            check=True, capture_output=True,
        )
        return self

    def remove(self, *paths: str) -> "Repo":
        subprocess.run(
            ["ruby", str(SCRIPTS / "pbxproj_remove_swift.rb"),
             "--project", str(self.project.parent), *paths],
            check=True, capture_output=True,
        )
        return self

    def set_setting(self, key: str, value: str) -> "Repo":
        script = (
            "require 'xcodeproj'; p = Xcodeproj::Project.open(ARGV[0]); "
            "p.objects.grep(Xcodeproj::Project::Object::XCBuildConfiguration)"
            ".each { |c| c.build_settings[ARGV[1]] = ARGV[2] }; p.save"
        )
        subprocess.run(
            ["ruby", "-e", script, str(self.project.parent), key, value],
            check=True, capture_output=True,
        )
        return self


@pytest.fixture
def base(tmp_path) -> Repo:
    _require_gem()
    root = tmp_path / "base"
    root.mkdir()
    subprocess.run(["ruby", "-e", MAKE_BASE, str(root)], check=True)
    repo = Repo(root)
    repo.add(PROD, "Palace/Existing/Kept.swift", "Palace/Existing/Doomed.swift")
    repo.add("PalaceTests", "PalaceTests/DoomedTests.swift")
    return repo


def describe(text: str, tmp_path: pathlib.Path, tag: str) -> dict:
    return replay.describe(text, tmp_path / "describe", tag)


def members_of(text, tmp_path, tag="r"):
    return describe(text, tmp_path, tag)["members"]


def test_two_branches_adding_different_files_keep_both_with_their_targets(base, tmp_path):
    ours = base.copy("ours").add(PROD, "Palace/Feature/Ours.swift")
    theirs = base.copy("theirs").add("PalaceTests", "PalaceTests/TheirsTests.swift")

    result = replay.replay(base.text(), ours.text(), theirs.text())

    members = members_of(result, tmp_path)
    assert members["Palace/Feature/Ours.swift"] == [
        "Palace-noDRM:PBXSourcesBuildPhase", "Palace:PBXSourcesBuildPhase"
    ]
    assert members["PalaceTests/TheirsTests.swift"] == ["PalaceTests:PBXSourcesBuildPhase"]


def test_files_their_side_deleted_stay_deleted(base, tmp_path):
    """The #1940 shape: develop deleted files this branch never touched."""
    ours = base.copy("ours").add("PalaceTests", "PalaceTests/OursTests.swift")
    theirs = base.copy("theirs").remove(
        "Palace/Existing/Doomed.swift", "PalaceTests/DoomedTests.swift"
    )

    members = members_of(replay.replay(base.text(), ours.text(), theirs.text()), tmp_path)

    assert "Palace/Existing/Doomed.swift" not in members
    assert "PalaceTests/DoomedTests.swift" not in members
    assert "PalaceTests/OursTests.swift" in members
    assert "Palace/Existing/Kept.swift" in members


def test_files_our_side_deleted_are_removed_from_theirs(base, tmp_path):
    ours = base.copy("ours").remove("Palace/Existing/Doomed.swift")
    theirs = base.copy("theirs").add("PalaceTests", "PalaceTests/TheirsTests.swift")

    members = members_of(replay.replay(base.text(), ours.text(), theirs.text()), tmp_path)

    assert "Palace/Existing/Doomed.swift" not in members
    assert "PalaceTests/TheirsTests.swift" in members


def test_both_adding_the_same_file_keeps_one_entry(base, tmp_path):
    ours = base.copy("ours").add(PROD, "Palace/Feature/Same.swift", "Palace/Feature/Ours.swift")
    theirs = base.copy("theirs").add(PROD, "Palace/Feature/Same.swift")

    result = replay.replay(base.text(), ours.text(), theirs.text())

    assert members_of(result, tmp_path)["Palace/Feature/Same.swift"] == [
        "Palace-noDRM:PBXSourcesBuildPhase", "Palace:PBXSourcesBuildPhase"
    ]
    assert result.count("/* Same.swift in Sources */ = {isa = PBXBuildFile") == 2


def test_both_adding_the_same_file_to_different_targets_is_refused(base):
    ours = base.copy("ours").add(PROD, "Palace/Feature/Same.swift")
    theirs = base.copy("theirs").add("Palace", "Palace/Feature/Same.swift")

    with pytest.raises(replay.Refusal, match="both sides changed Palace/Feature/Same.swift"):
        replay.replay(base.text(), ours.text(), theirs.text())


def test_our_build_setting_change_is_carried_onto_theirs(base, tmp_path):
    """The #1916 shape: a DEBUG_INFORMATION_FORMAT change with develop's new files."""
    ours = base.copy("ours").set_setting("DEBUG_INFORMATION_FORMAT", "dwarf")
    theirs = base.copy("theirs").add("PalaceTests", "PalaceTests/TheirsTests.swift")

    result = describe(replay.replay(base.text(), ours.text(), theirs.text()), tmp_path, "r")

    formats = {c.get("DEBUG_INFORMATION_FORMAT") for c in result["configs"].values()}
    assert formats == {"dwarf"}
    assert "PalaceTests/TheirsTests.swift" in result["members"]


def test_their_build_setting_change_survives(base, tmp_path):
    ours = base.copy("ours").add(PROD, "Palace/Feature/Ours.swift")
    theirs = base.copy("theirs").set_setting("DEBUG_INFORMATION_FORMAT", "dwarf")

    result = describe(replay.replay(base.text(), ours.text(), theirs.text()), tmp_path, "r")

    assert {c.get("DEBUG_INFORMATION_FORMAT") for c in result["configs"].values()} == {"dwarf"}
    assert "Palace/Feature/Ours.swift" in result["members"]


def test_both_sides_changing_one_setting_differently_is_refused(base):
    ours = base.copy("ours").set_setting("CURRENT_PROJECT_VERSION", "510")
    theirs = base.copy("theirs").set_setting("CURRENT_PROJECT_VERSION", "520")

    with pytest.raises(replay.Refusal, match="both sides changed CURRENT_PROJECT_VERSION"):
        replay.replay(base.text(), ours.text(), theirs.text())


def test_a_change_outside_membership_and_settings_is_refused(base):
    """A new target cannot be replayed by the add script, so a person merges it."""
    ours = base.copy("ours")
    subprocess.run(
        ["ruby", "-e",
         "require 'xcodeproj'; p = Xcodeproj::Project.open(ARGV[0]); "
         "p.new_target(:framework, 'Extra', :ios, '17.0'); p.save",
         str(ours.project.parent)],
        check=True,
    )
    theirs = base.copy("theirs").add("PalaceTests", "PalaceTests/TheirsTests.swift")

    with pytest.raises(replay.Refusal, match="only a person can merge"):
        replay.replay(base.text(), ours.text(), theirs.text())


LAYOUT_EDITS = {
    "file_moved_into_a_pathless_group": (
        "g = p.main_group.new_group('Virtual'); "
        "f = p.files.find { |r| r.path == 'Kept.swift' }; f.move(g)"
    ),
    "group_renamed": "p.main_group['Palace'].name = 'App'",
    "empty_group_added": "p.main_group.new_group('Empty', 'Empty')",
    "file_reference_renamed": "p.files.find { |r| r.path == 'Kept.swift' }.name = 'Renamed.swift'",
}


@pytest.mark.parametrize("edit", sorted(LAYOUT_EDITS))
def test_a_layout_change_the_add_script_cannot_repeat_is_refused(base, edit):
    """Each of these keeps every path and target, so only the layout shows it."""
    ours = base.copy("ours")
    subprocess.run(
        ["ruby", "-e",
         f"require 'xcodeproj'; p = Xcodeproj::Project.open(ARGV[0]); {LAYOUT_EDITS[edit]}; p.save",
         str(ours.project.parent)],
        check=True,
    )
    theirs = base.copy("theirs").add("PalaceTests", "PalaceTests/TheirsTests.swift")

    with pytest.raises(replay.Refusal, match="beyond adding and removing files"):
        replay.replay(base.text(), ours.text(), theirs.text())


def test_a_resource_file_is_refused(base):
    ours = base.copy("ours")
    (ours.root / "Palace/Feature").mkdir(parents=True)
    (ours.root / "Palace/Feature/data.json").write_text("{}")
    subprocess.run(
        ["ruby", "-e",
         "require 'xcodeproj'; p = Xcodeproj::Project.open(ARGV[0]); "
         "f = p.main_group.new_file(ARGV[1]); "
         "p.targets.first.resources_build_phase.add_file_reference(f); p.save",
         str(ours.project.parent), str(ours.root / "Palace/Feature/data.json")],
        check=True,
    )
    theirs = base.copy("theirs").add("PalaceTests", "PalaceTests/TheirsTests.swift")

    with pytest.raises(replay.Refusal):
        replay.replay(base.text(), ours.text(), theirs.text())


def test_the_plan_for_an_unchanged_side_is_empty(base, tmp_path):
    theirs = base.copy("theirs").add("PalaceTests", "PalaceTests/TheirsTests.swift")
    d = describe(base.text(), tmp_path, "b")

    p = replay.plan(d, d, describe(theirs.text(), tmp_path, "t"))

    assert (p.removals, p.additions, p.settings) == ([], {}, [])


# --- wiring: git calls the driver, the driver falls back to the replay ------


def _git(cwd, *args):
    return subprocess.run(["git", "-C", str(cwd), *args], check=True,
                          capture_output=True, text=True).stdout


def _merge_repo(tmp_path, base: Repo, ours: Repo, theirs: Repo) -> pathlib.Path:
    """A git repo whose two branches carry `ours` and `theirs`."""
    repo = tmp_path / "git"
    repo.mkdir()
    _git(repo, "init", "-q", "-b", "main")
    _git(repo, "config", "user.email", "t@example.com")
    _git(repo, "config", "user.name", "t")
    _git(repo, "config", "merge.pbxproj.driver",
         f"{sys.executable} {SCRIPTS / 'pbxproj_merge_driver.py'} --base %O --ours %A --theirs %B")
    (repo / ".gitattributes").write_text("*.pbxproj text merge=pbxproj\n")
    (repo / "Palace.xcodeproj").mkdir()

    def commit(src: Repo, msg: str):
        shutil.copy(src.project, repo / PROJECT)
        _git(repo, "add", "-A")
        _git(repo, "commit", "-q", "-m", msg)

    commit(base, "base")
    _git(repo, "checkout", "-q", "-b", "develop")
    commit(theirs, "theirs")
    _git(repo, "checkout", "-q", "main")
    commit(ours, "ours")
    return repo


def test_git_merge_with_a_deletion_on_develop_resolves_through_the_driver(base, tmp_path):
    """End to end: the shape that refused four times on one day now merges."""
    ours = base.copy("ours").add("PalaceTests", "PalaceTests/OursTests.swift")
    theirs = base.copy("theirs").remove("Palace/Existing/Doomed.swift").add(
        "PalaceTests", "PalaceTests/TheirsTests.swift"
    )
    repo = _merge_repo(tmp_path, base, ours, theirs)

    merged = subprocess.run(["git", "-C", str(repo), "merge", "--no-edit", "develop"],
                            capture_output=True, text=True)

    assert merged.returncode == 0, merged.stderr
    members = members_of((repo / PROJECT).read_text(), tmp_path)
    assert "PalaceTests/OursTests.swift" in members
    assert "PalaceTests/TheirsTests.swift" in members
    assert "Palace/Existing/Doomed.swift" not in members
    assert replay.check_merge(repo, "HEAD") == 0


def test_git_merge_falls_back_to_the_replay_when_the_text_merge_refuses(base, tmp_path):
    """Both sides adding one file under two keys refuses as text; the replay keeps one."""
    ours = base.copy("ours").add(PROD, "Palace/Feature/Same.swift", "Palace/Feature/Ours.swift")
    theirs = base.copy("theirs").remove("Palace/Existing/Doomed.swift").add(
        PROD, "Palace/Feature/Same.swift"
    )
    repo = _merge_repo(tmp_path, base, ours, theirs)

    merged = subprocess.run(["git", "-C", str(repo), "merge", "--no-edit", "develop"],
                            capture_output=True, text=True)

    assert merged.returncode == 0, merged.stderr
    assert "text merge refused" in merged.stderr
    assert "resolved by replaying" in merged.stderr
    members = members_of((repo / PROJECT).read_text(), tmp_path)
    assert members["Palace/Feature/Same.swift"] == [
        "Palace-noDRM:PBXSourcesBuildPhase", "Palace:PBXSourcesBuildPhase"
    ]
    assert "Palace/Feature/Ours.swift" in members
    assert "Palace/Existing/Doomed.swift" not in members


def test_git_merge_stops_for_a_person_when_both_paths_refuse(base):
    ours = base.copy("ours").set_setting("CURRENT_PROJECT_VERSION", "510")
    theirs = base.copy("theirs").set_setting("CURRENT_PROJECT_VERSION", "520")
    repo = _merge_repo(base.root.parent, base, ours, theirs)

    merged = subprocess.run(["git", "-C", str(repo), "merge", "--no-edit", "develop"],
                            capture_output=True, text=True)

    assert merged.returncode != 0
    assert "replay refused" in merged.stderr
    assert PROJECT in _git(repo, "diff", "--name-only", "--diff-filter=U")


def test_check_merge_fails_a_merge_that_took_theirs_whole(base, tmp_path):
    """The reproducibility check must be able to say no."""
    ours = base.copy("ours").add("PalaceTests", "PalaceTests/OursTests.swift")
    theirs = base.copy("theirs").add("PalaceTests", "PalaceTests/TheirsTests.swift")
    repo = _merge_repo(tmp_path, base, ours, theirs)
    subprocess.run(["git", "-C", str(repo), "merge", "--no-commit", "-s", "ours", "develop"],
                   check=True, capture_output=True)
    shutil.copy(theirs.project, repo / PROJECT)
    _git(repo, "commit", "-q", "-am", "took theirs")

    assert replay.check_merge(repo, "HEAD") == 1
