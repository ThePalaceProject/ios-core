#!/usr/bin/env python3
"""
check-no-raw-urlsession.py — keep app code from starting its own URLSession.

Outgoing identity (User-Agent, Authorization, library scope) is applied by the
network layer (`Palace/Packages/PalaceNetwork/`, `TPPNetworkExecutor`). A
request sent on a session built elsewhere skips all of it. PP-5639 found the
circulation-analytics event request doing this: it went out without Authorization and
with the system default User-Agent.

The gate fails on Swift code under `Palace/` that:

  init            builds a session:           URLSession(configuration: ...)
  shared          reads the shared session:   URLSession.shared
  default-shared  defaults a parameter to it: session: URLSession = .shared

Out of scope: test directories (`*Tests`, `Tests`, `Mocks`, `Preview Content`)
and `Palace/Packages/PalaceNetwork/`, which is the layer allowed to build
sessions. Matches inside comments and string literals are ignored.

Existing instances are listed in ALLOWLIST below, keyed by (file, construct),
each with a category and a one-line reason:

  exception  a legitimate use that stays (third-party host, background
             session, image fetching, and similar)
  remove     a bypass that PP-5639 moves onto the network layer; the entry
             goes away with that change

A new instance fails. An entry that matches nothing is stale and is reported
so the list shrinks. `--stale fail` makes it an error (verify-pr and CI);
the default `--stale warn` only prints it, because the pre-commit hook runs
against trees that do not hold every allowlisted file.

Flags:
  --scan <repo-root>   Repository root to walk. Default: current directory.
  --stale warn|fail    Print stale allowlist entries (default) or fail on them.
  --quiet              Suppress the trailing summary on stderr.
  --dry-run            Print findings, always exit 0 (a missing tree still exits 2).

Exit codes:
  0  no new instances, and no stale entry under `--stale fail`
  1  a new instance, or a stale entry under `--stale fail`
  2  the tree is unusable: no `Palace/` directory or no Swift file in it.
     An empty scan is never reported as a pass.
"""

from __future__ import annotations

import argparse
import os
import re
import sys
from dataclasses import dataclass
from pathlib import Path

INIT = "init"
SHARED = "shared"
DEFAULT_SHARED = "default-shared"

_PATTERNS: dict[str, re.Pattern] = {
    INIT: re.compile(r"\bURLSession\s*(?:\.\s*init\s*)?\("),
    SHARED: re.compile(r"\bURLSession\s*\.\s*shared\b"),
    DEFAULT_SHARED: re.compile(r":\s*URLSession\s*=\s*\.shared\b"),
}

_DESCRIPTIONS = {
    INIT: "builds its own URLSession",
    SHARED: "uses URLSession.shared",
    DEFAULT_SHARED: "defaults a parameter to URLSession.shared",
}

REMOVE = "remove"
EXCEPTION = "exception"

# (path, construct) -> (category, reason). Remove entries as sites move onto
# the network layer; a stale entry is reported so this list only shrinks.
ALLOWLIST: dict[tuple[str, str], tuple[str, str]] = {
    # Removed by PP-5639.
    ("Palace/OPDS2/Service/TPPCirculationAnalytics.swift", INIT):
        (REMOVE, "analytics POST sends no Authorization or app User-Agent; PP-5639 routes it through the executor"),
    ("Palace/MyBooks/MyBooksSimplifiedBearerToken.swift", SHARED):
        (REMOVE, "hand-builds a Bearer request on the shared session; PP-5639 moves it to the executor"),
    ("Palace/OPDS2/Service/UnifiedOPDSService.swift", DEFAULT_SHARED):
        (REMOVE, "default session sends no app User-Agent; PP-5639 injects the executor's session"),
    # Legitimate exceptions.
    ("Palace/Audiobooks/DPLA/DPLAAudiobooks.swift", SHARED):
        (EXCEPTION, "fetches a third-party certificate; the app's identity and credentials must not go to that host"),
    ("Palace/Accounts/Library/LibraryRegistryCrawler.swift", SHARED):
        (EXCEPTION, "crawls the public library registry with no patron credentials"),
    ("Palace/Book/Models/TPPBookCoverRegistry.swift", INIT):
        (EXCEPTION, "image-only session with a short timeout, no credentials"),
    ("Palace/MyBooks/MyBooksDownloadCenter.swift", INIT):
        (EXCEPTION, "background download sessions need their own configuration and delegate"),
    ("Palace/Reader2/ReaderStackConfiguration/LCP/LicensesService.swift", INIT):
        (EXCEPTION, "LCP license fetch needs a session with its own delegate"),
    ("Palace/Audiobooks/Vendors/Adapters+Production.swift", DEFAULT_SHARED):
        (EXCEPTION, "vendor adapter fetching third-party audiobook manifests"),
    ("Palace/Utilities/SwiftUI/AsyncImage.swift", DEFAULT_SHARED):
        (EXCEPTION, "image loading from arbitrary hosts, no credentials"),
    ("Palace/ReaderStreaming/StreamingReaderViewModel.swift", DEFAULT_SHARED):
        (EXCEPTION, "streaming reader session; credentials are not attached by this session"),
    ("Palace/Packages/PalaceTriageBot/Sources/TriageBotIOS/ClaudeFallbackClassifier.swift", DEFAULT_SHARED):
        (EXCEPTION, "triage bot calls a third-party API"),
    ("Palace/Packages/PalaceAuth/Sources/PalaceAuth/TokenRequest.swift", DEFAULT_SHARED):
        (EXCEPTION, "token endpoint call; callers pass the session, the default covers standalone use"),
}

