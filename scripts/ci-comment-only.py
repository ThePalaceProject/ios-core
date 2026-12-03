#!/usr/bin/env python3
"""Decide whether a change touches only comments in Swift files.

A change is comment-only when every changed path is an app or test Swift file
(under Palace/, PalaceTests/ or PalaceUITests/, not a package manifest) that exists
on both sides with the same file mode, and the token stream of each file is
equal before and after. The token streams come from scripts/swift-token-dump,
which uses swift-syntax: comments and whitespace are dropped, but token kinds
(`a -b` against `a - b`), line breaks between tokens and the whitespace inside
string literals are kept.

Anything else is not comment-only, including every failure: no tool, a tool
error or timeout, a parse error on either side, unusual trivia, a rename, a
mode change, a submodule, a file that is not Swift. The caller then runs the
normal suite.

    ci-comment-only.py --base SHA --head SHA --tool PATH [--github-output]
                       [--proposal FILE]

Prints a JSON report and, with --github-output, writes `comment_only=true` or
`comment_only=false` to $GITHUB_OUTPUT. With --proposal it writes a proposal
for scripts/ci-test-selection.py: `lint-only` with the classes that read
source files (lint_classes), or `full` with the reason. Exits 0 whenever it
wrote a verdict.

A comment can still change what a test sees when the test reads source text,
so a comment-only change runs those classes: every XCTestCase subclass in a
PalaceTests file that uses `#filePath` or `#file`, and every one under
PalaceTests/MetaTests (the lint tests, some of which read sources through a
helper). Test bodies elsewhere cannot see comments.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOTS = ("Palace/", "PalaceTests/", "PalaceUITests/")
REGULAR_MODE = "100644"
TOOL_TIMEOUT_S = 300
MAX_FILES = 500


# `Package.swift` and its versioned variants (`Package@swift-6.0.swift`): their
# `// swift-tools-version` line is a comment the build reads.
MANIFEST = re.compile(r"Package(@swift-[^/]*)?\.swift")


def eligible_path(path: str) -> bool:
    return (path.endswith(".swift") and path.startswith(ROOTS)
            and not MANIFEST.fullmatch(Path(path).name))


def dump_tokens(tool: str, files: list[str], timeout_s: float = TOOL_TIMEOUT_S) -> list[dict]:
    """Runs the token dumper; raises RuntimeError on any failure."""
    if not tool or not os.access(tool, os.X_OK):
        raise RuntimeError(f"token dumper not found or not executable: {tool!r}")
    try:
        proc = subprocess.run([tool, *files], capture_output=True, timeout=timeout_s)
    except subprocess.TimeoutExpired as exc:
        raise RuntimeError(f"token dumper timed out after {timeout_s}s") from exc
    except OSError as exc:
        raise RuntimeError(f"token dumper did not start: {exc}") from exc
    if proc.returncode != 0:
        raise RuntimeError(f"token dumper exited {proc.returncode}: "
                           f"{proc.stderr.decode(errors='replace')[:200]}")
    try:
        results = json.loads(proc.stdout)
    except ValueError as exc:
        raise RuntimeError(f"token dumper wrote no JSON: {exc}") from exc
    if (not isinstance(results, list) or len(results) != len(files)
            or any(not isinstance(r, dict) or r.get("path") != f for r, f in zip(results, files))):
        raise RuntimeError("token dumper output does not match the files asked for")
    return results


def compare_pairs(tool: str, pairs: list[tuple[bytes, bytes]],
                  timeout_s: float = TOOL_TIMEOUT_S) -> list[str]:
    """For each (before, after) source pair: 'comment-only', 'code', or an error reason."""
    if not pairs:
        return []
    with tempfile.TemporaryDirectory(prefix="comment-only-") as tmp:
        files = []
        for i, (before, after) in enumerate(pairs):
            for side, text in (("a", before), ("b", after)):
                p = Path(tmp) / f"{i}-{side}.swift"
                p.write_bytes(text)
                files.append(str(p))
        results = dump_tokens(tool, files, timeout_s)
    verdicts = []
    for i in range(len(pairs)):
        a, b = results[2 * i], results[2 * i + 1]
        if not a.get("ok") or not b.get("ok"):
            verdicts.append(f"not parsed: {a.get('error') or b.get('error')}")
        elif not isinstance(a.get("tokens"), list) or not a["tokens"]:
            verdicts.append("no tokens")
        elif a["tokens"] == b["tokens"]:
            verdicts.append("comment-only")
        else:
            verdicts.append("code")
    return verdicts


def git(repo: str, *args: str) -> bytes:
    return subprocess.run(["git", "-C", repo, *args], check=True, capture_output=True,
                          timeout=120).stdout


def changed_entries(repo: str, base: str, head: str) -> list[dict]:
    """One entry per changed path from `git diff --raw`, renames split in two."""
    raw = git(repo, "diff", "--raw", "--no-renames", "-z", "--no-abbrev", base, head)
    parts = raw.split(b"\0")
    out = []
    i = 0
    while i < len(parts) - 1:
        meta = parts[i].decode()
        path = parts[i + 1].decode()
        i += 2
        if not meta.startswith(":"):
            raise RuntimeError(f"unexpected diff line: {meta!r}")
        old_mode, new_mode, _old, _new, status = meta[1:].split(" ")
        out.append({"path": path, "status": status, "old_mode": old_mode, "new_mode": new_mode})
    return out


def classify(repo: str, base: str, head: str, tool: str) -> dict:
    try:
        entries = changed_entries(repo, base, head)
    except (subprocess.SubprocessError, RuntimeError, ValueError, UnicodeDecodeError) as exc:
        return {"comment_only": False, "reason": f"could not list the changes: {exc}", "files": []}
    if not entries:
        return {"comment_only": False, "reason": "no changed file", "files": []}
    if len(entries) > MAX_FILES:
        return {"comment_only": False, "reason": f"{len(entries)} changed files", "files": []}
    for e in entries:
        if not eligible_path(e["path"]):
            return {"comment_only": False, "reason": f"not an app or test Swift file: {e['path']}",
                    "files": []}
        if e["status"] != "M" or e["old_mode"] != REGULAR_MODE or e["new_mode"] != REGULAR_MODE:
            return {"comment_only": False,
                    "reason": f"{e['path']}: status {e['status']}, mode {e['old_mode']}->{e['new_mode']}",
                    "files": []}
    try:
        pairs = [(git(repo, "show", f"{base}:{e['path']}"), git(repo, "show", f"{head}:{e['path']}"))
                 for e in entries]
        verdicts = compare_pairs(tool, pairs)
    except (subprocess.SubprocessError, RuntimeError, OSError) as exc:
        return {"comment_only": False, "reason": str(exc), "files": []}
    files = [{"path": e["path"], "verdict": v} for e, v in zip(entries, verdicts)]
    bad = [f for f in files if f["verdict"] != "comment-only"]
    if bad:
        return {"comment_only": False, "reason": f"{bad[0]['path']}: {bad[0]['verdict']}", "files": files}
    return {"comment_only": True, "reason": f"{len(files)} Swift file(s), comments only", "files": files}


SOURCE_READER = re.compile(r"#filePath\b|#file\b")
LINT_DIR = "PalaceTests/MetaTests/"
CLASS_DECL = re.compile(
    r"^[ \t]*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:final|open|public|internal|private|fileprivate)\s+)*"
    r"class\s+(\w+)\s*(?:<[^>{]*>)?\s*:\s*([\w.]+)", re.M)
TEST_ROOT_CLASS = "XCTestCase"
TEST_METHOD = re.compile(r"\bfunc\s+test\w*\s*\(")


def code_only(text: str) -> str:
    """`text` with comments and string-literal contents replaced by spaces, so
    a class declared inside a lint test's fixture string is not read as code.
    Newlines are kept. Raw strings and interpolation are treated as plain
    strings; a mistake here can only add or drop a lint class, and a class the
    test bundle does not have makes the planner run the full suite."""
    out, i, n = [], 0, len(text)
    while i < n:
        if text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
        elif text.startswith("/*", i):
            j, depth = i + 2, 1
            while j < n and depth:
                if text.startswith("/*", j):
                    depth, j = depth + 1, j + 2
                elif text.startswith("*/", j):
                    depth, j = depth - 1, j + 2
                else:
                    j += 1
        elif text.startswith('"""', i):
            j = text.find('"""', i + 3)
            j = n if j < 0 else j + 3
        elif text[i] == '"':
            j = i + 1
            while j < n and text[j] not in '"\n':
                j += 2 if text[j] == "\\" else 1
            j = min(j + 1, n)
        else:
            out.append(text[i])
            i += 1
            continue
        out.append("".join(c if c == "\n" else " " for c in text[i:j]))
        i = j
    return "".join(out)


