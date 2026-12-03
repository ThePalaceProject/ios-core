"""Tests for scripts/check-secret-content.py and its flake-lint step.

Every fake key is built at run time from pieces, so this file holds no value the
check (or a hosted secret scanner) would match.
"""

from __future__ import annotations

import importlib.util
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

_REPO = Path(__file__).resolve().parents[2]
_SCRIPT = _REPO / "scripts/check-secret-content.py"
_WORKFLOW = _REPO / ".github/workflows/tooling-checks.yml"
_INVOCATION = 'python3 scripts/check-secret-content.py --base "origin/${BASE}"'

_spec = importlib.util.spec_from_file_location("check_secret_content", _SCRIPT)
sc = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(sc)

GOOGLE = "AI" + "za" + "Sy" + "D3k9Qx7LmN2pR8vT4wZ1bC6fH0jK5sUaE"
AWS = "AK" + "IA" + "Q7W2E9R4T6Y1U3I8"
STRIPE = "sk" + "_live_" + "51HxQ2kLm9Np3Rs7Tu"
PEM = "-----BEGIN " + "RSA PRIVATE KEY-----"
RANDOM = "q8Zr2Lx" + "N4vB7mK1tP9sW3yC6"


def _diff(path: str, *lines: str, context: str = "") -> str:
    body = "".join(f"+{line}\n" for line in lines)
    ctx = f" {context}\n" if context else ""
    return f"diff --git a/{path} b/{path}\n--- a/{path}\n+++ b/{path}\n@@ -1,0 +1,{len(lines)} @@\n{ctx}{body}"


def _run(tmp_path: Path, diff_text: str, allow: str | None = None) -> subprocess.CompletedProcess:
    if allow is not None:
        (tmp_path / "config/ci").mkdir(parents=True, exist_ok=True)
        (tmp_path / sc.ALLOWLIST).write_text(allow)
    diff = tmp_path / "pr.diff"
    diff.write_text(diff_text)
    return subprocess.run([sys.executable, str(_SCRIPT), "--diff", str(diff), "--root", str(tmp_path)],
                          capture_output=True, text=True)


@pytest.mark.parametrize("rule,line", [
    ("google-api-key", f'let maps = "{GOOGLE}"'),
    ("aws-access-key", f"aws_access_key_id = {AWS}"),
    ("stripe-live-key", f'"{STRIPE}"'),
    ("private-key", PEM),
])
def test_token_rules_fail_in_any_file(tmp_path, rule, line):
    result = _run(tmp_path, _diff("Palace/Services/ServiceKeys.swift", line))
    assert result.returncode == 1, result.stdout
    assert f"Palace/Services/ServiceKeys.swift:1: {rule} " in result.stdout
    assert line not in result.stdout


def test_a_random_value_assigned_to_a_key_name_in_swift_fails(tmp_path):
    result = _run(tmp_path, _diff("Palace/A.swift", f'static let clientSecret = "{RANDOM}"'))
    assert result.returncode == 1, result.stdout
    assert "Palace/A.swift:1: assigned-secret" in result.stdout


def test_a_random_value_under_a_key_name_in_a_plist_fails(tmp_path):
    result = _run(tmp_path, _diff("PalaceConfig/Info.plist", f"\t<string>{RANDOM}</string>",
                                  context="\t<key>ServiceAPIKey</key>"))
    assert result.returncode == 1, result.stdout
    assert "PalaceConfig/Info.plist:2: assigned-secret" in result.stdout


@pytest.mark.parametrize("line", [
    'static let clientSecret = "test-secret-value-abc"',        # readable placeholder
    f'static let welcomeTitle = "{RANDOM}"',                   # not a key name
    'let tokenURL = "https://example.org/oauth/token/refresh"',  # a URL
    'let apiKey = "short1"',                                    # too short
    'let accessToken = ""',
])
def test_near_misses_pass(tmp_path, line):
    result = _run(tmp_path, _diff("Palace/A.swift", line))
    assert result.returncode == 0, result.stdout


def test_a_random_plist_string_under_an_ordinary_key_passes(tmp_path):
    result = _run(tmp_path, _diff("PalaceConfig/Info.plist", f"\t<string>{RANDOM}</string>",
                                  context="\t<key>CFBundleIdentifier</key>"))
    assert result.returncode == 0, result.stdout


def test_removed_lines_are_not_checked(tmp_path):
    diff = (f"--- a/Palace/A.swift\n+++ b/Palace/A.swift\n@@ -1,1 +1,0 @@\n"
            f'-let maps = "{GOOGLE}"\n')
    assert _run(tmp_path, diff).returncode == 0


def test_an_allowlisted_fingerprint_passes_only_for_its_path_and_rule(tmp_path):
    line = f'static let clientSecret = "{RANDOM}"'
    fp = sc.fingerprint(RANDOM)
    allow = f"Palace/A.swift assigned-secret {fp}  # fake value for a test\n"
    assert _run(tmp_path, _diff("Palace/A.swift", line), allow).returncode == 0
    other = _run(tmp_path, _diff("Palace/B.swift", line), allow)
    assert other.returncode == 1, other.stdout
    assert fp in other.stdout


