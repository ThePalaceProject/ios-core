#!/usr/bin/env python3
"""Propose the unit-test classes a pull request's changes can affect.

This is the selector behind CI_TEST_SELECTION's `package` and `impact` stages.
It writes a proposal for scripts/ci-test-selection.py, which decides whether to
use it. A proposal is `full` unless every changed path is understood.

Every changed path falls in one of these kinds:

  ignored        cannot change the unit-test result (ci-unit-test-relevance.py)
  package        a .swift file under Palace/Packages/<P>/Sources or Tests
  test           a PalaceTests .swift file that declares test classes
  app            a .swift file anywhere else under Palace/
  project        Palace.xcodeproj/project.pbxproj, when its diff only adds
                 Swift files (file references, build files, group entries)
  build          a UI-test source (PalaceUITests/): every selected run still
                 builds it, and no unit-test class lives there
  full           anything else, with the reason

These always run the full suite (`full` kind):

  - a project file change that is not an addition of Swift files, an
    unreadable or absent project diff, any other Palace.xcodeproj file
    (schemes, Package.resolved)
  - any Package.swift or Package.resolved
  - any submodule path
  - a file on the unit-test path: the workflow, its actions, a script it runs
  - PalaceTests/Mocks/, a PalaceTests .swift file with no test class, a test
    base class (a class another test class inherits from), any non-Swift file
    under PalaceTests (fixtures, localized strings)
  - any non-Swift file that can affect the tests: resources, .strings, plists,
    xcconfig, Objective-C sources and headers, bridging headers
  - any path this script does not know

    python3 scripts/ci-test-impact.py propose --stage package|impact \\
        --changed FILE [--pbxproj-diff FILE] [--coverage-map MAP --map-behind N] \\
        --out proposal.json
    python3 scripts/ci-test-impact.py reference-map --out reference-map.json
"""
from __future__ import annotations

import argparse
import datetime as dt
import importlib.util
import json
import re
import sys
from dataclasses import dataclass, field
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
PROJECT_FILE = "Palace.xcodeproj/project.pbxproj"
PACKAGES_DIR = "Palace/Packages/"
TEST_ROOT = "PalaceTests/"
TEST_BUNDLE = "PalaceTests"
STAGES = ("package", "impact")


def _load(name: str, file: str):
    spec = importlib.util.spec_from_file_location(name, REPO / "scripts" / file)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


# --------------------------------------------------------------------------
# The project file diff
# --------------------------------------------------------------------------

_ID = r"[0-9A-Z]{24}"
_SWIFT = r"[^/*\n]+\.swift"
_BUILD_FILE = re.compile(
    rf"^\t\t(?P<id>{_ID}) /\* (?P<name>{_SWIFT}) in Sources \*/ = \{{isa = PBXBuildFile; "
    rf"fileRef = (?P<ref>{_ID}) /\* (?P=name) \*/; \}};$")
_FILE_REF = re.compile(
    rf"^\t\t(?P<id>{_ID}) /\* (?P<name>{_SWIFT}) \*/ = \{{isa = PBXFileReference; "
    r"(?:includeInIndex = 1; )?(?:fileEncoding = 4; )?lastKnownFileType = sourcecode\.swift; "
    r'(?:name = [^;]+; )?path = (?P<path>"[^"\n]+\.swift"|[^;"\n]+\.swift); sourceTree = "<group>"; \};$')
_SWIFT_CHILD = re.compile(rf"^\t+(?P<id>{_ID}) /\* (?P<name>{_SWIFT})(?: in Sources)? \*/,$")
_ANY_CHILD = re.compile(rf"^\t+(?P<id>{_ID}) /\* [^*\n]+ \*/,$")
_GROUP_OPEN = re.compile(rf"^\t\t(?P<id>{_ID}) /\* [^*\n]+ \*/ = \{{$")
_GROUP_BODY = (
    re.compile(r"^\t\t\tisa = PBXGroup;$"),
    re.compile(r"^\t\t\tchildren = \($"),
    re.compile(rf"^\t\t\t\t{_ID} /\* [^*\n]+ \*/,$"),
    re.compile(r"^\t\t\t\);$"),
    re.compile(r"^\t\t\t(?:path|name) = [^;\n]+;$"),
    re.compile(r'^\t\t\tsourceTree = "<group>";$'),
)
_GROUP_CLOSE = re.compile(r"^\t\t\};$")


@dataclass
class ProjectDiff:
    ok: bool
    reason: str = ""
    new_swift: list[str] = field(default_factory=list)