def class_body(code: str, start: int) -> str:
    """The brace-balanced body after the declaration at `start`."""
    open_at = code.find("{", start)
    if open_at < 0:
        return ""
    depth = 0
    for j in range(open_at, len(code)):
        depth += {"{": 1, "}": -1}.get(code[j], 0)
        if depth == 0:
            return code[open_at:j + 1]
    return code[open_at:]


def lint_classes(root: str) -> dict[str, str]:
    """Test classes that read source text, as {"PalaceTests/Name": reason}.

    A class counts when it is declared in a file under PalaceTests that uses
    `#filePath` or `#file`, or under PalaceTests/MetaTests, its own body
    declares a `test...()` method, and its superclass chain (resolved over
    every PalaceTests file) reaches XCTestCase."""
    base = Path(root)
    files = sorted((base / "PalaceTests").rglob("*.swift"))
    if not files:
        raise RuntimeError(f"no Swift files under {base / 'PalaceTests'}")
    parent: dict[str, str] = {}
    declared: dict[str, list[str]] = {}
    for f in files:
        rel = f.relative_to(base).as_posix()
        text = f.read_text(encoding="utf-8", errors="replace")
        reads = rel.startswith(LINT_DIR) or SOURCE_READER.search(text) is not None
        code = code_only(text)
        for m in CLASS_DECL.finditer(code):
            name, sup = m.group(1), m.group(2)
            parent.setdefault(name, sup.split(".")[-1])
            if reads and TEST_METHOD.search(class_body(code, m.end())):
                declared.setdefault(name, []).append(rel)

    def is_test(name: str) -> bool:
        seen = set()
        while name in parent and name not in seen:
            seen.add(name)
            name = parent[name]
        return name == TEST_ROOT_CLASS

    out = {}
    for name, paths in sorted(declared.items()):
        if is_test(name):
            why = "lint test" if paths[0].startswith(LINT_DIR) else "reads source files"
            out[f"PalaceTests/{name}"] = f"{why} ({paths[0]})"
    return out


