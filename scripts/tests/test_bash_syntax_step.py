"""The tooling-quick `bash -n` step checks every committed shell script.

The git hooks in scripts/git-hooks/ have no `.sh` suffix, so a step that lists
`*.sh` files left them out. These tests run the step's own `run:` body in a
scratch repository: a syntax error in an extensionless hook with a bash or sh shebang
fails it, an extensionless Python script is not handed to bash, and a clean
tree passes.
"""

from __future__ import annotations

import os
import subprocess
from pathlib import Path

import pytest

yaml = pytest.importorskip("yaml")

_REPO = Path(__file__).resolve().parents[2]
_WORKFLOW = _REPO / ".github/workflows/tooling-checks.yml"
_STEP = "bash -n all shell scripts"


def _step() -> dict:
    jobs = yaml.safe_load(_WORKFLOW.read_text())["jobs"]
    # tooling-quick is not required by name; the required tooling-integrity needs it.
    assert "tooling-quick" in jobs["tooling-integrity"]["needs"]
    steps = [s for s in jobs["tooling-quick"]["steps"] if s.get("name") == _STEP]
    assert len(steps) == 1, f"expected one step named {_STEP!r}"
    assert not steps[0].get("continue-on-error")
    return steps[0]


def _tree(tmp_path: Path, files: dict[str, str]) -> Path:
    root = tmp_path / "tree"
    for rel, text in files.items():
        p = root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)
    subprocess.run(["git", "init", "-q"], cwd=root, check=True)
    subprocess.run(["git", "add", "-A"], cwd=root, check=True)
    return root


def _run(root: Path) -> subprocess.CompletedProcess:
    return subprocess.run(["bash", "-c", _step()["run"]], cwd=root, env=os.environ,
                          capture_output=True, text=True)


BROKEN = "if true; then\n  echo hi\n"
CLEAN_SH = "#!/bin/bash\necho ok\n"


@pytest.mark.parametrize("shebang", ["#!/usr/bin/env bash", "#!/bin/bash", "#!/bin/sh",
                                     "#! /usr/bin/env sh"])
def test_an_extensionless_hook_with_a_shell_shebang_is_checked(tmp_path, shebang):
    root = _tree(tmp_path, {"scripts/ok.sh": CLEAN_SH,
                            "scripts/git-hooks/pre-commit": f"{shebang}\n{BROKEN}"})
    result = _run(root)
    assert result.returncode == 1, result.stdout + result.stderr
    assert "::error file=scripts/git-hooks/pre-commit::bash syntax error" in result.stdout


def test_a_dot_sh_script_is_still_checked(tmp_path):
    root = _tree(tmp_path, {"scripts/broken.sh": BROKEN})
    result = _run(root)
    assert result.returncode == 1
    assert "::error file=scripts/broken.sh::" in result.stdout


def test_an_untracked_script_is_not_checked(tmp_path):
    root = _tree(tmp_path, {"scripts/ok.sh": CLEAN_SH})
    (root / "scripts/scratch.sh").write_text(BROKEN)
    result = _run(root)
    assert result.returncode == 0, result.stdout + result.stderr


def test_a_tree_with_no_shell_scripts_fails_rather_than_passing_empty(tmp_path):
    root = _tree(tmp_path, {"scripts/tool.py": "print('x')\n"})
    result = _run(root)
    assert result.returncode == 1
    assert "the check read nothing" in result.stdout


def test_an_extensionless_python_script_is_not_given_to_bash(tmp_path):
    root = _tree(tmp_path, {"scripts/ok.sh": CLEAN_SH,
                            "scripts/tool": "#!/usr/bin/env python3\nif True:\n    print('x')\n"})
    result = _run(root)
    assert result.returncode == 0, result.stdout + result.stderr


def test_a_clean_tree_passes_and_counts_the_hooks(tmp_path):
    root = _tree(tmp_path, {"scripts/ok.sh": CLEAN_SH,
                            "scripts/git-hooks/pre-push": "#!/usr/bin/env bash\necho ok\n"})
    result = _run(root)
    assert result.returncode == 0, result.stdout + result.stderr
    assert "2 committed shell script(s) pass bash -n" in result.stdout


def test_a_script_outside_scripts_is_checked(tmp_path):
    root = _tree(tmp_path, {"tools/run/bin/runner": f"#!/usr/bin/env bash\n{BROKEN}",
                            ".state/restore.sh": CLEAN_SH})
    result = _run(root)
    assert result.returncode == 1
    assert "::error file=tools/run/bin/runner::" in result.stdout


def test_the_real_git_hooks_are_selected():
    """The four hooks in this tree are checked (the step prints each one it picks by shebang)."""
    result = _run(_REPO)
    assert result.returncode == 0, result.stdout + result.stderr
    for hook in ("commit-msg", "post-commit", "pre-commit", "pre-push"):
        assert f"scripts/git-hooks/{hook}" in result.stdout
