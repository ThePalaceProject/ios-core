#!/usr/bin/env python3
"""Check a PR title and body against the writing conventions in CLAUDE.md.

Reads the pull_request event ($GITHUB_EVENT_PATH or --event), or --title and
--body-file when run locally. Dependabot PRs are exempt.

--changed-files (one path per line) and --diff-file (the PR's unified diff) let
the check require the Evidence section when the PR changes Palace/ or
PalaceTests/, and match `// Known:` markers the diff adds against the
"Known behavior kept:" line. Without either, the section is optional. A PR
that changes a path a patron can reach (UI_REACHABLE_*) must name in-app steps
on its "Simulator:" line, and what it checked for accessibility on its
"Accessibility:" line.

--commits (the PR's commits, see read_commits) or --git-range BASE..HEAD lets
the check match each commit the Evidence section names ("approved at <sha>")
against the PR's own commits, and warn when commits after the reviewed one
change files other than through a merge of the base branch.

Exit codes: 0 clean, exempt or warnings only, 1 findings, 2 input error.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import re
import subprocess
import sys
from pathlib import Path

TITLE_MAX = 72
BODY_MAX = 1500
# 750 leaves room for the Accessibility line next to the five other keys.
EVIDENCE_MAX = 750
EVIDENCE_REQUIRED_ROOTS = ("Palace/", "PalaceTests/")
EXEMPT_AUTHORS = {"dependabot[bot]"}

# Paths a patron can see or reach: a PR that changes one names in-app steps on
# its 'Simulator:' line. The list is a floor, and the check reads only what the
# PR declares, not whether the steps were run.
UI_REACHABLE_DIRS = (
    "Palace/Accounts/", "Palace/AppRating/", "Palace/Audiobooks/", "Palace/Book/UI/",
    "Palace/CarPlay/", "Palace/CatalogUI/", "Palace/Holds/", "Palace/MyBooks/", "Palace/PDF/",
    "Palace/Reader2/", "Palace/ReaderStreaming/", "Palace/Settings/", "Palace/SignInLogic/",
    "Palace/Utilities/SwiftUI/", "Palace/Views/",
)
UI_REACHABLE_FILES = (
    "Palace/AppInfrastructure/SceneDelegate.swift", "Palace/AppInfrastructure/TPPAppDelegate.swift",
    "ios-audiobooktoolkit", "ios-audiobook-overdrive",
)
# Debug-only screens a patron cannot open.
UI_EXCLUDED_DIRS = ("Palace/Settings/Debug/",)
_UI_NAME = re.compile(r"(View|ViewModel|ViewController|Cell|Sheet)(\+[^/]*)?\.swift$")
_UI_APP_INFRA = re.compile(r"^Palace/AppInfrastructure/(Audiobook|Navigation)[^/]*\.swift$"
                           r"|^Palace/AppInfrastructure/[^/]*Router\.swift$")
_UI_STRINGS = re.compile(r"^Palace/.*Localizable\.strings(dict)?$")
# The launch screen, storyboards and the app's colors and images.
_UI_RESOURCES = re.compile(r"^(Palace|PalaceConfig)/.*\.(storyboard|xib)$|^PalaceConfig/[^/]+\.xcassets/")
# A Simulator value that names no in-app check.
_NOT_IN_APP = re.compile(
    r"^(did\s+)?not[\s_-]*(run|tested|applicable|verified|checked)\b"
    r"|^(n/?a|none|skipped|skip)(\s*[:;,.(-]|\s*$)"
    r"|^no\s+((ui|visible|in-app|(patron|user)[\s-](visible|facing))\s+)?changes?\b|^-+$", re.I)
_MIN_STEP_WORDS = 4

# Internal run / campaign identifiers. Not allowed in titles or bodies.
RUN_IDS = [
    (re.compile(r"\bswarm(?:_\w+)?\b", re.I), "swarm ID"),
    (re.compile(r"\bwave\s*\d+[a-z]?\b", re.I), "wave ID"),
    (re.compile(r"\bphase\s*\d+(?:\.\d+)?\b", re.I), "phase ID"),
    (re.compile(r"\bWS\d+\b"), "workstream ID"),
    (re.compile(r"\brev_[0-9a-f]{6,}\b", re.I), "review ID"),
]

# Harness vocabulary and AI footers. Not allowed in bodies (or titles).
BANNED = [
    (re.compile(r"Generated with \[?Claude Code", re.I), "'Generated with Claude Code' footer"),
    (re.compile(r"Co-Authored-By:\s*Claude", re.I), "Co-Authored-By: Claude trailer"),
    (re.compile(r"\bheka2?\b", re.I), "heka"),
    (re.compile(r"\bforge(?:-review|os)?\b", re.I), "forge / forge-review / ForgeOS"),
    (re.compile(r"\bswarm\b", re.I), "swarm"),
    (re.compile(r"\bwaves?\b", re.I), "wave"),
    (re.compile(r"\bwall[- ]failures?\b", re.I), "wall-failure"),
    (re.compile(r"\bSoD\b"), "SoD"),
    (re.compile(r"\b(?:architect|qa_test|blast[_ -]radius)[- ]reviewers?\b", re.I), "reviewer role"),
    (re.compile(r"\b(?:qa_test|blast_radius)\b", re.I), "reviewer role"),
    (re.compile(r"\brigorous-fix\b", re.I), "rigorous-fix"),
    (re.compile(r"\bintent files?\b", re.I), "intent file"),
    (re.compile(r"\bchangesets?\b", re.I), "changeset"),
    (re.compile(r"\battested-done\b", re.I), "attested-done"),
    (re.compile(r"\bverify-tiers\b", re.I), "verify-tiers"),
    (re.compile(r"\bsimdrive session\b", re.I), "simdrive session"),
]

_HTML_COMMENT = re.compile(r"<!--.*?-->", re.S)
# The "Closes #N" lines scripts/release-closing-issues.py adds to a release PR
# are generated, one per issue, and must stay visible for GitHub to act on them.
# Only lines of that exact shape, inside its markers, are left out of the count.
_CLOSING_SECTION = re.compile(
    r"<!-- release-closing-issues:start -->(.*?)<!-- release-closing-issues:end -->", re.S)
_GENERATED_CLOSING_LINE = re.compile(
    r"^(?:### Issues fixed on develop|Closes #\d+ \(from #\d+(?:, #\d+)*\))[ \t]*$")


def _drop_generated_closing_lines(match: re.Match) -> str:
    kept = [line for line in match.group(1).split("\n")
            if not _GENERATED_CLOSING_LINE.match(line.strip())]
    return "\n".join(kept)
_MD_IMAGE = re.compile(r"!\[[^\]]*\]\([^)]*\)")
_HTML_IMG = re.compile(r"<img\b[^>]*>", re.I)
# The Jira GitHub integration edits the body after creation and appends a
# link reference definition per linked key, tagged with atlOrigin=. Those lines
# render as nothing and are not the author's text. Author-written definitions
# (no atlOrigin=) still count.
_JIRA_BOT_LINK_REF = re.compile(r"^[ \t]*\[[^\]]+\]:[ \t]*\S*atlOrigin=\S*[ \t]*$", re.M)


def countable_body(body: str) -> str:
    """The body as a reader sees it: no HTML comments, no images, no
    reference definitions appended by the Jira integration."""
    text = _CLOSING_SECTION.sub(_drop_generated_closing_lines, body)
    text = _HTML_COMMENT.sub("", text)
    text = _JIRA_BOT_LINK_REF.sub("", text)
    text = _MD_IMAGE.sub("", text)
    text = _HTML_IMG.sub("", text)
    return "\n".join(line.rstrip() for line in text.strip().splitlines())


_EVIDENCE_HEADING = re.compile(r"^##[ \t]+Evidence[ \t]*$", re.I | re.M)
_NEXT_HEADING = re.compile(r"^#{1,6}[ \t]", re.M)
EVIDENCE_KEYS = ("Red first", "Mutation", "Simulator", "Reviews", "Known behavior kept")
# Required only when the PR changes a path a patron can reach.
UI_EVIDENCE_KEYS = ("Accessibility",)
_KEY_LINE = re.compile(
    r"^[ \t]*(?:[-*][ \t]+)?(?:\*\*)?(" + "|".join(EVIDENCE_KEYS + UI_EVIDENCE_KEYS)
    + r"):(?:\*\*)?[ \t]*(.*)$",
    re.I | re.M,
)
# "not run: <reason>", "not applicable: <reason>" or "none; <reason>".
_SKIP = re.compile(r"^(not run:|not applicable:|none;)\s*(.*)$", re.I)
# "killed N, survived N, errored N", or per-file "N/N/N" with that order stated.
_MUTATION = re.compile(
    r"\bkilled \d+, survived \d+, errored \d+\b"
    r"|\b\d+/\d+/\d+\b.*\(killed/survived/errored\)", re.I)
# A count and the short SHA the reviews approved.
_REVIEWS = re.compile(r"^\d+\b.*\b[0-9a-f]{7,40}\b", re.I)
_BARE_SKIPS = {"none", "n/a", "na", "not run", "not applicable", "-"}
_PP_KEY = re.compile(r"\bPP-\d+\b")


def split_evidence(body: str) -> tuple[str, str | None]:
    """(body without the Evidence section, the section's text or None)."""
    m = _EVIDENCE_HEADING.search(body)
    if not m:
        return body, None
    nxt = _NEXT_HEADING.search(body, m.end())
    end = nxt.start() if nxt else len(body)
    return body[:m.start()] + body[end:], body[m.end():end]


def _load_marker_parser():
    path = Path(__file__).resolve().with_name("list-known-behaviors.py")
    spec = importlib.util.spec_from_file_location("list_known_behaviors", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod.markers_in_diff


def files_in_diff(diff_text: str) -> list[str]:
    return re.findall(r"^\+\+\+ b/(.+)$", diff_text, re.M)


def evidence_required(changed_files: list[str] | None) -> bool:
    return bool(changed_files) and (any(f.startswith(EVIDENCE_REQUIRED_ROOTS) for f in changed_files)
                                    or bool(ui_reachable_paths(changed_files)))


def ui_reachable_paths(changed_files: list[str] | None) -> list[str]:
    """The changed paths a patron can see or reach, in the PR's order."""
    hits = []
    for f in changed_files or []:
        if f.startswith(UI_EXCLUDED_DIRS):
            continue
        if _UI_RESOURCES.search(f) or f in UI_REACHABLE_FILES:
            hits.append(f)
            continue
        if not f.startswith("Palace/"):
            continue
        if (f.startswith(UI_REACHABLE_DIRS) or _UI_NAME.search(f)
                or _UI_APP_INFRA.search(f) or _UI_STRINGS.search(f)):
            hits.append(f)
    return hits


def check_in_app_evidence(section: str | None, ui_paths: list[str]) -> list[str]:
    """A UI-reachable change names in-app steps on 'Simulator:'; a skip or a
    word or two is not a step. 'on device: <steps>' counts."""
    if section is None or not ui_paths:
        return []
    values = [m.group(2).strip() for m in _KEY_LINE.finditer(countable_body(section))
              if m.group(1).lower() == "simulator"]
    if not values:
        return []
    # Markup around a skip ("`not run`", "*n/a*") does not make it a step.
    value = values[0].lstrip("`*_ ").replace("`", "").replace("*", "")
    if not value:
        return []  # check_evidence reports the empty line
    if _NOT_IN_APP.search(value) or len(value.split()) < _MIN_STEP_WORDS:
        shown = ", ".join(ui_paths[:3]) + (f" and {len(ui_paths) - 3} more" if len(ui_paths) > 3 else "")
        return [f"Evidence 'Simulator:' needs in-app steps and the result (in the simulator, or "
                f"'on device: <steps>'): the PR changes {shown}, which a patron can reach"]
    return []


# What an Accessibility line can name as checked.
_A11Y_ASPECT = re.compile(
    r"voice\s*over|\blabels?\b|reading order|focus order|rotor"
    r"|text size|dynamic type|largest text|\bAX\d|accessibility (?:size|text|inspector|audit)"
    r"|\baudit\b|contrast|colou?r|reduce(?:d)? motion|switch control|voice control"
    r"|tap target|hit target", re.I)
# A line that names an aspect but says it was not checked.
_A11Y_NOT_CHECKED = re.compile(
    r"\b(?:not|never|didn'?t|haven'?t|wasn'?t)\s+(?:been\s+)?(?:check|test|verif|run|audit|tri)\w*"
    r"|\bskip(?:ped)?\b|\buntested\b|\bunchecked\b", re.I)


def check_accessibility_evidence(section: str | None, ui_paths: list[str]) -> list[str]:
    """A UI-reachable change says on 'Accessibility:' what it checked (VoiceOver,
    the largest text size, contrast and color, Reduce Motion) and the result.
    Any other PR may leave the line out, or skip it with a reason."""
    if section is None:
        return []
    values = [m.group(2).strip() for m in _KEY_LINE.finditer(countable_body(section))
              if m.group(1).lower() == "accessibility"]
    value = values[0].lstrip("`*_ ").replace("`", "").replace("*", "") if values else None
    if not ui_paths:
        if value and (_SKIP.match(value) or value.lower().strip(" .;:") in _BARE_SKIPS):
            m = _SKIP.match(value)
            if not m or not m.group(2).strip(" .;"):
                return [f"Evidence 'Accessibility: {value}' needs a reason after it, "
                        "e.g. 'not applicable: <reason>'"]
        return []
    shown = ", ".join(ui_paths[:3]) + (f" and {len(ui_paths) - 3} more" if len(ui_paths) > 3 else "")
    if value is None:
        return [f"Evidence is missing the 'Accessibility:' line; the PR changes {shown}, "
                "which a patron can reach"]
    if not value:
        return ["Evidence 'Accessibility:' is empty"]
    if (_NOT_IN_APP.search(value) or _A11Y_NOT_CHECKED.search(value) or not _A11Y_ASPECT.search(value)
            or len(value.split()) < _MIN_STEP_WORDS):
        return [f"Evidence 'Accessibility:' needs what was checked (VoiceOver labels and order, "
                f"the largest text size, contrast and color, Reduce Motion) and the result: "
                f"the PR changes {shown}, which a patron can reach"]
    return []


def check_evidence(section: str | None, required: bool, marker_keys: list[str],
                   ui_change: bool = False) -> list[str]:
    """Findings for the Evidence section. Every key is required, and must be
    non-empty, when the PR changes product or test code."""
    if section is None:
        if required:
            return ["body has no '## Evidence' section; it is required when the PR changes "
                    "Palace/, PalaceTests/ or the audiobook toolkit (see .github/PULL_REQUEST_TEMPLATE.md)"]
        if marker_keys:
            return [f"the diff adds Known markers for {', '.join(marker_keys)}; add an "
                    "'## Evidence' section with a 'Known behavior kept:' line naming them"]
        return []
    findings: list[str] = []
    visible = countable_body(section)
    if len(visible) > EVIDENCE_MAX:
        findings.append(f"Evidence section is {len(visible)} characters; limit {EVIDENCE_MAX}, "
                        "one line per key")
    values: dict[str, str] = {}
    for m in _KEY_LINE.finditer(visible):
        key = next(k for k in EVIDENCE_KEYS + UI_EVIDENCE_KEYS if k.lower() == m.group(1).lower())
        values.setdefault(key, m.group(2).strip())
    for key in EVIDENCE_KEYS:
        value = values.get(key)
        if value is None:
            if required:
                findings.append(f"Evidence is missing the '{key}:' line")
            continue
        if not value:
            if required:
                findings.append(f"Evidence '{key}:' is empty")
            continue
        skip = _SKIP.match(value)
        bare = value.lower().strip(" .;:") in _BARE_SKIPS
        if (skip or bare) and key == "Simulator" and ui_change:
            continue  # check_in_app_evidence reports it, with what to write instead
        if (skip or bare) and key not in ("Reviews", "Known behavior kept"):
            if bare or not skip.group(2).strip(" .;"):
                findings.append(f"Evidence '{key}: {value}' needs a reason after it, "
                                "e.g. 'not run: <reason>'")
            continue
        if key == "Mutation" and not _MUTATION.search(value):
            findings.append("Evidence 'Mutation:' should read 'killed N, survived N, errored N "
                            "on changed lines' (or per file 'N/N/N (killed/survived/errored)') "
                            "or 'not run: <reason>'")
        elif key == "Reviews" and not value.lower().startswith("none") and not _REVIEWS.match(value):
            findings.append("Evidence 'Reviews:' should read 'N independent reviews, approved at "
                            "<short sha>' or 'none'")
        elif key == "Known behavior kept" and value.lower().strip(" .") != "none" and not _PP_KEY.search(value):
            findings.append("Evidence 'Known behavior kept:' should list PP keys or read 'none'")
    listed = set(_PP_KEY.findall(values.get("Known behavior kept") or ""))
    unlisted = [k for k in marker_keys if k not in listed]
    if unlisted:
        findings.append(f"the diff adds Known markers for {', '.join(unlisted)}; list them on "
                        "the 'Known behavior kept:' line")
    return findings


# --- Commits the Evidence section names ----------------------------------------

# A short or full commit SHA: 7-40 lowercase hex characters with a digit and a
# letter, so words ("decade") and plain numbers are not read as one. A token
# inside a UUID (a simulator UDID), a path or a URL is not a commit of this PR.
_CITED_SHA = re.compile(
    r"(?<![\w/:-])((?=[0-9a-f]*\d)(?=[0-9a-f]*[a-f])[0-9a-f]{7,40})(?![\w/-])")


class Commit:
    def __init__(self, sha: str, parents: list[str] | None = None, files: list[str] | None = None):
        self.sha = sha.lower()
        self.parents = [p.lower() for p in parents] if parents is not None else None
        self.files = files


def read_commits(text: str) -> list[Commit]:
    """The PR's commits, oldest first: one line per commit, '<sha> [<parent> ...]',
    each followed by the paths it changes on indented lines. Parents and paths
    are optional; without parents only the cited SHAs are matched."""
    commits: list[Commit] = []
    for line in text.splitlines():
        if not line.strip():
            continue
        if line[0] in " \t":
            if commits:
                commits[-1].files = (commits[-1].files or []) + [line.strip()]
            continue
        sha, *parents = line.split()
        commits.append(Commit(sha, parents if parents else None))
    return commits


def commits_from_git(git_range: str, cwd: str | None = None) -> list[Commit]:
    """The commits in BASE..HEAD, oldest first, with the paths each non-merge
    commit changes."""
    out = subprocess.run(["git", "rev-list", "--reverse", "--topo-order", "--parents", git_range],
                         capture_output=True, text=True, check=True, cwd=cwd).stdout
    commits = []
    for line in out.splitlines():
        sha, *parents = line.split()
        files = None
        if len(parents) == 1:
            files = subprocess.run(["git", "diff-tree", "--no-commit-id", "--name-only", "-r", sha],
                                   capture_output=True, text=True, check=True, cwd=cwd).stdout.split()
        commits.append(Commit(sha, parents, files))
    return commits


def _resolve(short: str, commits: list[Commit]) -> Commit | None:
    return next((c for c in commits if c.sha.startswith(short.lower())), None)


def cited_shas(section: str | None) -> list[tuple[str, str]]:
    """(evidence key or '', short sha) for each commit the section names."""
    if section is None:
        return []
    hits = []
    for line in countable_body(section).splitlines():
        km = _KEY_LINE.match(line)
        key = next((k for k in EVIDENCE_KEYS + UI_EVIDENCE_KEYS
                    if km and k.lower() == km.group(1).lower()), "")
        for m in _CITED_SHA.finditer(line):
            hits.append((key, m.group(1)))
    return hits


def _submodule_paths() -> tuple[str, ...]:
    gitmodules = Path(__file__).resolve().parents[1] / ".gitmodules"
    try:
        text = gitmodules.read_text(encoding="utf-8")
    except OSError:
        return ("ios-audiobooktoolkit", "ios-audiobook-overdrive")
    return tuple(re.findall(r"^\s*path\s*=\s*(\S+)", text, re.M))


def cited_commit_findings(section: str | None, commits: list[Commit] | None,
                          changed_files: list[str] | None = None) -> tuple[list[str], list[str]]:
    """(failures, warnings) for the commits the Evidence section names. A named
    commit is one of the PR's commits or a parent of one (the base it starts
    from, as on a 'Red first' line). When the PR moves a submodule, a commit
    the check cannot place may be in the submodule, so it warns instead."""
    if not commits:
        return [], []
    known = {c.sha for c in commits} | {p for c in commits for p in c.parents or []}
    in_submodule = [f for f in changed_files or [] if f in _submodule_paths()]
    failures, warns = [], []
    for key, short in cited_shas(section):
        if any(sha.startswith(short.lower()) for sha in known):
            continue
        where = f"'{key}:'" if key else "the Evidence section"
        if in_submodule:
            warns.append(f"Evidence {where} names commit {short}, which is not one of this PR's "
                         f"commits; if it is a commit in {', '.join(in_submodule)}, say so on that line")
        else:
            failures.append(f"Evidence {where} names commit {short}, which is not one of this PR's "
                            f"{len(commits)} commits; name a commit from this PR (the head after "
                            "the last push, or the commit the review approved)")
    return failures, warns


def _after(cited: Commit, commits: list[Commit]) -> list[Commit] | None:
    """The PR commits that descend from `cited`, or None without parent data."""
    if any(c.parents is None for c in commits):
        return None
    by_sha = {c.sha: c for c in commits}
    memo: dict[str, bool] = {}

    def descends(sha: str) -> bool:
        if sha in memo:
            return memo[sha]
        memo[sha] = False
        c = by_sha.get(sha)
        memo[sha] = bool(c) and any(p == cited.sha or descends(p) for p in c.parents)
        return memo[sha]

    return [c for c in commits if c.sha != cited.sha and descends(c.sha)]


def review_drift_warnings(section: str | None, commits: list[Commit] | None) -> list[str]:
    """Warn when commits after the reviewed commit change files. Merge commits
    do not count: a merge of the base branch brings in reviewed base commits,
    and a merge of two PR lines brings in PR commits that are counted on their
    own. Edits made while resolving a merge conflict are not seen."""
    if not commits:
        return []
    reviewed = [c for key, short in cited_shas(section) if key == "Reviews"
                for c in [_resolve(short, commits)] if c]
    if not reviewed:
        return []
    candidates = [(c, _after(c, commits)) for c in reviewed]
    if any(after is None for _, after in candidates):
        return []
    cited, after = min(candidates, key=lambda ca: len(ca[1]))
    changed = [c for c in after if len(c.parents) <= 1]
    if not changed:
        return []
    files: list[str] = []
    for c in changed:
        files += [f for f in c.files or [] if f not in files]
    shown = ", ".join(files[:8]) + (f" and {len(files) - 8} more" if len(files) > 8 else "")
    what = f"change {shown}" if files else "change files"
    return [f"{len(changed)} commit(s) after the reviewed commit {cited.sha[:9]} {what}; "
            "review them again, or say in the PR why they do not need it"]


def _matches(patterns, text: str) -> list[str]:
    seen: list[str] = []
    for rx, label in patterns:
        m = rx.search(text)
        if m and label not in seen:
            seen.append(f"{label} ({m.group(0)!r})")
    return seen


def check(title: str, body: str, changed_files: list[str] | None = None,
          diff_text: str | None = None, commits: list[Commit] | None = None) -> list[str]:
    findings: list[str] = []
    title = title.strip()
    if len(title) > TITLE_MAX:
        findings.append(f"title is {len(title)} characters; the limit is {TITLE_MAX}")
    for hit in _matches(RUN_IDS, title):
        findings.append(f"title contains an internal run identifier: {hit}")
    for hit in _matches(BANNED, title):
        findings.append(f"title contains banned text: {hit}")

    visible = countable_body(body or "")
    for hit in _matches(RUN_IDS, visible):
        findings.append(f"body contains an internal run identifier: {hit}")
    for hit in _matches(BANNED, visible):
        findings.append(f"body contains banned text: {hit}")
    rest, section = split_evidence(body or "")
    rest_visible = countable_body(rest)
    if len(rest_visible) > BODY_MAX:
        findings.append(
            f"body is {len(rest_visible)} characters excluding images and comments (the "
            f"Evidence section is counted separately); aim for about 20 lines, limit {BODY_MAX}"
        )
    if changed_files is None and diff_text is not None:
        changed_files = files_in_diff(diff_text)
    marker_keys: list[str] = []
    if diff_text:
        for _, _, keys, _ in _load_marker_parser()(diff_text):
            marker_keys += [k for k in keys if k not in marker_keys]
    ui_paths = ui_reachable_paths(changed_files)
    findings += check_evidence(section, evidence_required(changed_files), marker_keys, bool(ui_paths))
    findings += check_in_app_evidence(section, ui_paths)
    findings += check_accessibility_evidence(section, ui_paths)
    findings += cited_commit_findings(section, commits, changed_files)[0]
    return findings


def warnings(body: str, commits: list[Commit] | None = None,
             changed_files: list[str] | None = None) -> list[str]:
    """Findings that do not fail the check."""
    section = split_evidence(body or "")[1]
    return (cited_commit_findings(section, commits, changed_files)[1]
            + review_drift_warnings(section, commits))


def _load(args) -> tuple[str, str, str]:
    if args.title is not None:
        body = Path(args.body_file).read_text(encoding="utf-8") if args.body_file else ""
        return args.title, body, args.author or ""
    event_path = args.event or os.environ.get("GITHUB_EVENT_PATH")
    if not event_path:
        raise ValueError("pass --title/--body-file, --event, or set GITHUB_EVENT_PATH")
    event = json.loads(Path(event_path).read_text(encoding="utf-8"))
    pr = event.get("pull_request")
    if not pr:
        raise ValueError(f"{event_path} is not a pull_request event")
    return pr.get("title") or "", pr.get("body") or "", (pr.get("user") or {}).get("login", "")


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--event", help="path to a GitHub pull_request event JSON")
    ap.add_argument("--title")
    ap.add_argument("--body-file")
    ap.add_argument("--author", help="PR author login (local mode)")
    ap.add_argument("--changed-files", help="file listing the PR's changed paths, one per line")
    ap.add_argument("--diff-file", help="the PR's unified diff")
    commit_src = ap.add_mutually_exclusive_group()
    commit_src.add_argument("--commits", help="file listing the PR's commits (see read_commits)")
    commit_src.add_argument("--git-range", help="BASE..HEAD: read the PR's commits from local git")
    args = ap.parse_args(argv)

    try:
        title, body, author = _load(args)
        changed = None
        if args.changed_files:
            changed = [ln.strip() for ln in
                       Path(args.changed_files).read_text(encoding="utf-8").splitlines()
                       if ln.strip()]
        diff_text = (Path(args.diff_file).read_text(encoding="utf-8", errors="replace")
                     if args.diff_file else None)
        commits = None
        if args.commits:
            commits = read_commits(Path(args.commits).read_text(encoding="utf-8"))
        elif args.git_range:
            commits = commits_from_git(args.git_range)
    except subprocess.CalledProcessError as e:
        print(f"check-pr-hygiene: git failed for --git-range: {e.stderr.strip()}", file=sys.stderr)
        return 2
    except (OSError, ValueError) as e:
        print(f"check-pr-hygiene: {e}", file=sys.stderr)
        return 2

    if author in EXEMPT_AUTHORS:
        print(f"check-pr-hygiene: {author} is exempt")
        return 0

    findings = check(title, body, changed, diff_text, commits)
    prefix = "::warning::" if os.environ.get("GITHUB_ACTIONS") == "true" else "warning: "
    for w in warnings(body, commits, changed):
        print(f"{prefix}{w}")
    if not findings:
        print("check-pr-hygiene: title and body follow the writing conventions")
        return 0
    print("check-pr-hygiene: the PR title/body does not follow the writing conventions:")
    for f in findings:
        print(f"  - {f}")
    print("See 'Writing conventions' in CLAUDE.md and .github/PULL_REQUEST_TEMPLATE.md.")
    return 1


if __name__ == "__main__":
    sys.exit(main())
