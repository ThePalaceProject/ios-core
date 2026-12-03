"""Tests for scripts/check-pr-hygiene.py."""

from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

_REPO = Path(__file__).resolve().parents[2]
_SCRIPT = _REPO / "scripts" / "check-pr-hygiene.py"
_TEMPLATE = _REPO / ".github" / "PULL_REQUEST_TEMPLATE.md"

CLEAN_TITLE = "PP-5202: honor show_title so a block message can stand alone"
CLEAN_BODY = """## What
Show the library's block message without the generic title when the
server sets `show_title: false`.

## Why
Patrons saw two contradictory headings on a blocked sign-in. PP-5202

## How verified
- ProblemDocumentTests asserts show_title false drops the title
- Signed in to a blocked test account on device

![screenshot](https://example.com/a.png)
"""


def run(tmp_path: Path, title: str, body: str, author: str | None = None):
    body_file = tmp_path / "body.md"
    body_file.write_text(body)
    cmd = [sys.executable, str(_SCRIPT), "--title", title, "--body-file", str(body_file)]
    if author:
        cmd += ["--author", author]
    return subprocess.run(cmd, capture_output=True, text=True, timeout=30)


def test_clean_title_and_body_pass(tmp_path):
    r = run(tmp_path, CLEAN_TITLE, CLEAN_BODY)
    assert r.returncode == 0, r.stdout


def test_filled_template_passes_because_its_comments_do_not_count(tmp_path):
    # The template's HTML comments are long; a PR that keeps them must not be
    # charged for them.
    template = _TEMPLATE.read_text()
    body = template.replace("-\n", "- FooTests asserts the fix\n")
    assert len(template) > 0
    r = run(tmp_path, CLEAN_TITLE, body)
    assert r.returncode == 0, r.stdout


def test_title_over_72_characters_fails(tmp_path):
    r = run(tmp_path, "x" * 73, CLEAN_BODY)
    assert r.returncode == 1
    assert "73 characters" in r.stdout


def test_title_of_exactly_72_characters_passes(tmp_path):
    r = run(tmp_path, "x" * 72, CLEAN_BODY)
    assert r.returncode == 0, r.stdout


@pytest.mark.parametrize("title", [
    "run the flag's consumer suites under ON (swarm_11522c07 B3)",
    "extract downloads package (wave 3b)",
    "add detector for Phase 3.5 class",
    "address review rev_742175c0 findings",
])
def test_title_with_internal_run_id_fails(tmp_path, title):
    r = run(tmp_path, title, CLEAN_BODY)
    assert r.returncode == 1
    assert "internal run identifier" in r.stdout


@pytest.mark.parametrize("footer", [
    "🤖 Generated with [Claude Code](https://claude.com/claude-code)",
    "Co-Authored-By: Claude Opus <noreply@anthropic.com>",
])
def test_ai_footer_fails(tmp_path, footer):
    r = run(tmp_path, CLEAN_TITLE, CLEAN_BODY + "\n" + footer + "\n")
    assert r.returncode == 1
    assert "banned text" in r.stdout


@pytest.mark.parametrize("token", [
    "heka verdict", "forge-review approved", "ForgeOS gates", "the swarm ran",
    "wall-failure logged", "SoD satisfied", "architect reviewer found",
    "qa_test", "blast_radius", "via rigorous-fix", "the intent file",
    "changeset cs_1", "attested-done", "verify-tiers", "simdrive session",
])
def test_harness_vocabulary_in_body_fails(tmp_path, token):
    r = run(tmp_path, CLEAN_TITLE, CLEAN_BODY + f"\nNote: {token}.\n")
    assert r.returncode == 1, token


def test_ordinary_words_near_banned_tokens_pass(tmp_path):
    # Near-misses: substrings and unrelated words that share letters.
    body = CLEAN_BODY + "\nRenders the waveform; the sod roof; SourceForge link; forget it.\n"
    r = run(tmp_path, CLEAN_TITLE, body)
    assert r.returncode == 0, r.stdout


def test_banned_token_inside_html_comment_is_ignored(tmp_path):
    body = "<!-- heka swarm ForgeOS -->\n" + CLEAN_BODY
    r = run(tmp_path, CLEAN_TITLE, body)
    assert r.returncode == 0, r.stdout


def test_body_over_limit_fails(tmp_path):
    body = CLEAN_BODY + "\n" + ("word " * 320)
    r = run(tmp_path, CLEAN_TITLE, body)
    assert r.returncode == 1
    assert "characters excluding images and comments" in r.stdout


def test_images_and_comments_do_not_count_toward_length(tmp_path):
    images = "\n".join(f"![shot {i}](https://example.com/{'a' * 80}{i}.png)" for i in range(30))
    imgs = "\n".join(f'<img width="300" src="https://example.com/{"b" * 80}{i}.png">' for i in range(10))
    comment = "<!-- " + ("c" * 3000) + " -->"
    r = run(tmp_path, CLEAN_TITLE, CLEAN_BODY + images + "\n" + imgs + "\n" + comment)
    assert r.returncode == 0, r.stdout


JIRA_REF = (
    "[PP-1234]: https://ebce-lyrasis.atlassian.net/browse/PP-1234"
    "?atlOrigin=eyJpIjoiNWRkNTljNzYxNjVmNDY3MDlhMDU5Y2ZhYzA5YTRkZjUiLCJwIjoiZ2l0aHViLWNvbS1KU1cifQ"
)


