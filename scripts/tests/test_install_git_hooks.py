"""scripts/install-git-hooks.sh turns on scripts/git-hooks the way CONTRIBUTING.md
says, registers the pbxproj merge driver, and does not switch off hooks a clone
already has in .git/hooks unless asked to.
"""
from __future__ import annotations

import os
import shutil
import subprocess
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "scripts" / "install-git-hooks.sh"
DRIVER = "python3 scripts/pbxproj_merge_driver.py --base %O --ours %A --theirs %B"


def _git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(repo), *args], capture_output=True,
                          text=True, check=False).stdout.strip()


@pytest.fixture
def repo(tmp_path):
    r = tmp_path / "clone"
    r.mkdir()
    subprocess.run(["git", "init", "-q", str(r)], check=True)
    (r / "scripts" / "git-hooks").mkdir(parents=True)
    shutil.copy(SCRIPT, r / "scripts" / "install-git-hooks.sh")
    (r / "scripts" / "pbxproj_merge_driver.py").write_text("")
    hooks = r / ".git" / "hooks"
    hooks.mkdir(exist_ok=True)
    for f in hooks.iterdir():
        f.unlink()
    (hooks / "pre-commit.sample").write_text("#!/bin/sh\n")
    return r


def _install(repo: Path, *flags: str, cwd: Path | None = None, env_extra: dict | None = None):
    env = {k: v for k, v in os.environ.items() if k != "GIT_CONFIG_GLOBAL"}
    env.update({"HOME": str(repo.parent), **(env_extra or {})})
    return subprocess.run(["bash", str(repo / "scripts" / "install-git-hooks.sh"), *flags],
                          cwd=cwd or repo, capture_output=True, text=True, env=env, timeout=30)


def test_a_clean_clone_gets_the_committed_hooks_and_the_merge_driver(repo):
    r = _install(repo)
    assert r.returncode == 0, r.stdout + r.stderr
    assert _git(repo, "config", "--local", "core.hooksPath") == "scripts/git-hooks"
    assert _git(repo, "config", "--local", "merge.pbxproj.driver") == DRIVER


def test_hooks_already_in_git_hooks_are_not_switched_off(repo):
    (repo / ".git" / "hooks" / "commit-msg").symlink_to("/nonexistent/commit-msg-hook")
    r = _install(repo)
    assert r.returncode == 1
    assert _git(repo, "config", "--local", "core.hooksPath") == ""
    assert "commit-msg" in r.stderr and "--force" in r.stderr
    assert _git(repo, "config", "--local", "merge.pbxproj.driver") == DRIVER


def test_force_sets_the_hooks_path_over_existing_hooks(repo):
    (repo / ".git" / "hooks" / "pre-push").write_text("#!/bin/sh\n")
    r = _install(repo, "--force")
    assert r.returncode == 0, r.stdout + r.stderr
    assert _git(repo, "config", "--local", "core.hooksPath") == "scripts/git-hooks"


def test_dry_run_changes_nothing(repo):
    r = _install(repo, "--dry-run")
    assert r.returncode == 0, r.stdout + r.stderr
    assert _git(repo, "config", "--local", "core.hooksPath") == ""
    assert _git(repo, "config", "--local", "merge.pbxproj.driver") == ""
    assert "SET" not in r.stdout


def test_another_local_hooks_path_is_not_replaced_without_force(repo):
    (repo / ".husky").mkdir()
    subprocess.run(["git", "-C", str(repo), "config", "--local", "core.hooksPath", ".husky"], check=True)
    r = _install(repo)
    assert r.returncode == 1
    assert _git(repo, "config", "--local", "core.hooksPath") == ".husky"
    assert ".husky" in r.stderr and "--force" in r.stderr
    assert _install(repo, "--force").returncode == 0
    assert _git(repo, "config", "--local", "core.hooksPath") == "scripts/git-hooks"


def test_a_global_hooks_path_is_not_overridden_without_force(tmp_path, repo):
    gconf = tmp_path / "global-gitconfig"
    gconf.write_text("[core]\n\thooksPath = /opt/team-hooks\n")
    r = _install(repo, env_extra={"GIT_CONFIG_GLOBAL": str(gconf)})
    assert r.returncode == 1
    assert _git(repo, "config", "--local", "core.hooksPath") == ""
    assert "/opt/team-hooks" in r.stderr


def test_a_failed_config_write_fails_the_run(repo):
    (repo / ".git" / "config.lock").write_text("")
    r = _install(repo)
    assert r.returncode != 0
    assert "SET" not in r.stdout


@pytest.mark.parametrize("form", ["absolute", "scripts/git-hooks/", "./scripts/git-hooks"])
def test_the_same_hooks_directory_written_another_way_is_accepted(repo, form):
    value = str(repo / "scripts" / "git-hooks") if form == "absolute" else form
    subprocess.run(["git", "-C", str(repo), "config", "--local", "core.hooksPath", value], check=True)
    r = _install(repo)
    assert r.returncode == 0, r.stdout + r.stderr
    assert "already" in r.stdout
    assert _git(repo, "config", "--local", "core.hooksPath") == value


def test_runs_from_a_subdirectory(repo):
    sub = repo / "scripts" / "git-hooks"
    r = _install(repo, cwd=sub)
    assert r.returncode == 0, r.stdout + r.stderr
    assert _git(repo, "config", "--local", "core.hooksPath") == "scripts/git-hooks"
    assert _git(repo, "config", "--local", "merge.pbxproj.driver") == DRIVER


