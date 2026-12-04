#!/usr/bin/env python3
"""Merge two versions of project.pbxproj by replaying one side's file changes.

Take THEIR project file whole, then re-apply OUR source-file additions,
removals and build-setting changes to it with pbxproj_add_swift.rb,
pbxproj_remove_swift.rb and pbxproj_inspect.rb. Our changes are read from
the project files themselves (base vs ours), so each added file keeps the
targets it had on our side.

A textual 3-way merge cannot do this when one side deleted entries next to
lines the other side added: the conflict hunk then carries the deleted lines
on one side, and keeping both sides restores them. The replay has no hunks.

It refuses, leaving the merge to a person, when:
  - our side changed anything other than source membership and build
    settings (targets, phases, packages, resources, per-file flags, group
    names or placement): our delta replayed onto the base must give back
    our file exactly;
  - both sides changed the same file's membership or the same setting
    differently;
  - the result does not hold exactly their membership plus our delta.

The result is deterministic apart from the UUIDs the gem generates, so a
merge commit can be checked by replaying it again and comparing the
UUID-free description (`--check-merge`).

    pbxproj_replay.py --base O --ours A --theirs B [--output R]
    pbxproj_replay.py --check-merge <merge-commit> [--repo DIR]
Exit 0 means resolved (or matched); 1 means a person must resolve it.
"""

from __future__ import annotations

import argparse
import json
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass, field
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent
INSPECT = SCRIPTS / "pbxproj_inspect.rb"
ADD = SCRIPTS / "pbxproj_add_swift.rb"
REMOVE = SCRIPTS / "pbxproj_remove_swift.rb"
PROJECT_FILE = "Palace.xcodeproj/project.pbxproj"

# What pbxproj_add_swift.rb can recreate: compiled sources in a Sources
# phase, headers in none.
COMPILED = (".swift", ".m", ".mm", ".c", ".cpp", ".cc")
HEADERS = (".h", ".hpp")
SOURCES_PHASE = "PBXSourcesBuildPhase"


class Refusal(Exception):
    """The merge is not one this replay may resolve."""


@dataclass
class Plan:
    removals: list[str] = field(default_factory=list)
    # targets tuple -> paths, so one add invocation per target set
    additions: dict[tuple[str, ...], list[str]] = field(default_factory=dict)
    settings: list[dict] = field(default_factory=list)
    expected_members: dict[str, list[str]] = field(default_factory=dict)
    expected_configs: dict[str, dict] = field(default_factory=dict)


def _run(cmd: list[str], **kw) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, capture_output=True, text=True, **kw)


def describe(pbxproj_text: str, workdir: Path, tag: str) -> dict:
    """The UUID-free description pbxproj_inspect.rb prints."""
    project = workdir / tag / PROJECT_FILE
    project.parent.mkdir(parents=True, exist_ok=True)
    project.write_text(pbxproj_text, encoding="utf-8")
    result = _run(["ruby", str(INSPECT), "dump", str(project)])
    if result.returncode != 0:
        raise Refusal(f"could not read the {tag} project: {result.stderr.strip()[:200]}")
    return json.loads(result.stdout)


def _target_names(entries: list[str]) -> tuple[str, ...]:
    return tuple(sorted(e.split(":", 1)[0] for e in entries))


def _replayable(path: str, entries: list[str]) -> bool:
    if path.endswith(HEADERS):
        return entries == []
    if not path.endswith(COMPILED):
        return False
    return all(e.endswith(":" + SOURCES_PHASE) for e in entries)


