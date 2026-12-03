"""pytest for scripts/check-objc-witness-nearly-matches.sh.

The detector scans a build log for "nearly matches optional requirement"
warnings on `@objc` protocols. A candidate that shares the requirement's base
name is a delegate method that is not registered as a witness, so it blocks.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

_REPO_ROOT = Path(__file__).resolve().parent.parent.parent
_SCRIPT = _REPO_ROOT / "scripts" / "check-objc-witness-nearly-matches.sh"

_WK_DRIFT = (
    "/src/SignInWebViewCoordinator.swift:50:10: warning: instance method "
    "'webView(_:decidePolicyFor:decisionHandler:)' nearly matches optional requirement "
    "'webView(_:decidePolicyFor:decisionHandler:)' of protocol 'WKNavigationDelegate'\n"
    "/src/SignInWebViewCoordinator.swift:50:10: note: candidate has non-matching type "
    "'(WKWebView, WKNavigationAction, @escaping (WKNavigationActionPolicy) -> Void) -> ()'\n"
)

# The compiler names the closest unsatisfied requirement (didSelect), not the one
# the method was meant to implement (didDisconnectInterfaceController).
_CARPLAY_DRIFT = (
    "/src/Palace/CarPlay/CarPlaySceneDelegate.swift:80:10: warning: instance method "
    "'templateApplicationScene(_:didDisconnect:)' nearly matches optional requirement "
    "'templateApplicationScene(_:didSelect:)' of protocol 'CPTemplateApplicationSceneDelegate'\n"
)

_UNRELATED = (
    "/src/Helper.swift:12:10: warning: instance method 'refresh(_:)' nearly matches "
    "optional requirement 'scrollViewDidScroll(_:)' of protocol 'UIScrollViewDelegate'\n"
)


def _run(tmp_path: Path, log_text: str | None, allowlist: str | None = None):
    env = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin"}
    allow = tmp_path / "allow.txt"
    if allowlist is not None:
        allow.write_text(allowlist)
    env["OBJC_WITNESS_ALLOWLIST"] = str(allow)
    cmd = ["bash", str(_SCRIPT)]
    if log_text is not None:
        log = tmp_path / "build.log"
        log.write_text(log_text)
        cmd.append(str(log))
    return subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=30)


def test_same_name_drift_blocks(tmp_path):
    result = _run(tmp_path, _WK_DRIFT)
    assert result.returncode == 1
    assert "decidePolicyFor" in result.stdout


def test_same_base_name_different_label_blocks(tmp_path):
    result = _run(tmp_path, _CARPLAY_DRIFT)
    assert result.returncode == 1
    assert "didDisconnect" in result.stdout


def test_different_base_name_passes(tmp_path):
    result = _run(tmp_path, _UNRELATED)
    assert result.returncode == 0, result.stdout


def test_clean_log_passes(tmp_path):
    result = _run(tmp_path, "Compiling CarPlaySceneDelegate.swift\n** BUILD SUCCEEDED **\n")
    assert result.returncode == 0, result.stdout


def test_allowlisted_drift_passes(tmp_path):
    result = _run(tmp_path, _CARPLAY_DRIFT, allowlist="# reason\nCarPlaySceneDelegate.swift\n")
    assert result.returncode == 0, result.stdout


def test_allowlist_for_another_file_still_blocks(tmp_path):
    result = _run(tmp_path, _CARPLAY_DRIFT + _WK_DRIFT, allowlist="CarPlaySceneDelegate.swift\n")
    assert result.returncode == 1
    assert "decidePolicyFor" in result.stdout
    assert "didDisconnect" not in result.stdout


def test_missing_log_argument_is_a_usage_error(tmp_path):
    result = _run(tmp_path, None)
    assert result.returncode == 2
