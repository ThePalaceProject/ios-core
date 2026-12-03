#!/usr/bin/env python3
"""Block secret-shaped values on added lines, whatever the file is called.

The pre-commit hook already refuses four secret file names (APIKeys.swift and
the others). A key pasted into any other file passed. This check reads added
lines for:

  google-api-key   AIza followed by 35 key characters
  aws-access-key   AKIA or ASIA followed by 16 upper-case letters or digits
  stripe-live-key  sk_live_ or rk_live_ followed by 10 or more characters
  private-key      a PEM header for a private key
  assigned-secret  in Swift, a name with key/secret/token/password assigned a
                   quoted value of 20+ characters that looks random (letters and
                   digits, Shannon entropy >= 3.5 bits per character); in a plist,
                   the same value in the <string> after such a <key>

  check-secret-content.py                # staged diff (the pre-commit hook)
  check-secret-content.py --diff FILE    # added lines of a unified diff
  check-secret-content.py --base REF     # lines changed since merge-base with REF
  check-secret-content.py --tree         # every tracked file (a census)

Known test fixtures go in config/ci/secret-content-allowlist.txt, one per line:
`<path> <rule> <fingerprint>  # reason`. The fingerprint is the first 12 hex
digits of the SHA-256 of the matched value, which every finding prints, so the
allowlist never holds the value itself.

Exit codes: 0 clean, 1 findings, 2 input error.
"""

from __future__ import annotations

import argparse
import hashlib
import math
import re
import subprocess
import sys
from collections import Counter
from pathlib import Path

ALLOWLIST = "config/ci/secret-content-allowlist.txt"

TOKEN_RULES = [
    ("google-api-key", re.compile(r"AIza[0-9A-Za-z_\-]{35}")),
    ("aws-access-key", re.compile(r"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b")),
    ("stripe-live-key", re.compile(r"\b[sr]k_live_[0-9A-Za-z]{10,}")),
    ("private-key", re.compile(r"-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----")),
]

_SECRET_NAME = r"[A-Za-z_]*(?:[Kk]ey|KEY|[Ss]ecret|SECRET|[Tt]oken|TOKEN|[Pp]assword|PASSWORD)[A-Za-z0-9_]*"
SWIFT_ASSIGN = re.compile(
    rf"\b(?P<name>{_SECRET_NAME})\s*(?::\s*String\s*)?=\s*\"(?P<value>[^\"\\\s]{{20,}})\"")
PLIST_KEY = re.compile(rf"<key>\s*(?P<name>{_SECRET_NAME})\s*</key>")
PLIST_VALUE = re.compile(r"<string>(?P<value>[^<\s]{20,})</string>")
MIN_ENTROPY = 3.5

# The allowlist names fingerprints, not values. The tests build their fake keys
# at run time, so no other file needs to be skipped.
SKIP_PATHS = {ALLOWLIST}


def entropy(value: str) -> float:
    counts = Counter(value)
    return -sum(c / len(value) * math.log2(c / len(value)) for c in counts.values())


def looks_random(value: str) -> bool:
    return (re.fullmatch(r"[A-Za-z0-9+/=_\-.]+", value) is not None
            and re.search(r"[A-Za-z]", value) is not None
            and re.search(r"\d", value) is not None
            and entropy(value) >= MIN_ENTROPY)


def fingerprint(value: str) -> str:
    return hashlib.sha256(value.encode()).hexdigest()[:12]


def scan_line(path: str, text: str, previous: str) -> list[tuple[str, str]]:
    """(rule, value) for each secret-shaped value on one added line."""
    hits = [(rule, m.group(0)) for rule, rx in TOKEN_RULES for m in rx.finditer(text)]
    if path.endswith(".swift"):
        hits += [("assigned-secret", m.group("value")) for m in SWIFT_ASSIGN.finditer(text)
                 if looks_random(m.group("value"))]
    elif path.endswith(".plist") and PLIST_KEY.search(previous):
        hits += [("assigned-secret", m.group("value")) for m in PLIST_VALUE.finditer(text)
                 if looks_random(m.group("value"))]
    return hits


def added_lines(diff_text: str):
    """Yield (path, line number, text, previous line text) for each added line."""
    path, line, previous = None, 0, ""
    for raw in diff_text.splitlines():
        if raw.startswith("+++ "):
            target = raw[4:].strip()
            path = target[2:] if target.startswith("b/") else None
            previous = ""
            continue
        if raw.startswith("--- ") or raw.startswith("diff --git"):
            continue
        if raw.startswith("@@"):
            m = re.match(r"@@ -\d+(?:,\d+)? \+(\d+)", raw)
            line, previous = (int(m.group(1)) if m else 0), ""
            continue
        if path is None:
            continue
        if raw.startswith("+"):
            yield path, line, raw[1:], previous
            previous, line = raw[1:], line + 1
        elif raw.startswith(" "):
            previous, line = raw[1:], line + 1


def tree_lines(root: Path):
    files = subprocess.run(["git", "ls-files", "-z"], cwd=root, capture_output=True,
                           check=True).stdout.decode().split("\0")
    for rel in filter(None, files):
        path = root / rel
        if not path.is_file() or path.is_symlink():
            continue
        try:
            text = path.read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError):
            continue
        previous = ""
        for n, line in enumerate(text.splitlines(), 1):
            yield rel, n, line, previous
            previous = line


def load_allowlist(root: Path) -> set[tuple[str, str, str]]:
    allowed = set()
    path = root / ALLOWLIST
    if not path.is_file():
        return allowed
    for raw in path.read_text().splitlines():
        fields = raw.split("#", 1)[0].split()
        if len(fields) == 3:
            allowed.add((fields[0], fields[1], fields[2]))
    return allowed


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
    group.add_argument("--tree", action="store_true", help="check every tracked file")
    ap.add_argument("--root", help="repository root (default: git toplevel, else cwd)")
    ap.add_argument("--quiet", action="store_true", help="print findings only")
    args = ap.parse_args(argv)
    root = Path(args.root or _toplevel()).resolve()

    try:
        if args.tree:
            lines = tree_lines(root)
        else:
            if args.diff:
                diff_text = Path(args.diff).read_text(encoding="utf-8", errors="replace")
            elif args.base:
                mb = _git(root, "merge-base", args.base, "HEAD").strip()
                diff_text = _git(root, "diff", mb, "HEAD")
            else:
                diff_text = _git(root, "diff", "--cached")
            lines = added_lines(diff_text)
        allowed = load_allowlist(root)
        findings = []
        for path, n, text, previous in lines:
            if path in SKIP_PATHS:
                continue
            for rule, value in scan_line(path, text, previous):
                fp = fingerprint(value)
                if (path, rule, fp) not in allowed:
                    findings.append(f"{path}:{n}: {rule} {fp} ({value[:4]}...)")
    except OSError as e:
        print(f"check-secret-content: {e}", file=sys.stderr)
        return 2
    except subprocess.CalledProcessError as e:
        print(f"check-secret-content: git failed: {(e.stderr or '').strip()}", file=sys.stderr)
        return 2

    for f in findings:
        print(f)
    if findings:
        if not args.quiet:
            print(f"check-secret-content: {len(findings)} secret-shaped value(s). Move the value "
                  "to a gitignored file or a CI secret and rotate it if it was real. A known "
                  f"fake fixture goes in {ALLOWLIST} as `<path> <rule> <fingerprint>  # reason`.")
        return 1
    if not args.quiet:
        print("check-secret-content: clean")
    return 0


if __name__ == "__main__":
    sys.exit(main())
