"""tooling-checks.yml re-checks, on the PR's diff, what the commit hook only warns about.

The commit hook's floor is warn-only for most diffs, so comment hygiene (Jira keys
included), committed signing info and the `.shared` read ratchet need a CI step.
These tests pin each step and run its own `run:` body: in a scratch repository
shaped like a GitHub pull_request checkout (HEAD merges the PR into its base) for
the two diff steps, and in a scratch tree for the whole-tree ratchet. Each step is
red on a violation and green on the clean version. Follows
test_fixed_font_size_ci_wiring.py.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

yaml = pytest.importorskip("yaml")

_REPO = Path(__file__).resolve().parents[2]
_WORKFLOW = _REPO / ".github/workflows/tooling-checks.yml"

sys.path.insert(0, str(_REPO / "scripts"))
from workflow_effective_runs import effective_runs  # noqa: E402

_COMMENT = 'python3 scripts/check-comment-hygiene.py --base "origin/${BASE}"'
_SIGNING = 'bash scripts/check-no-committed-signing.sh "$pr_diff"'
_SHARED = "bash scripts/check-shared-read-count.sh"


def _job_and_step(invocation: str) -> tuple[str, dict, dict]:
    jobs = yaml.safe_load(_WORKFLOW.read_text())["jobs"]
    hits = [(name, job, step) for name, job in jobs.items() for step in job.get("steps") or []
            if invocation in str(step.get("run", ""))]
    assert len(hits) == 1, f"expected one step running `{invocation}`, found {len(hits)}"
    return hits[0]


@pytest.mark.parametrize("invocation", [_COMMENT, _SIGNING, _SHARED])
def test_an_effective_step_runs_the_check(invocation):
    assert any(invocation in run for run in effective_runs(_WORKFLOW.read_text()))


@pytest.mark.parametrize("invocation", [_COMMENT, _SIGNING])
def test_diff_steps_run_in_flake_lint_after_a_full_base_fetch(invocation):
    name, job, step = _job_and_step(invocation)
    assert name == "flake-lint"
    assert "BASE" in (job.get("env") or {})
    steps = job["steps"]
    checkout = next(s for s in steps if str(s.get("uses", "")).startswith("actions/checkout"))
    assert (checkout.get("with") or {}).get("fetch-depth") == 0
    earlier = steps[: steps.index(step)]
    assert any("refs/heads/${BASE}" in str(s.get("run", "")) for s in earlier)
    shallow = [s.get("name") for s in earlier if "--depth" in str(s.get("run", ""))]
    assert not shallow, f"a --depth fetch runs before the step: {shallow}"
    assert not step.get("continue-on-error")


def test_the_shared_read_step_is_in_a_required_job():
    """tooling-quick is not required by name; tooling-integrity needs it and fails with it."""
    name, _, step = _job_and_step(_SHARED)
    assert name == "tooling-quick"
    assert "tooling-quick" in yaml.safe_load(_WORKFLOW.read_text())["jobs"]["tooling-integrity"]["needs"]
    assert not step.get("continue-on-error")


def _git(cwd: Path, *args: str) -> str:
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
           "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com"}
    return subprocess.run(["git", *args], cwd=cwd, env=env, check=True,
                          capture_output=True, text=True).stdout


def _pr_checkout(tmp_path: Path, rel: str, text: str) -> Path:
    """A clone whose HEAD merges a PR (adding `rel`) into a base that moved on."""
    seed = tmp_path / "seed"
    (seed / "scripts").mkdir(parents=True)
    (seed / "Palace").mkdir()
    for script in ("check-comment-hygiene.py", "check-no-committed-signing.sh"):
        shutil.copy(_REPO / "scripts" / script, seed / "scripts" / script)
    (seed / "Palace/Old.swift").write_text("// Old comment that names PP-1.\nlet old = 1\n")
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


def _run_step(invocation: str, cwd: Path, base: str = "develop") -> subprocess.CompletedProcess:
    _, _, step = _job_and_step(invocation)
    return subprocess.run(["bash", "-c", step["run"]], cwd=cwd,
                          env={**os.environ, "BASE": base}, capture_output=True, text=True)


def test_comment_step_fails_on_a_jira_key_the_pr_adds_to_a_comment(tmp_path):
    clone = _pr_checkout(tmp_path, "Palace/New.swift",
                         "// Retries once on a cold start (PP-1234).\nlet x = 1\n")
    result = _run_step(_COMMENT, clone)
    assert result.returncode == 1, result.stdout + result.stderr
    assert "Palace/New.swift:1: Jira key in a comment" in result.stdout
    assert "Old.swift" not in result.stdout


def test_comment_step_passes_when_the_comment_states_the_reason(tmp_path):
    clone = _pr_checkout(tmp_path, "Palace/New.swift",
                         "// Retries once because the server returns 503 on a cold start.\nlet x = 1\n")
    result = _run_step(_COMMENT, clone)
    assert result.returncode == 0, result.stdout + result.stderr


def test_comment_step_fails_when_the_base_ref_is_absent(tmp_path):
    clone = _pr_checkout(tmp_path, "Palace/New.swift", "let x = 1\n")
    result = _run_step(_COMMENT, clone, base="no-such-branch")
    assert result.returncode != 0
    assert "not fetched" in result.stdout


@pytest.mark.parametrize("line", [
    "DEVELOPMENT_TEAM = 88CBA74T8K;",
    'PROVISIONING_PROFILE_SPECIFIER = "Palace Development";',
    '"DEVELOPMENT_TEAM[sdk=iphoneos*]" = 88CBA74T8K;',
])
def test_signing_step_fails_on_signing_info_the_pr_adds(tmp_path, line):
    clone = _pr_checkout(tmp_path, "Palace.xcodeproj/project.pbxproj", f"\t\t\t\t{line}\n")
    result = _run_step(_SIGNING, clone)
    assert result.returncode == 1, result.stdout + result.stderr
    assert "[no-signing] BLOCK" in result.stdout


def test_signing_step_passes_a_blank_team_and_specifier(tmp_path):
    clone = _pr_checkout(tmp_path, "Palace.xcodeproj/project.pbxproj",
                         '\t\t\t\tDEVELOPMENT_TEAM = "";\n'
                         '\t\t\t\tPROVISIONING_PROFILE_SPECIFIER = "";\n')
    result = _run_step(_SIGNING, clone)
    assert result.returncode == 0, result.stdout + result.stderr


def test_signing_step_fails_when_the_base_ref_is_absent(tmp_path):
    clone = _pr_checkout(tmp_path, "Palace/New.swift", "let x = 1\n")
    result = _run_step(_SIGNING, clone, base="no-such-branch")
    assert result.returncode != 0
    assert "not fetched" in result.stdout


def _shared_tree(tmp_path: Path, reads: int) -> Path:
    root = tmp_path / "tree"
    (root / "scripts").mkdir(parents=True)
    (root / "Palace").mkdir()
    shutil.copy(_REPO / "scripts/check-shared-read-count.sh", root / "scripts")
    (root / "scripts/godclass-shared-read-baseline.txt").write_text("# baseline\n1\n")
    body = "\n".join(f"let r{i} = AccountsManager.shared" for i in range(reads))
    (root / "Palace/Reads.swift").write_text(body + "\n")
    return root


def test_shared_step_fails_when_a_read_is_added_over_the_baseline(tmp_path):
    result = _run_step(_SHARED, _shared_tree(tmp_path, 2))
    assert result.returncode == 1, result.stdout + result.stderr
    assert "went UP: 1 -> 2" in result.stdout


def test_shared_step_passes_at_the_baseline(tmp_path):
    result = _run_step(_SHARED, _shared_tree(tmp_path, 1))
    assert result.returncode == 0, result.stdout + result.stderr