def plan(base: dict, ours: dict, theirs: dict) -> Plan:
    """Our delta against base, checked against their file. Pure; no I/O."""
    out = Plan()

    for uuid in sorted(set(base["residual"]) | set(ours["residual"])):
        was, now = base["residual"].get(uuid), ours["residual"].get(uuid)
        if was == now or theirs["residual"].get(uuid) == now:
            continue
        isa = (now or was or {}).get("isa", uuid)
        raise Refusal(f"our side changed {isa} {uuid}, which only a person can merge")

    members = dict(theirs["members"])
    for path in sorted(set(base["members"]) | set(ours["members"])):
        was, now = base["members"].get(path), ours["members"].get(path)
        if was == now:
            continue
        current = theirs["members"].get(path)
        if current == now:
            continue  # both sides made the same change
        if current != was:
            raise Refusal(f"both sides changed {path}: ours {now}, theirs {current}")
        for entries in (was, now):
            if entries is not None and not _replayable(path, entries):
                raise Refusal(f"{path} {entries} is not a source-file membership change")
        if was is not None:
            out.removals.append(path)
            members.pop(path, None)
        if now is not None:
            out.additions.setdefault(_target_names(now), []).append(path)
            members[path] = now
    out.expected_members = dict(sorted(members.items()))

    configs = {uuid: dict(s) for uuid, s in theirs["configs"].items()}
    for uuid in sorted(set(base["configs"]) | set(ours["configs"])):
        was, now = base["configs"].get(uuid, {}), ours["configs"].get(uuid, {})
        for key in sorted(set(was) | set(now)):
            if was.get(key) == now.get(key):
                continue
            if uuid not in configs:
                raise Refusal(f"build configuration {uuid} is gone on their side")
            current = configs[uuid].get(key)
            if current == now.get(key):
                continue
            if current != was.get(key):
                raise Refusal(f"both sides changed {key} in {uuid}")
            out.settings.append({"config": uuid, "key": key, "value": now.get(key)})
            if now.get(key) is None:
                configs[uuid].pop(key, None)
            else:
                configs[uuid][key] = now[key]
    out.expected_configs = configs
    return out


def apply(theirs_text: str, p: Plan, workdir: Path) -> str:
    """Their file with our delta applied, through the repo's own scripts."""
    root = workdir / "result"
    project = root / PROJECT_FILE
    project.parent.mkdir(parents=True, exist_ok=True)
    project.write_text(theirs_text, encoding="utf-8")
    project_dir = str(project.parent)

    if p.removals:
        result = _run(["ruby", str(REMOVE), "--project", project_dir, *p.removals])
        if result.returncode != 0:
            raise Refusal(f"pbxproj_remove_swift.rb failed: {result.stderr.strip()[:200]}")
    for targets, paths in sorted(p.additions.items()):
        # pbxproj_add_swift.rb checks each file exists; only the name matters.
        for path in paths:
            (root / path).parent.mkdir(parents=True, exist_ok=True)
            (root / path).touch()
        result = _run(
            ["ruby", str(ADD), "--project", project_dir, "--repo-root", str(root),
             "--targets", ",".join(targets), "--force-targets", *paths]
        )
        if result.returncode != 0:
            raise Refusal(f"pbxproj_add_swift.rb failed: {(result.stderr or result.stdout).strip()[:200]}")
    if p.settings:
        changes = workdir / "settings.json"
        changes.write_text(json.dumps(p.settings), encoding="utf-8")
        result = _run(["ruby", str(INSPECT), "set-settings", str(project), str(changes)])
        if result.returncode != 0:
            raise Refusal(f"setting build settings failed: {result.stderr.strip()[:200]}")

    lint = _run(["plutil", "-lint", str(project)]) if shutil.which("plutil") else None
    if lint is not None and lint.returncode != 0:
        raise Refusal(f"plutil -lint rejected the result: {lint.stdout.strip()[:200]}")
    return project.read_text(encoding="utf-8")


def _diff_keys(a: dict, b: dict) -> list[str]:
    return sorted(k for k in set(a) | set(b) if a.get(k) != b.get(k))


def check_complete(own: dict, ours: dict) -> None:
    """Our delta replayed onto the base must give back our file.

    The plan reads membership and settings only. A group renamed or added,
    a file moved between groups that keeps its path, or a file reference
    renamed is in neither, and would be dropped without a word.
    """
    for key in ("members", "configs", "residual", "files", "groups"):
        if own[key] == ours[key]:
            continue
        if isinstance(own[key], dict):
            diff = _diff_keys(own[key], ours[key])
        else:
            diff = sorted(set(own[key]) ^ set(ours[key]))
        raise Refusal(f"our side changed {key} beyond adding and removing files: {diff[:5]}")


