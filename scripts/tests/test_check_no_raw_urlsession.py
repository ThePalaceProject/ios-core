#!/usr/bin/env python3
"""
test_check_no_raw_urlsession.py — self-verify scripts/check-no-raw-urlsession.py.

The gate keeps app code from building its own URLSession, which skips the
User-Agent and Authorization the network layer applies (PP-5639).
"""

from __future__ import annotations

import importlib.util
import subprocess
import sys
from pathlib import Path

_REPO_ROOT = Path(__file__).resolve().parent.parent.parent
_SCRIPT = _REPO_ROOT / "scripts" / "check-no-raw-urlsession.py"

_spec = importlib.util.spec_from_file_location("check_no_raw_urlsession", _SCRIPT)
gate = importlib.util.module_from_spec(_spec)
sys.modules[_spec.name] = gate  # dataclasses resolves annotations through sys.modules
_spec.loader.exec_module(gate)


def _scan(root: Path, *flags: str) -> tuple[int, str]:
    p = subprocess.run([sys.executable, str(_SCRIPT), "--scan", str(root), "--quiet", *flags],
                       capture_output=True, text=True)
    return p.returncode, p.stdout + p.stderr


def _swift(root: Path, rel: str, body: str) -> None:
    f = root / rel
    f.parent.mkdir(parents=True, exist_ok=True)
    f.write_text(body)


def _tree(tmp_path: Path, body: str, rel: str = "Palace/Thing.swift") -> Path:
    _swift(tmp_path, rel, body)
    return tmp_path


def test_cleanFilePasses(tmp_path):
    rc, out = _scan(_tree(tmp_path, "struct A { func f(_ s: URLSession) {} }\n"))
    assert rc == 0, out


def test_newSharedSessionFails(tmp_path):
    rc, out = _scan(_tree(tmp_path, "let t = URLSession.shared.dataTask(with: u)\n"))
    assert rc == 1
    assert "Palace/Thing.swift:1" in out and "[shared]" in out


def test_newConfigurationSessionFails(tmp_path):
    rc, out = _scan(_tree(tmp_path, "let s = URLSession(configuration: .ephemeral)\n"))
    assert rc == 1
    assert "[init]" in out


def test_newDefaultSharedParameterFails(tmp_path):
    rc, out = _scan(_tree(tmp_path, "init(session: URLSession = .shared) {}\n"))
    assert rc == 1
    assert "[default-shared]" in out


def test_lineCommentIgnored(tmp_path):
    rc, out = _scan(_tree(tmp_path, "// URLSession.shared is banned\nlet x = 1\n"))
    assert rc == 0, out


def test_trailingCommentIgnored(tmp_path):
    rc, out = _scan(_tree(tmp_path, "let x = 1 // was URLSession(configuration: c)\n"))
    assert rc == 0, out


def test_blockCommentIgnored(tmp_path):
    rc, out = _scan(_tree(tmp_path, "/*\n URLSession.shared\n /* nested URLSession( */\n URLSession.shared\n*/\nlet x = 1\n"))
    assert rc == 0, out


def test_stringLiteralIgnored(tmp_path):
    rc, out = _scan(_tree(tmp_path, 'let s = "URLSession.shared"\nlet r = #"URLSession(configuration:"#\n'))
    assert rc == 0, out


def test_codeAfterUrlInStringStillCaught(tmp_path):
    rc, out = _scan(_tree(tmp_path, 'let u = "https://x"; let s = URLSession.shared\n'))
    assert rc == 1, out


def test_lineNumberAfterBlockCommentIsExact(tmp_path):
    rc, out = _scan(_tree(tmp_path, "/* a\n b */\nlet s = URLSession.shared\n"))
    assert rc == 1 and "Palace/Thing.swift:3" in out


def test_testDirectoriesAndNetworkPackageAreExcluded(tmp_path):
    body = "let s = URLSession.shared\n"
    _swift(tmp_path, "Palace/Packages/PalaceNetwork/Sources/X.swift", body)
    _swift(tmp_path, "Palace/Packages/PalaceAuth/Tests/PalaceAuthTests/T.swift", body)
    _swift(tmp_path, "Palace/Mocks/M.swift", body)
    _swift(tmp_path, "Palace/Clean.swift", "let x = 1\n")
    rc, out = _scan(tmp_path)
    assert rc == 0, out


def test_allowlistedSitePasses(tmp_path):
    path, construct = "Palace/Audiobooks/DPLA/DPLAAudiobooks.swift", gate.DEFAULT_SHARED
    assert (path, construct) in gate.ALLOWLIST
    _swift(tmp_path, path, "static func f(session: URLSession = .shared) {}\n")
    rc, out = _scan(tmp_path)
    assert rc == 0, out
    assert "RAW-URLSESSION" not in out


def test_allowlistedFileStillFailsOnADifferentConstruct(tmp_path):
    _swift(tmp_path, "Palace/Audiobooks/DPLA/DPLAAudiobooks.swift",
           "let t = URLSession.shared.x\nlet s = URLSession(configuration: c)\n")
    rc, out = _scan(tmp_path)
    assert rc == 1 and "[init]" in out


def test_everyAllowlistEntryHasACategoryAndReason():
    for key, (cat, reason) in gate.ALLOWLIST.items():
        assert cat in (gate.REMOVE, gate.EXCEPTION), key
        assert reason.strip(), key


def test_staleEntryIsReportedAndOnlyFailsInFailMode(tmp_path):
    # The tree holds a Swift file but none of the allowlisted sites.
    tree = _tree(tmp_path, "let x = 1\n")
    rc, out = _scan(tree)
    assert rc == 0 and "STALE-ALLOWLIST" in out
    rc, out = _scan(tree, "--stale", "warn")
    assert rc == 0 and "STALE-ALLOWLIST" in out
    rc, out = _scan(tree, "--stale", "fail")
    assert rc == 1 and "STALE-ALLOWLIST" in out


def test_evaluateReportsStaleKeyWhenNoFindingUsesIt():
    allow = {("Palace/A.swift", "shared"): ("exception", "r"),
             ("Palace/B.swift", "init"): ("exception", "r")}
    findings = [gate.Finding("Palace/A.swift", 3, "shared")]
    new, stale = gate.evaluate(findings, allow)
    assert new == [] and stale == [("Palace/B.swift", "init")]


def test_missingPalaceDirectoryIsAnErrorNotAPass(tmp_path):
    rc, out = _scan(tmp_path)
    assert rc == 2 and "ERROR" in out


def test_palaceDirectoryWithNoSwiftIsAnErrorNotAPass(tmp_path):
    (tmp_path / "Palace").mkdir()
    rc, out = _scan(tmp_path)
    assert rc == 2


def test_palaceWithOnlyExcludedSwiftIsAnErrorNotAPass(tmp_path):
    _swift(tmp_path, "Palace/Packages/PalaceNetwork/X.swift", "let x = 1\n")
    rc, out = _scan(tmp_path)
    assert rc == 2


def test_dryRunNeverFailsOnFindings(tmp_path):
    rc, out = _scan(_tree(tmp_path, "let s = URLSession.shared\n"), "--dry-run")
    assert rc == 0 and "RAW-URLSESSION" in out


def test_currentTreePassesWithStaleFail():
    rc, out = _scan(_REPO_ROOT, "--stale", "fail")
    assert rc == 0, out
