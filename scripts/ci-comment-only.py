#!/usr/bin/env python3
"""Decide whether a change touches only comments in Swift files.

A change is comment-only when every changed path is an app or test Swift file
(under Palace/, PalaceTests/ or PalaceUITests/, not a Package.swift) that exists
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

Prints a JSON report and, with --github-output, writes `comment_only=true` or
`comment_only=false` to $GITHUB_OUTPUT. Exits 0 whenever it wrote a verdict.
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOTS = ("Palace/", "PalaceTests/", "PalaceUITests/")
REGULAR_MODE = "100644"
TOOL_TIMEOUT_S = 300
MAX_FILES = 500


def eligible_path(path: str) -> bool:
    return (path.endswith(".swift") and path.startswith(ROOTS)
            and Path(path).name != "Package.swift")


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


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="Decide whether a change touches only Swift comments.")
    p.add_argument("--base", required=True)
    p.add_argument("--head", required=True)
    p.add_argument("--tool", default="")
    p.add_argument("--repo", default=".")
    p.add_argument("--github-output", action="store_true")
    a = p.parse_args(argv)
    try:
        report = classify(a.repo, a.base, a.head, a.tool)
    except Exception as exc:  # noqa: BLE001 - any failure means the normal run
        report = {"comment_only": False, "reason": f"classifier error: {exc!r}", "files": []}
    print(json.dumps(report, indent=2))
    if a.github_output:
        with open(os.environ["GITHUB_OUTPUT"], "a") as out:
            out.write(f"comment_only={'true' if report['comment_only'] else 'false'}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