def test_a_linked_worktree_sets_the_shared_config(tmp_path, repo):
    subprocess.run(["git", "-C", str(repo), "add", "scripts"], check=True)
    subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com",
                    "commit", "-q", "--no-verify", "-m", "init"], check=True)
    wt = tmp_path / "wt"
    subprocess.run(["git", "-C", str(repo), "worktree", "add", "-q", str(wt)], check=True)
    r = _install(repo, cwd=wt)
    assert r.returncode == 0, r.stdout + r.stderr
    assert _git(repo, "config", "--local", "core.hooksPath") == "scripts/git-hooks"


def test_a_linked_worktree_finds_hooks_in_the_main_checkout(tmp_path, repo):
    subprocess.run(["git", "-C", str(repo), "add", "scripts"], check=True)
    subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com",
                    "commit", "-q", "--no-verify", "-m", "init"], check=True)
    wt = tmp_path / "wt"
    subprocess.run(["git", "-C", str(repo), "worktree", "add", "-q", str(wt)], check=True)
    (repo / ".git" / "hooks" / "pre-push").write_text("#!/bin/sh\n")
    r = _install(repo, cwd=wt)
    assert r.returncode == 1
    assert "pre-push" in r.stderr
    assert _git(repo, "config", "--local", "core.hooksPath") == ""


def test_a_second_run_is_a_no_op_success(repo):
    assert _install(repo).returncode == 0
    (repo / ".git" / "hooks" / "commit-msg").write_text("#!/bin/sh\n")
    r = _install(repo)
    assert r.returncode == 0, r.stdout + r.stderr
    assert "already" in r.stdout


# The committed hooks run nothing outside the repository: a contributor's
# home directory never changes what a commit or push does.
def _home_with_tool_hooks(tmp_path: Path) -> Path:
    home = tmp_path / "home"
    d = home / "harness" / "core" / "hooks"
    d.mkdir(parents=True)
    for name in ("commit-msg-stanza.sh", "pre-push-check.sh"):
        (d / name).write_text(f"#!/bin/sh\ntouch '{tmp_path}/outside-hook-ran'\nexit 7\n")
        (d / name).chmod(0o755)
    return home


def test_commit_msg_hook_runs_nothing_from_the_home_directory(tmp_path, repo):
    home = _home_with_tool_hooks(tmp_path)
    r = _commit_msg_on_a_large_change(repo, tmp_path, "Add values\n\nScope: values only.\n", home)
    assert r.returncode == 0, r.stdout + r.stderr
    assert not (tmp_path / "outside-hook-ran").exists()


def test_pre_push_hook_runs_nothing_from_the_home_directory(tmp_path, repo):
    home = _home_with_tool_hooks(tmp_path)
    # Runners with Git LFS installed set filter.lfs.required, so the hook hands
    # the push to `git lfs pre-push`, which needs a real remote.
    subprocess.run(["git", "-C", str(repo), "config", "--local", "filter.lfs.required", "true"], check=True)
    remote = tmp_path / "remote.git"
    subprocess.run(["git", "init", "-q", "--bare", str(remote)], check=True)
    subprocess.run(["git", "-C", str(repo), "remote", "add", "origin", str(remote)], check=True)
    r = subprocess.run(["bash", str(REPO / "scripts/git-hooks/pre-push"), "origin", str(remote)], cwd=repo,
                       input="", capture_output=True, text=True,
                       env={**os.environ, "HOME": str(home), "SKIP_VERIFY_PR": "1"})
    assert r.returncode == 0, r.stdout + r.stderr
    assert not (tmp_path / "outside-hook-ran").exists()


def _commit_msg_on_a_large_change(repo: Path, tmp_path: Path, message: str, home: Path | None = None):
    src = repo / "Palace" / "Area" / "Big.swift"
    src.parent.mkdir(parents=True, exist_ok=True)
    src.write_text("".join(f"let v{i} = {i}\n" for i in range(60)))
    subprocess.run(["git", "-C", str(repo), "add", "Palace/Area/Big.swift"], check=True)
    msg = tmp_path / "msg"
    msg.write_text(message)
    if home is None:
        home = tmp_path / "empty-home"
        home.mkdir(exist_ok=True)
    return subprocess.run(["bash", str(REPO / "scripts/git-hooks/commit-msg"), str(msg)], cwd=repo,
                          capture_output=True, text=True, env={**os.environ, "HOME": str(home)})


@pytest.mark.parametrize("line", ["Scope: adds the values only.", "**Scope:** adds the values only.",
                                  "Not done: the reader.", "Deferred: the reader."])
def test_commit_msg_accepts_the_plain_and_bold_stanza_lines(tmp_path, repo, line):
    r = _commit_msg_on_a_large_change(repo, tmp_path, f"Add values\n\n{line}\n")
    assert r.returncode == 0, r.stderr


@pytest.mark.parametrize("line", ["Scope:", "Scope:   ", "  Scope: indented, as in a quoted block."])
def test_commit_msg_rejects_an_empty_or_indented_stanza_line(tmp_path, repo, line):
    r = _commit_msg_on_a_large_change(repo, tmp_path, f"Add values\n\n{line}\n")
    assert r.returncode == 1, r.stderr


def test_commit_msg_blocks_a_large_change_without_a_stanza_line(tmp_path, repo):
    r = _commit_msg_on_a_large_change(repo, tmp_path, "Add values\n\nThe scope is small.\n")
    assert r.returncode == 1 and "Scope:" in r.stderr
