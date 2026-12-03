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
    "Closes\n\n#28 is a different topic",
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
    found, unread = rci.issues_to_close(prs, lambda n: issues[n], REPO)
    assert found == [(1944, [1953, 1962])]
    assert unread == []


def test_an_issue_that_cannot_be_read_is_reported_not_fatal():
    found, unread = rci.issues_to_close([{"number": 1, "body": "Closes #2"}],
                                        lambda n: None, REPO)
    assert (found, unread) == ([], [2])


def test_only_prs_whose_merge_commit_is_on_the_head_count():
    prs = [{"number": 1, "mergeCommit": {"oid": "aaa"}},
           {"number": 2, "mergeCommit": {"oid": "bbb"}},
           {"number": 3, "mergeCommit": None}]
    assert [p["number"] for p in rci.prs_on_head(prs, {"aaa"})] == [1]


def test_body_gets_a_marked_section_and_a_second_run_changes_nothing():
    body = "Release 3.5.0\n\nRegression signed off.\n"
    once = rci.with_closing_lines(body, [(1944, [1953]), (1950, [1960, 1961])])
    assert "Closes #1944 (from #1953)" in once
    assert "Closes #1950 (from #1960, #1961)" in once
    assert once.startswith("Release 3.5.0")
    assert rci.with_closing_lines(once, [(1944, [1953]), (1950, [1960, 1961])]) == once


def test_a_crlf_body_is_written_back_with_plain_newlines():
    once = rci.with_closing_lines("Release\r\n\r\nSigned off.\r\n", [(1, [2])])
    assert "\r" not in once
    assert once.startswith("Release\n\nSigned off.\n\n" + rci.MARK_START)


def test_rerun_replaces_the_section_rather_than_appending_a_second():
    once = rci.with_closing_lines("Body", [(1, [2])])
    twice = rci.with_closing_lines(once, [(1, [2]), (3, [4])])
    assert twice.count(rci.MARK_START) == 1
    assert "Closes #3 (from #4)" in twice
    assert rci.with_closing_lines(twice, []).strip() == "Body"


# --- CLI against a real git history and a stub `gh` ---------------------------

def _git(repo: Path, *args: str) -> str:
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t",
           "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"}
    return subprocess.run(["git", *args], cwd=repo, env=env, check=True,
                          capture_output=True, text=True).stdout.strip()


def _history(tmp_path: Path) -> tuple[Path, dict]:
    """main <- develop: #1953 (before the release cut), #1960; release/3.5.0 cut;
    then #1970 on develop. hotfix/3.4.3 is cut from main."""
    repo = tmp_path / "repo"
    repo.mkdir()
    _git(repo, "init", "-q", "-b", "main")
    oids = {}
    _git(repo, "commit", "-q", "--allow-empty", "-m", "main")
    _git(repo, "checkout", "-q", "-b", "develop")
    for pr in (1953, 1960):
        _git(repo, "commit", "-q", "--allow-empty", "-m", f"PR {pr}")
        oids[pr] = _git(repo, "rev-parse", "HEAD")
    _git(repo, "branch", "release/3.5.0")
    _git(repo, "commit", "-q", "--allow-empty", "-m", "PR 1970")
    oids[1970] = _git(repo, "rev-parse", "HEAD")
    _git(repo, "branch", "hotfix/3.4.3", "main")
    return repo, oids


