"""scripts/ci-comment-only.py accepts a change only when it touches comments alone.

The adversarial pairs below are edits a regex comment-stripper would call
comment-only although the program changes: comment markers inside strings,
raw strings and regex literals, operator spacing, joined lines, `#if`,
attributes, and whitespace that is part of a multi-line string. Each must be
refused. Every failure of the tool must also be refused (fail closed).

The token dumper is built from scripts/swift-token-dump. Set SWIFT_TOKEN_DUMP
to a built binary; without one the tool-dependent tests skip. The
comment-only-classifier job in tooling-checks builds it and sets
REQUIRE_SWIFT_TOKEN_DUMP, which turns a missing tool into a failure.
"""
from __future__ import annotations

import importlib.util
import json
import os
import stat
import subprocess
import sys
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]
_spec = importlib.util.spec_from_file_location("ci_comment_only", REPO / "scripts/ci-comment-only.py")
co = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(co)

_DEFAULT_TOOL = REPO / "scripts/swift-token-dump/.build/release/swift-token-dump"


@pytest.fixture(scope="module")
def tool() -> str:
    path = os.environ.get("SWIFT_TOKEN_DUMP") or str(_DEFAULT_TOOL)
    if not os.access(path, os.X_OK):
        if os.environ.get("REQUIRE_SWIFT_TOKEN_DUMP"):
            pytest.fail(f"SWIFT_TOKEN_DUMP is not a built tool: {path}")
        pytest.skip("token dumper not built (swift build -c release in scripts/swift-token-dump)")
    return path


def verdict(tool, before: str | bytes, after: str | bytes) -> str:
    enc = lambda s: s if isinstance(s, bytes) else s.encode()  # noqa: E731
    return co.compare_pairs(tool, [(enc(before), enc(after))])[0]


# --- comment edits are accepted ---------------------------------------------

ACCEPT = {
    "add a line comment": ("let a = 1\n", "// why\nlet a = 1\n"),
    "edit a doc comment": ("/// Old.\nfunc f() {}\n", "/// New, longer.\n/// Two lines.\nfunc f() {}\n"),
    "edit a block comment": ("/* a */ let a = 1\n", "/* b c */ let a = 1\n"),
    "remove a trailing comment": ("let a = 1 // note\n", "let a = 1\n"),
    "comment between tokens on one line": ("let a = b + c\n", "let a = b /* x */ + c\n"),
    "nested block comment": ("let a = 1\n", "/* outer /* inner */ still */ let a = 1\n"),
    "lint directive in a comment": ("let a = 1\n", "// swiftlint:disable:next identifier_name\nlet a = 1\n"),
    "comment that looks like code": ("func f() {}\n", "// func g() { fatalError() }\nfunc f() {}\n"),
    "comment inside a function body": ("func f() {\n  g()\n}\n", "func f() {\n  // step one\n  g()\n}\n"),
    "re-indented line with same breaks": ("func f() {\n  g()\n}\n", "func f() {\n      g()\n}\n"),
    "comment inside an inactive #if": ("#if false\nlet a = 1\n#endif\n", "#if false\n// note\nlet a = 1\n#endif\n"),
    "comment after a string literal": ('let s = "a" // old\n', 'let s = "a" // new\n'),
    "comment before a string literal": ('let s = /* x */ "a"\n', 'let s = /* y */ "a"\n'),
    "comment beside a line-continued string": ('let s = """\n  a \\\n  b\n  """\n', '// x\nlet s = """\n  a \\\n  b\n  """\n'),
    "comment after a multi-line string": ('let s = """\n  a\n  """ // x\n', 'let s = """\n  a\n  """\n'),
}


@pytest.mark.parametrize("name", sorted(ACCEPT))
def test_comment_edits_are_comment_only(tool, name):
    before, after = ACCEPT[name]
    assert verdict(tool, before, after) == "comment-only"


# --- code edits disguised as comment edits are refused ----------------------