def parse_project_diff(diff: str) -> ProjectDiff:
    """-> whether the project-file diff only adds Swift files.

    Accepted added lines: a PBXBuildFile for a .swift file in a Sources phase,
    a PBXFileReference of type sourcecode.swift, a .swift entry in a group or a
    Sources phase, and a whole new PBXGroup (its open line, body and close
    line), plus a group entry that names a group the same diff adds. Any
    removed line, any other added line, and a diff with no added line are not
    accepted: the caller then runs the full suite.
    """
    added: list[str] = []
    for line in diff.splitlines():
        if line.startswith(("diff --git", "index ", "--- ", "+++ ", "@@", "new file mode",
                            "old mode", "new mode", "similarity", "rename ")):
            continue
        if line.startswith("Binary files"):
            return ProjectDiff(False, "the project diff is binary")
        if line.startswith("-"):
            return ProjectDiff(False, f"the project diff removes or edits a line: {line[1:].strip()[:120]}")
        if line.startswith("+"):
            added.append(line[1:])
        elif line.startswith("\\"):
            continue
        elif line and not line.startswith(" "):
            return ProjectDiff(False, f"unrecognised project diff line: {line[:120]}")
    if not added:
        return ProjectDiff(False, "the project diff adds no line")

    new_groups: set[str] = set()
    group_children: list[str] = []
    new_swift: list[str] = []
    file_refs: set[str] = set()
    build_files: dict[str, str] = {}     # build file id -> the file reference it names
    swift_entries: list[str] = []
    i = 0
    while i < len(added):
        line = added[i]
        m = _GROUP_OPEN.match(line)
        if m and i + 1 < len(added) and _GROUP_BODY[0].match(added[i + 1]):
            j = i + 1
            while j < len(added) and not _GROUP_CLOSE.match(added[j]):
                if not any(p.match(added[j]) for p in _GROUP_BODY):
                    return ProjectDiff(False, f"a new group holds an unexpected line: {added[j].strip()[:120]}")
                j += 1
            if j == len(added):
                return ProjectDiff(False, "a new group is not closed in the diff")
            new_groups.add(m.group("id"))
            i = j + 1
            continue
        if m2 := _BUILD_FILE.match(line):
            build_files[m2.group("id")] = m2.group("ref")
            i += 1
            continue
        if m2 := _FILE_REF.match(line):
            file_refs.add(m2.group("id"))
            new_swift.append(m2.group("path").strip('"'))
            i += 1
            continue
        if m2 := _SWIFT_CHILD.match(line):
            swift_entries.append(m2.group("id"))
            i += 1
            continue
        if m3 := _ANY_CHILD.match(line):
            group_children.append(m3.group("id"))
            i += 1
            continue
        return ProjectDiff(False, f"the project diff adds a line that is not a Swift file: {line.strip()[:120]}")
    # Every entry must name an object this diff creates. A build file for an
    # existing file reference adds that file to another target, which changes
    # what a target compiles; an entry for an existing object moves it.
    unknown = [g for g in group_children if g not in new_groups]
    if unknown:
        return ProjectDiff(False, f"the project diff adds a group entry for an existing object {unknown[0]}")
    old_refs = sorted(r for r in build_files.values() if r not in file_refs)
    if old_refs:
        return ProjectDiff(False, f"the project diff adds an existing file {old_refs[0]} to a target")
    stray = [e for e in swift_entries if e not in file_refs and e not in build_files]
    if stray:
        return ProjectDiff(False, f"the project diff adds an entry for an existing object {stray[0]}")
    return ProjectDiff(True, "", sorted(set(new_swift)))


# --------------------------------------------------------------------------
# The test sources
# --------------------------------------------------------------------------

_CLASS_DECL = re.compile(
    r"^(?:@[A-Za-z]+(?:\([^)]*\))?\s+)*(?:(?:final|open|public|internal|private|fileprivate)\s+)*"
    r"class\s+(?P<name>[A-Za-z_][A-Za-z0-9_]*)\s*(?:<[^>]*>)?\s*:\s*(?P<base>[A-Za-z_][A-Za-z0-9_.]*)",
    re.M)
_TOP_DECL = re.compile(
    r"^(?:@[A-Za-z]+(?:\([^)]*\))?\s+)*(?:(?:final|open|public|internal|private|fileprivate|nonisolated|static)\s+)*"
    r"(?:class|struct|enum|actor|protocol|typealias|func|let|var)\s+(?P<name>[A-Za-z_][A-Za-z0-9_]*)", re.M)
_TOP_EXT = re.compile(r"^(?:@[A-Za-z]+\s+)*(?:(?:public|internal|private|fileprivate)\s+)?extension\s+(?P<name>[A-Za-z_][A-Za-z0-9_.]*)", re.M)
_WORDS = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
_TEST_FUNC = re.compile(r"^\s+(?:@[A-Za-z]+\s+)*(?:(?:override|public|internal|open|final)\s+)*func\s+test[A-Za-z0-9_]*\s*\(", re.M)


