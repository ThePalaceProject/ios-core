#!/usr/bin/env python3
"""Build and find the one "Ready for QA" comment the PR workflows keep on a ticket.

Each ticket has at most one comment from the PR workflows. It is found by its
first node (a heading that reads exactly "Ready for QA") and by its author (the
account the workflows post as), never by a phrase anywhere in the text, so a
comment a person wrote is never overwritten. Every PR for the ticket edits that
comment: it keeps one line per PR and the plain-language text of each.

"How to check" comes from the PR's `Simulator:` Evidence line, which holds the
in-app steps. The "How verified" section lists tests, which a tester cannot run.

Subcommands (used by scripts/jira-integration.sh):
  select --title T --account ID          comments JSON on stdin; prints the id or nothing
  transition-decision --current S --target T [--only-from "A|B"]
                                         prints move, already or skip
  render --pr N --title T --state open|merged [--existing FILE] [--body-file FILE]
         [--base B] [--uploaded true|false] [--version V] [--build N]
         [--feature-pr] [--date "7 Dec"]  prints the REST payload {"body": <ADF>}
"""

from __future__ import annotations

import argparse
import datetime as _dt
import json
import re
import sys
from typing import Optional

TITLE = "Ready for QA"
NO_PATRON_CHANGE = "No patron-facing change. Nothing to check by hand."
FOLLOW_CRITERIA = "Follow the acceptance criteria in the description."
NOT_MERGED = "Build: not merged yet."
MAX_ENTRY = 500

_SECTION_WHAT = "What changed"
_SECTION_HOW = "How to check"
_SECTION_CHANGES = "Changes"


# --- Finding the comment ---------------------------------------------------------------


def _node_text(node: dict) -> str:
    if "text" in node:
        return node.get("text") or ""
    return "".join(_node_text(c) for c in node.get("content", []) or [])


def _heading_title(text: str) -> str:
    # Earlier versions of the workflow put a check-mark emoji before the title.
    return text.replace("✅", "").strip()


def is_own_comment(comment: dict, title: str, account_id: str) -> bool:
    if (comment.get("author") or {}).get("accountId") != account_id:
        return False
    content = ((comment.get("body") or {}).get("content")) or []
    if not content or content[0].get("type") != "heading":
        return False
    return _heading_title(_node_text(content[0])) == title


def select_comment(comments: list, title: str, account_id: str) -> Optional[str]:
    """The newest comment that is ours and titled `title`, or None."""
    own = [c for c in comments if is_own_comment(c, title, account_id)]
    if not own:
        return None
    own.sort(key=lambda c: c.get("created") or "")
    return str(own[-1]["id"])


# --- Status moves ----------------------------------------------------------------------


def transition_decision(current: str, target: str, only_from: list) -> str:
    """'already' when the ticket is in `target`, 'skip' when a guard blocks, else 'move'.

    A ticket may only move forward: the PR-open workflow must not pull a ticket
    out of QA/Review or Done when a follow-up PR opens.
    """
    cur = (current or "").strip().lower()
    if cur and cur == target.strip().lower():
        return "already"
    allowed = [s.strip().lower() for s in only_from if s.strip()]
    if allowed and cur not in allowed:
        return "skip"
    return "move"


# --- Reading the PR body ---------------------------------------------------------------


def _strip_markup(text: str) -> str:
    text = re.sub(r"<!--.*?-->", "", text, flags=re.DOTALL)
    text = re.sub(r"[*`~]+", "", text)
    text = re.sub(r"^\s*#{1,6}\s+", "", text, flags=re.MULTILINE)
    text = re.sub(r"^\s*[-*•]\s+", "", text, flags=re.MULTILINE)
    text = re.sub(r"\s+", " ", text).strip()
    if len(text) > MAX_ENTRY:
        text = text[: MAX_ENTRY - 1].rstrip() + "…"
    return text


def _section(body: str, name: str) -> str:
    body = re.sub(r"<!--.*?-->", "", body, flags=re.DOTALL)
    m = re.search(r"^##\s*" + re.escape(name) + r"\s*\n(.*?)(?=^##\s|\Z)", body,
                  flags=re.DOTALL | re.MULTILINE)
    return m.group(1).strip() if m else ""