REJECT = {
    "// inside a string": ('let s = "a // b"\n', 'let s = "a "\n'),
    "/* */ inside a string": ('let s = "a /* b */ c"\n', 'let s = "a  c"\n'),
    "// inside a raw string": ('let s = #"a // b"#\n', 'let s = #"a "#\n'),
    "// inside a multi-line string": ('let s = """\n  a // b\n  """\n', 'let s = """\n  a\n  """\n'),
    "line continuation removed": ('let s = """\n  a \\\n  b\n  """\n', 'let s = """\n  a \n  b\n  """\n'),
    "content line indentation": ('let s = """\n    a\n  """\n', 'let s = """\n      a\n  """\n'),
    "closing delimiter indentation": ('let s = """\n    a\n  """\n', 'let s = """\n    a\n    """\n'),
    "// inside a regex literal": ("let r = #/a//b/#\n", "let r = #/a/#\n"),
    "binary to prefix operator": ("let x = a - b\n", "let x = a -b\n"),
    "postfix to binary operator": ("let x = a! + b\n", "let x = a ! + b\n"),
    "join a call onto one line": ("foo\n(x)\n", "foo(x)\n"),
    "split a call over two lines": ("foo(x)\n", "foo\n(x)\n"),
    "remove a multi-line block comment between tokens": ("foo/*\n*/(x)\n", "foo(x)\n"),
    "comment out a statement": ("g()\nh()\n", "g()\n// h()\n"),
    "uncomment a statement": ("g()\n// h()\n", "g()\nh()\n"),
    "#if condition": ("#if DEBUG\nlet a = 1\n#endif\n", "#if !DEBUG\nlet a = 1\n#endif\n"),
    "code inside an inactive #if": ("#if false\nlet a = 1\n#endif\n", "#if false\nlet a = 2\n#endif\n"),
    "attribute added": ("func f() {}\n", "@MainActor func f() {}\n"),
    "@available changed": ("@available(iOS 16, *)\nfunc f() {}\n", "@available(iOS 17, *)\nfunc f() {}\n"),
    "comment inside an interpolation": ('let s = "\\(a /* x */)"\n', 'let s = "\\(a)"\n'),
    "string content": ('let s = "a"\n', 'let s = "b"\n'),
    "identifier": ("let a = 1\n", "let b = 1\n"),
    "escaped identifier": ("let `class` = 1\n", "let `klass` = 1\n"),
    "#sourceLocation": ('#sourceLocation(file: "a", line: 1)\n', '#sourceLocation(file: "a", line: 2)\n'),
    "close a block comment early": ("/* a */ let a = 1\n", "/* a */ let a = 1 /* */\nlet b = 2\n"),
    "syntax error after": ("let a = 1\n", "let a = = 1 // oops\n"),
    "syntax error before": ("let a = = 1\n", "let a = = 1 // same error\n"),
    "unterminated block comment after": ("let a = 1\n", "/* let a = 1\n"),
    "shebang": ("let a = 1\n", "#!/usr/bin/env swift\nlet a = 1\n"),
    "form feed trivia": ("let a = 1\n", "let a = 1\f\n"),
    "byte-order mark": ("let a = 1\n", "\ufefflet a = 1\n"),
    "non-UTF-8 bytes in a comment": (b"let a = 1\n", b"// \xff\xfe\nlet a = 1\n"),
    "semicolon": ("g()\nh()\n", "g();\nh()\n"),
}


@pytest.mark.parametrize("name", sorted(REJECT))
def test_disguised_code_edits_are_refused(tool, name):
    before, after = REJECT[name]
    assert verdict(tool, before, after) != "comment-only"


def test_identical_files_compare_as_comment_only(tool):
    """The comparison itself; the repo-level classifier never sees an unchanged file."""
    assert verdict(tool, "let a = 1\n", "let a = 1\n") == "comment-only"


# --- every tool failure is refused ------------------------------------------

def _fake_tool(tmp_path, body: str) -> str:
    p = tmp_path / "fake-dump"
    p.write_text(f"#!/bin/sh\n{body}\n")
    p.chmod(p.stat().st_mode | stat.S_IXUSR)
    return str(p)


@pytest.mark.parametrize("body", [
    "exit 3",
    "echo not json",
    "echo '[]'",
    'echo \'[{"path": "x", "ok": true, "tokens": []}, {"path": "y", "ok": true, "tokens": []}]\'',
])
def test_a_broken_tool_raises(tmp_path, body):
    with pytest.raises(RuntimeError):
        co.compare_pairs(_fake_tool(tmp_path, body), [(b"a", b"b")])


def test_a_tool_that_hangs_raises(tmp_path):
    with pytest.raises(RuntimeError, match="timed out"):
        co.compare_pairs(_fake_tool(tmp_path, "sleep 30"), [(b"a", b"b")], timeout_s=1)