@dataclass
class TestIndex:
    """Test classes declared in the test sources, by file."""
    classes_by_file: dict[str, list[str]]
    bases: set[str]               # classes a test class inherits from (not XCTestCase)
    declared_in: dict[str, str]   # every class declared in the test sources -> its file
    # file -> why another test file can depend on it: a top-level name it
    # declares besides its test classes that another test file names, or an
    # extension of a type it does not declare (its members are visible to the
    # whole bundle and cannot be traced by name).
    shared: dict[str, str] = field(default_factory=dict)


def build_test_index(repo: Path = REPO) -> TestIndex:
    """Top-level classes in PalaceTests that inherit, through any chain of
    classes declared there, from XCTestCase, and that have a test method of
    their own or through a base. A class this misses is not lost: the planner
    falls back to the full suite when a selected name is not in the bundles,
    and a changed file whose class this misses reads as test support (full)."""
    decls: dict[str, tuple[str, str, bool]] = {}   # name -> (base, file, has tests)
    texts: dict[str, str] = {}
    for f in sorted((repo / TEST_ROOT).rglob("*.swift")):
        rel = str(f.relative_to(repo))
        text = f.read_text(encoding="utf-8", errors="replace")
        texts[rel] = text
        matches = list(_CLASS_DECL.finditer(text))
        for k, m in enumerate(matches):
            end = matches[k + 1].start() if k + 1 < len(matches) else len(text)
            body = text[m.end():end]
            base = m.group("base").split(".")[-1]
            decls[m.group("name")] = (base, rel, bool(_TEST_FUNC.search(body)))

    def is_test_case(name: str, seen=()) -> bool:
        if name == "XCTestCase":
            return True
        if name not in decls or name in seen:
            return False
        return is_test_case(decls[name][0], (*seen, name))

    def has_tests(name: str, seen=()) -> bool:
        if name not in decls or name in seen:
            return False
        return decls[name][2] or has_tests(decls[name][0], (*seen, name))

    tests = {n for n in decls if is_test_case(n) and has_tests(n)}
    bases = {decls[n][0] for n in decls if is_test_case(n)} & set(decls)
    by_file: dict[str, list[str]] = {}
    for n in sorted(tests):
        by_file.setdefault(decls[n][1], []).append(n)
    words = {f: set(_WORDS.findall(t)) for f, t in texts.items()}
    users: dict[str, set[str]] = {}
    for f, ws in words.items():
        for w in ws:
            users.setdefault(w, set()).add(f)
    shared: dict[str, str] = {}
    for f, text in texts.items():
        own_tests = set(by_file.get(f, []))
        # A private or fileprivate top-level declaration is invisible to other
        # files; a same-named private type elsewhere is not a use of this one.
        visible = {m.group("name") for m in _TOP_DECL.finditer(text)
                   if not re.search(r"\b(?:private|fileprivate)\b", m.group(0))}
        declared_here = {n for n, d in decls.items() if d[1] == f}
        own = visible | declared_here | {m.group("name") for m in _TOP_DECL.finditer(text)}
        for m in _TOP_EXT.finditer(text):
            ext = m.group("name").split(".")[0]
            if ext not in own:
                shared[f] = f"it extends {ext}, which it does not declare"
                break
        if f in shared:
            continue
        private_classes = {n for n in declared_here if re.search(
            rf"^(?:@[A-Za-z]+\s+)*(?:final\s+)?(?:private|fileprivate)\s+(?:final\s+)?class\s+{n}\b", text, re.M)}
        for name in sorted((visible | declared_here) - own_tests - private_classes):
            elsewhere = sorted(users.get(name, set()) - {f})
            if elsewhere:
                shared[f] = f"{name} is used by {elsewhere[0]}"
                break
    return TestIndex(by_file, bases, {n: d[1] for n, d in decls.items()}, shared)


# --------------------------------------------------------------------------
# The safety set (scripts/ci-test-safety-set.txt)
# --------------------------------------------------------------------------

SAFETY_SET = REPO / "scripts" / "ci-test-safety-set.txt"
_READS_SOURCES = re.compile(r"#filePath\b")


class SafetySetError(Exception):
    """The safety set cannot be read; the selector must propose the full suite."""


def read_safety_set(path: Path = SAFETY_SET) -> list[tuple[str, str]]:
    """-> [(kind, value)]; kind is class, dir or reads-sources."""
    rules = []
    for n, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        line = raw.strip()      # comments are whole lines; a pattern may hold '#'
        if not line or line.startswith("#"):
            continue
        kind, _, value = line.partition(" ")
        value = value.strip()
        if kind == "class" and value:
            try:
                re.compile(value)
            except re.error as exc:
                raise SafetySetError(f"{path.name}:{n}: bad pattern {value!r}: {exc}")
        elif kind == "dir" and value:
            pass
        elif kind == "reads-sources" and not value:
            pass
        else:
            raise SafetySetError(f"{path.name}:{n}: unknown rule {raw.strip()!r}")
        rules.append((kind, value))
    if not rules:
        raise SafetySetError(f"{path.name} has no rules")
    return rules