def verify(result: dict, theirs: dict, p: Plan, base: dict, own: dict) -> None:
    """The result must be their file plus our delta, and nothing else."""
    if result["members"] != p.expected_members:
        diff = _diff_keys(result["members"], p.expected_members)
        raise Refusal("replayed membership differs from the plan for: " + ", ".join(diff[:10]))
    if result["configs"] != p.expected_configs:
        raise Refusal("replayed build settings differ from the plan")
    if result["residual"] != theirs["residual"]:
        raise Refusal("the replay changed something outside membership and settings")
    ours_paths = set(p.removals) | {f for paths in p.additions.values() for f in paths}
    for path in sorted(set(result["files"]) | set(theirs["files"])):
        want = own["files"].get(path) if path in ours_paths else theirs["files"].get(path)
        if result["files"].get(path) != want:
            raise Refusal(f"replayed file layout differs for {path}")
    added = set(result["groups"]) - set(theirs["groups"])
    removed = set(theirs["groups"]) - set(result["groups"])
    # A group their side pruned comes back when one of our files needs it.
    if not added <= set(own["groups"]):
        raise Refusal(f"the replay created groups our side did not: {sorted(added)[:5]}")
    if not removed <= set(base["groups"]) - set(own["groups"]):
        raise Refusal(f"the replay removed groups our side did not: {sorted(removed)[:5]}")


def replay(base_text: str, ours_text: str, theirs_text: str) -> str:
    if shutil.which("ruby") is None:
        raise Refusal("ruby is not installed")
    with tempfile.TemporaryDirectory(prefix="pbxproj-replay-") as tmp:
        work = Path(tmp)
        base = describe(base_text, work, "base")
        ours = describe(ours_text, work, "ours")
        theirs = describe(theirs_text, work, "theirs")
        p = plan(base, ours, theirs)
        own = describe(apply(base_text, plan(base, ours, base), work / "own"), work, "own-check")
        check_complete(own, ours)
        text = apply(theirs_text, p, work / "merge")
        verify(describe(text, work, "check"), theirs, p, base, own)
        return text


def comparable(description: dict) -> dict:
    """What two correct resolutions of one merge must agree on."""
    return {k: description[k] for k in ("members", "configs", "residual", "files", "groups")}


def check_merge(repo: Path, commit: str) -> int:
    """Replay a merge commit's project file and compare with what was committed."""

    def git(*args: str) -> str:
        result = _run(["git", "-C", str(repo), *args])
        if result.returncode != 0:
            raise Refusal(f"git {' '.join(args)}: {result.stderr.strip()[:200]}")
        return result.stdout

    parents = git("rev-list", "--parents", "-n", "1", commit).split()[1:]
    if len(parents) != 2:
        raise Refusal(f"{commit} is not a two-parent merge")
    ours_c, theirs_c = parents
    base_c = git("merge-base", ours_c, theirs_c).strip()
    texts = {c: git("show", f"{c}:{PROJECT_FILE}") for c in (base_c, ours_c, theirs_c, commit)}
    replayed = replay(texts[base_c], texts[ours_c], texts[theirs_c])
    with tempfile.TemporaryDirectory(prefix="pbxproj-check-") as tmp:
        want = comparable(describe(replayed, Path(tmp), "replayed"))
        got = comparable(describe(texts[commit], Path(tmp), "committed"))
    if want == got:
        print(f"[pbxproj-replay] {commit}: committed project file matches the replay")
        return 0
    for key in want:
        if want[key] == got[key]:
            continue
        if isinstance(want[key], dict):
            diff = sorted(k for k in set(want[key]) | set(got[key])
                          if want[key].get(k) != got[key].get(k))
        else:
            diff = sorted(set(want[key]) ^ set(got[key]))
        print(f"[pbxproj-replay] {commit}: {key} differs: {diff[:10]}")
    return 1


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--base")
    parser.add_argument("--ours")
    parser.add_argument("--theirs")
    parser.add_argument("--output", help="where to write (default: --ours)")
    parser.add_argument("--check-merge", metavar="COMMIT")
    parser.add_argument("--repo", default=".")
    args = parser.parse_args(argv)
    try:
        if args.check_merge:
            return check_merge(Path(args.repo), args.check_merge)
        if not (args.base and args.ours and args.theirs):
            parser.error("--base, --ours and --theirs are required without --check-merge")
        text = replay(*(Path(p).read_text(encoding="utf-8")
                        for p in (args.base, args.ours, args.theirs)))
    except Refusal as refusal:
        print(f"[pbxproj-replay] refusing: {refusal}", file=sys.stderr)
        return 1
    Path(args.output or args.ours).write_text(text, encoding="utf-8")
    return 0


if __name__ == "__main__":
    sys.exit(main())
