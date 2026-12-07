"""Tests for scripts/jira_qa_comment.py.

The PR workflows keep one "Ready for QA" comment per ticket and edit it in
place. These tests pin which comment they may edit, when they may move a
ticket's status, and what the comment says across several PRs and a merge.
"""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent.parent
SCRIPT = REPO_ROOT / "scripts" / "jira_qa_comment.py"
sys.path.insert(0, str(REPO_ROOT / "scripts"))

import jira_qa_comment as qa  # noqa: E402

ME = "acct-me"
OTHER = "acct-other"


def heading(text, level=3):
    return {"type": "heading", "attrs": {"level": level}, "content": [{"type": "text", "text": text}]}


def para(text):
    return {"type": "paragraph", "content": [{"type": "text", "text": text}]}


def comment(cid, nodes, author=ME, created="2026-12-01T10:00:00.000+0000"):
    return {
        "id": cid,
        "author": {"accountId": author},
        "created": created,
        "body": {"type": "doc", "version": 1, "content": nodes},
    }


def texts(adf):
    """All text of an ADF document, one entry per paragraph, heading or list item."""
    out = []

    def walk(node):
        if node.get("type") in ("paragraph", "heading"):
            out.append("".join(c.get("text", "") for c in node.get("content", [])))
            return
        for child in node.get("content", []) or []:
            walk(child)

    walk(adf)
    return out


PR_BODY = """## What
Speak the **target** of a cross-chapter link, so a VoiceOver user hears where it goes.

## Why
Links said "1 Link". PP-5669.

## How verified
- `EndnoteSpeechTests`: the link speaks its target chapter

## Evidence
- Red first: EndnoteSpeechTests failed before the change
- Simulator: open Nona Vincent, tap footnote 1, VoiceOver says "Footnote 1, chapter 3"; full criteria: QA pass after merge
- Accessibility: VoiceOver labels checked
"""


# --- Which comment the workflow may edit ---------------------------------------


def test_select_skips_older_hand_written_comment_that_mentions_ready_for_qa():
    # A phrase match is not ownership: only our own titled comment may be edited.
    hand = comment("100", [para("Ready for QA once the device check is done, see notes.")])
    merged = comment("101", [para("Merged to develop."), para("Ready for QA — use the steps above.")])
    ours = comment("102", [heading("Ready for QA"), para("x")], created="2026-12-02T10:00:00.000+0000")
    assert qa.select_comment([hand, merged, ours], "Ready for QA", ME) == "102"


def test_select_ignores_heading_comment_written_by_another_account():
    theirs = comment("200", [heading("Ready for QA")], author=OTHER)
    assert qa.select_comment([theirs], "Ready for QA", ME) is None


def test_select_returns_none_when_only_phrase_matches_exist():
    hand = comment("300", [para("Ready for QA")])
    assert qa.select_comment([hand], "Ready for QA", ME) is None


def test_select_accepts_the_earlier_emoji_heading():
    legacy = comment("400", [heading("✅ Ready for QA"), heading("What changed", 4)])
    assert qa.select_comment([legacy], "Ready for QA", ME) == "400"


def test_select_takes_the_newest_when_two_own_comments_exist():
    a = comment("500", [heading("Ready for QA")], created="2026-12-01T10:00:00.000+0000")
    b = comment("501", [heading("Ready for QA")], created="2026-12-03T10:00:00.000+0000")
    assert qa.select_comment([b, a], "Ready for QA", ME) == "501"


def test_select_rejects_heading_with_extra_words():
    near = comment("600", [heading("Ready for QA after the release")])
    assert qa.select_comment([near], "Ready for QA", ME) is None


# --- When a status may move ---------------------------------------------------------

CODE_REVIEW_FROM = ["To Do", "In Progress"]
QA_REVIEW_FROM = ["In Progress", "Code Review"]


@pytest.mark.parametrize("current", ["QA/Review", "Done", "Closed", "Ready to Deploy"])
def test_pr_open_does_not_move_a_ticket_back_to_code_review(current):
    assert qa.transition_decision(current, "Code Review", CODE_REVIEW_FROM) == "skip"


@pytest.mark.parametrize("current", ["To Do", "In Progress", "in progress"])
def test_pr_open_moves_to_code_review_from_to_do_or_in_progress(current):
    assert qa.transition_decision(current, "Code Review", CODE_REVIEW_FROM) == "move"


def test_same_status_is_not_a_transition():
    assert qa.transition_decision("QA/Review", "QA/Review", QA_REVIEW_FROM) == "already"
    assert qa.transition_decision("Code Review", "Code Review", []) == "already"


@pytest.mark.parametrize("current,expected", [
    ("Code Review", "move"), ("In Progress", "move"), ("Done", "skip"), ("To Do", "skip"),
])
def test_merge_moves_to_qa_review_only_from_in_progress_or_code_review(current, expected):
    assert qa.transition_decision(current, "QA/Review", QA_REVIEW_FROM) == expected


def test_unknown_status_with_a_guard_does_not_move():
    assert qa.transition_decision("", "Code Review", CODE_REVIEW_FROM) == "skip"


