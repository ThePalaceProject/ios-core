"""The NonDRM Build workflow must run on pull requests and be able to build.

Palace-noDRM is how someone runs the app without Adobe DRM, on a simulator
included. It went unbuildable for months because the only workflow that builds
it was `workflow_dispatch`-only, and when dispatched it could not have built:
its checkout step fetched no submodules (PalaceAudiobookToolkit is one) and
passed no token. Each of those is a one-line edit that reads as harmless in a
diff, and the trigger has already been turned off once — so the wiring is
pinned here, parsed as YAML rather than grepped, step by step.

Three properties:

  1. the workflow triggers on pull_request (and stays dispatchable);
  2. it reads no repository secret, so a fork pull request builds: the
     checkout takes no submodules and persists no credentials, and
     scripts/fetch-nodrm-submodules.sh fetches the public submodules anonymously;
  3. after the build, the product is checked by
     scripts/check-nodrm-app-excludes-audioengine.sh, and the build was told
     where to put that product (NODRM_DERIVED_DATA_PATH) so the check can find
     it. A check pointed at a path the build never wrote exits 2 every time and
     would look like a failing build — which is at least not a false pass, but
     is a gate nobody would keep.

tooling-checks runs this on a clean ubuntu runner, so it depends only on the
repository.
"""

from __future__ import annotations

import os
import subprocess
from pathlib import Path

import pytest

yaml = pytest.importorskip("yaml")

_REPO = Path(__file__).resolve().parents[2]
_WORKFLOW = _REPO / ".github/workflows/non-drm-build.yml"
_CHECK = "scripts/check-nodrm-app-excludes-audioengine.sh"
_BUILD = "scripts/xcode-build-nodrm.sh"
_DEPS = "scripts/build-3rd-party-dependencies.sh"


def _doc() -> dict:
    return yaml.safe_load(_WORKFLOW.read_text())


def _triggers() -> dict:
    doc = _doc()
    # PyYAML reads a bare `on:` key as the boolean True.
    on = doc.get("on", doc.get(True))
    assert on is not None, "workflow has no `on:` block"
    if isinstance(on, str):
        return {on: None}
    if isinstance(on, list):
        return {k: None for k in on}
    return on


def _steps() -> list[dict]:
    jobs = _doc()["jobs"]
    assert set(jobs) == {"changes", "preflight", "build"}, f"expected changes, preflight and build, found {list(jobs)}"
    return jobs["build"]["steps"]


def _decide_step() -> dict:
    return next(s for s in _doc()["jobs"]["changes"]["steps"] if s.get("id") == "decide")


def _step_running(fragment: str) -> dict:
    hits = [s for s in _steps() if fragment in str(s.get("run", ""))]
    assert hits, f"no step runs `{fragment}`"
    assert len(hits) == 1, f"`{fragment}` is run by {len(hits)} steps; expected one"
    return hits[0]


# --- 1. trigger -------------------------------------------------------------

def test_workflow_runs_on_pull_request():
    triggers = _triggers()
    assert "pull_request" in triggers, (
        f"NonDRM Build triggers are {sorted(triggers)}; without `pull_request` the "
        "noDRM target is built by nobody until someone remembers to dispatch it."
    )


def test_pull_request_trigger_has_no_path_filter():
    """`build-nodrm` is a required check; a filtered-out workflow reports none."""
    pr = _triggers()["pull_request"] or {}
    assert "paths" not in pr and "paths-ignore" not in pr, pr


def test_build_runs_unless_the_changes_job_found_no_input():
    build = _doc()["jobs"]["build"]
    assert build["needs"] == ["changes", "preflight"]
    cond = " ".join(build["if"].split())
    assert cond == ("needs.preflight.result == 'success' && github.event_name != 'merge_group' "
                    "&& !cancelled() && (needs.changes.result != 'success' "
                    "|| needs.changes.outputs.run == 'true' || github.event_name != 'pull_request')")


