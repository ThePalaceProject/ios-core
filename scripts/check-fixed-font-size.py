#!/usr/bin/env python3
"""Block new fixed font sizes in app code under Palace/.

A font built with a point size (`.system(size:)`, `UIFont(name:size:)`,
`UIFont.systemFont(ofSize:)` and its bold, italic and monospaced variants,
`UIFont(descriptor:size:)`, `withSize(_:)`, `Font.custom(_:fixedSize:)`) does
not grow with the patron's text-size setting.
Use a text style (`.font(.body)`, `UIFont.preferredFont(forTextStyle:)`) or
scale the font (`UIFontMetrics.default.scaledFont(for:)` on the same line).

  check-fixed-font-size.py               # list every fixed size in the tree (exit 0)
  check-fixed-font-size.py --diff FILE   # fail on lines a unified diff adds
  check-fixed-font-size.py --base REF    # fail on lines changed since merge-base with REF

The fixed sizes already in the tree are the baseline: only diff and base modes
fail, and only on added lines. A size that must stay fixed (for example a
reader font the patron sizes in the reader's own settings, or a size read from
an `@ScaledMetric` property) takes a `// fixed-font-size: <reason>` comment on
the same line or on a comment-only line above.

Limits: the patterns match one line, so a call split with `size:` on the next
line is not seen; diff mode reads the working-tree file, so after a partial
stage the line numbers can differ from the staged text.

Exit codes: 0 clean, 1 findings (diff and base modes), 2 input error.
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path

ROOT_DIR = "Palace"
EXTENSIONS = {".swift", ".m", ".mm", ".h"}
# Swift package test targets live under Palace/Packages/<Name>/Tests/.
EXCLUDED_PARTS = {"Tests", "Preview Content"}

_VARIANT = r"(?:bold|italic|monospaced|monospacedDigit)?"
PATTERNS = [
    (re.compile(r"\.system\(\s*size\s*:"), ".system(size:)"),
    (re.compile(r"\bfixedSize\s*:"), "Font.custom(_:fixedSize:)"),
    (re.compile(r"\bUIFont\(\s*name\s*:.*\bsize\s*:"), "UIFont(name:size:)"),
    (re.compile(rf"\b{_VARIANT}[sS]ystemFont\(\s*ofSize\s*:"), "UIFont.systemFont(ofSize:)"),
    (re.compile(rf"\b{_VARIANT}[sS]ystemFontOfSize\s*:"), "[UIFont systemFontOfSize:]"),
    (re.compile(r"\bfontWithName\s*:.*\bsize\s*:"), "[UIFont fontWithName:size:]"),
    (re.compile(r"\bUIFont\(\s*descriptor\s*:.*\bsize\s*:"), "UIFont(descriptor:size:)"),
    (re.compile(r"\bfontWithDescriptor\s*:.*\bsize\s*:"), "[UIFont fontWithDescriptor:size:]"),
    (re.compile(r"\.withSize\(\s*\d"), "withSize(_:) with a literal size"),
]
# A fixed size wrapped in UIFontMetrics on the same line scales with the setting.
SCALED = re.compile(r"\bUIFontMetrics\b|\bscaledFont\s*\(")
ESCAPE = re.compile(r"//\s*fixed-font-size\s*:\s*\S")
STRING = re.compile(r'"(?:[^"\\\n]|\\.)*"')


def code_part(line: str) -> str:
    """The line with string contents blanked and any trailing // comment removed."""
    stripped = STRING.sub('""', line)
    cut = stripped.find("//")
    return stripped if cut == -1 else stripped[:cut]


def scan_lines(rel: str, lines: list[str], only: set[int] | None = None) -> list[str]:
    findings = []
    for idx, line in enumerate(lines, 1):
        if only is not None and idx not in only:
            continue
        code = code_part(line)
        if code.lstrip().startswith("*") or SCALED.search(code):
            continue
        prev = lines[idx - 2] if idx > 1 else ""
        if ESCAPE.search(line) or (ESCAPE.search(prev) and not code_part(prev).strip()):
            continue
        for rx, label in PATTERNS:
            if rx.search(code):
                findings.append(f"{rel}:{idx}: fixed font size: {label}")
                break
    return findings


