"""Tests for check-workflow-labels.py and its scheduled wiring."""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent.parent
CHECK = REPO_ROOT / "scripts" / "check-workflow-labels.py"


def run_check(workflows: Path, labels: list[str], tmp_path: Path) -> subprocess.CompletedProcess:
    existing = tmp_path / "labels.txt"
    existing.write_text("\n".join(labels) + "\n")
    return subprocess.run(
        [sys.executable, str(CHECK), "--workflows", str(workflows), "--existing", str(existing)],
        capture_output=True, text=True,
    )


def write_workflow(tmp_path: Path, condition: str) -> Path:
    wf = tmp_path / "wf"
    wf.mkdir()
    (wf / "lane.yml").write_text(
        "name: lane\non: pull_request\njobs:\n  j:\n"
        f"    if: {condition}\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo hi\n"
    )
    return wf


COND = "contains(github.event.pull_request.labels.*.name, 'full-ci')"


def test_a_label_the_repository_lacks_fails_and_is_named(tmp_path):
    result = run_check(write_workflow(tmp_path, COND), ["bug"], tmp_path)
    assert result.returncode == 1
    assert "'full-ci' read by lane.yml" in result.stderr


def test_the_same_workflow_passes_once_the_label_exists(tmp_path):
    assert run_check(write_workflow(tmp_path, COND), ["bug", "full-ci"], tmp_path).returncode == 0


def test_a_label_named_only_in_a_comment_is_not_a_read(tmp_path):
    wf = tmp_path / "wf"
    wf.mkdir()
    (wf / "c.yml").write_text(
        "# contains(github.event.pull_request.labels.*.name, 'ghost')\nname: c\non: push\n")
    assert run_check(wf, ["bug"], tmp_path).returncode == 0


def test_the_repository_workflows_name_full_ci():
    """The condition this check was written for is still read, so the check has
    something to find: the opt-in lanes read `full-ci`."""
    sys.path.insert(0, str(REPO_ROOT / "scripts"))
    import importlib.util
    spec = importlib.util.spec_from_file_location("check_workflow_labels", CHECK)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    found = module.referenced_labels(REPO_ROOT / ".github" / "workflows")
    assert {"ui-journeys.yml", "tsan.yml"} <= set(found["full-ci"])


def test_the_scheduled_workflow_runs_the_check():
    yaml = pytest.importorskip("yaml")
    doc = yaml.safe_load((REPO_ROOT / ".github/workflows/toolchain-availability.yml").read_text())
    steps = doc["jobs"]["labels"]["steps"]
    assert any("scripts/check-workflow-labels.py" in s.get("run", "") for s in steps)
    assert any("GH_TOKEN" in s.get("env", {}) for s in steps)