def safety_classes(rules: list[tuple[str, str]], index: TestIndex,
                   repo: Path = REPO) -> dict[str, str]:
    """-> {test class: the rule that put it in the safety set}."""
    out: dict[str, str] = {}
    for f, classes in sorted(index.classes_by_file.items()):
        reads = None
        for kind, value in rules:
            if kind == "class":
                hits = [c for c in classes if re.search(value, c)]
            elif kind == "dir":
                hits = classes if f.startswith(value) else []
            else:
                if reads is None:
                    try:
                        reads = bool(_READS_SOURCES.search(
                            (repo / f).read_text(encoding="utf-8", errors="replace")))
                    except OSError:
                        reads = False
                hits = classes if reads else []
            for c in hits:
                out.setdefault(c, f"safety set: {kind} {value}".rstrip())
    return out


# --------------------------------------------------------------------------
# Classifying the changed paths
# --------------------------------------------------------------------------

@dataclass
class Change:
    path: str
    kind: str            # ignored | package | test | app | project | build | full
    detail: str = ""     # the package, or the reason for full


def submodule_paths(repo: Path = REPO) -> list[str]:
    try:
        text = (repo / ".gitmodules").read_text(encoding="utf-8")
    except OSError:
        return []
    return re.findall(r"^\s*path\s*=\s*(\S+)\s*$", text, flags=re.M)


def classify_path(path: str, *, relevant: set[str], rel_mod, submodules: list[str],
                  index: TestIndex, project: ProjectDiff | None,
                  changed: frozenset[str] = frozenset()) -> Change:
    if not rel_mod.classify([path], relevant)[0]:
        return Change(path, "ignored")
    if any(path == s or path.startswith(s + "/") for s in submodules):
        return Change(path, "full", "a submodule changed")
    name = path.rsplit("/", 1)[-1]
    if name in ("Package.swift", "Package.resolved"):
        return Change(path, "full", f"{name} changed")
    if path == PROJECT_FILE:
        if project is None:
            return Change(path, "full", "the project file changed and its diff is not available")
        if not project.ok:
            return Change(path, "full", project.reason)
        names = {p.rsplit("/", 1)[-1] for p in changed}
        absent = sorted(n for n in (x.rsplit("/", 1)[-1] for x in project.new_swift) if n not in names)
        if absent:
            return Change(path, "full", f"the project file references {absent[0]}, "
                                        "which this change does not add")
        return Change(path, "project", f"adds {len(project.new_swift)} Swift file(s)")
    if path.startswith("Palace.xcodeproj/"):
        return Change(path, "full", "a project setting, scheme or package pin changed")
    if path.startswith((".github/", "scripts/")):
        return Change(path, "full", "the unit-test workflow or a script it runs changed")
    if not path.endswith(".swift"):
        return Change(path, "full", "a resource, setting, string or Objective-C file changed")
    if path.startswith(PACKAGES_DIR):
        parts = path[len(PACKAGES_DIR):].split("/")
        if len(parts) >= 3 and parts[1] in ("Sources", "Tests"):
            return Change(path, "package", parts[0])
        return Change(path, "full", "a package file outside Sources and Tests changed")
    if path.startswith("PalaceUITests/") and path.endswith(".swift"):
        return Change(path, "build")
    if path.startswith(TEST_ROOT):
        if path.startswith(TEST_ROOT + "Mocks/"):
            return Change(path, "full", "a shared test mock changed")
        classes = index.classes_by_file.get(path, [])
        bases = sorted(c for c in index.bases if index.declared_in.get(c) == path)
        if bases:
            return Change(path, "full", f"a test base class changed ({bases[0]})")
        if not classes:
            return Change(path, "full", "a test support file with no test class changed")
        if path in index.shared:
            return Change(path, "full", f"a test file other tests depend on changed: {index.shared[path]}")
        return Change(path, "test", ",".join(classes))
    if path.startswith("Palace/"):
        return Change(path, "app")
    return Change(path, "full", "a path the selector does not know")


def classify(paths: list[str], *, project_diff: str | None, repo: Path = REPO,
             index: TestIndex | None = None, relevant: set[str] | None = None) -> list[Change]:
    rel_mod = _load("ci_unit_test_relevance", "ci-unit-test-relevance.py")
    if relevant is None:
        relevant = rel_mod.relevant_scripts(repo)
    if index is None:
        index = build_test_index(repo)
    project = parse_project_diff(project_diff) if project_diff is not None else None
    subs = submodule_paths(repo)
    clean = [p for p in (x.strip() for x in paths) if p]
    changed = frozenset(clean)
    return [classify_path(p, relevant=relevant, rel_mod=rel_mod, submodules=subs,
                          index=index, project=project, changed=changed)
            for p in clean]


