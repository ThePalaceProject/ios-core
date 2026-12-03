"""tooling-checks.yml must run check-fixed-font-size.py against each PR's base.

Run with no flags the checker lists the tree and exits 0, so a step that drops
`--base` passes every PR. These tests pin the step and the history it needs, then
run the step's own `run:` body in a scratch repository shaped like a GitHub
pull_request checkout (HEAD merges the PR into its base): red on an added fixed
font size, unguarded animation or untitled view controller, green on a text style. Follows test_doc_hygiene_pr_diff_wiring.py.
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
_CHECKER = _REPO / "scripts/check-fixed-font-size.py"
_INVOCATION = 'python3 scripts/check-fixed-font-size.py --base "origin/${BASE}"'

sys.path.insert(0, str(_REPO / "scripts"))
from workflow_effective_runs import effective_runs  # noqa: E402


def _job_and_step() -> tuple[dict, dict]:
    jobs = yaml.safe_load(_WORKFLOW.read_text())["jobs"]
    hits = [(job, step) for job in jobs.values() for step in job.get("steps") or []
            if _INVOCATION in str(step.get("run", ""))]
    assert len(hits) == 1, f"expected one step running `{_INVOCATION}`, found {len(hits)}"
    return hits[0]


def test_an_effective_step_runs_the_checker_against_the_pr_base():
    assert any(_INVOCATION in line for line in effective_runs(_WORKFLOW.read_text()))


def test_the_job_fetches_history_and_the_base_before_the_step_with_no_shallow_fetch():
    job, step = _job_and_step()
    assert "BASE" in (job.get("env") or {})
    steps = job["steps"]
    checkout = next(s for s in steps if str(s.get("uses", "")).startswith("actions/checkout"))
    assert (checkout.get("with") or {}).get("fetch-depth") == 0
    earlier = steps[: steps.index(step)]
    assert any("refs/heads/${BASE}" in str(s.get("run", "")) for s in earlier)
    shallow = [s.get("name") for s in earlier if "--depth" in str(s.get("run", ""))]
    assert not shallow, f"a --depth fetch runs before the step: {shallow}"


def _git(cwd: Path, *args: str) -> str:
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
           "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com"}
    return subprocess.run(["git", *args], cwd=cwd, env=env, check=True,
                          capture_output=True, text=True).stdout


def _pr_checkout(tmp_path: Path, line: str) -> Path:
    seed = tmp_path / "seed"
    (seed / "scripts").mkdir(parents=True)
    (seed / "Palace").mkdir()
    shutil.copy(_CHECKER, seed / "scripts/check-fixed-font-size.py")
    (seed / "Palace/Old.swift").write_text("import SwiftUI\nlet old = Font.system(size: 16)\n")
    _git(seed, "init", "-q", "-b", "develop")
    _git(seed, "add", "-A")
    _git(seed, "commit", "-q", "-m", "base")
    _git(seed, "checkout", "-q", "-b", "feature")
    (seed / "Palace/Title.swift").write_text(f"import SwiftUI\n{line}\n")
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


def _run_step(cwd: Path, base: str) -> subprocess.CompletedProcess:
    _, step = _job_and_step()
    return subprocess.run(["bash", "-c", step["run"]], cwd=cwd, env={**os.environ, "BASE": base},
                          capture_output=True, text=True)


def test_step_fails_when_the_pr_adds_a_fixed_font_size(tmp_path):
    result = _run_step(_pr_checkout(tmp_path, "let t = Font.system(size: 22)"), "develop")
    assert result.returncode == 1, result.stdout + result.stderr
    assert "Palace/Title.swift:2: fixed font size" in result.stdout
    assert "Old.swift" not in result.stdout


def test_step_fails_when_the_pr_adds_an_unguarded_animation(tmp_path):
    line = ("struct Spin: View {\n    @State var on = false\n"
            "    var body: some View { Text(\"x\").animation(.easeIn, value: on) }\n}")
    result = _run_step(_pr_checkout(tmp_path, line), "develop")
    assert result.returncode == 1, result.stdout + result.stderr
    assert "Palace/Title.swift:4: reduce motion: .animation(_:)" in result.stdout


def test_step_fails_when_the_pr_adds_an_untitled_view_controller(tmp_path):
    line = "final class NewScreen: UIViewController {}"
    result = _run_step(_pr_checkout(tmp_path, line), "develop")
    assert result.returncode == 1, result.stdout + result.stderr
    assert "Palace/Title.swift:2: screen title: view controller NewScreen" in result.stdout


def test_step_passes_when_the_pr_uses_a_text_style(tmp_path):
    result = _run_step(_pr_checkout(tmp_path, "let t = Font.title2"), "develop")
    assert result.returncode == 0, result.stdout + result.stderr


def test_step_fails_when_the_base_ref_is_absent(tmp_path):
    result = _run_step(_pr_checkout(tmp_path, "let t = Font.title2"), "no-such-branch")
    assert result.returncode != 0
    assert "not fetched" in result.stdout


def test_step_fails_when_the_pr_deletes_an_accessibility_label(tmp_path):
    clone = _pr_checkout(tmp_path, "let t = Font.title2")
    (clone / "Palace/Cover.swift").write_text(
        'import SwiftUI\nlet c = Image("c")\n    .accessibilityLabel(Text("Cover"))\n')
    _git(clone, "add", "-A")
    _git(clone, "commit", "-q", "-m", "base has a labeled cover")
    _git(clone, "update-ref", "refs/remotes/origin/labeled", "HEAD")
    (clone / "Palace/Cover.swift").write_text('import SwiftUI\nlet c = Image("c")\n')
    _git(clone, "commit", "-q", "-am", "pr drops the label")
    result = _run_step(clone, "labeled")
    assert result.returncode == 1, result.stdout + result.stderr
    assert "Palace/Cover.swift:3: removed accessibility label" in result.stdout