def test_no_guard_moves_from_any_other_status():
    assert qa.transition_decision("QA/Review", "Done", []) == "move"


# --- What the comment says ----------------------------------------------------------


def test_open_comment_uses_what_and_simulator_line_not_test_names():
    adf = qa.update(None, pr=2048, title="PP-5669: Speak the target of a cross-chapter link",
                    state="open", body=PR_BODY, date="7 Dec")
    lines = texts(adf)
    assert lines[0] == "Ready for QA"
    assert "Speak the target of a cross-chapter link, so a VoiceOver user hears where it goes." in lines
    assert 'open Nona Vincent, tap footnote 1, VoiceOver says "Footnote 1, chapter 3"' in lines
    assert "#2048 Speak the target of a cross-chapter link — in review" in lines
    assert "Build: not merged yet." in lines
    joined = "\n".join(lines)
    assert "EndnoteSpeechTests" not in joined
    assert "Links said" not in joined  # Why is not copied
    assert "full criteria" not in joined


def test_simulator_not_applicable_says_nothing_to_check_by_hand():
    body = "## What\nShard the CI tests.\n\n## Evidence\n- Simulator: not applicable: CI only\n"
    adf = qa.update(None, pr=10, title="Shard CI", state="open", body=body, date="7 Dec")
    assert qa.NO_PATRON_CHANGE in texts(adf)


def test_missing_simulator_line_points_at_acceptance_criteria():
    body = "## What\nFix it.\n"
    adf = qa.update(None, pr=11, title="Fix", state="open", body=body, date="7 Dec")
    assert qa.FOLLOW_CRITERIA in texts(adf)


def test_second_pr_keeps_the_first_pr_line_and_text():
    first = qa.update(None, pr=1932, title="Label footnotes for VoiceOver", state="open",
                      body="## What\nFootnotes have labels.\n", date="1 Dec")
    first = qa.update(first, pr=1932, title="Label footnotes for VoiceOver", state="merged",
                      body="## What\nFootnotes have labels.\n", date="2 Dec", base="develop",
                      uploaded=False, version="3.5.0", build="523")
    second = qa.update(first, pr=2048, title="Speak the target of a cross-chapter link",
                       state="open", body=PR_BODY, date="7 Dec")
    lines = texts(second)
    assert "#1932 Label footnotes for VoiceOver — merged 2 Dec" in lines
    assert "#2048 Speak the target of a cross-chapter link — in review" in lines
    assert "#1932: Footnotes have labels." in lines
    assert any(l.startswith("#2048: Speak the target") for l in lines)
    # The build line from the first merge stays while the second PR is open.
    assert any(l.startswith("Build: on develop.") for l in lines)


def test_rerun_for_the_same_pr_replaces_its_line_without_duplicates():
    a = qa.update(None, pr=5, title="T", state="open", body="## What\nOne.\n", date="1 Dec")
    b = qa.update(a, pr=5, title="T", state="open", body="## What\nTwo.\n", date="2 Dec")
    lines = texts(b)
    assert lines.count("#5 T — in review") == 1
    assert "Two." in lines and "One." not in lines


def test_merge_to_develop_without_upload_names_develop_and_next_testflight_build():
    a = qa.update(None, pr=7, title="T", state="open", body=PR_BODY, date="1 Dec")
    b = qa.update(a, pr=7, title="T", state="merged", body=PR_BODY, date="2 Dec",
                  base="develop", uploaded=False, version="3.5.0", build="523")
    lines = texts(b)
    assert "#7 T — merged 2 Dec" in lines
    build = [l for l in lines if l.startswith("Build:")]
    assert build == ["Build: on develop. Automated QA checks the develop build. For a hands-on "
                     "check, use the next TestFlight build after 3.5.0 (523)."]
    assert "Hold QA" not in "\n".join(lines)


def test_merge_with_upload_names_the_testflight_build():
    b = qa.update(None, pr=8, title="T", state="merged", body=PR_BODY, date="2 Dec",
                  base="develop", uploaded=True, version="3.5.0", build="524")
    assert "Build: in TestFlight 3.5.0 (524)." in texts(b)


def test_merge_of_ci_only_change_leaves_out_testflight_sentence():
    body = "## What\nShard the CI tests.\n\n## Evidence\n- Simulator: not applicable: CI only\n"
    b = qa.update(None, pr=9, title="T", state="merged", body=body, date="2 Dec",
                  base="develop", uploaded=False, version="3.5.0", build="523")
    assert "Build: on develop." in texts(b)
    assert "TestFlight" not in "\n".join(texts(b))


def test_feature_pr_merge_marks_sub_pr_lines_and_does_not_copy_feature_text():
    sub = qa.update(None, pr=1980, title="Add test selection", state="open",
                    body="## What\nPick tests by changed files.\n", date="1 Dec")
    merged = qa.update(sub, pr=1989, title="PP-5673: Add test selection to CI", state="merged",
                       body="## What\nThe whole feature.\n", date="3 Dec", base="develop",
                       uploaded=False, version="3.5.0", build="523", feature_pr=True)
    lines = texts(merged)
    assert "#1980 Add test selection — merged 3 Dec with #1989" in lines
    assert "The whole feature." not in lines
    assert not any("Add test selection to CI" in l for l in lines)