# --------------------------------------------------------------------------
# The package graph and who uses each package
# --------------------------------------------------------------------------

_PKG_DEP = re.compile(r'\.package\(\s*path:\s*"\.\./(?P<name>[A-Za-z0-9_]+)"')
_PKG_TARGET = re.compile(r'\.(?P<kind>target|testTarget|executableTarget)\(\s*name:\s*"(?P<name>[A-Za-z0-9_]+)"')
_IMPORT = re.compile(r"^\s*(?:@testable\s+|@_exported\s+|@preconcurrency\s+)*import\s+(?:class\s+|struct\s+|enum\s+)?"
                     r"(?P<mod>[A-Za-z0-9_]+)", re.M)
# Top-level declarations only: a nested type (CodingKeys, Error) is named
# through its parent, and matching its bare name selects nearly every test.
_TYPE_DECL = re.compile(r"^(?:@[A-Za-z]+(?:\([^)]*\))?\s+)*(?:(?:public|internal|open|final|private|"
                        r"fileprivate|nonisolated|indirect)\s+)*(?:class|struct|enum|actor|protocol|typealias)"
                        r"\s+(?!(?:func|var|let|init|subscript|class|static)\b)(?P<name>[A-Za-z_][A-Za-z0-9_]*)", re.M)
# A file that only extends a type still changes what a test of that type runs.
_APP_EXT = re.compile(r"^(?:@[A-Za-z]+\s+)*(?:(?:public|internal|private|fileprivate)\s+)?extension\s+"
                      r"(?P<name>[A-Za-z_][A-Za-z0-9_.]*)", re.M)
_WORD = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
# Packages whose `swift test` step the workflow runs (the `packages` extra).
WIRED_PACKAGE_TESTS = REPO / ".github" / "workflows" / "unit-testing.yml"
_WIRED = re.compile(r"swift test --enable-code-coverage --package-path Palace/Packages/(?P<name>[A-Za-z0-9_]+)")
FLAG_READ = re.compile(r"isLCPAudiobookStreamingEnabled|lcpStreamingEnabledProvider")


@dataclass
class PackageGraph:
    deps: dict[str, set[str]]        # package -> packages it depends on
    modules: dict[str, set[str]]     # package -> its non-test target (module) names
    wired: set[str]                  # packages whose tests the workflow runs

    def users_closure(self, packages: set[str]) -> set[str]:
        """-> the packages plus every package that depends on one, transitively."""
        out = set(packages)
        changed = True
        while changed:
            changed = False
            for p, ds in self.deps.items():
                if p not in out and ds & out:
                    out.add(p)
                    changed = True
        return out


def read_package_graph(repo: Path = REPO) -> PackageGraph:
    deps, modules = {}, {}
    for f in sorted((repo / PACKAGES_DIR).glob("*/Package.swift")):
        name = f.parent.name
        text = f.read_text(encoding="utf-8")
        deps[name] = {m.group("name") for m in _PKG_DEP.finditer(text)}
        modules[name] = {m.group("name") for m in _PKG_TARGET.finditer(text) if m.group("kind") != "testTarget"}
        if not modules[name]:
            raise ValueError(f"{f}: no target found")
    unknown = {d for ds in deps.values() for d in ds} - set(deps)
    if unknown:
        raise ValueError(f"package dependencies on unknown packages: {sorted(unknown)}")
    wf = (repo / WIRED_PACKAGE_TESTS.relative_to(REPO)).read_text(encoding="utf-8")
    return PackageGraph(deps, modules, {m.group("name") for m in _WIRED.finditer(wf)})


# Top-level functions, constants and variables: a test can call or read them
# by name without naming any type.
_TOP_VALUE = re.compile(r"^(?:@[A-Za-z]+(?:\([^)]*\))?\s+)*(?:(?:public|internal|open|final|private|fileprivate|"
                        r"nonisolated)\s+)*(?:func|let|var)\s+(?P<name>[A-Za-z_][A-Za-z0-9_]*)", re.M)


@dataclass
class SourceFile:
    imports: set[str]
    declares: set[str]
    words: set[str]
    reads_flag: bool
    top_values: set[str] = field(default_factory=set)
    # Top-level lines that hold a declaration keyword no pattern above read.
    unread: list[str] = field(default_factory=list)


_DECL_KEYWORD = re.compile(r"\b(?:class|struct|enum|actor|protocol|typealias|func|let|var|extension|macro|"
                           r"operator|precedencegroup)\b")
_BLOCK_COMMENT = re.compile(r"/\*.*?\*/", re.S)
_STRING = re.compile(r'"(?:[^"\\\n]|\\.)*"')