def what_changed(body: str) -> str:
    return _strip_markup(_section(body, "What"))


def how_to_check(body: str) -> str:
    body = re.sub(r"<!--.*?-->", "", body or "", flags=re.DOTALL)
    m = re.search(r"^\s*[-*]?\s*\**Simulator\**\s*:\**\s*(.*)$", body, flags=re.MULTILINE)
    line = m.group(1).strip() if m else ""
    if not line:
        return FOLLOW_CRITERIA
    lowered = line.lower()
    if lowered.startswith(("not applicable", "none")):
        return NO_PATRON_CHANGE
    if lowered.startswith("not run"):
        return FOLLOW_CRITERIA
    # The QA pass is the next step for every ticket; the reader does not need it here.
    line = re.sub(r"[;,.]?\s*full criteria\s*:.*$", "", line, flags=re.IGNORECASE)
    return _strip_markup(line) or FOLLOW_CRITERIA


def clean_title(title: str) -> str:
    t = title or ""
    t = re.sub(r"^\s*(?:PP-\d+\s*[:,]?\s*)+", "", t)
    t = re.sub(r"\s*\((?:PP-\d+[,\s]*)+\)\s*$", "", t)
    t = re.sub(r"\s*[-—:]\s*PP-\d+\s*$", "", t)
    return t.strip()


# --- The comment's own structure --------------------------------------------------------


class State:
    def __init__(self) -> None:
        self.what: dict = {}      # PR number -> text
        self.how: dict = {}       # PR number -> text
        self.changes: dict = {}   # PR number -> (title, status)
        self.build: str = ""


_CHANGE_LINE = re.compile(r"^#(\d+)(?:\s+(.*))?\s+—\s+(.*)$")
_KEYED = re.compile(r"^#(\d+):\s*(.*)$")


def parse(adf: Optional[dict]) -> State:
    state = State()
    if not adf:
        return state
    content = adf.get("content") or []
    headings = [_heading_title(_node_text(n)) for n in content if n.get("type") == "heading"]
    if _SECTION_CHANGES not in headings:
        # An earlier format (test names, commit block, no PR lines): rebuild from scratch.
        return state

    section = None
    loose = {_SECTION_WHAT: [], _SECTION_HOW: []}
    for node in content:
        kind = node.get("type")
        if kind == "heading":
            section = _heading_title(_node_text(node))
            continue
        items = []
        if kind in ("bulletList", "orderedList"):
            items = [_node_text(li).strip() for li in node.get("content", []) or []]
        else:
            items = [_node_text(node).strip()]
        for text in items:
            if not text:
                continue
            if text.startswith("Build:"):
                state.build = text
                continue
            if section == _SECTION_CHANGES:
                m = _CHANGE_LINE.match(text)
                if m:
                    state.changes[int(m.group(1))] = ((m.group(2) or "").strip(), m.group(3).strip())
            elif section in (_SECTION_WHAT, _SECTION_HOW):
                m = _KEYED.match(text)
                target = state.what if section == _SECTION_WHAT else state.how
                if m:
                    target[int(m.group(1))] = m.group(2).strip()
                else:
                    loose[section].append(text)
    # With one PR the entries carry no "#N:" prefix; they belong to the first PR.
    first = min(state.changes) if state.changes else None
    if first is not None:
        for section, target in ((_SECTION_WHAT, state.what), (_SECTION_HOW, state.how)):
            if loose[section] and first not in target:
                target[first] = " ".join(loose[section])
    return state


def _text(text: str) -> dict:
    return {"type": "text", "text": text}


def _heading(text: str, level: int) -> dict:
    return {"type": "heading", "attrs": {"level": level}, "content": [_text(text)]}


def _para(text: str) -> dict:
    return {"type": "paragraph", "content": [_text(text)]}


def _entries(entries: dict, several_prs: bool) -> list:
    keys = sorted(entries)
    if not several_prs and len(keys) == 1:
        return [_para(entries[keys[0]])]
    return [_para(f"#{k}: {entries[k]}") for k in keys]