def _stub_gh(tmp_path: Path, data: dict) -> dict:
    """A `gh` that answers the script's calls from `data` and logs PR edits."""
    (tmp_path / "data.json").write_text(json.dumps(data))
    gh = tmp_path / "bin" / "gh"
    gh.parent.mkdir(exist_ok=True)
    gh.write_text(f"""#!{sys.executable}
import json, sys
data = json.load(open({str(tmp_path / 'data.json')!r}))
args = sys.argv[1:]
if args[:2] == ["pr", "list"]:
    since = args[args.index("--search") + 1].split(">=")[1]
    print(json.dumps([p for p in data["prs"] if p.get("mergedAt", "9999") >= since]))
elif args[:2] == ["api", "graphql"]:
    num = int([a for a in args if a.startswith("number=")][0].split("=")[1])
    issue = data["issues"].get(str(num))
    print(json.dumps({{"data": {{"repository": {{"issueOrPullRequest": issue}}}}}}))
elif args[:2] == ["pr", "view"]:
    print(json.dumps({{"body": data["release_body"], "baseRefName": "main",
                      "headRefName": data["release_head"], "headRefOid": data["release_oid"]}}))
elif args[:2] == ["pr", "edit"]:
    body = open(args[args.index("--body-file") + 1]).read()
    open({str(tmp_path / 'edited.md')!r}, "w").write(body)
else:
    sys.exit("unexpected gh call: " + " ".join(args))
""")
    gh.chmod(gh.stat().st_mode | stat.S_IEXEC)
    return {**os.environ, "PATH": f"{gh.parent}:{os.environ['PATH']}"}


def _data(oids: dict, head: str, oid: str, body: str = "Release 3.5.0") -> dict:
    return {
        "prs": [
            {"number": 1953, "body": "## What\nAdds the manifest.\n\nCloses #1944",
             "mergeCommit": {"oid": oids[1953]}},
            {"number": 1960, "body": "fixes #1900", "mergeCommit": {"oid": oids[1960]}},
            {"number": 1970, "body": "Closes #1965", "mergeCommit": {"oid": oids[1970]}},
        ],
        "issues": {"1944": {"__typename": "Issue", "state": "OPEN"},
                   "1900": {"__typename": "Issue", "state": "CLOSED"},
                   "1965": {"__typename": "Issue", "state": "OPEN"}},
        "release_body": body, "release_head": head, "release_oid": oid,
    }


def _cli(repo, env, *args):
    return subprocess.run([sys.executable, str(_SCRIPT), "--repo", REPO, "--main", "main", *args],
                          cwd=repo, capture_output=True, text=True, env=env)


def test_cli_lists_open_issues_from_develop_prs_on_the_release_head(tmp_path):
    repo, oids = _history(tmp_path)
    env = _stub_gh(tmp_path, _data(oids, "release/3.5.0", ""))
    r = _cli(repo, env, "--head", "release/3.5.0")
    assert r.returncode == 0, r.stderr
    assert "Closes #1944 (from #1953)" in r.stdout
    assert "#1900" not in r.stdout                  # already closed
    assert "#1965" not in r.stdout                  # merged after the release was cut
    assert "2 develop PR(s) on release/3.5.0" in r.stdout


def test_cli_next_release_reads_everything_on_develop(tmp_path):
    repo, oids = _history(tmp_path)
    r = _cli(repo, _stub_gh(tmp_path, _data(oids, "", "")), "--head", "develop")
    assert r.returncode == 0, r.stderr
    assert "Closes #1944 (from #1953)" in r.stdout and "Closes #1965 (from #1970)" in r.stdout


def test_cli_a_hotfix_cut_from_main_gets_no_develop_issues(tmp_path):
    repo, oids = _history(tmp_path)
    r = _cli(repo, _stub_gh(tmp_path, _data(oids, "", "")), "--head", "hotfix/3.4.3")
    assert r.returncode == 0, r.stderr
    assert "0 open issue(s)" in r.stdout and "Closes #" not in r.stdout


def test_cli_warns_about_an_issue_it_could_not_read(tmp_path):
    repo, oids = _history(tmp_path)
    data = _data(oids, "", "")
    del data["issues"]["1944"]
    r = _cli(repo, _stub_gh(tmp_path, data), "--head", "release/3.5.0")
    assert r.returncode == 0, r.stderr
    assert "could not read #1944" in r.stderr