def _near_limit_body() -> str:
    # CLEAN_BODY padded to within 100 characters of the 1,500 limit, so any
    # appended reference line pushes it over if it is counted.
    filler = "word " * ((1400 - len(CLEAN_BODY.strip())) // 5)
    return CLEAN_BODY + "\n" + filler.rstrip() + "\n"


def test_jira_bot_link_reference_does_not_count_toward_length(tmp_path):
    body = _near_limit_body()
    assert len(body.strip()) + len(JIRA_REF) > 1500
    r = run(tmp_path, CLEAN_TITLE, body + "\n" + JIRA_REF + "\n")
    assert r.returncode == 0, r.stdout


def test_body_over_limit_with_jira_bot_reference_still_fails(tmp_path):
    body = CLEAN_BODY + "\n" + ("word " * 320) + "\n\n" + JIRA_REF + "\n"
    r = run(tmp_path, CLEAN_TITLE, body)
    assert r.returncode == 1
    assert "characters excluding images and comments" in r.stdout


def test_author_link_reference_without_atlorigin_still_counts(tmp_path):
    own_ref = "[notes]: https://example.com/" + "n" * 140
    r = run(tmp_path, CLEAN_TITLE, _near_limit_body() + "\n" + own_ref + "\n")
    assert r.returncode == 1
    assert "characters excluding images and comments" in r.stdout


def test_inline_jira_link_with_atlorigin_still_counts(tmp_path):
    # Only whole reference-definition lines are dropped; an inline link is
    # visible text and keeps counting.
    inline = "See [PP-1234](" + JIRA_REF.split(": ", 1)[1] + ") for details."
    r = run(tmp_path, CLEAN_TITLE, _near_limit_body() + "\n" + inline + "\n")
    assert r.returncode == 1


def test_inline_jira_link_in_short_body_passes(tmp_path):
    inline = "Tracked in [PP-1234](https://ebce-lyrasis.atlassian.net/browse/PP-1234)."
    r = run(tmp_path, CLEAN_TITLE, CLEAN_BODY + "\n" + inline + "\n")
    assert r.returncode == 0, r.stdout


def test_dependabot_is_exempt(tmp_path):
    r = run(tmp_path, "chore(deps): bump fastlane from 2.239.0 to 2.240.1 in /some/long/path",
            "x" * 5000, author="dependabot[bot]")
    assert r.returncode == 0


def test_reads_pull_request_event(tmp_path):
    event = tmp_path / "event.json"
    event.write_text(json.dumps({"pull_request": {
        "title": "x" * 80, "body": CLEAN_BODY, "user": {"login": "someone"}}}))
    r = subprocess.run([sys.executable, str(_SCRIPT), "--event", str(event)],
                       capture_output=True, text=True, timeout=30)
    assert r.returncode == 1
    assert "80 characters" in r.stdout


def test_event_with_null_body_is_checked_as_empty(tmp_path):
    event = tmp_path / "event.json"
    event.write_text(json.dumps({"pull_request": {
        "title": CLEAN_TITLE, "body": None, "user": {"login": "someone"}}}))
    r = subprocess.run([sys.executable, str(_SCRIPT), "--event", str(event)],
                       capture_output=True, text=True, timeout=30)
    assert r.returncode == 0, r.stdout


def test_non_pull_request_event_is_an_input_error(tmp_path):
    event = tmp_path / "event.json"
    event.write_text(json.dumps({"push": {}}))
    r = subprocess.run([sys.executable, str(_SCRIPT), "--event", str(event)],
                       capture_output=True, text=True, timeout=30)
    assert r.returncode == 2


def test_workflow_runs_the_check_on_edits_and_exempts_dependabot():
    import yaml
    wf = yaml.safe_load((_REPO / ".github" / "workflows" / "pr-hygiene.yml").read_text())
    on = wf.get("on", wf.get(True))
    types = on["pull_request"]["types"]
    assert {"opened", "edited", "synchronize"} <= set(types)
    job = next(iter(wf["jobs"].values()))
    assert "dependabot[bot]" in job.get("if", "")
    runs = " ".join(s.get("run", "") for s in job["steps"])
    assert "scripts/check-pr-hygiene.py" in runs


# --- Evidence section ---------------------------------------------------------

EVIDENCE = """
## Evidence
- Red first: ProblemDocumentTests.testShowTitleFalse_DropsTitle
- Mutation: killed 6, survived 0, errored 0 on changed lines
- Simulator: signed in to a blocked account; one heading shown
- Accessibility: VoiceOver reads the heading then the message; no clipping at the largest text size
- Reviews: 2 independent reviews, approved at 1a2b3c4
- Known behavior kept: none
"""

# Product code no patron reaches directly, so a skipped Simulator line is allowed.
PRODUCT_FILES = ["Palace/Network/TPPNetworkResponder.swift", "PalaceTests/ProblemDocumentTests.swift"]
UI_FILES = ["Palace/SignInLogic/ProblemDocument.swift", "PalaceTests/ProblemDocumentTests.swift"]
TOOLING_FILES = ["scripts/check-pr-hygiene.py", "docs/README.md", "CLAUDE.md"]

MARKER_DIFF = """diff --git a/PalaceTests/BorrowTests.swift b/PalaceTests/BorrowTests.swift
--- a/PalaceTests/BorrowTests.swift
+++ b/PalaceTests/BorrowTests.swift
@@ -10,2 +10,4 @@ final class BorrowTests: XCTestCase {
     func testCancel() {
+        // Known: PP-1234 an alert still shows after a cancelled borrow
+        ContractSnapshot.assert(log, named: "cancel")
     }
"""

CLEAN_DIFF = MARKER_DIFF.replace("// Known: PP-1234 an alert still shows after a cancelled borrow",
                                 "// The cancel path records no alert call.")


def run_ev(tmp_path: Path, body: str, files=None, diff: str | None = None, author=None):
    body_file = tmp_path / "body.md"
    body_file.write_text(body)
    cmd = [sys.executable, str(_SCRIPT), "--title", CLEAN_TITLE, "--body-file", str(body_file)]
    if files is not None:
        (tmp_path / "files.txt").write_text("\n".join(files) + "\n")
        cmd += ["--changed-files", str(tmp_path / "files.txt")]
    if diff is not None:
        (tmp_path / "pr.diff").write_text(diff)
        cmd += ["--diff-file", str(tmp_path / "pr.diff")]
    if author:
        cmd += ["--author", author]
    return subprocess.run(cmd, capture_output=True, text=True, timeout=30)


def test_product_change_without_evidence_section_fails(tmp_path):
    r = run_ev(tmp_path, CLEAN_BODY, PRODUCT_FILES)
    assert r.returncode == 1
    assert "no '## Evidence' section" in r.stdout


def test_product_change_with_complete_evidence_passes(tmp_path):
    r = run_ev(tmp_path, CLEAN_BODY + EVIDENCE, PRODUCT_FILES)
    assert r.returncode == 0, r.stdout


def test_tooling_only_change_without_evidence_passes(tmp_path):
    r = run_ev(tmp_path, CLEAN_BODY, TOOLING_FILES)
    assert r.returncode == 0, r.stdout


def test_tooling_only_change_with_template_placeholders_passes(tmp_path):
    # The empty template keys are optional when no product or test code changed.
    template = _TEMPLATE.read_text().replace("-\n", "- FooTests asserts the fix\n")
    r = run_ev(tmp_path, template, TOOLING_FILES)
    assert r.returncode == 0, r.stdout


def test_product_change_with_unfilled_template_evidence_fails(tmp_path):
    template = _TEMPLATE.read_text().replace("-\n", "- FooTests asserts the fix\n")
    r = run_ev(tmp_path, template, PRODUCT_FILES)
    assert r.returncode == 1
    assert "Evidence 'Red first:' is empty" in r.stdout


def test_dependabot_product_change_without_evidence_is_exempt(tmp_path):
    r = run_ev(tmp_path, CLEAN_BODY, PRODUCT_FILES, author="dependabot[bot]")
    assert r.returncode == 0, r.stdout


@pytest.mark.parametrize("key", ["Red first", "Mutation", "Simulator", "Reviews",
                                 "Known behavior kept"])
def test_product_change_missing_one_evidence_key_fails(tmp_path, key):
    evidence = "\n".join(ln for ln in EVIDENCE.splitlines() if f"{key}:" not in ln)
    r = run_ev(tmp_path, CLEAN_BODY + evidence, PRODUCT_FILES)
    assert r.returncode == 1
    assert f"missing the '{key}:' line" in r.stdout


@pytest.mark.parametrize("key", ["Red first", "Mutation", "Simulator"])
def test_skip_value_without_reason_fails(tmp_path, key):
    word = "not run" if key == "Mutation" else "not applicable"
    lines = [f"- {key}: {word}:" if ln.startswith(f"- {key}:") else ln for ln in EVIDENCE.splitlines()]
    r = run_ev(tmp_path, CLEAN_BODY + "\n".join(lines), PRODUCT_FILES)
    assert r.returncode == 1
    assert "needs a reason after it" in r.stdout


def test_skip_values_with_reasons_pass(tmp_path):
    evidence = """
## Evidence
- Red first: not applicable: copy change only
- Mutation: not run: no mutation tooling on this machine
- Simulator: not applicable: no visible change
- Reviews: none
- Known behavior kept: none
"""
    r = run_ev(tmp_path, CLEAN_BODY + evidence, PRODUCT_FILES)
    assert r.returncode == 0, r.stdout


@pytest.mark.parametrize("line,message", [
    ("- Mutation: all killed", "'Mutation:' should read"),
    ("- Reviews: approved", "'Reviews:' should read"),
    ("- Reviews: two approvals", "'Reviews:' should read"),
    ("- Mutation: 20/0/0", "'Mutation:' should read"),
    ("- Known behavior kept: the alert", "should list PP keys"),
])
def test_malformed_evidence_value_fails(tmp_path, line, message):
    key = line.split(":")[0]
    lines = [line if ln.startswith(key + ":") else ln for ln in EVIDENCE.splitlines()]
    r = run_ev(tmp_path, CLEAN_BODY + "\n".join(lines), PRODUCT_FILES)
    assert r.returncode == 1
    assert message in r.stdout


def test_evidence_over_the_limit_fails(tmp_path):
    evidence = EVIDENCE.replace("one heading shown", "one heading shown " + "x" * 500)
    r = run_ev(tmp_path, CLEAN_BODY + evidence, PRODUCT_FILES)
    assert r.returncode == 1
    assert "Evidence section is" in r.stdout


def test_evidence_does_not_count_toward_body_limit(tmp_path):
    body = _near_limit_body() + EVIDENCE
    assert len(countable(body)) > 1500
    r = run_ev(tmp_path, body, PRODUCT_FILES)
    assert r.returncode == 0, r.stdout


def test_section_after_evidence_still_counts_toward_body_limit(tmp_path):
    body = CLEAN_BODY + EVIDENCE + "\n## Not done\n" + ("word " * 320)
    r = run_ev(tmp_path, body, PRODUCT_FILES)
    assert r.returncode == 1
    assert "characters excluding images and comments" in r.stdout


def test_banned_vocabulary_in_evidence_fails(tmp_path):
    evidence = EVIDENCE.replace("2 independent reviews", "2 independent reviews (architect reviewer)")
    r = run_ev(tmp_path, CLEAN_BODY + evidence, PRODUCT_FILES)
    assert r.returncode == 1
    assert "reviewer role" in r.stdout


def test_added_known_marker_not_listed_fails(tmp_path):
    r = run_ev(tmp_path, CLEAN_BODY + EVIDENCE, PRODUCT_FILES, MARKER_DIFF)
    assert r.returncode == 1
    assert "Known markers for PP-1234" in r.stdout


def test_added_known_marker_listed_passes(tmp_path):
    evidence = EVIDENCE.replace("Known behavior kept: none", "Known behavior kept: PP-1234")
    r = run_ev(tmp_path, CLEAN_BODY + evidence, PRODUCT_FILES, MARKER_DIFF)
    assert r.returncode == 0, r.stdout


def test_clean_diff_without_markers_passes(tmp_path):
    r = run_ev(tmp_path, CLEAN_BODY + EVIDENCE, PRODUCT_FILES, CLEAN_DIFF)
    assert r.returncode == 0, r.stdout


def test_known_marker_in_a_doc_is_not_a_marker(tmp_path):
    diff = MARKER_DIFF.replace("PalaceTests/BorrowTests.swift", "CLAUDE.md")
    r = run_ev(tmp_path, CLEAN_BODY, None, diff)
    assert r.returncode == 0, r.stdout


def test_changed_files_come_from_the_diff_when_no_list_is_given(tmp_path):
    r = run_ev(tmp_path, CLEAN_BODY, None, CLEAN_DIFF)
    assert r.returncode == 1
    assert "no '## Evidence' section" in r.stdout


def test_event_mode_takes_changed_files(tmp_path):
    event = tmp_path / "event.json"
    event.write_text(json.dumps({"pull_request": {
        "title": CLEAN_TITLE, "body": CLEAN_BODY, "user": {"login": "someone"}}}))
    (tmp_path / "files.txt").write_text("\n".join(PRODUCT_FILES))
    r = subprocess.run([sys.executable, str(_SCRIPT), "--event", str(event),
                        "--changed-files", str(tmp_path / "files.txt")],
                       capture_output=True, text=True, timeout=30)
    assert r.returncode == 1
    assert "no '## Evidence' section" in r.stdout


def countable(body: str) -> str:
    import importlib.util
    spec = importlib.util.spec_from_file_location("cph", _SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod.countable_body(body)


# --- Workflow wiring: run the step's script with a stub `gh` -------------------

def _hygiene_step():
    import yaml
    wf = yaml.safe_load((_REPO / ".github" / "workflows" / "pr-hygiene.yml").read_text())
    job = next(iter(wf["jobs"].values()))
    step = next(s for s in job["steps"] if "check-pr-hygiene.py" in s.get("run", ""))
    return wf, job, step


# The PR's commits as the stub API returns them: (sha, parents, files).
REVIEWED = "1a2b3c4d5e6f708192a3b4c5d6e7f80912345678"
STEP_COMMITS = [(REVIEWED, ["0" * 40], ["Palace/Network/TPPNetworkResponder.swift"])]


def _run_step(tmp_path: Path, body: str, files: list[str], diff: str, diff_fails=False,
              commits=None, commits_fail=False):
    _, _, step = _hygiene_step()
    bindir = tmp_path / "bin"
    bindir.mkdir()
    (tmp_path / "files.txt").write_text("\n".join(files) + "\n")
    (tmp_path / "pr.diff.src").write_text(diff)
    commits = STEP_COMMITS if commits is None else commits
    (tmp_path / "commits.txt").write_text("".join(f"{c[0]} {' '.join(c[1])}\n" for c in commits))
    per_commit = "".join(
        f'  "api --paginate repos/o/r/commits/{c[0]}") printf "%s\\n" {" ".join(c[2]) or "x"} ;;\n'
        for c in commits)
    gh = bindir / "gh"
    gh.write_text(f"""#!/usr/bin/env bash
case "$1 $2 $3" in
  "api --paginate repos/o/r/pulls/1/files") cat "{tmp_path}/files.txt" ;;
  "api --paginate repos/o/r/pulls/1/commits") {"exit 1" if commits_fail else f'cat "{tmp_path}/commits.txt"'} ;;
{per_commit}  "pr diff 1") {"exit 1" if diff_fails else f'cat "{tmp_path}/pr.diff.src"'} ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
""")
    gh.chmod(0o755)
    event = tmp_path / "event.json"
    event.write_text(json.dumps({"pull_request": {
        "title": CLEAN_TITLE, "body": body, "user": {"login": "someone"}}}))
    runner_temp = tmp_path / "runner"
    runner_temp.mkdir()
    env = {"PATH": f"{bindir}:/usr/bin:/bin", "GITHUB_EVENT_PATH": str(event),
           "RUNNER_TEMP": str(runner_temp), "PR": "1", "REPO": "o/r", "GH_TOKEN": "x",
           "GITHUB_ACTIONS": "true"}
    # The step runs with the repository root as its working directory.
    return subprocess.run(["bash", "-c", step["run"]], cwd=_REPO, env=env,
                          capture_output=True, text=True, timeout=60)


def test_workflow_grants_pull_request_read_and_checks_out_both_scripts():
    wf, job, _ = _hygiene_step()
    assert wf["permissions"].get("pull-requests") == "read"
    sparse = job["steps"][0]["with"]["sparse-checkout"]
    assert "scripts/check-pr-hygiene.py" in sparse
    assert "scripts/list-known-behaviors.py" in sparse


def test_workflow_step_fails_product_pr_without_evidence(tmp_path):
    r = _run_step(tmp_path, CLEAN_BODY, PRODUCT_FILES, CLEAN_DIFF)
    assert r.returncode == 1, r.stdout + r.stderr
    assert "no '## Evidence' section" in r.stdout


def test_workflow_step_passes_tooling_pr_without_evidence(tmp_path):
    r = _run_step(tmp_path, CLEAN_BODY, TOOLING_FILES, "")
    assert r.returncode == 0, r.stdout + r.stderr


def test_workflow_step_matches_markers_from_the_diff(tmp_path):
    r = _run_step(tmp_path, CLEAN_BODY + EVIDENCE, PRODUCT_FILES, MARKER_DIFF)
    assert r.returncode == 1, r.stdout + r.stderr
    assert "Known markers for PP-1234" in r.stdout


def test_workflow_step_passes_clean_product_pr(tmp_path):
    r = _run_step(tmp_path, CLEAN_BODY + EVIDENCE, PRODUCT_FILES, CLEAN_DIFF)
    assert r.returncode == 0, r.stdout + r.stderr


def test_workflow_step_still_checks_when_the_diff_is_refused(tmp_path):
    r = _run_step(tmp_path, CLEAN_BODY, PRODUCT_FILES, "", diff_fails=True)
    assert r.returncode == 1, r.stdout + r.stderr
    assert "::warning::gh pr diff failed" in r.stdout
    assert "no '## Evidence' section" in r.stdout


@pytest.mark.parametrize("value", ["none;", "none; ", "not run: .", "none"])
def test_none_without_reason_fails_for_a_run_key(tmp_path, value):
    lines = [f"- Simulator: {value}" if ln.startswith("- Simulator:") else ln
             for ln in EVIDENCE.splitlines()]
    r = run_ev(tmp_path, CLEAN_BODY + "\n".join(lines), PRODUCT_FILES)
    assert r.returncode == 1, value


# The first Evidence section written for a real PR (#1878), verbatim.
PR_1878_EVIDENCE = """
## Evidence
- Red first: the 58 snapshots were recorded on the old code (#1868) before the move.
- Mutation: `BorrowReducerCore` 20/0/0, `BorrowOperation` 1/0/0 (killed/survived/errored).
- Simulator: none; no patron-visible change.
- Reviews: 2 approvals on d8aad0d29.
- Known behavior kept: PP-5565 (alert on a cancelled borrow).
"""


def test_evidence_in_the_first_real_pr_passes(tmp_path):
    diff = MARKER_DIFF.replace("PP-1234", "PP-5565")
    r = run_ev(tmp_path, CLEAN_BODY + PR_1878_EVIDENCE, PRODUCT_FILES, diff)
    assert r.returncode == 0, r.stdout


# --- In-app evidence for UI-reachable changes ---------------------------------

_hygiene = None


def _module():
    global _hygiene
    if _hygiene is None:
        import importlib.util
        spec = importlib.util.spec_from_file_location("check_pr_hygiene", _SCRIPT)
        _hygiene = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(_hygiene)
    return _hygiene


def _with_simulator(value: str) -> str:
    return "\n".join(f"- Simulator: {value}" if ln.startswith("- Simulator:") else ln
                     for ln in EVIDENCE.splitlines())


@pytest.mark.parametrize("path", [
    "Palace/SignInLogic/TPPSignInBusinessLogic.swift",
    "Palace/CatalogUI/Views/CatalogView.swift",
    "Palace/MyBooks/MyBooks/MyBooksViewModel.swift",
    "Palace/Reader2/UI/ReaderView.swift",
    "Palace/PDF/Views/TPPPDFReaderView.swift",
    "Palace/Audiobooks/AudiobookSessionManager.swift",
    "Palace/AppRating/AppRatingService.swift",
    "Palace/Holds/HoldsView.swift",
    "Palace/Settings/SettingsView.swift",
    "Palace/Book/UI/BookDetail/BookDetailViewModel.swift",
    "Palace/CarPlay/CarPlaySceneDelegate.swift",
    "Palace/ReaderStreaming/StreamingReaderViewModel.swift",
    "Palace/Views/LoadingView.swift",
    "Palace/Utilities/SwiftUI/ToastModifier.swift",
    "Palace/Accounts/Library/AccountsManager.swift",
    "Palace/AppInfrastructure/SceneDelegate.swift",
    "Palace/AppInfrastructure/TPPAppDelegate.swift",
    "Palace/AppInfrastructure/AudiobookMorphingPlayerView.swift",
    "Palace/AppInfrastructure/PlaybackSpeedSheet.swift",
    "Palace/AppInfrastructure/BookOpenRouter.swift",
    "Palace/AppInfrastructure/NavigationCoordinator.swift",
    "Palace/Somewhere/BookCell.swift",
    "Palace/Somewhere/ShelfView+Accessibility.swift",
    "Palace/fr.lproj/Localizable.strings",
    "Palace/en.lproj/Localizable.stringsdict",
    "ios-audiobooktoolkit",
    "ios-audiobook-overdrive",
    "PalaceConfig/TPP_Launch_Screen.storyboard",
    "PalaceConfig/Images.xcassets/AppIcon.appiconset/Contents.json",
    "Palace/Reader2/UI/TPPReaderPositions.storyboard",
])
def test_ui_reachable_paths(path):
    assert _module().ui_reachable_paths([path]) == [path]


@pytest.mark.parametrize("path", [
    "Palace/Network/TPPNetworkResponder.swift",
    "Palace/AppInfrastructure/AppContainer.swift",
    "Palace/OPDS2/OPDS2Feed.swift",
    "PalaceTests/CatalogUI/CatalogViewTests.swift",
    "PalaceTests/Mocks/MockSettingsView.swift",
    "scripts/check-pr-hygiene.py",
    "docs/architecture/reader.md",
    "Palace.xcodeproj/project.pbxproj",
    "Palace/Settings/Debug/MockBackend/MockBackendView.swift",
    "PalaceConfig/Info.plist",
])
def test_paths_no_patron_reaches_are_not_ui(path):
    assert _module().ui_reachable_paths([path]) == []


def test_every_listed_ui_directory_and_file_exists():
    mod = _module()
    missing = [p for p in mod.UI_REACHABLE_DIRS + mod.UI_REACHABLE_FILES + mod.UI_EXCLUDED_DIRS
               if not (_REPO / p).exists()]
    assert missing == []


@pytest.mark.parametrize("value", [
    "not run: the wait cannot be reproduced on demand",
    "not applicable: memory behaviour",
    "none; no patron-visible change",
    "n/a - logic only",
    "N/A",
    "skipped, covered by unit tests",
    "not run - no simulator here",
    "-",
    "ok",
    "verified",
    "looks right",
    "not run because no simulator was free",
    "Did not run; tooling machine only",
    "Not tested in app, unit tests cover it",
    "no UI change in this PR at all",
    "No patron-visible change; parser only",
    "no change visible to patrons here",
    "`not run`: reason here ok",
    "*not run*: tooling only here",
    "**N/A**",
])
def test_ui_change_with_a_skipped_or_empty_simulator_line_fails(tmp_path, value):
    r = run_ev(tmp_path, CLEAN_BODY + _with_simulator(value), UI_FILES)
    assert r.returncode == 1, (value, r.stdout)
    assert "Simulator:' needs in-app steps" in r.stdout
    assert "Palace/SignInLogic/ProblemDocument.swift" in r.stdout


@pytest.mark.parametrize("value", [
    "signed in to a blocked account; one heading shown",
    "on device: iPhone SE, played 40 min in the background, memory stayed under 180 MB",
    "None of the three borrows showed an alert after sign-in",
    "Skip button on the onboarding sheet closes it and opens the catalog",
    "No UI freeze when opening a 600-page EPUB after sign-in",
    "No visible flicker on the catalog lane after pull to refresh",
    "No user-facing alert after borrowing three books",
])
def test_ui_change_with_in_app_steps_passes(tmp_path, value):
    r = run_ev(tmp_path, CLEAN_BODY + _with_simulator(value), UI_FILES)
    assert r.returncode == 0, (value, r.stdout)


def test_non_ui_product_change_may_skip_the_simulator(tmp_path):
    r = run_ev(tmp_path, CLEAN_BODY + _with_simulator("not applicable: parser only"), PRODUCT_FILES)
    assert r.returncode == 0, r.stdout


def test_tests_only_change_may_skip_the_simulator(tmp_path):
    files = ["PalaceTests/CatalogUI/CatalogViewTests.swift"]
    r = run_ev(tmp_path, CLEAN_BODY + _with_simulator("not applicable: tests only"), files)
    assert r.returncode == 0, r.stdout


def test_locale_only_change_needs_in_app_steps(tmp_path):
    files = ["Palace/fr.lproj/Localizable.strings"]
    r = run_ev(tmp_path, CLEAN_BODY + _with_simulator("not run: translations only"), files)
    assert r.returncode == 1, r.stdout
    assert "Palace/fr.lproj/Localizable.strings" in r.stdout


def test_deleted_or_renamed_ui_file_counts(tmp_path):
    # The PR's file list names a deleted file and a rename's new path, neither in this tree.
    files = ["Palace/CatalogUI/Views/RemovedOldView.swift"]
    r = run_ev(tmp_path, CLEAN_BODY + _with_simulator("none; view deleted"), files)
    assert r.returncode == 1, r.stdout


def test_ui_change_without_evidence_reports_only_the_missing_section(tmp_path):
    r = run_ev(tmp_path, CLEAN_BODY, UI_FILES)
    assert r.returncode == 1
    assert "no '## Evidence' section" in r.stdout
    assert "needs in-app steps" not in r.stdout


def test_finding_names_at_most_three_paths(tmp_path):
    files = [f"Palace/CatalogUI/V{i}View.swift" for i in range(5)]
    r = run_ev(tmp_path, CLEAN_BODY + _with_simulator("not run: later"), files)
    assert r.returncode == 1
    assert "V2View.swift" in r.stdout and "V3View.swift" not in r.stdout
    assert "and 2 more" in r.stdout


def test_without_a_file_list_the_simulator_rule_cannot_apply(tmp_path):
    # Local mode with no --changed-files: Evidence is optional and the UI rule is off.
    r = run_ev(tmp_path, CLEAN_BODY + _with_simulator("not run: later"))
    assert r.returncode == 0, r.stdout


def test_workflow_step_fails_ui_pr_with_a_skipped_simulator_line(tmp_path):
    r = _run_step(tmp_path, CLEAN_BODY + _with_simulator("not run: no time"), UI_FILES, CLEAN_DIFF)
    assert r.returncode == 1, r.stdout + r.stderr
    assert "needs in-app steps" in r.stdout


def test_workflow_step_passes_ui_pr_with_in_app_steps(tmp_path):
    r = _run_step(tmp_path, CLEAN_BODY + EVIDENCE, UI_FILES, CLEAN_DIFF)
    assert r.returncode == 0, r.stdout + r.stderr


def test_workflow_step_passes_tooling_pr_with_a_skipped_simulator_line(tmp_path):
    r = _run_step(tmp_path, CLEAN_BODY + _with_simulator("not applicable: tooling"), TOOLING_FILES, "")
    assert r.returncode == 0, r.stdout + r.stderr


def test_toolkit_bump_without_evidence_fails(tmp_path):
    r = run_ev(tmp_path, CLEAN_BODY, ["ios-audiobooktoolkit"])
    assert r.returncode == 1
    assert "no '## Evidence' section" in r.stdout


@pytest.mark.parametrize("value", ["not run", "not applicable:", "none"])
def test_ui_change_skip_gets_one_message_not_two(tmp_path, value):
    r = run_ev(tmp_path, CLEAN_BODY + _with_simulator(value), UI_FILES)
    assert r.returncode == 1
    assert "needs in-app steps" in r.stdout
    assert "needs a reason after it" not in r.stdout


def test_ui_change_empty_simulator_line_reports_only_empty(tmp_path):
    lines = ["- Simulator:" if ln.startswith("- Simulator:") else ln for ln in EVIDENCE.splitlines()]
    r = run_ev(tmp_path, CLEAN_BODY + "\n".join(lines), UI_FILES)
    assert r.returncode == 1
    assert "Evidence 'Simulator:' is empty" in r.stdout
    assert "needs in-app steps" not in r.stdout


# --- Accessibility line for UI-reachable changes -------------------------------


def _with_accessibility(value: str | None) -> str:
    lines = []
    for ln in EVIDENCE.splitlines():
        if ln.startswith("- Accessibility:"):
            if value is None:
                continue
            ln = f"- Accessibility: {value}" if value else "- Accessibility:"
        lines.append(ln)
    return "\n".join(lines)


def test_evidence_of_exactly_the_limit_passes_and_one_more_fails(tmp_path):
    mod = _module()
    base = countable(_with_accessibility("VoiceOver reads it in order; fine at the largest text size"))
    pad = mod.EVIDENCE_MAX - len(base.split("## Evidence", 1)[1].strip())
    evidence = _with_accessibility("VoiceOver reads it in order; fine at the largest text size" + "x" * pad)
    r = run_ev(tmp_path, CLEAN_BODY + evidence, UI_FILES)
    assert r.returncode == 0, r.stdout
    r = run_ev(tmp_path, CLEAN_BODY + evidence.replace("size" + "x" * pad, "size" + "x" * (pad + 1)), UI_FILES)
    assert r.returncode == 1
    assert "Evidence section is" in r.stdout


def test_template_lists_the_accessibility_key():
    assert "- Accessibility:" in _TEMPLATE.read_text()


def test_ui_change_without_an_accessibility_line_fails(tmp_path):
    r = run_ev(tmp_path, CLEAN_BODY + _with_accessibility(None), UI_FILES)
    assert r.returncode == 1
    assert "missing the 'Accessibility:' line" in r.stdout
    assert "Palace/SignInLogic/ProblemDocument.swift" in r.stdout


@pytest.mark.parametrize("value", [
    "not applicable: logic only",
    "not run: no time",
    "none; nothing visible",
    "N/A",
    "-",
    "ok",
    "checked, all fine",
    "looks good to me overall",
    "`not applicable`: tooling",
    "VoiceOver was not checked here",
    "did not check color or contrast",
    "skipped VoiceOver, no time today",
    "largest text size untested for now",
    "haven't tried VoiceOver on this screen",
    "VoiceOver fine",
    "not run: no VoiceOver device here",
    "not applicable: only color constant renamed here",
    "n/a: color tokens only, no screen",
    "none; color asset rename only",
    "no UI changes, color only refactor",
])
def test_ui_change_with_a_skipped_or_vague_accessibility_line_fails(tmp_path, value):
    r = run_ev(tmp_path, CLEAN_BODY + _with_accessibility(value), UI_FILES)
    assert r.returncode == 1, (value, r.stdout)
    assert "Accessibility:' needs what was checked" in r.stdout


def test_ui_change_with_an_empty_accessibility_line_reports_empty(tmp_path):
    r = run_ev(tmp_path, CLEAN_BODY + _with_accessibility(""), UI_FILES)
    assert r.returncode == 1
    assert "Evidence 'Accessibility:' is empty" in r.stdout
    assert "needs what was checked" not in r.stdout


@pytest.mark.parametrize("value", [
    "VoiceOver reads the new button as 'Return book'; order unchanged",
    "largest text size (AX5): title wraps, nothing cut off",
    "Dynamic Type at AX3 and Increase Contrast: badge stays readable",
    "Reduce Motion on: the sheet fades instead of sliding",
    "accessibility audit on Settings: 0 new findings",
    "state is not shown by color alone; icon and text change too",
    "VoiceOver labels read; title not truncated, checked at AX5",
])
def test_ui_change_naming_what_was_checked_passes(tmp_path, value):
    r = run_ev(tmp_path, CLEAN_BODY + _with_accessibility(value), UI_FILES)
    assert r.returncode == 0, (value, r.stdout)


def test_locale_only_change_needs_an_accessibility_line(tmp_path):
    files = ["Palace/fr.lproj/Localizable.strings"]
    evidence = _with_simulator("switched to French; the borrow button shows Emprunter").replace(
        EVIDENCE.split("- Accessibility: ")[1].split("\n")[0], "not applicable: strings only")
    r = run_ev(tmp_path, CLEAN_BODY + evidence, files)
    assert r.returncode == 1
    assert "Accessibility:' needs what was checked" in r.stdout


def test_non_ui_product_change_may_leave_out_the_accessibility_line(tmp_path):
    r = run_ev(tmp_path, CLEAN_BODY + _with_accessibility(None), PRODUCT_FILES)
    assert r.returncode == 0, r.stdout


def test_non_ui_product_change_may_skip_accessibility_with_a_reason(tmp_path):
    r = run_ev(tmp_path, CLEAN_BODY + _with_accessibility("not applicable: parser only"), PRODUCT_FILES)
    assert r.returncode == 0, r.stdout


@pytest.mark.parametrize("value", ["not applicable", "not applicable:", "n/a"])
def test_non_ui_accessibility_skip_without_a_reason_fails(tmp_path, value):
    r = run_ev(tmp_path, CLEAN_BODY + _with_accessibility(value), PRODUCT_FILES)
    assert r.returncode == 1, (value, r.stdout)
    assert "needs a reason after it" in r.stdout


def test_tooling_change_may_skip_accessibility(tmp_path):
    r = run_ev(tmp_path, CLEAN_BODY + _with_accessibility("not applicable: CI scripts only"), TOOLING_FILES)
    assert r.returncode == 0, r.stdout


def test_workflow_step_fails_ui_pr_without_an_accessibility_line(tmp_path):
    r = _run_step(tmp_path, CLEAN_BODY + _with_accessibility(None), UI_FILES, CLEAN_DIFF)
    assert r.returncode == 1, r.stdout + r.stderr
    assert "missing the 'Accessibility:' line" in r.stdout


def test_evidence_limit_is_750_characters(tmp_path):
    lines = ("- Red first: x\n- Mutation: not run: tooling\n- Simulator: not applicable: tooling\n"
             "- Reviews: none\n- Known behavior kept: none\n- Accessibility: not applicable: ")
    for size, code in ((750, 0), (751, 1)):
        section = lines + "y" * (size - len(lines))
        assert len(countable(section)) == size
        r = run_ev(tmp_path, CLEAN_BODY + "\n## Evidence\n" + section + "\n", TOOLING_FILES)
        assert r.returncode == code, (size, r.stdout)


def test_non_ui_marked_up_skip_without_a_reason_fails(tmp_path):
    r = run_ev(tmp_path, CLEAN_BODY + _with_accessibility("`n/a`"), PRODUCT_FILES)
    assert r.returncode == 1
    assert "needs a reason after it" in r.stdout


def test_accessibility_line_inside_an_html_comment_does_not_count(tmp_path):
    evidence = _with_accessibility(None) + "\n<!-- - Accessibility: VoiceOver reads it in order -->\n"
    r = run_ev(tmp_path, CLEAN_BODY + evidence, UI_FILES)
    assert r.returncode == 1
    assert "missing the 'Accessibility:' line" in r.stdout


# --- Commits named in Evidence ------------------------------------------------

BASE_TIP = "5e" * 20
CODE_FIX = "2b3c4d5e6f708192a3b4c5d6e7f8091234567891"
BASE_MERGE = "3c4d5e6f708192a3b4c5d6e7f809123456789123"
FIRST = "0a1b2c3d4e5f60718293a4b5c6d7e8f901234567"


def _commits_file(tmp_path: Path, commits) -> Path:
    """commits: (sha, parents, files); files None for a merge."""
    lines = []
    for sha, parents, files in commits:
        lines.append(" ".join([sha] + parents))
        lines += [f"  {f}" for f in files or []]
    path = tmp_path / "commits.txt"
    path.write_text("\n".join(lines) + "\n")
    return path


def run_commits(tmp_path: Path, body: str, commits, files=PRODUCT_FILES):
    body_file = tmp_path / "body.md"
    body_file.write_text(body)
    (tmp_path / "files.txt").write_text("\n".join(files) + "\n")
    cmd = [sys.executable, str(_SCRIPT), "--title", CLEAN_TITLE, "--body-file", str(body_file),
           "--changed-files", str(tmp_path / "files.txt"),
           "--commits", str(_commits_file(tmp_path, commits))]
    return subprocess.run(cmd, capture_output=True, text=True, timeout=30,
                          env={k: v for k, v in os.environ.items() if k != "GITHUB_ACTIONS"})


def _reviewed_at(sha: str) -> str:
    return CLEAN_BODY + EVIDENCE.replace("approved at 1a2b3c4", f"approved at {sha}")


TWO_COMMITS = [(FIRST, [BASE_TIP], ["Palace/Network/TPPNetworkResponder.swift"]),
               (REVIEWED, [FIRST], ["PalaceTests/ProblemDocumentTests.swift"])]


def test_evidence_naming_a_commit_of_the_pr_passes(tmp_path):
    r = run_commits(tmp_path, _reviewed_at("1a2b3c4d5"), TWO_COMMITS)
    assert r.returncode == 0, r.stdout
    assert "warning" not in r.stdout


def test_evidence_naming_a_commit_outside_the_pr_fails(tmp_path):
    # A SHA from a superseded push, or from another PR's body, is not in the list.
    r = run_commits(tmp_path, _reviewed_at("e49d31661"), TWO_COMMITS)
    assert r.returncode == 1
    assert "'Reviews:' names commit e49d31661, which is not one of this PR's 2 commits" in r.stdout


def test_a_commit_named_on_another_evidence_line_is_matched_too(tmp_path):
    body = _reviewed_at("1a2b3c4").replace(
        "- Simulator: signed in", "- Simulator: built 9f8e7d6c5, signed in")
    r = run_commits(tmp_path, body, TWO_COMMITS)
    assert r.returncode == 1
    assert "'Simulator:' names commit 9f8e7d6c5" in r.stdout


@pytest.mark.parametrize("text", [
    "iPhone 16 Pro 4f2a1b3c-9d8e-4a7b-8c6d-5e4f3a2b1c0d",  # a simulator UDID
    "https://github.com/o/r/commit/9f8e7d6c5b4a",  # a link to another repository
    "decade feedface 1234567",  # words and numbers that are not commits
])
def test_text_that_is_not_a_commit_of_this_pr_is_not_matched(tmp_path, text):
    body = _reviewed_at("1a2b3c4").replace("- Simulator: signed in", f"- Simulator: {text}, signed in")
    r = run_commits(tmp_path, body, TWO_COMMITS)
    assert r.returncode == 0, r.stdout


def test_a_code_commit_after_the_reviewed_commit_warns_and_names_its_files(tmp_path):
    commits = TWO_COMMITS + [(CODE_FIX, [REVIEWED], ["Palace/Network/TPPNetworkExecutor.swift"])]
    r = run_commits(tmp_path, _reviewed_at("1a2b3c4"), commits)
    assert r.returncode == 0, r.stdout
    assert ("warning: 1 commit(s) after the reviewed commit 1a2b3c4d5 change "
            "Palace/Network/TPPNetworkExecutor.swift") in r.stdout


def test_a_merge_of_the_base_branch_after_the_reviewed_commit_does_not_warn(tmp_path):
    # The merge's second parent is a base-branch commit, which is not in the PR's list.
    commits = TWO_COMMITS + [(BASE_MERGE, [REVIEWED, BASE_TIP], None)]
    r = run_commits(tmp_path, _reviewed_at("1a2b3c4"), commits)
    assert r.returncode == 0, r.stdout
    assert "warning" not in r.stdout


def test_a_code_commit_after_a_base_merge_still_warns(tmp_path):
    commits = TWO_COMMITS + [(BASE_MERGE, [REVIEWED, BASE_TIP], None),
                             (CODE_FIX, [BASE_MERGE], ["Palace/Network/TPPNetworkExecutor.swift"])]
    r = run_commits(tmp_path, _reviewed_at("1a2b3c4"), commits)
    assert "warning: 1 commit(s) after the reviewed commit 1a2b3c4d5" in r.stdout


def test_commits_before_the_reviewed_commit_do_not_warn(tmp_path):
    r = run_commits(tmp_path, _reviewed_at("1a2b3c4"),
                    TWO_COMMITS[:1] + [(REVIEWED, [FIRST], ["Palace/Network/TPPNetworkExecutor.swift"])])
    assert "warning" not in r.stdout


def test_a_sha_list_without_parents_still_matches_cited_commits(tmp_path):
    commits = [(FIRST, [], None), (REVIEWED, [], None)]
    assert run_commits(tmp_path, _reviewed_at("1a2b3c4"), commits).returncode == 0
    assert run_commits(tmp_path, _reviewed_at("e49d31661"), commits).returncode == 1


# A fixed date makes the scratch repository's SHAs the same on every run. With
# this date the reviewed commit's first 9 characters are all digits, which the
# checker does not read as a commit, so the test must cite the full SHA.
_FIXED_GIT_DATE = "1700000010 +0000"


def _git(repo: Path, *args: str) -> str:
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
           "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com",
           "GIT_AUTHOR_DATE": _FIXED_GIT_DATE, "GIT_COMMITTER_DATE": _FIXED_GIT_DATE}
    return subprocess.run(["git", "-c", "commit.gpgsign=false", "-C", str(repo), *args],
                          capture_output=True, text=True, check=True, env=env).stdout.strip()


def test_git_range_reads_the_commits_from_local_history(tmp_path):
    repo = tmp_path / "repo"
    repo.mkdir()
    _git(repo, "init", "-q", "-b", "develop")
    (repo / "a.txt").write_text("a")
    _git(repo, "add", "a.txt")
    _git(repo, "commit", "-qm", "base")
    _git(repo, "checkout", "-qb", "feature")
    (repo / "b.swift").write_text("b")
    _git(repo, "add", "b.swift")
    _git(repo, "commit", "-qm", "reviewed")
    reviewed = _git(repo, "rev-parse", "HEAD")
    _git(repo, "checkout", "-q", "develop")
    (repo / "c.txt").write_text("c")
    _git(repo, "add", "c.txt")
    _git(repo, "commit", "-qm", "base moves")
    _git(repo, "checkout", "-q", "feature")
    _git(repo, "merge", "-q", "--no-edit", "develop")
    body_file = tmp_path / "body.md"
    body_file.write_text(_reviewed_at(reviewed))

    def run_range():
        return subprocess.run([sys.executable, str(_SCRIPT), "--title", CLEAN_TITLE, "--body-file",
                               str(body_file), "--git-range", "develop..feature"], cwd=repo,
                              capture_output=True, text=True, timeout=30)

    r = run_range()
    assert r.returncode == 0, r.stdout + r.stderr
    assert "warning" not in r.stdout
    (repo / "b.swift").write_text("b2")
    _git(repo, "commit", "-qam", "after review")
    r = run_range()
    assert r.returncode == 0, r.stdout + r.stderr
    assert f"after the reviewed commit {reviewed[:9]} change b.swift" in r.stdout


def test_workflow_step_fails_evidence_naming_a_commit_outside_the_pr(tmp_path):
    body = CLEAN_BODY + EVIDENCE.replace("approved at 1a2b3c4", "approved at 77c0f2394")
    r = _run_step(tmp_path, body, PRODUCT_FILES, CLEAN_DIFF)
    assert r.returncode == 1, r.stdout + r.stderr
    assert "names commit 77c0f2394, which is not one of this PR's 1 commits" in r.stdout


def test_workflow_step_warns_on_a_code_commit_after_the_review(tmp_path):
    commits = STEP_COMMITS + [(CODE_FIX, [REVIEWED], ["Palace/Network/TPPNetworkExecutor.swift"])]
    r = _run_step(tmp_path, CLEAN_BODY + EVIDENCE, PRODUCT_FILES, CLEAN_DIFF, commits=commits)
    assert r.returncode == 0, r.stdout + r.stderr
    assert ("::warning::1 commit(s) after the reviewed commit 1a2b3c4d5 change "
            "Palace/Network/TPPNetworkExecutor.swift") in r.stdout


def test_workflow_step_does_not_warn_after_a_base_merge(tmp_path):
    commits = STEP_COMMITS + [(BASE_MERGE, [REVIEWED, BASE_TIP], [])]
    r = _run_step(tmp_path, CLEAN_BODY + EVIDENCE, PRODUCT_FILES, CLEAN_DIFF, commits=commits)
    assert r.returncode == 0, r.stdout + r.stderr
    assert "warning" not in r.stdout


def test_workflow_step_still_checks_when_the_commits_are_refused(tmp_path):
    body = CLEAN_BODY + EVIDENCE.replace("approved at 1a2b3c4", "approved at 77c0f2394")
    r = _run_step(tmp_path, body, PRODUCT_FILES, CLEAN_DIFF, commits_fail=True)
    assert r.returncode == 0, r.stdout + r.stderr
    assert "::warning::could not list the PR's commits" in r.stdout


def test_a_red_first_line_may_name_the_base_commit_the_pr_starts_from(tmp_path):
    body = _reviewed_at("1a2b3c4").replace(
        "- Red first: ProblemDocumentTests.testShowTitleFalse_DropsTitle",
        f"- Red first: ProblemDocumentTests failed on {BASE_TIP[:9]} before the fix")
    r = run_commits(tmp_path, body, TWO_COMMITS)
    assert r.returncode == 0, r.stdout


def test_both_ends_of_a_commit_range_are_matched(tmp_path):
    body = _reviewed_at("1a2b3c4").replace(
        "- Simulator: signed in", f"- Simulator: built {FIRST[:9]}..9f8e7d6c5, signed in")
    r = run_commits(tmp_path, body, TWO_COMMITS)
    assert r.returncode == 1
    assert "names commit 9f8e7d6c5" in r.stdout


def test_an_unknown_commit_only_warns_when_the_pr_moves_a_submodule(tmp_path):
    # The named commit may be in the submodule, whose history the check does not read.
    r = run_commits(tmp_path, _reviewed_at("b9e4252"), TWO_COMMITS,
                    files=PRODUCT_FILES + ["ios-audiobooktoolkit"])
    assert r.returncode == 0, r.stdout
    assert "warning: Evidence 'Reviews:' names commit b9e4252" in r.stdout
    assert "ios-audiobooktoolkit" in r.stdout


def test_a_merge_of_two_pr_lines_after_the_review_does_not_warn(tmp_path):
    side = "4d5e6f708192a3b4c5d6e7f80912345678912345"
    commits = [(FIRST, [BASE_TIP], ["a.swift"]), (side, [FIRST], ["b.swift"]),
               (REVIEWED, [FIRST], ["c.swift"]), (BASE_MERGE, [REVIEWED, side], None)]
    r = run_commits(tmp_path, _reviewed_at("1a2b3c4"), commits)
    # The side commit is not after the reviewed one; the merge itself does not count.
    assert "warning" not in r.stdout, r.stdout


def test_workflow_step_reads_paths_for_the_newest_30_commits_only(tmp_path):
    shas = [f"{i:02d}" + "ab" * 19 for i in range(35)]
    commits = [(shas[0], [BASE_TIP], ["Palace/A.swift"])] + [
        (shas[i], [shas[i - 1]], [f"Palace/F{i}.swift"]) for i in range(1, 35)]
    body = CLEAN_BODY + EVIDENCE.replace("approved at 1a2b3c4", f"approved at {shas[0][:9]}")
    r = _run_step(tmp_path, body, PRODUCT_FILES, CLEAN_DIFF, commits=commits)
    calls_ok = "unexpected gh call" not in r.stderr
    assert r.returncode == 0 and calls_ok, r.stdout + r.stderr
    assert "34 commit(s) after the reviewed commit" in r.stdout
    # Commits 1-4 are older than the newest 30, so their paths are not read.
    assert "change Palace/F5.swift," in r.stdout and "Palace/F4.swift" not in r.stdout


def test_workflow_checks_out_gitmodules_for_the_submodule_paths():
    _, job, _ = _hygiene_step()
    assert ".gitmodules" in job["steps"][0]["with"]["sparse-checkout"]


def test_the_release_closing_issues_section_does_not_count_toward_length():
    """scripts/release-closing-issues.py appends one visible "Closes #N" line per
    issue to a release PR; a long list must not fail the length limit."""
    section = ("<!-- release-closing-issues:start -->\n### Issues fixed on develop\n"
               + "\n".join(f"Closes #{n} (from #{n + 1})" for n in range(100))
               + "\n<!-- release-closing-issues:end -->\n")
    assert countable("Release 3.5.0\n\n" + section) == "Release 3.5.0"


def test_text_outside_the_closing_section_still_counts():
    body = ("Intro\n<!-- release-closing-issues:start -->\nCloses #1 (from #2)\n"
            "<!-- release-closing-issues:end -->\nOutro")
    counted = countable(body)
    assert "Closes" not in counted
    assert counted.startswith("Intro") and counted.endswith("Outro")


def test_prose_wrapped_in_the_closing_markers_still_counts():
    prose = "A long paragraph the author wrote. " * 50
    body = ("Release\n<!-- release-closing-issues:start -->\nCloses #1 (from #2)\n"
            f"{prose}\n<!-- release-closing-issues:end -->")
    assert prose.strip() in countable(body)
    assert "Closes #1" not in countable(body)