def test_a_missing_tool_raises(tmp_path):
    with pytest.raises(RuntimeError, match="not found"):
        co.compare_pairs(str(tmp_path / "absent"), [(b"a", b"b")])


def test_a_tool_reporting_empty_tokens_is_refused(tmp_path):
    """Two empty streams compare equal; that must not read as comment-only."""
    script = ('python3 -c \'import json,sys; print(json.dumps([{"path": p, "ok": True, "tokens": []} '
              'for p in sys.argv[1:]]))\' "$@"')
    assert co.compare_pairs(_fake_tool(tmp_path, script), [(b"a", b"b")]) == ["no tokens"]


# --- the repository-level decision -------------------------------------------

def _git(cwd, *args):
    return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *args], cwd=cwd,
                          check=True, capture_output=True, text=True).stdout.strip()


@pytest.fixture
def repo(tmp_path):
    r = tmp_path / "repo"
    (r / "Palace/A").mkdir(parents=True)
    (r / "PalaceTests").mkdir()
    (r / "scripts").mkdir()
    (r / "Palace/A/One.swift").write_text("let a = 1\n")
    (r / "Palace/A/Two.swift").write_text("let b = 2\n")
    (r / "PalaceTests/T.swift").write_text("let t = 3\n")
    (r / "Palace/A/Package.swift").write_text("// swift-tools-version: 5.9\nlet p = 1\n")
    (r / "Palace/A/Package@swift-6.0.swift").write_text("// swift-tools-version: 6.0\nlet p = 1\n")
    (r / "scripts/s.swift").write_text("let s = 1\n")
    (r / "README.md").write_text("x\n")
    _git(r, "init", "-q")
    _git(r, "add", ".")
    _git(r, "commit", "-qm", "base")
    return r


def _commit(r, msg="head"):
    _git(r, "add", "-A")
    _git(r, "commit", "-qm", msg)
    return _git(r, "rev-parse", "HEAD")


def _classify(r, tool):
    return co.classify(str(r), "HEAD~1", "HEAD", tool)


def test_comment_edits_in_app_and_test_files_are_comment_only(repo, tool):
    (repo / "Palace/A/One.swift").write_text("// note\nlet a = 1\n")
    (repo / "PalaceTests/T.swift").write_text("let t = 3 // why\n")
    _commit(repo)
    rep = _classify(repo, tool)
    assert rep["comment_only"] is True, rep
    assert [f["path"] for f in rep["files"]] == ["Palace/A/One.swift", "PalaceTests/T.swift"]


@pytest.mark.parametrize("change", [
    "code in a second file", "a markdown file too", "a new Swift file", "a deleted Swift file",
    "a rename", "a mode change", "a Package.swift comment", "a versioned manifest comment",
    "a Swift file outside the app",
])
def test_anything_else_in_the_change_is_not_comment_only(repo, tool, change):
    (repo / "Palace/A/One.swift").write_text("// note\nlet a = 1\n")
    if change == "code in a second file":
        (repo / "Palace/A/Two.swift").write_text("let b = 3\n")
    elif change == "a markdown file too":
        (repo / "README.md").write_text("y\n")
    elif change == "a new Swift file":
        (repo / "Palace/A/Three.swift").write_text("// only a comment\n")
    elif change == "a deleted Swift file":
        (repo / "Palace/A/Two.swift").unlink()
    elif change == "a rename":
        (repo / "Palace/A/Two.swift").rename(repo / "Palace/A/Renamed.swift")
    elif change == "a mode change":
        p = repo / "Palace/A/Two.swift"
        p.chmod(p.stat().st_mode | stat.S_IXUSR)
    elif change == "a Package.swift comment":
        (repo / "Palace/A/Package.swift").write_text("// swift-tools-version: 5.10\nlet p = 1\n")
    elif change == "a versioned manifest comment":
        (repo / "Palace/A/Package@swift-6.0.swift").write_text("// swift-tools-version: 6.1\nlet p = 1\n")
    elif change == "a Swift file outside the app":
        (repo / "scripts/s.swift").write_text("// c\nlet s = 1\n")
    _commit(repo)
    rep = _classify(repo, tool)
    assert rep["comment_only"] is False, rep


def test_no_change_is_not_comment_only(repo, tool):
    _git(repo, "commit", "-q", "--allow-empty", "-m", "empty")
    assert _classify(repo, tool)["comment_only"] is False