def test_feature_pr_merge_without_an_earlier_comment_names_only_the_number():
    merged = qa.update(None, pr=1989, title="PP-5673: Add test selection to CI", state="merged",
                       body="## What\nThe whole feature.\n", date="3 Dec", base="develop",
                       uploaded=False, version="3.5.0", build="523", feature_pr=True)
    lines = texts(merged)
    assert "#1989 — merged 3 Dec" in lines
    assert "The whole feature." not in lines


def test_legacy_comment_is_rebuilt_without_test_name_list():
    legacy = {"type": "doc", "version": 1, "content": [
        heading("✅ Ready for QA"), heading("What changed", 4), para("Old text"),
        heading("How to verify (QA)", 4), para("FooTests: asserts bar"),
        heading("Build/commit (traceability)", 4), para("Commit: abc"),
    ]}
    adf = qa.update(legacy, pr=12, title="T", state="open", body=PR_BODY, date="7 Dec")
    joined = "\n".join(texts(adf))
    assert "FooTests" not in joined and "Commit: abc" not in joined
    assert texts(adf)[0] == "Ready for QA"


def test_title_keys_are_removed_from_the_change_line():
    assert qa.clean_title("PP-5669: Speak the target") == "Speak the target"
    assert qa.clean_title("Speak the target (PP-5669)") == "Speak the target"
    assert qa.clean_title("Speak the target — PP-5669") == "Speak the target"


# --- Command line, as the shell script calls it --------------------------------------


def run_cli(*args, stdin=""):
    return subprocess.run([sys.executable, str(SCRIPT), *args], input=stdin,
                          capture_output=True, text=True)


def test_cli_select_prints_only_the_own_comment_id():
    payload = {"comments": [
        comment("100", [para("Ready for QA once checked.")]),
        comment("102", [heading("Ready for QA")]),
    ]}
    r = run_cli("select", "--title", "Ready for QA", "--account", ME, stdin=json.dumps(payload))
    assert r.returncode == 0, r.stderr
    assert r.stdout.strip() == "102"


def test_cli_transition_decision():
    r = run_cli("transition-decision", "--current", "QA/Review", "--target", "Code Review",
                "--only-from", "To Do|In Progress")
    assert r.stdout.strip() == "skip"


def test_cli_render_wraps_body_for_the_rest_api(tmp_path):
    body = tmp_path / "body.md"
    body.write_text(PR_BODY)
    r = run_cli("render", "--pr", "2048", "--title", "T", "--state", "open",
                "--body-file", str(body), "--date", "7 Dec")
    assert r.returncode == 0, r.stderr
    doc = json.loads(r.stdout)["body"]
    assert doc["type"] == "doc" and texts(doc)[0] == "Ready for QA"


def test_title_with_a_dash_survives_a_second_run():
    a = qa.update(None, pr=3, title="Fix A — and B", state="open", body="## What\nX.\n", date="1 Dec")
    b = qa.update(a, pr=3, title="Fix A — and B", state="merged", body="## What\nX.\n", date="2 Dec",
                  base="develop", version="3.5.0", build="523")
    assert "#3 Fix A — and B — merged 2 Dec" in texts(b)


def test_text_of_the_second_pr_stays_with_it_when_the_first_had_none():
    a = qa.update(None, pr=1, title="A", state="open", body="no sections", date="1 Dec")
    b = qa.update(a, pr=2, title="B", state="open", body="## What\nB text.\n", date="2 Dec")
    c = qa.update(b, pr=1, title="A", state="merged", body="no sections", date="3 Dec",
                  base="develop", version="3.5.0", build="523")
    assert "#2: B text." in texts(c)


def test_feature_pr_that_was_open_on_the_ticket_is_marked_merged_not_merged_with_itself():
    opened = qa.update(None, pr=1989, title="Add test selection to CI", state="open",
                       body="## What\nThe whole feature.\n", date="1 Dec")
    merged = qa.update(opened, pr=1989, title="Add test selection to CI", state="merged",
                       body="## What\nThe whole feature.\n", date="3 Dec", base="develop",
                       version="3.5.0", build="523", feature_pr=True)
    lines = texts(merged)
    assert "#1989 Add test selection to CI — merged 3 Dec" in lines
    assert not any("with #1989" in l for l in lines)


def test_simulator_not_run_points_at_acceptance_criteria():
    body = "## What\nFix.\n\n## Evidence\n- Simulator: not run: no test library\n"
    assert qa.how_to_check(body) == qa.FOLLOW_CRITERIA


def test_merge_to_main_names_the_release_build():
    b = qa.update(None, pr=4, title="T", state="merged", body=PR_BODY, date="2 Dec",
                  base="main", uploaded=False, version="3.5.0", build="530")
    assert "Build: in TestFlight 3.5.0 (530)." in texts(b)


def test_long_what_text_is_cut_to_the_limit():
    body = "## What\n" + "word " * 300 + "\n"
    text = qa.what_changed(body)
    assert len(text) == qa.MAX_ENTRY and text.endswith("…")