def _git(cwd: Path, *args: str) -> str:
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
           "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com"}
    return subprocess.run(["git", *args], cwd=cwd, env=env, check=True,
                          capture_output=True, text=True).stdout


def test_tree_mode_reports_a_tracked_file_and_honours_the_allowlist(tmp_path):
    (tmp_path / "Palace").mkdir()
    (tmp_path / "Palace/Keys.swift").write_text(f'let k = "{GOOGLE}"\n')
    _git(tmp_path, "init", "-q")
    _git(tmp_path, "add", "-A")
    cmd = [sys.executable, str(_SCRIPT), "--tree", "--root", str(tmp_path)]
    first = subprocess.run(cmd, capture_output=True, text=True)
    assert first.returncode == 1 and "Palace/Keys.swift:1: google-api-key" in first.stdout
    (tmp_path / "config/ci").mkdir(parents=True)
    (tmp_path / sc.ALLOWLIST).write_text(f"Palace/Keys.swift google-api-key {sc.fingerprint(GOOGLE)}\n")
    assert subprocess.run(cmd, capture_output=True, text=True).returncode == 0


def test_the_current_tree_is_clean():
    result = subprocess.run([sys.executable, str(_SCRIPT), "--tree", "--root", str(_REPO)],
                            capture_output=True, text=True)
    assert result.returncode == 0, result.stdout


# --- flake-lint wiring: run the step's own body in a pull_request-shaped clone ---

yaml = pytest.importorskip("yaml")


def _step() -> tuple[dict, dict]:
    jobs = yaml.safe_load(_WORKFLOW.read_text())["jobs"]
    hits = [(job, step) for job in jobs.values() for step in job.get("steps") or []
            if _INVOCATION in str(step.get("run", ""))]
    assert len(hits) == 1, f"expected one step running `{_INVOCATION}`, found {len(hits)}"
    return hits[0]


def test_the_step_is_in_flake_lint_after_a_full_base_fetch():
    jobs = yaml.safe_load(_WORKFLOW.read_text())["jobs"]
    job, step = _step()
    assert job == jobs["flake-lint"]
    steps = job["steps"]
    earlier = steps[: steps.index(step)]
    assert any("refs/heads/${BASE}" in str(s.get("run", "")) for s in earlier)
    assert not [s for s in earlier if "--depth" in str(s.get("run", ""))]
    assert not step.get("continue-on-error")


def _pr_checkout(tmp_path: Path, rel: str, text: str) -> Path:
    seed = tmp_path / "seed"
    (seed / "scripts").mkdir(parents=True)
    shutil.copy(_SCRIPT, seed / "scripts/check-secret-content.py")
    (seed / "README.md").write_text("base\n")
    _git(seed, "init", "-q", "-b", "develop")
    _git(seed, "add", "-A")
    _git(seed, "commit", "-q", "-m", "base")
    _git(seed, "checkout", "-q", "-b", "feature")
    (seed / rel).parent.mkdir(parents=True, exist_ok=True)
    (seed / rel).write_text(text)
    _git(seed, "add", "-A")
    _git(seed, "commit", "-q", "-m", "pr")
    _git(seed, "checkout", "-q", "develop")
    (seed / "later.md").write_text("base moved\n")
    _git(seed, "add", "later.md")
    _git(seed, "commit", "-q", "-m", "base moves on")
    clone = tmp_path / "clone"
    _git(tmp_path, "clone", "-q", f"file://{seed}", str(clone))
    _git(clone, "fetch", "-q", "origin", "+refs/heads/feature:refs/remotes/origin/feature")
    _git(clone, "checkout", "-q", "--detach", "origin/develop")
    _git(clone, "merge", "-q", "--no-ff", "-m", "merge pr", "origin/feature")
    return clone


def _run_step(cwd: Path, base: str = "develop") -> subprocess.CompletedProcess:
    _, step = _step()
    return subprocess.run(["bash", "-c", step["run"]], cwd=cwd,
                          env={**os.environ, "BASE": base}, capture_output=True, text=True)


def test_step_fails_when_the_pr_adds_a_key(tmp_path):
    result = _run_step(_pr_checkout(tmp_path, "Palace/ServiceKeys.swift", f'let k = "{GOOGLE}"\n'))
    assert result.returncode == 1, result.stdout + result.stderr
    assert "Palace/ServiceKeys.swift:1: google-api-key" in result.stdout


def test_step_passes_a_pr_without_secrets(tmp_path):
    result = _run_step(_pr_checkout(tmp_path, "Palace/ServiceKeys.swift", "let k = Keys.load()\n"))
    assert result.returncode == 0, result.stdout + result.stderr


def test_step_fails_when_the_base_ref_is_absent(tmp_path):
    result = _run_step(_pr_checkout(tmp_path, "Palace/A.swift", "let a = 1\n"), "no-such-branch")
    assert result.returncode != 0
    assert "not fetched" in result.stdout