def test_the_changes_job_matches_the_build_inputs():
    paths = _decide_step()["env"]["NODRM_PATHS"].split()
    for required in ("Palace/**", "Palace.xcodeproj/**", "ios-audiobooktoolkit"):
        assert required in paths, f"pull_request.paths lacks {required!r}: {paths}"
    # The scripts the job runs are inputs too: a change that breaks them must
    # run the job that would show it.
    for script in (_BUILD, _DEPS, _CHECK, "scripts/build-carthage.sh",
                   "scripts/fetch-audioengine.sh", "scripts/setup-repo-nodrm.sh",
                   "scripts/fetch-nodrm-submodules.sh"):
        assert script in paths, f"NODRM_PATHS lacks {script!r}"
    assert ".github/workflows/non-drm-build.yml" in paths


def _decide(tmp_path, changed: list[str], event: str = "pull_request") -> str:
    """Runs the decide step in a repo whose HEAD changes `changed` over HEAD^1."""
    def git(*a):
        subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *a],
                       cwd=tmp_path, check=True, capture_output=True)
    git("init", "-q")
    (tmp_path / "base.txt").write_text("base")
    git("add", "-A")
    git("commit", "-qm", "base")
    for f in changed:
        (tmp_path / f).parent.mkdir(parents=True, exist_ok=True)
        (tmp_path / f).write_text("x")
    git("add", "-A")
    git("commit", "-qm", "change")
    out = tmp_path / "out"
    out.write_text("")
    step = _decide_step()
    env = {"PATH": os.environ["PATH"], "GITHUB_OUTPUT": str(out), "EVENT": event,
           "NODRM_PATHS": step["env"]["NODRM_PATHS"]}
    subprocess.run(["bash", "-c", step["run"]], cwd=tmp_path, env=env, check=True,
                   capture_output=True)
    return out.read_text().strip()


@pytest.mark.parametrize("changed,expected", [
    (["docs/README.md", "scripts/tests/test_x.py"], "run=false"),
    (["docs/a.md", "Palace/Book/Book.swift"], "run=true"),
    (["Palace.xcodeproj/project.pbxproj"], "run=true"),
    ([".github/workflows/non-drm-build.yml"], "run=true"),
    ([".github/workflows/unit-testing.yml"], "run=false"),
])
def test_decide_builds_only_for_a_changed_input(tmp_path, changed, expected):
    assert _decide(tmp_path, changed) == expected


@pytest.mark.parametrize("event", ["merge_group", "workflow_dispatch"])
def test_decide_always_builds_outside_a_pull_request(tmp_path, event):
    assert _decide(tmp_path, ["docs/README.md"], event) == "run=true"


def test_workflow_stays_manually_dispatchable():
    assert "workflow_dispatch" in _triggers()


def test_superseded_runs_are_cancelled():
    """A re-push must not leave the previous macos-26 build running.

    This job averaged ~19 minutes and was the only macOS workflow in the repo
    without a `concurrency` block, so every push to an open PR started a fresh
    build while the old one ran to completion against a commit nobody would
    merge. macOS minutes bill at 10x, so the waste is the expensive kind and
    it is invisible: both runs go green and the board looks healthy.

    The group must key on the PR (or ref) rather than being a constant, or one
    PR's push would cancel another PR's build.
    """
    concurrency = _doc().get("concurrency")
    assert concurrency, "workflow has no `concurrency:` block; a re-push would run two builds"
    assert concurrency.get("cancel-in-progress") is True, (
        f"cancel-in-progress must be true, got {concurrency.get('cancel-in-progress')!r}"
    )
    group = concurrency.get("group", "")
    assert "github.event.pull_request.number" in group or "github.ref" in group, (
        f"the group must be per-PR or per-ref, else PRs cancel each other: {group!r}"
    )


# --- 2. checkout ------------------------------------------------------------

def _checkout_steps() -> list[dict]:
    return [s for s in _steps() if str(s.get("uses", "")).startswith("actions/checkout@")]