def test_cli_pr_mode_edits_the_release_pr_body_once(tmp_path):
    repo, oids = _history(tmp_path)
    head_oid = _git(repo, "rev-parse", "release/3.5.0")
    r = _cli(repo, _stub_gh(tmp_path, _data(oids, "release/3.5.0", head_oid)), "--pr", "2001")
    assert r.returncode == 0, r.stderr
    edited = (tmp_path / "edited.md").read_text()
    assert edited.startswith("Release 3.5.0") and "Closes #1944 (from #1953)" in edited
    assert "#1965" not in edited
    again = tmp_path / "again"
    again.mkdir()
    r2 = _cli(repo, _stub_gh(again, _data(oids, "release/3.5.0", head_oid, edited)),
              "--pr", "2001")
    assert r2.returncode == 0, r2.stderr
    assert "already up to date" in r2.stdout
    assert not (again / "edited.md").exists()


def test_cli_pr_mode_leaves_a_non_release_pr_alone(tmp_path):
    repo, oids = _history(tmp_path)
    r = _cli(repo, _stub_gh(tmp_path, _data(oids, "ci/nightly-on-main", "")), "--pr", "2001")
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
    checkout = next(s for s in job["steps"] if str(s.get("uses", "")).startswith("actions/checkout"))
    assert (checkout.get("with") or {}).get("fetch-depth") == 0
    step = next(s for s in job["steps"] if "release-closing-issues.py" in str(s.get("run", "")))
    assert not step.get("continue-on-error")
    repo, oids = _history(tmp_path)
    _git(repo, "update-ref", "refs/remotes/origin/main", "main")
    (repo / "scripts").mkdir()
    (repo / "scripts/release-closing-issues.py").write_text(_SCRIPT.read_text())
    head_oid = _git(repo, "rev-parse", "release/3.5.0")
    env = _stub_gh(tmp_path, _data(oids, "release/3.5.0", head_oid))
    run = (step["run"].replace("${{ github.repository }}", REPO)
           .replace("${{ github.event.pull_request.number }}", "2001")
           .replace("git fetch --no-tags origin main", "true"))
    r = subprocess.run(["bash", "-c", run], cwd=repo, env=env, capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    edited = (tmp_path / "edited.md").read_text()
    assert "Closes #1944 (from #1953)" in edited and "#1965" not in edited


def test_cli_reads_develop_prs_older_than_a_main_merge_into_develop(tmp_path):
    """Merging main into develop (a hotfix forward-port) moves the merge base past
    develop PRs that main still lacks; they must still be found."""
    repo = tmp_path / "repo"
    repo.mkdir()

    def commit(msg, when, *extra):
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t",
               "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t",
               "GIT_AUTHOR_DATE": f"{when}T12:00:00Z", "GIT_COMMITTER_DATE": f"{when}T12:00:00Z"}
        subprocess.run(["git", *extra] if extra else
                       ["git", "commit", "-q", "--allow-empty", "-m", msg],
                       cwd=repo, env=env, check=True, capture_output=True)

    _git(repo, "init", "-q", "-b", "main")
    commit("main", "2026-10-01")
    _git(repo, "checkout", "-q", "-b", "develop")
    commit("PR 1953", "2026-10-21")
    oid_1953 = _git(repo, "rev-parse", "HEAD")
    _git(repo, "checkout", "-q", "main")
    commit("hotfix", "2026-11-11")
    _git(repo, "checkout", "-q", "develop")
    commit("", "2026-11-11", "merge", "-q", "--no-ff", "-m", "forward-port", "main")
    data = _data({1953: oid_1953, 1960: "0" * 40, 1970: "1" * 40}, "", "")
    data["prs"][0]["mergedAt"] = "2026-10-21T12:00:00Z"
    r = _cli(repo, _stub_gh(tmp_path, data), "--head", "develop")
    assert r.returncode == 0, r.stderr
    assert "Closes #1944 (from #1953)" in r.stdout
