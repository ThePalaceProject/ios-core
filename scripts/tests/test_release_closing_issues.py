"""Tests for scripts/release-closing-issues.py.

GitHub closes an issue from "Closes #N" only when the PR merges into the default
branch (main). Fixes land on develop by squash, and the squash commit drops the
PR body, so the release PR into main must carry those lines. These tests pin the
keyword parsing, the issue filter, the idempotent body edit and the CLI against
a stub `gh`.
"""

from __future__ import annotations

import importlib.util
import json
import os
import stat
import subprocess
import sys
from pathlib import Path

import pytest

_REPO = Path(__file__).resolve().parents[2]
_SCRIPT = _REPO / "scripts" / "release-closing-issues.py"

_spec = importlib.util.spec_from_file_location("release_closing_issues", _SCRIPT)
rci = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(rci)

REPO = "ThePalaceProject/ios-core"


@pytest.mark.parametrize("body,expected", [
    ("Closes #1944", [1944]),
    ("closes #1", [1]),
    ("CLOSED #2", [2]),
    ("Close #3", [3]),
    ("Fix #4", [4]),
    ("fixes #5", [5]),
    ("Fixed: #6", [6]),
    ("Resolve #7", [7]),
    ("resolves #8", [8]),
    ("RESOLVED #9", [9]),
    ("Closes ThePalaceProject/ios-core#10", [10]),
    ("Fixes https://github.com/ThePalaceProject/ios-core/issues/11", [11]),
    ("Closes #12, fixes #13\nResolves #12", [12, 13]),
])
def test_each_closing_keyword_form_is_found(body, expected):
    assert rci.closing_refs(body, REPO) == expected


@pytest.mark.parametrize("body", [
    "Related to #20",
    "See #21; follows #22",
    "This prefixes #23 and unfixed #24",
    "Closes OtherOrg/other-repo#25",
    "Fixes https://github.com/OtherOrg/other/issues/26",
    "closes#27",
    "",
    None,
])
def test_non_closing_and_other_repo_references_are_ignored(body):
    assert rci.closing_refs(body, REPO) == []


def test_issues_to_close_skips_closed_issues_and_pull_requests():
    prs = [
        {"number": 1953, "body": "Closes #1944"},
        {"number": 1960, "body": "Fixes #1900"},       # already closed
        {"number": 1961, "body": "Resolves #1958"},    # #1958 is a PR, not an issue
        {"number": 1962, "body": "closes #1944"},      # duplicate
    ]
    issues = {1944: {"state": "OPEN", "is_pr": False},
              1900: {"state": "CLOSED", "is_pr": False},
              1958: {"state": "OPEN", "is_pr": True}}
    found = rci.issues_to_close(prs, lambda n: issues[n], REPO)
    assert found == [(1944, [1953, 1962])]


def test_an_issue_that_cannot_be_read_is_skipped_not_fatal():
    def lookup(n):
        return None
    assert rci.issues_to_close([{"number": 1, "body": "Closes #2"}], lookup, REPO) == []


def test_body_gets_a_marked_section_and_a_second_run_changes_nothing():
    body = "Release 3.5.0\n\nRegression signed off.\n"
    once = rci.with_closing_lines(body, [(1944, [1953]), (1950, [1960, 1961])])
    assert "Closes #1944 (from #1953)" in once
    assert "Closes #1950 (from #1960, #1961)" in once
    assert once.startswith("Release 3.5.0")
    assert rci.with_closing_lines(once, [(1944, [1953]), (1950, [1960, 1961])]) == once


def test_rerun_replaces_the_section_rather_than_appending_a_second():
    once = rci.with_closing_lines("Body", [(1, [2])])
    twice = rci.with_closing_lines(once, [(1, [2]), (3, [4])])
    assert twice.count(rci.MARK_START) == 1
    assert "Closes #3 (from #4)" in twice
    assert rci.with_closing_lines(twice, []).strip() == "Body"


def test_last_release_merge_picks_the_newest_release_or_hotfix_head():
    merged = [
        {"number": 1955, "headRefName": "ci/nightly-drop-ledger", "mergedAt": "2026-12-02T19:04:00Z"},
        {"number": 1874, "headRefName": "hotfix/3.4.2", "mergedAt": "2026-11-17T01:21:26Z"},
        {"number": 1800, "headRefName": "release/3.4.0", "mergedAt": "2026-11-01T00:00:00Z"},
    ]
    assert rci.last_release_merge(merged)["number"] == 1874
    assert rci.last_release_merge([merged[0]]) is None


# --- CLI against a stub `gh` -------------------------------------------------