_EXCLUDED_PREFIXES = ("Palace/Packages/PalaceNetwork/",)
_EXCLUDED_DIR_NAMES = ("Mocks", "Preview Content", "Tests")

_STRING_OPEN = re.compile(r'(#*)("""|")')


def is_excluded(rel_path: str) -> bool:
    if rel_path.startswith(_EXCLUDED_PREFIXES):
        return True
    parts = rel_path.split("/")[:-1]
    return any(p in _EXCLUDED_DIR_NAMES or p.endswith("Tests") for p in parts)


def blank_comments_and_strings(src: str) -> str:
    """Return `src` with comment and string-literal contents replaced by
    spaces (newlines kept), so offsets and line numbers still line up."""
    out = list(src)
    n = len(src)
    i = 0

    def blank(a: int, b: int) -> None:
        for k in range(a, min(b, n)):
            if out[k] != "\n":
                out[k] = " "

    while i < n:
        c = src[i]
        if src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j == -1 else j
            blank(i, j)
            i = j
        elif src.startswith("/*", i):
            depth, j = 1, i + 2
            while j < n and depth:
                if src.startswith("/*", j):
                    depth += 1
                    j += 2
                elif src.startswith("*/", j):
                    depth -= 1
                    j += 2
                else:
                    j += 1
            blank(i, j)
            i = j
        elif c == '"' or c == "#":
            m = _STRING_OPEN.match(src, i)
            if not m:
                i += 1
                continue
            hashes, quote = m.group(1), m.group(2)
            closer = quote + hashes
            esc = "\\" + hashes
            j = m.end()
            while j < n:
                if src.startswith(esc, j):
                    j += len(esc) + 1
                elif src.startswith(closer, j):
                    break
                elif quote == '"' and src[j] == "\n":
                    break  # unterminated single-line string; stop at the newline
                else:
                    j += 1
            blank(m.end(), j)
            i = min(j + len(closer), n)
        else:
            i += 1
    return "".join(out)


@dataclass(frozen=True)
class Finding:
    path: str
    line: int
    construct: str

    def render(self) -> str:
        return (f"{self.path}:{self.line}: RAW-URLSESSION: "
                f"{_DESCRIPTIONS[self.construct]} [{self.construct}]. Send the request "
                "through the network layer (TPPNetworkExecutor), or add an "
                "ALLOWLIST entry with a reason.")


def scan_source(rel_path: str, source: str) -> list[Finding]:
    if is_excluded(rel_path) or not rel_path.endswith(".swift"):
        return []
    code = blank_comments_and_strings(source)
    found = []
    for construct, rx in _PATTERNS.items():
        for m in rx.finditer(code):
            found.append(Finding(rel_path, code.count("\n", 0, m.start()) + 1, construct))
    return sorted(found, key=lambda f: (f.path, f.line, f.construct))


class EmptyScan(Exception):
    pass


def scan_tree(root: Path) -> list[Finding]:
    palace = root / "Palace"
    if not palace.is_dir():
        raise EmptyScan(f"{palace} is not a directory; nothing to scan")
    swift_seen = 0
    findings: list[Finding] = []
    for dirpath, _dirs, files in os.walk(palace):
        for name in files:
            if not name.endswith(".swift"):
                continue
            full = Path(dirpath) / name
            rel = full.relative_to(root).as_posix()
            if is_excluded(rel):
                continue
            swift_seen += 1
            try:
                findings.extend(scan_source(rel, full.read_text(encoding="utf-8", errors="replace")))
            except OSError:
                continue
    if swift_seen == 0:
        raise EmptyScan(f"no in-scope Swift files under {palace}; refusing to report a pass")
    return findings


def evaluate(findings: list[Finding], allowlist=None):
    """Split findings into (new, stale_keys). A finding is new when its
    (path, construct) is not allowlisted; an entry is stale when no finding
    uses it."""
    allowlist = ALLOWLIST if allowlist is None else allowlist
    used = {(f.path, f.construct) for f in findings}
    new = [f for f in findings if (f.path, f.construct) not in allowlist]
    stale = sorted(k for k in allowlist if k not in used)
    return new, stale


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(prog="check-no-raw-urlsession.py",
                                 description="Fail on URLSession construction or URLSession.shared in Palace/.")
    ap.add_argument("--scan", default=None, help="repository root (default: current directory)")
    ap.add_argument("--stale", choices=("warn", "fail"), default="warn")
    ap.add_argument("--quiet", action="store_true")
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args(argv)

    root = Path(args.scan).resolve() if args.scan else Path.cwd()
    try:
        findings = scan_tree(root)
    except EmptyScan as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2

    new, stale = evaluate(findings)
    for f in new:
        print(f.render())
    for path, construct in stale:
        cat = ALLOWLIST[(path, construct)][0]
        print(f"{path}: STALE-ALLOWLIST: no [{construct}] match remains ({cat} entry); "
              "delete it from ALLOWLIST in scripts/check-no-raw-urlsession.py")

    if not args.quiet:
        allowed = len(findings) - len(new)
        awaiting = sum(1 for k, v in ALLOWLIST.items() if v[0] == REMOVE and k not in stale)
        print(f"\n{len(new)} new instance(s); {allowed} allowlisted match(es), "
              f"{awaiting} entr{'y' if awaiting == 1 else 'ies'} awaiting PP-5639; "
              f"{len(stale)} stale entr{'y' if len(stale) == 1 else 'ies'}", file=sys.stderr)

    if args.dry_run:
        return 0
    if new or (stale and args.stale == "fail"):
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