def test_an_unknown_ref_is_not_comment_only(repo, tool):
    rep = co.classify(str(repo), "deadbeef", "HEAD", tool)
    assert rep["comment_only"] is False
    assert "could not list the changes" in rep["reason"]


def test_a_missing_tool_is_not_comment_only(repo, tmp_path):
    (repo / "Palace/A/One.swift").write_text("// note\nlet a = 1\n")
    _commit(repo)
    rep = _classify(repo, str(tmp_path / "absent"))
    assert rep["comment_only"] is False
    assert "not found" in rep["reason"]


def test_cli_writes_the_verdict_for_the_workflow(repo, tool, tmp_path):
    (repo / "Palace/A/One.swift").write_text("// note\nlet a = 1\n")
    _commit(repo)
    out = tmp_path / "gh-out"
    out.write_text("")
    r = subprocess.run([sys.executable, str(REPO / "scripts/ci-comment-only.py"), "--repo", str(repo),
                        "--base", "HEAD~1", "--head", "HEAD", "--tool", tool, "--github-output"],
                       capture_output=True, text=True, env={**os.environ, "GITHUB_OUTPUT": str(out)})
    assert r.returncode == 0, r.stderr
    assert json.loads(r.stdout)["comment_only"] is True
    assert out.read_text() == "comment_only=true\n"


def test_cli_writes_false_when_the_classifier_breaks(repo, tmp_path):
    out = tmp_path / "gh-out"
    out.write_text("")
    r = subprocess.run([sys.executable, str(REPO / "scripts/ci-comment-only.py"), "--repo",
                        str(tmp_path / "not-a-repo"), "--base", "a", "--head", "b", "--github-output"],
                       capture_output=True, text=True, env={**os.environ, "GITHUB_OUTPUT": str(out)})
    assert r.returncode == 0
    assert out.read_text() == "comment_only=false\n"


# --- CI builds the tool, so these tests run there -----------------------------

def test_a_ci_job_builds_the_dumper_and_requires_these_tests_to_run():
    """The tool-dependent tests skip without the tool, so one job must build it
    and turn a skip into a failure. It is not the required tooling-integrity,
    which the macOS workflows wait for: a cold build takes minutes."""
    import yaml
    jobs = yaml.safe_load((REPO / ".github/workflows/tooling-checks.yml").read_text())["jobs"]
    steps = jobs["comment-only-classifier"]["steps"]
    names = [s.get("name", "") for s in steps]
    build = names.index("Build the token dumper")
    tests = names.index("Comment-only classifier tests")
    assert build < tests
    assert "--package-path scripts/swift-token-dump" in steps[build]["run"]
    assert "scripts/tests/test_ci_comment_only.py" in steps[tests]["run"]
    env = steps[tests]["env"]
    assert env["SWIFT_TOKEN_DUMP"].endswith("scripts/swift-token-dump/.build/release/swift-token-dump")
    assert env["REQUIRE_SWIFT_TOKEN_DUMP"] == "1"
    for job in ("tooling-quick", "tooling-integrity"):
        assert all("swift-token-dump" not in str(s) for s in jobs[job]["steps"])


def test_a_required_run_without_the_tool_fails(tmp_path):
    r = subprocess.run([sys.executable, "-m", "pytest", str(Path(__file__)), "-q", "-p", "no:cacheprovider",
                        "-k", "test_comment_edits_are_comment_only"],
                       capture_output=True, text=True,
                       env={**os.environ, "SWIFT_TOKEN_DUMP": str(tmp_path / "absent"),
                            "REQUIRE_SWIFT_TOKEN_DUMP": "1"})
    assert r.returncode != 0, r.stdout
    assert "is not a built tool" in r.stdout


def test_the_swift_syntax_version_is_pinned_exactly():
    manifest = (REPO / "scripts/swift-token-dump/Package.swift").read_text()
    assert 'exact: "603.0.2"' in manifest
    resolved = json.loads((REPO / "scripts/swift-token-dump/Package.resolved").read_text())
    pins = {p["identity"]: p["state"].get("version") for p in resolved["pins"]}
    assert pins == {"swift-syntax": "603.0.2"}


# --- the lint-only proposal ----------------------------------------------------

def _tree(tmp_path, files: dict[str, str]) -> Path:
    for rel, text in files.items():
        p = tmp_path / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)
    return tmp_path


READER = "let here = URL(fileURLWithPath: #filePath)\n"