def unread_declarations(text: str) -> list[str]:
    """-> top-level lines (brace depth 0) that hold a declaration keyword but
    match none of the declaration patterns: an indented declaration inside
    `#if`, or a form the patterns do not know (`nonisolated(unsafe) var`,
    `private(set) var`, `package`, `distributed actor`). Comments and string
    literals are dropped first; a miscount here can only leave a file out."""
    out, depth = [], 0
    for raw in _BLOCK_COMMENT.sub("", text).splitlines():
        line = _STRING.sub('""', raw).split("//", 1)[0]
        if depth == 0 and _DECL_KEYWORD.search(line) and not (
                _TYPE_DECL.match(line) or _APP_EXT.match(line) or _TOP_VALUE.match(line)):
            out.append(line.strip())
        depth = max(0, depth + line.count("{") - line.count("}"))
    return out


def read_sources(root: Path, repo: Path = REPO, skip: str | None = None) -> dict[str, SourceFile]:
    out = {}
    for f in sorted(root.rglob("*.swift")):
        rel = str(f.relative_to(repo))
        if skip and rel.startswith(skip):
            continue
        text = f.read_text(encoding="utf-8", errors="replace")
        out[rel] = SourceFile({m.group("mod") for m in _IMPORT.finditer(text)},
                              {m.group("name") for m in _TYPE_DECL.finditer(text)}
                              | {m.group("name").split(".")[0] for m in _APP_EXT.finditer(text)},
                              set(_WORD.findall(text)), bool(FLAG_READ.search(text)),
                              {m.group("name") for m in _TOP_VALUE.finditer(text)},
                              unread_declarations(text))
    return out


def package_selection(packages: set[str], graph: PackageGraph, app: dict[str, SourceFile],
                      tests: dict[str, SourceFile], index: TestIndex) -> tuple[dict[str, str], list[str], list[str]]:
    """-> (classes with reasons, extras, notes) for a change inside `packages`.

    The app is one module, so a test can reach a package through
    `@testable import Palace` without importing it. Step 3 covers that with a
    name match: a test that names any type declared in an app file importing
    the package, or a package above it, is selected. It over-selects by design."""
    closure = graph.users_closure(packages)
    mods = set().union(*(graph.modules[p] for p in closure))
    out: dict[str, str] = {}
    notes = [f"packages {', '.join(sorted(packages))}; with their users: {', '.join(sorted(closure))}"]
    for f, src in tests.items():
        hit = sorted(src.imports & mods)
        if hit:
            for c in index.classes_by_file.get(f, []):
                out.setdefault(c, f"imports {hit[0]}")
    app_users = {f: s for f, s in app.items() if s.imports & mods}
    types = {t: f for f, s in app_users.items() for t in s.declares}
    for f, src in tests.items():
        named = sorted(src.words & set(types))
        if named:
            for c in index.classes_by_file.get(f, []):
                out.setdefault(c, f"uses {named[0]} from {types[named[0]]}, which imports a changed package")
    extras = []
    if closure & graph.wired:
        extras.append("packages")
    if "PalaceFeatureFlags" in closure or any(s.reads_flag for s in app_users.values()):
        extras.append("streaming-on")
    return out, extras, notes


# --------------------------------------------------------------------------
# The static reference map (impact stage)
# --------------------------------------------------------------------------

def reference_map(app: dict[str, SourceFile], tests: dict[str, SourceFile],
                  index: TestIndex) -> dict[str, dict[str, str]]:
    """-> {app file: {test class: why}} for every app file the matcher can read.

    A test class is listed when its file names a top-level type, extension,
    function, constant or variable the app file declares, or names a
    declaration of a test support file (a file with no test class, such as a
    mock, or a test file other tests depend on) that names one. This is a
    whole-word match, one hop through support files and none through app
    files; the coverage map covers chains of app code by recording what ran.
    It finds what a run can miss: a protocol a test reaches through a mock, a
    declaration with no code, code no test happened to reach.

    A file is left out, so the selector runs the full suite for it, when it
    declares no name or has a top-level declaration the patterns cannot read."""
    users: dict[str, set[str]] = {}
    for f, src in tests.items():
        if index.classes_by_file.get(f):
            for w in src.words:
                users.setdefault(w, set()).add(f)
    support = {f: src for f, src in tests.items()
               if not index.classes_by_file.get(f) or f in index.shared}
    out: dict[str, dict[str, str]] = {}
    for f, src in sorted(app.items()):
        names = src.declares | src.top_values
        if not names or src.unread:
            continue
        classes: dict[str, str] = {}
        for name in sorted(names):
            for tf in sorted(users.get(name, ())):
                for c in index.classes_by_file[tf]:
                    classes.setdefault(c, f"names {name}, declared in {f}")
        for sf, ssrc in sorted(support.items()):
            hit = sorted(ssrc.words & names)
            if not hit:
                continue
            for via in sorted((ssrc.declares | ssrc.top_values) - names):
                for tf in sorted(users.get(via, ())):
                    if tf == sf:
                        continue
                    for c in index.classes_by_file[tf]:
                        classes.setdefault(c, f"names {via} from {sf}, which names {hit[0]} from {f}")
        out[f] = classes
    return out