def in_scope(rel: str) -> bool:
    p = Path(rel)
    return (len(p.parts) > 1 and p.parts[0] == ROOT_DIR and p.suffix in EXTENSIONS
            and not EXCLUDED_PARTS & set(p.parts))


def scan_file(root: Path, rel: str, only: set[int] | None = None) -> list[str]:
    try:
        text = (root / rel).read_text(encoding="utf-8", errors="replace")
    except OSError:
        return []
    return scan_lines(rel, text.splitlines(), only)


def added_lines(diff_text: str) -> dict[str, set[int]]:
    files: dict[str, set[int]] = {}
    current = None
    new_line = 0
    prev = ""
    for raw in diff_text.splitlines():
        is_header = raw.startswith("+++ ") and prev.startswith("--- ")
        prev = raw
        if is_header:
            target = raw[4:].strip()
            current = target[2:] if target.startswith("b/") else None
            if current is not None:
                files.setdefault(current, set())
            continue
        if raw.startswith("@@"):
            m = re.match(r"@@ -\d+(?:,\d+)? \+(\d+)", raw)
            new_line = int(m.group(1)) if m else 0
            continue
        if current is None or raw.startswith("--- "):
            continue
        if raw.startswith("+"):
            files[current].add(new_line)
            new_line += 1
        elif not (raw.startswith("-") or raw.startswith("\\")):
            new_line += 1
    return files


def _git(root: Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=root, capture_output=True, text=True,
                          check=True).stdout


def _toplevel() -> str:
    r = subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 and r.stdout.strip() else "."


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    group = ap.add_mutually_exclusive_group()
    group.add_argument("--diff", help="unified diff file; check only added lines")
    group.add_argument("--base", help="git ref; check lines changed since its merge-base")
    ap.add_argument("--root", help="repository root (default: git toplevel, else cwd)")
    ap.add_argument("--quiet", action="store_true", help="print findings only")
    args = ap.parse_args(argv)
    root = Path(args.root or _toplevel()).resolve()

    if not (args.diff or args.base):
        findings = []
        base = root / ROOT_DIR
        for path in sorted(base.rglob("*")) if base.is_dir() else []:
            rel = path.relative_to(root).as_posix()
            if path.is_file() and in_scope(rel):
                findings += scan_file(root, rel)
        for f in findings:
            print(f)
        if not args.quiet:
            print(f"check-fixed-font-size: {len(findings)} fixed font size(s) in the tree "
                  "(the baseline; --diff and --base fail only on added ones)")
        return 0

    untracked: list[str] = []
    if args.diff:
        try:
            diff_text = Path(args.diff).read_text(encoding="utf-8", errors="replace")
        except OSError as e:
            print(f"check-fixed-font-size: {e}", file=sys.stderr)
            return 2
    else:
        try:
            mb = _git(root, "merge-base", args.base, "HEAD").strip()
            diff_text = _git(root, "diff", "--unified=0", mb, "--", ROOT_DIR)
            untracked = _git(root, "ls-files", "--others", "--exclude-standard", "--",
                             ROOT_DIR).splitlines()
        except subprocess.CalledProcessError as e:
            print(f"check-fixed-font-size: git failed: {e.stderr.strip()}", file=sys.stderr)
            return 2

    changed: dict[str, set[int] | None] = dict(added_lines(diff_text))
    for rel in untracked:
        changed[rel] = None  # a new file not yet added to git is wholly added
    findings = []
    for rel, lines in sorted(changed.items()):
        if in_scope(rel) and (lines is None or lines):
            findings += scan_file(root, rel, lines)

    for f in findings:
        print(f)
    if findings:
        if not args.quiet:
            print(f"check-fixed-font-size: {len(findings)} new fixed font size(s). Use a text "
                  "style, @ScaledMetric or UIFontMetrics so text grows with the patron's "
                  "text-size setting, or add `// fixed-font-size: <reason>`.")
        return 1
    if not args.quiet:
        print("check-fixed-font-size: no new fixed font sizes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