def test_lint_classes_are_the_test_classes_that_read_sources(tmp_path):
    root = _tree(tmp_path, {
        "PalaceTests/Support/Base.swift":
            "class PalaceTestCase: XCTestCase {\n  func helper() {}\n}\n",
        "PalaceTests/A/ReaderTests.swift": READER +
            "final class ReaderTests: XCTestCase {\n  func testA() {}\n}\n"
            "@MainActor class DerivedTests: PalaceTestCase {\n  func testB() {}\n}\n"
            "class NoTestsHere: XCTestCase {\n  func helper() {}\n}\n"
            "class NotATest: NSObject {\n  func testLooksLikeOne() {}\n}\n",
        "PalaceTests/MetaTests/SomeLintTests.swift":
            "class SomeLintTests: XCTestCase {\n  func testLint() {}\n}\n"
            'let fixture = """\nclass FixtureTests: XCTestCase {\n  func testX() {}\n}\n"""\n'
            "// class CommentedTests: XCTestCase { func testY() {} }\n",
        "PalaceTests/B/PlainTests.swift":
            "class PlainTests: XCTestCase {\n  func testC() {}\n}\n",
    })
    assert sorted(co.lint_classes(str(root))) == [
        "PalaceTests/DerivedTests", "PalaceTests/ReaderTests", "PalaceTests/SomeLintTests"]


def test_lint_classes_needs_test_sources(tmp_path):
    with pytest.raises(RuntimeError):
        co.lint_classes(str(tmp_path))


def test_the_real_tree_selects_lint_and_source_reading_classes():
    classes = co.lint_classes(str(REPO))
    meta = [c for c, why in classes.items() if why.startswith("lint test")]
    readers = [c for c, why in classes.items() if why.startswith("reads source files")]
    assert meta and readers
    assert "PalaceTests/PalaceTestCase" not in classes


def _report(comment_only, paths=("Palace/A/One.swift",)):
    return {"comment_only": comment_only, "reason": "why",
            "files": [{"path": p, "verdict": "comment-only"} for p in paths]}


def test_a_code_change_proposes_the_full_suite(tmp_path):
    doc = co.proposal(_report(False), str(tmp_path))
    assert doc == {"stage": "lint-only", "mode": "full", "reasons": ["why"]}


def test_a_comment_only_change_proposes_the_lint_classes(tmp_path):
    root = _tree(tmp_path, {"PalaceTests/MetaTests/L.swift":
                            "class LTests: XCTestCase {\n  func testL() {}\n}\n"})
    doc = co.proposal(_report(True), str(root))
    assert doc["mode"] == "lint-only" and doc["stage"] == "lint-only"
    assert list(doc["classes"]) == ["PalaceTests/LTests"]
    assert doc["extras"] == []


def test_a_package_file_adds_the_package_tests(tmp_path):
    root = _tree(tmp_path, {"PalaceTests/MetaTests/L.swift":
                            "class LTests: XCTestCase {\n  func testL() {}\n}\n"})
    doc = co.proposal(_report(True, ("Palace/Packages/P/Sources/P/X.swift",)), str(root))
    assert doc["extras"] == ["packages"]


@pytest.mark.parametrize("files", [{}, {"PalaceTests/A.swift": "let a = 1\n"}])
def test_no_lint_classes_proposes_the_full_suite(tmp_path, files):
    doc = co.proposal(_report(True), str(_tree(tmp_path, files)))
    assert doc["mode"] == "full"