def build_reference_map(repo: Path = REPO, index: TestIndex | None = None) -> dict[str, dict[str, str]]:
    index = index or build_test_index(repo)
    return reference_map(read_sources(repo / "Palace", repo, skip=PACKAGES_DIR),
                         read_sources(repo / TEST_ROOT, repo), index)


# --------------------------------------------------------------------------
# The coverage map (impact stage; scripts/ci-coverage-map.py builds it)
# --------------------------------------------------------------------------

MAP_MAX_AGE_HOURS = 72
MAP_MAX_BEHIND = 150


def read_coverage_map(path: str | None) -> dict | None:
    """-> the map, or None when there is no path or it cannot be read as JSON."""
    if not path:
        return None
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None


def coverage_map_problem(doc, *, now: dt.datetime, behind: int | None) -> str:
    """-> why the coverage map cannot be used for a selection, or "".

    Absent, unreadable, built from a run that did not pass, older than 72
    hours, dated in the future, an unknown distance from the base, or more
    than 150 commits behind it: each one runs the full suite."""
    if doc is None:
        return "is absent or unreadable"
    if not isinstance(doc, dict) or doc.get("schema") != 1 or doc.get("kind") != "coverage":
        return "is not a schema-1 coverage map"
    files, classes = doc.get("files"), doc.get("classes")
    if (not isinstance(files, dict) or not files or not isinstance(classes, list) or not classes
            or not all(isinstance(v, list) for v in files.values())):
        return "holds no files or no classes"
    if doc.get("suite_passed") is not True:
        return "was built from a run that did not pass"
    if not re.fullmatch(r"[0-9a-f]{40}", str(doc.get("commit") or "")):
        return "names no commit"
    try:
        built = dt.datetime.fromisoformat(str(doc.get("date")))
    except ValueError:
        return f"has an unreadable date {doc.get('date')!r}"
    if built.tzinfo is None:
        return "has a date with no time zone"
    age = now - built
    if age > dt.timedelta(hours=MAP_MAX_AGE_HOURS):
        return f"is {age.total_seconds() / 3600:.0f} hours old (limit {MAP_MAX_AGE_HOURS})"
    if age < -dt.timedelta(hours=1):
        return "is dated in the future"
    if behind is None or behind < 0:
        return "is an unknown number of commits behind the base"
    if behind > MAP_MAX_BEHIND:
        return f"is {behind} commits behind the base (limit {MAP_MAX_BEHIND})"
    return ""


# --------------------------------------------------------------------------
# Proposal
# --------------------------------------------------------------------------

def full_proposal(stage: str, reasons: list[str]) -> dict:
    return {"stage": stage, "mode": "full", "classes": {}, "extras": [], "reasons": reasons}