def proposal(report: dict, root: str) -> dict:
    """The selection proposal for this verdict; any doubt proposes the full suite."""
    if not report["comment_only"]:
        return {"stage": "lint-only", "mode": "full", "reasons": [report["reason"]]}
    try:
        classes = lint_classes(root)
    except (OSError, RuntimeError) as exc:
        return {"stage": "lint-only", "mode": "full",
                "reasons": [f"could not list the source-reading classes: {exc}"]}
    if not classes:
        return {"stage": "lint-only", "mode": "full",
                "reasons": ["no source-reading class found"]}
    packages = any(f["path"].startswith("Palace/Packages/") for f in report["files"])
    return {"stage": "lint-only", "mode": "lint-only", "classes": classes,
            "extras": ["packages"] if packages else [],
            "reasons": [report["reason"]]}


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="Decide whether a change touches only Swift comments.")
    p.add_argument("--base", required=True)
    p.add_argument("--head", required=True)
    p.add_argument("--tool", default="")
    p.add_argument("--repo", default=".")
    p.add_argument("--github-output", action="store_true")
    p.add_argument("--proposal", help="write a selection proposal to this file")
    a = p.parse_args(argv)
    try:
        report = classify(a.repo, a.base, a.head, a.tool)
    except Exception as exc:  # noqa: BLE001 - any failure means the normal run
        report = {"comment_only": False, "reason": f"classifier error: {exc!r}", "files": []}
    print(json.dumps(report, indent=2))
    if a.proposal:
        try:
            doc = proposal(report, a.repo)
        except Exception as exc:  # noqa: BLE001 - any failure means the full suite
            doc = {"stage": "lint-only", "mode": "full", "reasons": [f"proposal error: {exc!r}"]}
        Path(a.proposal).write_text(json.dumps(doc, indent=2) + "\n")
        print(f"proposal: mode {doc['mode']}, {len(doc.get('classes') or {})} class(es)")
    if a.github_output:
        with open(os.environ["GITHUB_OUTPUT"], "a") as out:
            out.write(f"comment_only={'true' if report['comment_only'] else 'false'}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