def render(state: State) -> dict:
    several = len(state.changes) > 1
    nodes = [_heading(TITLE, 3)]
    if state.what:
        nodes += [_heading(_SECTION_WHAT, 4)] + _entries(state.what, several)
    nodes.append(_heading(_SECTION_HOW, 4))
    nodes += _entries(state.how, several) if state.how else [_para(FOLLOW_CRITERIA)]
    if state.changes:
        items = []
        for pr in sorted(state.changes):
            title, status = state.changes[pr]
            label = f"#{pr} {title}" if title else f"#{pr}"
            items.append({"type": "listItem", "content": [_para(f"{label} — {status}")]})
        nodes += [_heading(_SECTION_CHANGES, 4), {"type": "bulletList", "content": items}]
    nodes.append(_para(state.build or NOT_MERGED))
    return {"type": "doc", "version": 1, "content": nodes}


def _build_line(state: State, base: str, uploaded: bool, version: str, build: str) -> str:
    if uploaded or base == "main":
        return f"Build: in TestFlight {version} ({build})."
    patron_facing = not state.how or any(v != NO_PATRON_CHANGE for v in state.how.values())
    if not patron_facing:
        return f"Build: on {base}."
    return (f"Build: on {base}. Automated QA checks the {base} build. For a hands-on check, "
            f"use the next TestFlight build after {version} ({build}).")


def update(existing: Optional[dict], *, pr: int, title: str, state: str, body: str,
           date: str, base: str = "develop", uploaded: bool = False, version: str = "",
           build: str = "", feature_pr: bool = False) -> dict:
    s = parse(existing)
    if feature_pr:
        # The feature PR's text describes the whole story, not this ticket's part.
        in_review = [k for k, (_, st) in s.changes.items() if st == "in review" and k != pr]
        for k in in_review:
            t, _ = s.changes[k]
            s.changes[k] = (t, f"merged {date} with #{pr}")
        if pr in s.changes:
            s.changes[pr] = (s.changes[pr][0], f"merged {date}")
        elif not in_review:
            s.changes[pr] = ("", f"merged {date}")
    else:
        what = what_changed(body)
        if what:
            s.what[pr] = what
        s.how[pr] = how_to_check(body)
        status = "in review" if state == "open" else f"merged {date}"
        s.changes[pr] = (clean_title(title), status)
    if state == "merged":
        s.build = _build_line(s, base, uploaded, version, build)
    return render(s)


# --- Command line ---------------------------------------------------------------------


def _today() -> str:
    d = _dt.datetime.now(_dt.timezone.utc)
    return f"{d.day} {d:%b}"


def main(argv: list) -> int:
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = p.add_subparsers(dest="cmd", required=True)

    sel = sub.add_parser("select")
    sel.add_argument("--title", default=TITLE)
    sel.add_argument("--account", required=True)

    td = sub.add_parser("transition-decision")
    td.add_argument("--current", default="")
    td.add_argument("--target", required=True)
    td.add_argument("--only-from", default="")

    r = sub.add_parser("render")
    r.add_argument("--pr", type=int, required=True)
    r.add_argument("--title", default="")
    r.add_argument("--state", choices=["open", "merged"], required=True)
    r.add_argument("--existing")
    r.add_argument("--body-file")
    r.add_argument("--base", default="develop")
    r.add_argument("--uploaded", default="false")
    r.add_argument("--version", default="")
    r.add_argument("--build", default="")
    r.add_argument("--feature-pr", action="store_true")
    r.add_argument("--date")

    a = p.parse_args(argv)
    if a.cmd == "select":
        data = json.load(sys.stdin)
        found = select_comment(data.get("comments", []), a.title, a.account)
        if found:
            print(found)
        return 0
    if a.cmd == "transition-decision":
        print(transition_decision(a.current, a.target, a.only_from.split("|")))
        return 0

    existing = None
    if a.existing:
        with open(a.existing, encoding="utf-8") as f:
            raw = f.read().strip()
        existing = json.loads(raw) if raw else None
    body = ""
    if a.body_file:
        with open(a.body_file, encoding="utf-8") as f:
            body = f.read()
    doc = update(existing, pr=a.pr, title=a.title, state=a.state, body=body,
                 date=a.date or _today(), base=a.base,
                 uploaded=a.uploaded.lower() in ("true", "1", "yes"),
                 version=a.version, build=a.build, feature_pr=a.feature_pr)
    print(json.dumps({"body": doc}))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