def _selection():
    spec = importlib.util.spec_from_file_location("ci_test_selection",
                                                  REPO / "scripts/ci-test-selection.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


@pytest.mark.parametrize("switch,mode", [("off", "full"), ("lint-only", "lint-only"),
                                         ("impact", "lint-only")])
def test_the_selection_step_accepts_the_proposal_only_when_switched_on(tmp_path, switch, mode):
    sel = _selection()
    path = tmp_path / "p.json"
    path.write_text(json.dumps(co.proposal(_report(True), str(REPO))))
    doc, problem = sel.read_proposal(str(path))
    assert doc is not None, problem
    out = sel.decide(["Palace/A/One.swift"], event="pull_request", base_ref="develop",
                     head_ref="topic", switch=switch, labels=[], proposals=[str(path)],
                     relevant=set(), audit_state="ok")
    assert out["mode"] == mode, out


@pytest.mark.parametrize("audit_state", [None, "red", "stale", "missing"])
def test_the_lint_only_stage_also_waits_for_a_green_audit(tmp_path, audit_state):
    """Every switched-on stage, lint-only included, runs full unless the
    post-nightly selection audit is green and recent."""
    sel = _selection()
    path = tmp_path / "p.json"
    path.write_text(json.dumps(co.proposal(_report(True), str(REPO))))
    out = sel.decide(["Palace/A/One.swift"], event="pull_request", base_ref="develop",
                     head_ref="topic", switch="lint-only", labels=[], proposals=[str(path)],
                     relevant=set(), audit_state=audit_state)
    assert out["mode"] == "full" and "audit" in out["reasons"][0], out


def test_cli_writes_a_full_proposal_when_the_tool_is_missing(repo, tmp_path):
    (repo / "Palace/A/One.swift").write_text("// note\nlet a = 1\n")
    _commit(repo)
    prop = tmp_path / "prop.json"
    r = subprocess.run([sys.executable, str(REPO / "scripts/ci-comment-only.py"), "--repo", str(repo),
                        "--base", "HEAD~1", "--head", "HEAD", "--tool", str(tmp_path / "absent"),
                        "--proposal", str(prop)], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    assert json.loads(prop.read_text())["mode"] == "full"


# --- the Unit Tests wiring ------------------------------------------------------

def _changes_steps():
    import yaml
    return yaml.safe_load((REPO / ".github/workflows/unit-testing.yml").read_text())[
        "jobs"]["changes"]["steps"]


def _step(name):
    return next(s for s in _changes_steps() if s.get("name") == name)


@pytest.mark.parametrize("event,switch,runs,builds", [
    ("pull_request", "lint-only", True, True), ("pull_request", "package", True, True),
    ("pull_request", "impact", True, True), ("pull_request", "off", False, False),
    ("pull_request", "", False, False), ("pull_request", "bogus", False, False),
    ("merge_group", "impact", False, False),
    ("workflow_dispatch", "", False, True), ("workflow_dispatch", "lint-only", False, True),
])
def test_the_comment_only_check_runs_only_on_switched_on_pull_requests(tmp_path, event, switch,
                                                                       runs, builds):
    """A dispatch (the nightly on develop) only builds, to seed a cache every PR can read."""
    out = tmp_path / "out"
    out.write_text("")
    subprocess.run(["bash", "-c", _step("Check whether a comment-only proposal can apply")["run"]],
                   check=True, capture_output=True,
                   env={**os.environ, "GITHUB_OUTPUT": str(out), "EVENT": event, "SWITCH": switch})
    assert ("run=true" in out.read_text()) is runs
    assert ("build=true" in out.read_text()) is builds
    assert _step("Cache the token dumper")["if"] == "steps.comment_only.outputs.build == 'true'"
    assert _step("Build the token dumper")["if"] == "steps.comment_only.outputs.build == 'true'"
    assert _step("Classify a comment-only change")["if"] == (
        "steps.comment_only.outputs.run == 'true' && steps.token_dump.outcome == 'success'")


def test_the_proposal_reaches_the_decide_step_and_failures_do_not_fail_the_job():
    names = [s.get("name") for s in _changes_steps()]
    assert names.index("Classify a comment-only change") < names.index("Decide which tests run")
    classify = _step("Classify a comment-only change")
    build = _step("Build the token dumper")
    assert classify["continue-on-error"] is True and build["continue-on-error"] is True
    assert "--proposal selection/comment-only-proposal.json" in classify["run"]
    assert "--base HEAD^1 --head HEAD" in classify["run"]
    assert "--proposal selection/comment-only-proposal.json" in _step("Decide which tests run")["run"]
    checkout = _step("Checkout")["with"]
    assert checkout["fetch-depth"] == 2 and "PalaceTests" in checkout["sparse-checkout"]


@pytest.mark.parametrize("path,ok", [
    ("Palace/A/One.swift", True), ("PalaceTests/T.swift", True), ("PalaceUITests/J.swift", True),
    ("Palace/Packages/P/Package.swift", False), ("Palace/Packages/P/Package@swift-6.0.swift", False),
    ("Palace/Packages/P/Package@swift-5.10.1.swift", False), ("Palace/A/PackageInfo.swift", True),
    ("scripts/s.swift", False), ("Palace/A/One.m", False),
])
def test_eligible_paths(path, ok):
    assert co.eligible_path(path) is ok