def test_workflow_reads_no_secrets():
    """Fork pull requests get no repository secrets. A secret read anywhere in
    this workflow is empty on a fork, so the job would fail or skip for a
    reason unrelated to the contributor's change."""
    text = _WORKFLOW.read_text()
    assert "secrets." not in text, "the noDRM build must run without repository secrets"


def test_workflow_token_is_read_only():
    """A fork pull request runs code the maintainers have not reviewed; its
    GITHUB_TOKEN should be able to read the repository and nothing more."""
    assert _doc().get("permissions") == {"contents": "read"}, (
        "non-drm-build.yml must set top-level `permissions: contents: read`"
    )


def test_checkout_fetches_no_submodules_and_keeps_no_credentials():
    checkouts = _checkout_steps()
    assert len(checkouts) == 1, f"expected one checkout step, found {len(checkouts)}"
    with_ = checkouts[0].get("with") or {}
    # The private DRM submodules are registered in .gitmodules; checkout would
    # try them and fail without a token. fetch-nodrm-submodules.sh fetches the
    # public ones instead.
    assert not with_.get("submodules"), "checkout must not fetch submodules"
    assert "token" not in with_, "checkout must use the default read-only token"
    # A persisted token would also authenticate later git fetches, so a
    # private input could pass here and fail on a fork.
    assert with_.get("persist-credentials") is False


def test_public_submodules_are_fetched_before_dependencies_and_build():
    steps = _steps()
    order = [next(i for i, s in enumerate(steps) if frag in str(s.get("run", "")))
             for frag in ("scripts/setup-repo-nodrm.sh", _DEPS, _BUILD)]
    assert order == sorted(order), "setup must run before the dependency and app builds"
    setup = (_REPO / "scripts/setup-repo-nodrm.sh").read_text()
    assert "./scripts/fetch-nodrm-submodules.sh" in setup, (
        "setup-repo-nodrm.sh must fetch submodules through fetch-nodrm-submodules.sh"
    )
    assert "git submodule update" not in setup, (
        "a direct submodule update in setup would bypass the anonymous fetch"
    )


# --- 3. build → check -------------------------------------------------------

def test_dependencies_are_built_on_the_no_private_path():
    step = _step_running(_DEPS)
    assert "--no-private" in step["run"]


def test_build_and_check_share_the_derived_data_path():
    build = _step_running(_BUILD)
    check = _step_running(_CHECK)
    build_env = build.get("env") or {}
    assert "NODRM_DERIVED_DATA_PATH" in build_env, (
        "the build step must set NODRM_DERIVED_DATA_PATH so the product lands "
        "somewhere the check step can name"
    )
    dd = build_env["NODRM_DERIVED_DATA_PATH"]
    check_env = check.get("env") or {}
    assert check_env.get("NODRM_DERIVED_DATA_PATH") == dd, (
        "the check step must read the SAME NODRM_DERIVED_DATA_PATH the build wrote to"
    )
    assert "Palace-noDRM.app" in check["run"], "the check must be pointed at Palace-noDRM.app"


def test_check_runs_after_the_build_and_only_when_it_succeeded():
    steps = _steps()
    build_idx = next(i for i, s in enumerate(steps) if _BUILD in str(s.get("run", "")))
    check_idx = next(i for i, s in enumerate(steps) if _CHECK in str(s.get("run", "")))
    assert check_idx > build_idx, "the product check must follow the build"
    check = steps[check_idx]
    # `if: always()` would run the check against a product a failed build never
    # wrote, reporting exit 2 on top of the real failure.
    assert "always()" not in str(check.get("if", "")), (
        "the product check must not run with `if: always()` — a failed build has no product"
    )


def test_check_script_is_tracked_and_executable():
    path = _REPO / _CHECK
    assert path.is_file(), f"{_CHECK} is missing; the workflow step would exit 127"
    assert os.access(path, os.X_OK), f"{_CHECK} is not executable; the step would exit 126"