def propose(stage: str, changes: list[Change], repo: Path = REPO,
            index: TestIndex | None = None, *, coverage: dict | None = None,
            map_behind: int | None = None, now: dt.datetime | None = None) -> dict:
    """-> a proposal. Any `full` change gives a full proposal naming every
    reason, and so does an app change at the package stage. Otherwise the
    selection is the union of: the classes of every changed test file; the
    package selection for every changed package; for every changed app file,
    the classes the coverage map and the reference map list for it; every
    test class the coverage map does not hold (new since it was built); and
    the safety set.

    An app change runs full when the coverage map fails a guard
    (coverage_map_problem), or when a changed app file is missing from either
    map: missing from the coverage map means the run that built it compiled
    no code from the file (a new file, or declarations only); missing from the
    reference map means it declares no name a test could use. It also runs
    full when a changed app file ran at app launch: launch code sets state
    every test starts from, and the map credits it to no class.

    The flag-ON leg runs when a changed app file reads the streaming flag, or
    when an app file that reads it names a declaration of a changed file: the
    map was recorded with the flag off, so code reached only with it on is
    credited to no class."""
    reasons = [f"{c.path}: {c.detail}" for c in changes if c.kind == "full"]
    app_changes = [c for c in changes if c.kind == "app"]
    if stage == "package":
        reasons += [f"{c.path}: an app source change needs the impact stage" for c in app_changes]
    elif app_changes:
        problem = coverage_map_problem(coverage, now=now or dt.datetime.now(dt.timezone.utc),
                                       behind=map_behind)
        if problem:
            reasons.append(f"app source change: the coverage map {problem}")
    if not [c for c in changes if c.kind != "ignored"]:
        reasons.append("no changed path can affect the tests")
    if reasons:
        return full_proposal(stage, reasons)

    index = index or build_test_index(repo)
    classes: dict[str, str] = {}
    extras: list[str] = []
    notes: list[str] = []
    app = tests = None
    if app_changes:
        app = read_sources(repo / "Palace", repo, skip=PACKAGES_DIR)
        tests = read_sources(repo / TEST_ROOT, repo)
        refs = reference_map(app, tests, index)
        missing = []
        launch = set(coverage.get("launch_files") or [])
        for c in app_changes:
            if c.path in launch:
                missing.append(f"{c.path}: runs at app launch, before any test class; "
                               "launch state is credited to no class")
            if c.path not in coverage["files"]:
                missing.append(f"{c.path}: not in the coverage map (a new file, or no compiled code)")
            if c.path not in refs:
                missing.append(f"{c.path}: declares no name the reference map can follow")
        if missing:
            return full_proposal(stage, missing)
        notes.append(f"coverage map at {coverage['commit'][:12]} ({coverage['date']}), "
                     f"{map_behind} commit(s) behind the base")
        for c in app_changes:
            for cls in coverage["files"][c.path]:
                classes.setdefault(cls, f"ran code in {c.path}")
            for cls, why in refs[c.path].items():
                classes.setdefault(cls, why)
            names = app[c.path].declares | app[c.path].top_values
            if app[c.path].reads_flag or any(
                    src.reads_flag and src.words & names for f, src in app.items() if f != c.path):
                extras.append("streaming-on")
        mapped = set(coverage["classes"])
        for cs in index.classes_by_file.values():
            for cls in cs:
                if cls not in mapped:
                    classes.setdefault(cls, f"not in the coverage map at {coverage['commit'][:12]}")
    for c in changes:
        if c.kind == "test":
            for cls in c.detail.split(","):
                classes.setdefault(cls, f"declared in changed file {c.path}")
    packages = {c.detail for c in changes if c.kind == "package"}
    if packages:
        graph = read_package_graph(repo)
        unknown = packages - set(graph.deps)
        if unknown:
            return full_proposal(stage, [f"changed package(s) not in the package graph: {sorted(unknown)}"])
        app = app if app is not None else read_sources(repo / "Palace", repo, skip=PACKAGES_DIR)
        tests = tests if tests is not None else read_sources(repo / TEST_ROOT, repo)
        sel, pkg_extras, pkg_notes = package_selection(packages, graph, app, tests, index)
        extras += pkg_extras
        notes += pkg_notes
        for k, v in sel.items():
            classes.setdefault(k, v)
    for k, v in safety_classes(read_safety_set(repo / "scripts" / SAFETY_SET.name), index, repo).items():
        classes.setdefault(k, v)
    doc = {"stage": stage, "mode": "selected",
           "classes": {f"{TEST_BUNDLE}/{k}": v for k, v in sorted(classes.items())},
           "extras": sorted(set(extras)), "reasons": notes}
    if app_changes:
        doc["map_commit"] = coverage["commit"]
    return doc


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("propose")
    p.add_argument("--stage", choices=STAGES, required=True)
    p.add_argument("--changed", required=True)
    p.add_argument("--pbxproj-diff", help="git diff of the project file; absent means unavailable")
    p.add_argument("--coverage-map", help="scripts/ci-coverage-map.py output; absent means an app "
                   "change runs the full suite")
    p.add_argument("--map-behind", type=int, default=None,
                   help="commits from the map's commit to the base; absent means unknown")
    p.add_argument("--out", required=True)
    r = sub.add_parser("reference-map", help="write the static reference map for this tree")
    r.add_argument("--out", required=True)
    args = ap.parse_args(argv[1:])
    if args.cmd == "reference-map":
        refs = build_reference_map()
        doc = {"schema": 1, "kind": "reference",
               "files": {f: sorted(cs) for f, cs in refs.items()}}
        Path(args.out).write_text(json.dumps(doc, indent=1, sort_keys=True) + "\n", encoding="utf-8")
        named = sum(1 for cs in refs.values() if cs)
        print(f"reference map: {len(refs)} app files declare a name, {named} of them named by a test class")
        return 0
    try:
        paths = Path(args.changed).read_text(encoding="utf-8").splitlines()
        diff = None
        if args.pbxproj_diff and Path(args.pbxproj_diff).is_file():
            diff = Path(args.pbxproj_diff).read_text(encoding="utf-8", errors="replace")
        doc = propose(args.stage, classify(paths, project_diff=diff),
                      coverage=read_coverage_map(args.coverage_map), map_behind=args.map_behind)
        if doc["mode"] == "selected" and not doc["classes"]:
            doc = full_proposal(args.stage, ["the selection is empty"])
    except Exception as exc:  # a selector defect costs minutes, not coverage
        doc = full_proposal(args.stage, [f"the selector failed: {type(exc).__name__}: {exc}"])
    Path(args.out).write_text(json.dumps(doc, indent=1, sort_keys=True) + "\n", encoding="utf-8")
    print(f"{args.stage} proposal: {doc['mode']}, {len(doc['classes'])} class(es)")
    for r in doc["reasons"][:30]:
        print(f"  {r}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