def _stub_gh(tmp_path: Path, data: dict) -> dict:
    """A `gh` that answers the script's calls from `data` and logs PR edits."""
    (tmp_path / "data.json").write_text(json.dumps(data))
    gh = tmp_path / "bin" / "gh"
    gh.parent.mkdir()
    gh.write_text(f"""#!{sys.executable}
import json, sys
data = json.load(open({str(tmp_path / 'data.json')!r}))
args = sys.argv[1:]
if args[:2] == ["pr", "list"]:
    base = args[args.index("--base") + 1]
    print(json.dumps(data["prs"][base]))
elif args[:2] == ["api", "graphql"]:
    num = int([a for a in args if a.startswith("number=")][0].split("=")[1])
    issue = data["issues"].get(str(num))
    print(json.dumps({{"data": {{"repository": {{"issueOrPullRequest": issue}}}}}}))
elif args[:2] == ["pr", "view"]:
    print(json.dumps({{"body": data["release_body"], "baseRefName": "main",
                      "headRefName": data.get("release_head", "release/3.5.0")}}))
elif args[:2] == ["pr", "edit"]:
    body = open(args[args.index("--body-file") + 1]).read()
    open({str(tmp_path / 'edited.md')!r}, "w").write(body)
else:
    sys.exit("unexpected gh call: " + " ".join(args))
""")
    gh.chmod(gh.stat().st_mode | stat.S_IEXEC)
    return {**os.environ, "PATH": f"{gh.parent}:{os.environ['PATH']}"}


DATA = {
    "prs": {
        "main": [{"number": 1874, "headRefName": "hotfix/3.4.2", "mergedAt": "2026-11-17T01:21:26Z"}],
        "develop": [
            {"number": 1953, "body": "## What\nAdds the manifest.\n\nCloses #1944", "mergedAt": "2026-12-03T01:43:58Z"},
            {"number": 1960, "body": "fixes #1900", "mergedAt": "2026-12-01T00:00:00Z"},
            {"number": 1700, "body": "Closes #1600", "mergedAt": "2026-10-01T00:00:00Z"},
        ],
    },
    "issues": {"1944": {"__typename": "Issue", "state": "OPEN"},
               "1900": {"__typename": "Issue", "state": "CLOSED"},
               "1600": {"__typename": "Issue", "state": "OPEN"}},
    "release_body": "Release 3.5.0",
}


def _cli(env, *args):
    return subprocess.run([sys.executable, str(_SCRIPT), "--repo", REPO, *args],
                          capture_output=True, text=True, env=env)


def test_cli_lists_open_issues_closed_by_develop_prs_since_the_last_release(tmp_path):
    r = _cli(_stub_gh(tmp_path, DATA))
    assert r.returncode == 0, r.stderr
    assert "Closes #1944 (from #1953)" in r.stdout
    assert "#1900" not in r.stdout                  # already closed
    assert "#1600" not in r.stdout                  # merged before the last release
    assert "since #1874 (hotfix/3.4.2," in r.stdout


def test_cli_pr_mode_edits_the_release_pr_body_once(tmp_path):
    env = _stub_gh(tmp_path, DATA)
    r = _cli(env, "--pr", "2001")
    assert r.returncode == 0, r.stderr
    edited = (tmp_path / "edited.md").read_text()
    assert edited.startswith("Release 3.5.0") and "Closes #1944 (from #1953)" in edited
    again = tmp_path / "again"
    again.mkdir()
    r2 = _cli(_stub_gh(again, {**DATA, "release_body": edited}), "--pr", "2001")
    assert r2.returncode == 0, r2.stderr
    assert "already up to date" in r2.stdout
    assert not (tmp_path / "again" / "edited.md").exists()


def test_cli_pr_mode_leaves_a_non_release_pr_alone(tmp_path):
    env = _stub_gh(tmp_path, {**DATA, "release_head": "ci/nightly-on-main"})
    r = _cli(env, "--pr", "2001")
    assert r.returncode == 0, r.stderr
    assert "not a release or hotfix branch" in r.stdout
    assert not (tmp_path / "edited.md").exists()


# --- Workflow wiring ----------------------------------------------------------

_WORKFLOW = _REPO / ".github/workflows/release-closing-issues.yml"


def _workflow():
    yaml = pytest.importorskip("yaml")
    wf = yaml.safe_load(_WORKFLOW.read_text())
    # PyYAML reads the bare key `on` as True.
    return wf, wf.get("on", wf.get(True)), wf["jobs"]["closing-issues"]


def test_workflow_runs_on_release_and_hotfix_prs_into_main_only():
    wf, on, job = _workflow()
    assert on["pull_request"]["branches"] == ["main"]
    assert set(on["pull_request"]["types"]) >= {"opened", "edited", "synchronize"}
    cond = job["if"]
    assert "startsWith(github.event.pull_request.head.ref, 'release/')" in cond
    assert "startsWith(github.event.pull_request.head.ref, 'hotfix/')" in cond
    assert wf["permissions"]["pull-requests"] == "write"


def test_workflow_step_edits_the_pr_through_the_script(tmp_path):
    _, _, job = _workflow()
    step = next(s for s in job["steps"] if "release-closing-issues.py" in str(s.get("run", "")))
    assert not step.get("continue-on-error")
    work = tmp_path / "work"
    (work / "scripts").mkdir(parents=True)
    (work / "scripts/release-closing-issues.py").write_text(_SCRIPT.read_text())
    env = _stub_gh(tmp_path, DATA)
    run = (step["run"].replace("${{ github.repository }}", REPO)
           .replace("${{ github.event.pull_request.number }}", "2001"))
    r = subprocess.run(["bash", "-c", run], cwd=work, env=env, capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    assert "Closes #1944 (from #1953)" in (tmp_path / "edited.md").read_text()
