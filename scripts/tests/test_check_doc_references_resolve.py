#!/usr/bin/env python3
"""
Tests for check-doc-references-resolve.py.

The detector exists because documentation kept pointing at scripts and workflows
that had been removed, and one of those dangling pointers was a CI summary
telling reviewers that excluded coverage was "covered by simdrive E2E journeys"
via a workflow that did not exist. So these tests care about two things equally:
that a NEW dangling reference blocks, and that a CLEAN tree passes — a gate that
false-positives gets disabled, and a disabled gate is indistinguishable from a
passing one.
"""

import json
import os
import subprocess
import sys
import textwrap

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
DETECTOR = os.path.join(HERE, "..", "check-doc-references-resolve.py")


def make_repo(tmp_path, docs: dict, scripts=(), workflows=(), baseline=None,
              gitignore=(), citations=None):
    """A throwaway git repo — the detector enumerates via `git ls-files`."""
    (tmp_path / "scripts").mkdir(parents=True, exist_ok=True)
    if gitignore:
        (tmp_path / ".gitignore").write_text(
            "\n".join(gitignore) + "\n", encoding="utf-8")
    (tmp_path / ".github" / "workflows").mkdir(parents=True, exist_ok=True)
    for rel, body in docs.items():
        p = tmp_path / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(textwrap.dedent(body), encoding="utf-8")
    for s in scripts:
        (tmp_path / "scripts" / s).write_text("#!/bin/sh\n", encoding="utf-8")
    for w in workflows:
        (tmp_path / ".github" / "workflows" / w).write_text("on: push\n", encoding="utf-8")
    if baseline is not None:
        body = {"known_dangling": baseline}
        if citations is not None:
            body["line_citations"] = citations
        (tmp_path / "scripts" / "doc-references-baseline.json").write_text(
            json.dumps(body), encoding="utf-8")

    subprocess.run(["git", "init", "-q"], cwd=tmp_path, check=True)
    subprocess.run(["git", "add", "-A"], cwd=tmp_path, check=True)
    return tmp_path


def run(root):
    return subprocess.run(
        [sys.executable, DETECTOR, "--root", str(root)],
        capture_output=True, text=True,
    )


def test_clean_tree_passes(tmp_path):
    """THE PATH THAT MATTERS MOST. A gate that blocks a clean tree gets disabled."""
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "Run `scripts/real.sh`, gated by `unit-testing.yml`.\n"},
        scripts=["real.sh"], workflows=["unit-testing.yml"], baseline=[],
    )
    r = run(root)
    assert r.returncode == 0, r.stdout + r.stderr


def test_missing_script_blocks(tmp_path):
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "Run `scripts/gone.py` first.\n"},
        baseline=[],
    )
    r = run(root)
    assert r.returncode == 1
    assert "scripts/gone.py" in r.stdout


def test_missing_workflow_blocks(tmp_path):
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "Enforced by `ghost-gate.yml` on every PR.\n"},
        baseline=[],
    )
    r = run(root)
    assert r.returncode == 1
    assert "ghost-gate.yml" in r.stdout


def test_harness_prefixed_path_is_not_dangling(tmp_path):
    """`~/harness/...` means deliberately-not-in-this-repo, not a broken link.

    Without this the detector would flag every correct reference to the
    maintainer-local tooling and be worse than useless.
    """
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "Run `~/harness/palace-qa/scripts/fan.sh` locally.\n"},
        baseline=[],
    )
    r = run(root)
    assert r.returncode == 0, r.stdout


def test_baselined_reference_is_tolerated(tmp_path):
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "Legacy: `scripts/old.py`.\n"},
        baseline=[{"doc": "docs/a.md", "kind": "script", "target": "scripts/old.py"}],
    )
    assert run(root).returncode == 0


def test_new_reference_blocks_even_when_another_is_baselined(tmp_path):
    """The baseline tolerates a backlog; it must not become a blanket amnesty."""
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "Legacy `scripts/old.py`, and new `scripts/fresh.py`.\n"},
        baseline=[{"doc": "docs/a.md", "kind": "script", "target": "scripts/old.py"}],
    )
    r = run(root)
    assert r.returncode == 1
    assert "scripts/fresh.py" in r.stdout
    assert "scripts/old.py" not in r.stdout


def test_stale_baseline_entry_blocks(tmp_path):
    """A baseline that outlives the problem silently grows amnesty forever."""
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "Run `scripts/fixed.sh`.\n"},
        scripts=["fixed.sh"],
        baseline=[{"doc": "docs/a.md", "kind": "script", "target": "scripts/fixed.sh"}],
    )
    r = run(root)
    assert r.returncode == 1
    assert "now resolve" in r.stdout


def test_archival_directories_are_skipped(tmp_path):
    """`.forgeos/` records what was true then; rewriting it to quiet a linter is worse."""
    root = make_repo(
        tmp_path,
        docs={".forgeos/intent/old.md": "Ran `scripts/long-gone.sh`.\n"},
        baseline=[],
    )
    assert run(root).returncode == 0


def test_non_workflow_yaml_that_exists_is_not_dangling(tmp_path):
    """Not every `.yml` in prose is a workflow.

    Resolving yaml names against `.github/workflows/` ALONE reported
    `dependabot.yml`, an orchestrator config, and an atlas manifest as broken
    links — all three tracked and present. A yaml reference is satisfied by that
    basename existing anywhere in the tree.
    """
    root = make_repo(
        tmp_path,
        docs={
            "docs/a.md": "Config in `.github/dependabot.yml` and `tools/x/test-matrix.yml`.\n",
            ".github/dependabot.yml": "version: 2\n",
            "tools/x/test-matrix.yml": "matrix: []\n",
        },
        baseline=[],
    )
    r = run(root)
    assert r.returncode == 0, r.stdout


def test_harness_prefixed_workflow_is_not_dangling(tmp_path):
    """The harness escape must work on the YAML arm too.

    It was implemented only for scripts, so the tool's own printed remedy
    ("write it as ~/harness/...") did not work for a yaml reference.
    """
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "Registered in `~/harness/projects/palace-ios.yml`.\n"},
        baseline=[],
    )
    r = run(root)
    assert r.returncode == 0, r.stdout


def test_yaml_that_exists_nowhere_still_blocks(tmp_path):
    """Control for the two above — the relaxation must not blind the arm."""
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "Gated by `no-such-gate.yml`.\n"},
        baseline=[],
    )
    r = run(root)
    assert r.returncode == 1
    assert "no-such-gate.yml" in r.stdout


def test_update_baseline_refuses_to_absorb_a_new_finding(tmp_path):
    """The fix for a red run must never be re-running it with a flag.

    Without this, `--update-baseline` is an amnesty button and the gate cannot
    hold: anyone hitting it can make the failure disappear without fixing it.
    """
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "Run `scripts/brand-new-gone.py`.\n"},
        baseline=[],
    )
    r = subprocess.run([sys.executable, DETECTOR, "--root", str(root), "--update-baseline"],
                       capture_output=True, text=True)
    assert r.returncode == 1, r.stdout
    assert "Refusing to grow the baseline" in r.stdout
    kept = json.loads((tmp_path / "scripts" / "doc-references-baseline.json").read_text())
    assert kept["known_dangling"] == [], "the baseline was written despite refusing"


def test_update_baseline_grows_only_with_accept_new(tmp_path):
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "Run `scripts/brand-new-gone.py`.\n"},
        baseline=[],
    )
    r = subprocess.run(
        [sys.executable, DETECTOR, "--root", str(root), "--update-baseline", "--accept-new"],
        capture_output=True, text=True)
    assert r.returncode == 0, r.stdout
    kept = json.loads((tmp_path / "scripts" / "doc-references-baseline.json").read_text())
    assert len(kept["known_dangling"]) == 1


def test_directory_qualified_yaml_must_resolve_at_that_path(tmp_path):
    """Basename-only matching traded a false-positive class for a false-negative one.

    A doc naming `.github/workflows/test-matrix.yml` passed because an unrelated
    `test-matrix.yml` existed under tools/. When a reference carries a directory
    it names a specific file and must resolve as written.
    """
    root = make_repo(
        tmp_path,
        docs={
            "docs/a.md": "Gated by `.github/workflows/test-matrix.yml`.\n",
            "tools/x/test-matrix.yml": "matrix: []\n",
        },
        baseline=[],
    )
    r = run(root)
    assert r.returncode == 1
    assert ".github/workflows/test-matrix.yml" in r.stdout


def test_dot_slash_prefix_is_stripped_not_lstripped(tmp_path):
    """`./.github/x.yml` must resolve to `.github/x.yml`.

    `str.lstrip("./")` removes a character SET, so it ate the leading dot of
    `.github/` and reported every workflow reference in the repo as missing.
    """
    root = make_repo(
        tmp_path,
        docs={
            "docs/a.md": "See `./.github/workflows/ci.yml`.\n",
            ".github/workflows/ci.yml": "on: push\n",
        },
        baseline=[],
    )
    r = run(root)
    assert r.returncode == 0, r.stdout


def test_url_reference_resolves_by_name(tmp_path):
    """A URL names a file on a server, not a path in this checkout."""
    root = make_repo(
        tmp_path,
        docs={
            "docs/a.md": "See github.com/org/repo/actions/workflows/upload.yml\n",
            ".github/workflows/upload.yml": "on: push\n",
        },
        baseline=[],
    )
    r = run(root)
    assert r.returncode == 0, r.stdout


def test_untracked_script_does_not_satisfy_a_reference(tmp_path):
    """An untracked local file satisfies a reference on the author's machine and
    not in CI — a gate that passes only where it was written."""
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "Run `scripts/local-only.sh`.\n"},
        baseline=[],
    )
    # Present on disk but never added to the index.
    (tmp_path / "scripts" / "local-only.sh").write_text("#!/bin/sh\n", encoding="utf-8")
    r = run(root)
    assert r.returncode == 1
    assert "scripts/local-only.sh" in r.stdout


def test_claude_directory_is_scanned(tmp_path):
    """`.claude/skills` and `.claude/agents` are live instructions, not archive."""
    root = make_repo(
        tmp_path,
        docs={".claude/skills/x.md": "Run `scripts/gone.py`.\n"},
        baseline=[],
    )
    r = run(root)
    assert r.returncode == 1
    assert "scripts/gone.py" in r.stdout


def test_claude_worktrees_are_skipped(tmp_path):
    """Sibling checkouts under `.claude/worktrees/` are not this repo's content."""
    root = make_repo(
        tmp_path,
        docs={".claude/worktrees/other/docs/a.md": "Run `scripts/gone.py`.\n"},
        baseline=[],
    )
    assert run(root).returncode == 0


# ---------------------------------------------------------------------------
# The SOURCE arm. Added when the decomposition waves moved files into
# Palace/Packages/* and left 37 doc pointers aimed at addresses that no longer
# existed. Same two things matter as above: a NEW dead path blocks, and the
# legitimate reasons a path is absent do NOT block — because the three exempt
# classes here (ellipsis, deliberately-untracked secret, documented placeholder)
# are all common enough that a false positive on any of them would get the whole
# gate switched off.
# ---------------------------------------------------------------------------


def make_src_repo(tmp_path, docs: dict, sources=(), baseline=None):
    for rel, body in docs.items():
        p = tmp_path / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(textwrap.dedent(body), encoding="utf-8")
    for s in sources:
        p = tmp_path / s
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text("// swift\n", encoding="utf-8")
    (tmp_path / "scripts").mkdir(parents=True, exist_ok=True)
    (tmp_path / "scripts" / "doc-references-baseline.json").write_text(
        json.dumps({"known_dangling": baseline or []}), encoding="utf-8")
    subprocess.run(["git", "init", "-q"], cwd=tmp_path, check=True)
    subprocess.run(["git", "add", "-A"], cwd=tmp_path, check=True)
    return tmp_path


def test_existing_source_path_passes(tmp_path):
    """The clean path, again: a doc naming a real file must not block."""
    root = make_src_repo(
        tmp_path,
        docs={"docs/a.md": "See `Palace/Network/Executor.swift` for the retry.\n"},
        sources=["Palace/Network/Executor.swift"])
    r = run(root)
    assert r.returncode == 0, r.stdout


def test_missing_source_path_blocks(tmp_path):
    """The defect this arm exists for: a pointer at a file that moved away."""
    root = make_src_repo(
        tmp_path,
        docs={"docs/a.md": "See `Palace/Book/Models/TPPBookRegistry.swift`.\n"})
    r = run(root)
    assert r.returncode == 1
    assert "TPPBookRegistry.swift" in r.stdout
    assert "source" in r.stdout


def test_ellipsis_path_is_not_dangling(tmp_path):
    """`Palace/Reader2/.../LicensesService.swift` abbreviates a path rather than
    claiming one. Docs use this constantly; flagging it would bury the real
    findings under noise and the gate would be turned off."""
    root = make_src_repo(
        tmp_path,
        docs={"docs/a.md": "See `Palace/Reader2/.../LicensesService.swift`.\n"})
    r = run(root)
    assert r.returncode == 0, r.stdout


def test_deliberately_untracked_secret_is_not_dangling(tmp_path):
    """APIKeys.swift is never committed by repo rule (CLAUDE.md "Secrets"), so
    its absence is the rule working. Flagging it would pressure someone to
    "fix" the gate by committing the secret."""
    root = make_src_repo(
        tmp_path,
        docs={"docs/a.md": "Provide `Palace/AppInfrastructure/APIKeys.swift` locally.\n"})
    r = run(root)
    assert r.returncode == 0, r.stdout


def test_documented_placeholder_is_not_dangling(tmp_path):
    """`Palace/Path/ChangedFile.swift` in a usage example teaches the shape of a
    command; it is not a claim that the file exists."""
    root = make_src_repo(
        tmp_path,
        docs={"docs/a.md": "    palace_mutate.py --file Palace/Path/ChangedFile.swift\n"})
    r = run(root)
    assert r.returncode == 0, r.stdout


def test_placeholder_exemption_does_not_leak_to_a_real_sibling(tmp_path):
    """The exemption is a set of exact literals, not a prefix or a heuristic on
    the segment name. If it matched "anything under Palace/Path/", a real file
    added there later would become permanently unguarded."""
    root = make_src_repo(
        tmp_path,
        docs={"docs/a.md": "See `Palace/Path/RealFile.swift`.\n"})
    r = run(root)
    assert r.returncode == 1, r.stdout
    assert "RealFile.swift" in r.stdout


def test_source_fixtures_directory_is_skipped(tmp_path):
    """scripts/_fixtures/ is detector INPUT: its paths are deliberately fake."""
    root = make_src_repo(
        tmp_path,
        docs={"scripts/_fixtures/m1/intent.md": "- Palace/SomeOther/Fake.swift\n"})
    r = run(root)
    assert r.returncode == 0, r.stdout


def test_baselined_source_entry_is_tolerated_but_a_new_one_still_blocks(tmp_path):
    """The amnesty is per-reference, not per-kind — baselining the backlog must
    not switch the source arm off."""
    root = make_src_repo(
        tmp_path,
        docs={"docs/a.md": "`Palace/Old/Gone.swift` and `Palace/New/AlsoGone.swift`\n"},
        baseline=[{"doc": "docs/a.md", "kind": "source",
                   "target": "Palace/Old/Gone.swift"}])
    r = run(root)
    assert r.returncode == 1, r.stdout
    assert "AlsoGone.swift" in r.stdout
    assert "Old/Gone.swift" not in r.stdout.split("Baseline entries")[0]


def test_real_repo_is_clean(tmp_path):
    """The live tree must pass against its committed baseline."""
    repo = os.path.abspath(os.path.join(HERE, "..", ".."))
    if not os.path.exists(os.path.join(repo, "scripts", "doc-references-baseline.json")):
        pytest.skip("baseline not present")
    r = subprocess.run([sys.executable, DETECTOR, "--root", repo],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr


# ---------------------------------------------------------------------------
# Targets the repo's own ignore rules deny.
#
# The swarm archive was removed and `.forgeos/swarms/` added to .gitignore on
# 2026-08-24. Nothing about the DOCS changed, but four references went dangling
# the moment the archive stopped being tracked — because a bare `manifest.yaml`
# in an ASCII layout diagram had been resolving, by basename, against archived
# files that happened to carry that name.
#
# Those references are not drift. `.forgeos/swarms/` is written at RUN TIME by
# the swarm skill into a directory git is told to ignore, so no tracked file can
# ever satisfy them. That is the same category the detector already spells out
# for APIKeys.swift: absence is the rule working. Baselining them instead would
# file a permanent exemption under "pre-existing drift to fix one day", which is
# the one thing the baseline is documented not to accept.
# ---------------------------------------------------------------------------


def test_runtime_artifact_target_with_directory_is_not_dangling(tmp_path):
    """A path the repo's own ignore rules deny cannot be a broken pointer."""
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": """
            Set `.forgeos/swarms/swarm_afec67f0/manifest.yaml` to `complete`.
            """},
        baseline=[], gitignore=[".forgeos/swarms/"],
    )
    r = run(root)
    assert r.returncode == 0, r.stdout + r.stderr


def test_runtime_artifact_bare_name_is_not_dangling(tmp_path):
    """The layout-diagram form, which carries no directory to check-ignore."""
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": """
            ```
            .forgeos/swarms/<swarm_id>/
            \u251c\u2500\u2500 manifest.yaml   # machine-readable state
            ```
            The `status` field in manifest.yaml progresses triaged -> complete.
            """},
        baseline=[], gitignore=[".forgeos/swarms/"],
    )
    r = run(root)
    assert r.returncode == 0, r.stdout + r.stderr


def test_dangling_workflow_still_blocks_when_nothing_ignores_it(tmp_path):
    """CONTROL. The exemption must cover only what the ignore rules cover.

    Without this, a fix for the four findings above is indistinguishable from
    switching the workflow arm off — which is the failure the module docstring
    exists to prevent."""
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "Gated by `nightly-soak.yml`, see .github/workflows.\n"},
        baseline=[], gitignore=[".forgeos/swarms/"],
    )
    r = run(root)
    assert r.returncode == 1, "a genuinely missing workflow must still block"
    assert "nightly-soak.yml" in r.stdout


def test_ignore_exemption_does_not_swallow_other_forgeos_targets(tmp_path):
    """CONTROL. Only the swarms/ prefix is exempt; any other `.forgeos/` target a doc names still blocks."""
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "See `.forgeos/intent/pp-1234.yaml` for the contract.\n"},
        baseline=[], gitignore=[".forgeos/swarms/"],
    )
    r = run(root)
    assert r.returncode == 1, "a non-ignored .forgeos target must still block"
    assert "pp-1234.yaml" in r.stdout


def test_gitignored_but_EXTRACTED_script_still_blocks(tmp_path):
    """THE REGRESSION THIS NEARLY SHIPPED.

    A first cut exempted anything `git check-ignore` called ignored. That reads
    as principled and quietly switches the detector off: the scripts extracted to
    the maintainer-local harness are gitignored too, so every doc still pointing
    at `scripts/regression-report.sh` — the exact rot this gate was built for —
    would have gone silent. Ignored means "not tracked here", which covers the
    artifact written tomorrow AND the script deleted yesterday. Only the first is
    compliance, so the exemption is a path prefix and not an ignore query.
    """
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "Generate it with `scripts/regression-report.sh`.\n"},
        baseline=[], gitignore=["scripts/regression-report.sh", ".forgeos/swarms/"],
    )
    r = run(root)
    assert r.returncode == 1, "an extracted-but-gitignored script must still block"
    assert "regression-report.sh" in r.stdout


def test_gitignored_but_EXTRACTED_workflow_still_blocks(tmp_path):
    """Same trap on the workflow arm, where the first cut also applied it."""
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "The atlas runs from `tools/ci/atlas.yml`.\n"},
        baseline=[], gitignore=["tools/ci/atlas.yml", ".forgeos/swarms/"],
    )
    r = run(root)
    assert r.returncode == 1, "an extracted-but-gitignored workflow must still block"
    assert "atlas.yml" in r.stdout


# --- Line-citation ratchet -------------------------------------------------


def test_new_line_citation_blocks(tmp_path):
    """A doc that cites a source line by number fails when no baseline allows it."""
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "See `AccountsManager.swift:241` for the swap.\n"},
        baseline=[], citations={},
    )
    r = run(root)
    assert r.returncode == 1
    assert "docs/a.md:1: AccountsManager.swift:241" in r.stdout


def test_line_range_and_objc_citations_are_counted(tmp_path):
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "`Foo.swift:10-20` and `TPPBar.m:7` and `Baz.h:3`.\n"},
        baseline=[], citations={"docs/a.md": 2},
    )
    r = run(root)
    assert r.returncode == 1
    assert "3 line citation(s), baseline 2" in r.stdout
    assert "docs/a.md:1: Foo.swift:10-20" in r.stdout


def test_baselined_citation_count_passes(tmp_path):
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "See `Foo.swift:12` and `Bar.swift:40`.\n"},
        baseline=[], citations={"docs/a.md": 2},
    )
    r = run(root)
    assert r.returncode == 0, r.stdout
    assert "2 line citations, 0 new" in r.stdout


def test_citation_added_to_a_baselined_doc_blocks(tmp_path):
    """The baseline is a count per doc, so a third citation fails even though two
    were already tolerated."""
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "`Foo.swift:12` `Bar.swift:40` `Baz.swift:9`\n"},
        baseline=[], citations={"docs/a.md": 2},
    )
    r = run(root)
    assert r.returncode == 1
    assert "docs/a.md  ->  3 line citation(s), baseline 2" in r.stdout


def test_lower_citation_count_asks_for_a_baseline_update(tmp_path):
    """Counts only go down: a removed citation must also lower the baseline."""
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "Named by symbol: `Foo.bar`.\n"},
        baseline=[], citations={"docs/a.md": 1},
    )
    r = run(root)
    assert r.returncode == 1
    assert "Line citations went down" in r.stdout


def test_file_name_without_line_and_non_markdown_are_not_citations(tmp_path):
    root = make_repo(
        tmp_path,
        docs={
            "docs/a.md": "The file `Foo.swift` and the ratio 3:1 and `foo.py:12`.\n",
            "docs/b.json": '{"x": "Foo.swift:12"}\n',
        },
        baseline=[], citations={},
    )
    r = run(root)
    assert r.returncode == 0, r.stdout


def test_update_baseline_lowers_citation_count(tmp_path):
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "`Foo.swift:12`\n"},
        baseline=[], citations={"docs/a.md": 3},
    )
    r = subprocess.run([sys.executable, DETECTOR, "--root", str(root), "--update-baseline"],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stdout
    data = json.loads((root / "scripts" / "doc-references-baseline.json").read_text())
    assert data["line_citations"] == {"docs/a.md": 1}
    assert run(root).returncode == 0


def test_update_baseline_refuses_to_absorb_a_new_citation(tmp_path):
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "`Foo.swift:12`\n"},
        baseline=[], citations={},
    )
    r = subprocess.run([sys.executable, DETECTOR, "--root", str(root), "--update-baseline"],
                       capture_output=True, text=True)
    assert r.returncode == 1
    data = json.loads((root / "scripts" / "doc-references-baseline.json").read_text())
    assert data.get("line_citations") == {}


# --- --fix: shrink-only repair ---------------------------------------------


def _baseline(root):
    return json.loads((root / "scripts" / "doc-references-baseline.json").read_text())


def _fix(root):
    return subprocess.run([sys.executable, DETECTOR, "--root", str(root), "--fix"],
                          capture_output=True, text=True)


def test_fix_lowers_citation_count_and_drops_resolved_entry(tmp_path):
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "`Foo.swift:1` and `scripts/real.sh`.\n"},
        scripts=["real.sh"],
        baseline=[{"doc": "docs/a.md", "kind": "script", "target": "scripts/real.sh"}],
        citations={"docs/a.md": 3, "docs/gone.md": 2},
    )
    r = _fix(root)
    assert r.returncode == 0, r.stdout
    data = _baseline(root)
    assert data["line_citations"] == {"docs/a.md": 1}
    assert data["known_dangling"] == []


def test_fix_is_idempotent(tmp_path):
    root = make_repo(
        tmp_path, docs={"docs/a.md": "`Foo.swift:1`\n"},
        baseline=[], citations={"docs/a.md": 2},
    )
    _fix(root)
    first = (root / "scripts" / "doc-references-baseline.json").read_text()
    r = _fix(root)
    assert r.returncode == 0
    assert "fixed:" not in r.stdout
    assert (root / "scripts" / "doc-references-baseline.json").read_text() == first


def test_fix_never_absorbs_a_new_citation(tmp_path):
    """A new citation needs a prose edit, so --fix leaves the baseline alone and
    still fails, naming the line to edit."""
    root = make_repo(
        tmp_path, docs={"docs/a.md": "`Foo.swift:1`\n"},
        baseline=[], citations={},
    )
    before = (root / "scripts" / "doc-references-baseline.json").read_text()
    r = _fix(root)
    assert r.returncode == 1
    assert "docs/a.md:1: Foo.swift:1" in r.stdout
    assert (root / "scripts" / "doc-references-baseline.json").read_text() == before


def test_check_without_fix_never_writes(tmp_path):
    root = make_repo(
        tmp_path, docs={"docs/a.md": "plain\n"},
        baseline=[], citations={"docs/a.md": 2},
    )
    before = (root / "scripts" / "doc-references-baseline.json").read_text()
    r = run(root)
    assert r.returncode == 1
    assert "--fix" in r.stdout
    assert (root / "scripts" / "doc-references-baseline.json").read_text() == before


def test_fix_never_raises_a_baselined_count(tmp_path):
    root = make_repo(
        tmp_path, docs={"docs/a.md": "`Foo.swift:1` `Bar.swift:2`\n"},
        baseline=[], citations={"docs/a.md": 1},
    )
    r = _fix(root)
    assert r.returncode == 1
    assert _baseline(root)["line_citations"] == {"docs/a.md": 1}


def test_fix_never_raises_a_count_while_lowering_another(tmp_path):
    """A lowered count makes --fix write the file; a grown count in another doc
    must not ride along in that write."""
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "`Foo.swift:1` `Bar.swift:2`\n", "docs/b.md": "plain\n"},
        baseline=[], citations={"docs/a.md": 1, "docs/b.md": 1},
    )
    _fix(root)
    assert _baseline(root)["line_citations"] == {"docs/a.md": 1}


def test_link_anchor_and_line_word_citations_are_counted(tmp_path):
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "[x](Palace/Foo.swift#L12) and see Bar.swift line 76.\n"},
        baseline=[], citations={},
    )
    r = run(root)
    assert r.returncode == 1
    assert "docs/a.md:1: Foo.swift#L12" in r.stdout
    assert "docs/a.md:1: Bar.swift line 76" in r.stdout
# --- Anchors: claims a doc makes about the Swift tree ----------------------

SWIFT_STATE = """\
import Foundation

public enum BookState: Int, CaseIterable {
    case idle = 0
    // case commentedOut
    case loading,
         loaded
    case failed(reason: String,
                code: Int)
    @available(*, deprecated)
    case legacy

    enum Kind {
        case ebook, audio
    }

    var label: String {
        switch self {
        case .idle: return "idle"
        default: return "other"
        }
    }
}

public extension BookState {
    static let allowedTransitions: Set<Pair> = [
        .init(from: .idle, to: .loading),
        .init(from: .loading, to: .loaded),
        .init(from: .loading, to: .failed),
    ]
    struct Pair: Hashable { let from: BookState; let to: BookState }
}

final class Shelf {
    enum State { case empty, full }
    func setState(_ s: BookState) {}
}

extension Shelf {
    var count: Int { 0 }
}

enum Other { enum State { case on, off } }
"""

SWIFT_TEST = """\
import XCTest
final class ShelfTests: XCTestCase {
    func testSetState_moves() {}
}
"""

FRONT = "---\npurpose: A test doc.\nread_when: Testing.\n---\n\n"

DOC_OK = FRONT + """\
# Model

```mermaid
stateDiagram-v2
    %% transitions: BookState.allowedTransitions
    idle --> loading
    loading --> loaded
    loading --> failed
```

```mermaid
stateDiagram-v2
    %% states: Shelf.State
    [*] --> empty
    empty --> full : add
```

<!-- anchors
type: Shelf BookState
member: Shelf.setState Shelf.count BookState.allowedTransitions
cases: BookState = idle loading loaded failed legacy
cases: Shelf.State = empty full
test: ShelfTests ShelfTests.testSetState_moves KitTests
-->
"""


def anchored_repo(tmp_path, doc=DOC_OK, swift=SWIFT_STATE, extra=None):
    files = {
        "docs/model.md": doc,
        "Palace/Model/BookState.swift": swift,
        "PalaceTests/ShelfTests.swift": SWIFT_TEST,
        # A package's own test target counts as tests, not as app code.
        "Palace/Packages/Kit/Tests/KitTests/KitTests.swift":
            "import XCTest\nfinal class KitTests: XCTestCase {}\n",
        # Swift outside the app's source roots is not part of the tree's model.
        "tools/Scratch/Gone.swift": "struct Gone {}\n",
    }
    files.update(extra or {})
    return make_repo(tmp_path, docs=files, baseline=[], citations={})


def test_anchors_that_hold_pass(tmp_path):
    r = run(anchored_repo(tmp_path))
    assert r.returncode == 0, r.stdout
    assert "anchors hold" in r.stdout


def test_added_enum_case_turns_the_cases_anchor_red(tmp_path):
    """The reintroduction case: a PR adds a state and the doc's list fails until
    it names it."""
    swift = SWIFT_STATE.replace("    case legacy\n", "    case legacy\n    case paused\n")
    r = run(anchored_repo(tmp_path, swift=swift))
    assert r.returncode == 1
    assert "cases BookState differ from the code: the doc lacks paused" in r.stdout


def test_listed_case_missing_from_code_is_red(tmp_path):
    doc = DOC_OK.replace("failed legacy", "failed legacy archived")
    r = run(anchored_repo(tmp_path, doc=doc))
    assert r.returncode == 1
    assert "the code has no archived" in r.stdout


def test_cases_parse_skips_comments_and_nested_switch_cases(tmp_path):
    """`case .idle:` inside a switch and a commented-out case are not enum cases;
    a multi-line case with associated values is one case."""
    r = run(anchored_repo(tmp_path))
    assert "commentedOut" not in r.stdout
    assert r.returncode == 0, r.stdout


def test_qualified_nested_enum_resolves_to_its_parent(tmp_path):
    """`Shelf.State` and `Other.State` share a name; the qualifier picks one, and
    the bare name is ambiguous, so it fails rather than guessing."""
    doc = DOC_OK.replace("cases: Shelf.State = empty full", "cases: State = empty full")
    r = run(anchored_repo(tmp_path, doc=doc))
    assert r.returncode == 1
    assert "matches more than one enum" in r.stdout


def test_missing_type_member_and_test_are_red(tmp_path):
    doc = (DOC_OK.replace("type: Shelf BookState", "type: Shelf Gone")
           .replace("member: Shelf.setState", "member: Shelf.setStatus")
           .replace("test: ShelfTests ShelfTests.testSetState_moves",
                    "test: GoneTests ShelfTests.testNothing"))
    r = run(anchored_repo(tmp_path, doc=doc))
    assert r.returncode == 1
    assert "type Gone is not declared" in r.stdout
    assert "Shelf declares no setStatus" in r.stdout
    assert "test class GoneTests is not declared" in r.stdout
    assert "ShelfTests declares no testNothing" in r.stdout


def test_member_declared_in_an_extension_counts(tmp_path):
    r = run(anchored_repo(tmp_path))
    assert "count" not in r.stdout.replace("line citations", "")
    assert r.returncode == 0


def test_a_type_declared_only_in_tests_is_not_an_app_type(tmp_path):
    doc = DOC_OK.replace("type: Shelf BookState", "type: ShelfTests")
    r = run(anchored_repo(tmp_path, doc=doc))
    assert r.returncode == 1
    assert "type ShelfTests is not declared under Palace/" in r.stdout


def test_unreadable_anchor_line_fails_closed(tmp_path):
    doc = DOC_OK.replace("type: Shelf BookState", "types Shelf\nkind: Shelf")
    r = run(anchored_repo(tmp_path, doc=doc))
    assert r.returncode == 1
    assert "unreadable anchor line 'types Shelf'" in r.stdout
    assert "unreadable anchor line 'kind: Shelf'" in r.stdout


def test_enum_with_no_readable_case_fails_closed(tmp_path):
    swift = SWIFT_STATE + "\nenum Built {\n    #generateCases\n}\n"
    doc = DOC_OK.replace("cases: Shelf.State = empty full", "cases: Built = a")
    r = run(anchored_repo(tmp_path, doc=doc, swift=swift))
    assert r.returncode == 1
    assert "could not read any case of Built" in r.stdout


def test_transition_diagram_must_equal_the_code_table(tmp_path):
    doc = DOC_OK.replace("    loading --> failed\n", "    loaded --> idle\n")
    r = run(anchored_repo(tmp_path, doc=doc))
    assert r.returncode == 1
    assert "missing loading --> failed" in r.stdout
    assert "not in code loaded --> idle" in r.stdout


def test_added_transition_in_code_turns_the_diagram_red(tmp_path):
    swift = SWIFT_STATE.replace(
        "        .init(from: .loading, to: .failed),\n",
        "        .init(from: .loading, to: .failed),\n        .init(from: .failed, to: .idle),\n")
    r = run(anchored_repo(tmp_path, swift=swift))
    assert r.returncode == 1
    assert "missing failed --> idle" in r.stdout


def test_state_diagram_states_must_equal_the_enum(tmp_path):
    doc = DOC_OK.replace("    empty --> full : add\n", "    empty --> half\n")
    r = run(anchored_repo(tmp_path, doc=doc))
    assert r.returncode == 1
    assert "diagram states Shelf.State differ" in r.stdout
    assert "missing full" in r.stdout and "not in code half" in r.stdout


def test_anchored_doc_needs_purpose_and_read_when(tmp_path):
    doc = DOC_OK.replace("read_when: Testing.\n", "related: [nowhere.md]\n")
    r = run(anchored_repo(tmp_path, doc=doc))
    assert r.returncode == 1
    assert "front matter lacks `read_when:`" in r.stdout
    assert "names nowhere.md, which does not exist" in r.stdout


def test_fix_rewrites_cases_and_transitions_from_the_code(tmp_path):
    swift = (SWIFT_STATE.replace("    case legacy\n", "    case legacy\n    case paused\n")
             .replace("        .init(from: .loading, to: .failed),\n",
                      "        .init(from: .loading, to: .failed),\n"
                      "        .init(from: .failed, to: .paused),\n"))
    root = anchored_repo(tmp_path, swift=swift)
    r = _fix(root)
    assert r.returncode == 0, r.stdout
    doc = (root / "docs/model.md").read_text()
    assert "cases: BookState = idle loading loaded failed legacy paused" in doc
    assert "    failed --> paused\n" in doc
    assert "%% transitions: BookState.allowedTransitions" in doc


def test_fix_is_idempotent_on_anchored_docs(tmp_path):
    swift = SWIFT_STATE.replace("    case legacy\n", "    case legacy\n    case paused\n")
    root = anchored_repo(tmp_path, swift=swift)
    _fix(root)
    first = (root / "docs/model.md").read_text()
    r = _fix(root)
    assert "fixed:" not in r.stdout
    assert (root / "docs/model.md").read_text() == first


def test_fix_leaves_non_mechanical_breaks_and_names_them(tmp_path):
    doc = DOC_OK.replace("type: Shelf BookState", "type: Shelf Gone")
    root = anchored_repo(tmp_path, doc=doc)
    r = _fix(root)
    assert r.returncode == 1
    assert "type Gone is not declared" in r.stdout
    assert "type: Shelf Gone" in (root / "docs/model.md").read_text()


def test_check_without_fix_never_rewrites_a_doc(tmp_path):
    swift = SWIFT_STATE.replace("    case legacy\n", "    case legacy\n    case paused\n")
    root = anchored_repo(tmp_path, swift=swift)
    before = (root / "docs/model.md").read_text()
    r = run(root)
    assert r.returncode == 1
    assert "--fix" in r.stdout
    assert (root / "docs/model.md").read_text() == before


def test_prose_that_mentions_the_anchor_marker_is_not_a_block(tmp_path):
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "Declare claims in a `<!-- anchors -->` block.\n"},
        baseline=[], citations={},
    )
    r = run(root)
    assert r.returncode == 0, r.stdout


# --- Malformed claims fail instead of being skipped -------------------------


def test_block_closed_on_the_last_anchor_line_is_red(tmp_path):
    doc = DOC_OK.replace("ShelfTests.testSetState_moves KitTests\n-->",
                         "ShelfTests.testSetState_moves KitTests -->")
    r = run(anchored_repo(tmp_path, doc=doc))
    assert r.returncode == 1
    assert "an anchors block could not be read" in r.stdout


def test_block_opener_with_trailing_text_is_red(tmp_path):
    doc = DOC_OK.replace("<!-- anchors\n", "<!-- anchors (checked by CI)\n")
    r = run(anchored_repo(tmp_path, doc=doc))
    assert r.returncode == 1
    assert "an anchors block could not be read" in r.stdout


def test_mermaid_fence_with_trailing_space_is_still_checked(tmp_path):
    doc = (DOC_OK.replace("```mermaid\nstateDiagram-v2\n    %% transitions",
                          "```mermaid  \nstateDiagram-v2\n    %% transitions")
           .replace("    loading --> failed\n", "    loaded --> idle\n"))
    r = run(anchored_repo(tmp_path, doc=doc))
    assert r.returncode == 1
    assert "not in code loaded --> idle" in r.stdout


def test_diagram_claim_outside_a_mermaid_block_is_red(tmp_path):
    doc = DOC_OK + "\n%% transitions: BookState.allowedTransitions\n"
    r = run(anchored_repo(tmp_path, doc=doc))
    assert r.returncode == 1
    assert "not inside a ```mermaid block" in r.stdout


def test_crlf_doc_is_checked(tmp_path):
    doc = DOC_OK.replace("failed legacy", "failed legacy archived").replace("\n", "\r\n")
    r = run(anchored_repo(tmp_path, doc=doc))
    assert r.returncode == 1
    assert "the code has no archived" in r.stdout


def test_related_written_as_a_block_list_is_red(tmp_path):
    doc = DOC_OK.replace("read_when: Testing.\n", "read_when: Testing.\nrelated:\n  - x.md\n")
    r = run(anchored_repo(tmp_path, doc=doc))
    assert r.returncode == 1
    assert "`related:` is empty" in r.stdout


def test_type_qualified_transition_pair_is_read(tmp_path):
    swift = SWIFT_STATE.replace(".init(from: .idle, to: .loading)",
                                ".init(from: BookState.idle, to: .loading)")
    r = run(anchored_repo(tmp_path, swift=swift))
    assert r.returncode == 0, r.stdout


def test_unreadable_transition_pair_fails_closed(tmp_path):
    swift = SWIFT_STATE.replace(".init(from: .idle, to: .loading)",
                                ".init(from: start, to: .loading)")
    r = run(anchored_repo(tmp_path, swift=swift))
    assert r.returncode == 1
    assert "has a pair this check cannot read" in r.stdout


def test_enum_in_a_file_with_unbalanced_braces_fails_closed(tmp_path):
    swift = SWIFT_STATE + '\nlet pattern = /[{]/\n'
    r = run(anchored_repo(tmp_path, swift=swift))
    assert r.returncode == 1
    assert "could not parse Palace/Model/BookState.swift reliably" in r.stdout


def test_fix_keeps_edge_labels_and_note_positions(tmp_path):
    doc = DOC_OK.replace("    idle --> loading\n", "    idle --> loading : start\n    note right of idle : waits\n")
    swift = SWIFT_STATE.replace("        .init(from: .loading, to: .failed),\n",
                                "        .init(from: .loading, to: .failed),\n"
                                "        .init(from: .failed, to: .idle),\n")
    root = anchored_repo(tmp_path, doc=doc, swift=swift)
    assert _fix(root).returncode == 0
    text = (root / "docs/model.md").read_text()
    assert "    idle --> loading : start\n    note right of idle : waits\n" in text
    assert "    loading --> failed\n    failed --> idle\n" in text
# --- Coverage, stubs, renames, index rows, staging -------------------------

MODEL_DOC = FRONT + """\
# Domain model

<!-- anchors
type: Shelf
-->
"""

REDUCER = "enum CartReducer {\n    static func reduce() {}\n}\n"


def model_repo(tmp_path, doc=MODEL_DOC, extra=None, unmodelled=None, commit=False):
    files = {
        "docs/architecture/domain-model.md": doc,
        "docs/architecture/README.md": "# Index\n\n| Doc | What |\n|---|---|\n"
                                       "| [`domain-model.md`](./domain-model.md) | Model. |\n",
        "Palace/Model/Shelf.swift": "final class Shelf {\n    func setState() {}\n}\n",
    }
    files.update(extra or {})
    root = make_repo(tmp_path, docs=files, baseline=[], citations={})
    if unmodelled is not None:
        path = root / "scripts" / "doc-references-baseline.json"
        data = json.loads(path.read_text())
        data["unmodelled_types"] = unmodelled
        path.write_text(json.dumps(data))
        subprocess.run(["git", "add", "-A"], cwd=root, check=True)
    if commit:
        subprocess.run(["git", "-c", "user.email=t@t", "-c", "user.name=t", "commit",
                        "-qm", "base"], cwd=root, check=True)
    return root


def _run(root, *flags):
    return subprocess.run([sys.executable, DETECTOR, "--root", str(root), *flags],
                          capture_output=True, text=True)


def test_new_reducer_without_an_anchor_is_red(tmp_path):
    root = model_repo(tmp_path, extra={"Palace/Cart/CartReducer.swift": REDUCER})
    r = run(root)
    assert r.returncode == 1
    assert "not anchored in docs/architecture/domain-model.md" in r.stdout
    assert "  CartReducer" in r.stdout


def test_anchored_reducer_passes(tmp_path):
    doc = MODEL_DOC.replace("type: Shelf", "type: Shelf CartReducer") + "\n`CartReducer` totals a cart.\n"
    root = model_repo(tmp_path, doc=doc, extra={"Palace/Cart/CartReducer.swift": REDUCER})
    r = run(root)
    assert r.returncode == 0, r.stdout


def test_state_enum_counts_only_in_critical_path_dirs(tmp_path):
    state = "enum LoanState {\n    case a, b\n}\n"
    root = model_repo(tmp_path, extra={"Palace/MyBooks/LoanState.swift": state,
                                       "Palace/Settings/ThemeState.swift":
                                           state.replace("LoanState", "ThemeState")})
    r = run(root)
    assert r.returncode == 1
    assert "  LoanState" in r.stdout
    assert "ThemeState" not in r.stdout


def test_status_enum_in_a_critical_path_dir_needs_an_anchor(tmp_path):
    status = "enum BorrowRetryStatus {\n    case waiting, retrying, failed\n}\n"
    root = model_repo(tmp_path, extra={"Palace/MyBooks/BorrowRetryStatus.swift": status,
                                       "Palace/Settings/SyncStatus.swift":
                                           status.replace("BorrowRetryStatus", "SyncStatus")})
    r = run(root)
    assert r.returncode == 1
    assert "  BorrowRetryStatus" in r.stdout
    assert "SyncStatus" not in r.stdout


def test_a_status_struct_or_a_name_ending_in_status_text_is_not_a_model_type(tmp_path):
    root = model_repo(tmp_path, extra={
        "Palace/MyBooks/LoanStatus.swift": "struct LoanStatus {\n    let due: Int\n}\n",
        "Palace/MyBooks/Labels.swift": "enum LoanStatusText {\n    case a\n}\n"})
    r = run(root)
    assert r.returncode == 0, r.stdout


def test_fix_adds_a_stub_that_ci_rejects_and_local_commits_allow(tmp_path):
    root = model_repo(tmp_path, extra={"Palace/Cart/CartReducer.swift": REDUCER})
    r = _fix(root)
    doc = (root / "docs/architecture/domain-model.md").read_text()
    assert "type: CartReducer" in doc
    assert "STUB: `CartReducer` in `Palace/Cart/CartReducer.swift`" in doc
    assert r.returncode == 1
    assert "Stub entries left by --fix" in run(root).stdout
    assert _run(root, "--allow-stubs").returncode == 0
    again = _fix(root)
    assert "fixed:" not in again.stdout
    assert (root / "docs/architecture/domain-model.md").read_text() == doc


def test_baselined_type_that_is_now_anchored_is_stale_and_fix_drops_it(tmp_path):
    doc = MODEL_DOC.replace("type: Shelf", "type: Shelf CartReducer") + "\n`CartReducer` totals a cart.\n"
    root = model_repo(tmp_path, doc=doc, extra={"Palace/Cart/CartReducer.swift": REDUCER},
                      unmodelled=["CartReducer"])
    r = run(root)
    assert r.returncode == 1
    assert "anchored or gone" in r.stdout
    assert _fix(root).returncode == 0
    assert _baseline(root)["unmodelled_types"] == []


def test_fix_follows_a_clear_type_rename(tmp_path):
    doc = MODEL_DOC + "\nThe `Shelf` holds books. Shelf space is limited.\n"
    root = model_repo(tmp_path, doc=doc, commit=True)
    (root / "Palace/Model/Shelf.swift").write_text(
        "final class Bookshelf {\n    func setState() {}\n}\n")
    r = _fix(root)
    text = (root / "docs/architecture/domain-model.md").read_text()
    assert "type: Bookshelf" in text and "The `Bookshelf` holds books." in text
    assert "Shelf space is limited." in text
    assert r.returncode == 0, r.stdout
    assert "fixed:" not in _fix(root).stdout


def test_fix_follows_a_clear_member_rename(tmp_path):
    doc = MODEL_DOC.replace("type: Shelf", "type: Shelf\nmember: Shelf.setState")
    root = model_repo(tmp_path, doc=doc, commit=True)
    (root / "Palace/Model/Shelf.swift").write_text(
        "final class Shelf {\n    func updateState() {}\n}\n")
    r = _fix(root)
    assert "member: Shelf.updateState" in (root / "docs/architecture/domain-model.md").read_text()
    assert r.returncode == 0, r.stdout


def test_fix_leaves_an_unclear_rename_alone(tmp_path):
    root = model_repo(tmp_path, commit=True)
    (root / "Palace/Model/Shelf.swift").write_text(
        "final class Bookshelf {}\nfinal class Bookcase {}\n")
    r = _fix(root)
    assert r.returncode == 1
    assert "type Shelf is not declared" in r.stdout
    assert "type: Shelf" in (root / "docs/architecture/domain-model.md").read_text()


def test_fix_indexes_a_new_doc_with_its_purpose(tmp_path):
    root = model_repo(tmp_path, extra={
        "docs/architecture/new-thing.md": "---\npurpose: How the new thing works.\n"
                                          "read_when: Changing it.\n---\n\n# New\n"})
    assert run(root).returncode == 0  # this check does not own the index gate
    r = _fix(root)
    index = (root / "docs/architecture/README.md").read_text()
    assert "| [`new-thing.md`](./new-thing.md) | How the new thing works. |" in index
    assert r.returncode == 0, r.stdout


def test_fix_indexes_a_doc_without_purpose_as_a_stub(tmp_path):
    root = model_repo(tmp_path, extra={"docs/architecture/bare.md": "# Bare\n"})
    _fix(root)
    assert "STUB: say what this doc covers" in (root / "docs/architecture/README.md").read_text()
    assert run(root).returncode == 1
    assert _run(root, "--allow-stubs").returncode == 0


def _staged(root):
    return subprocess.run(["git", "diff", "--cached", "--name-only"], cwd=root,
                          capture_output=True, text=True).stdout.split()


def test_stage_adds_only_files_fix_changed(tmp_path):
    root = model_repo(tmp_path, extra={"Palace/Cart/CartReducer.swift": REDUCER}, commit=True)
    r = _run(root, "--fix", "--allow-stubs", "--stage")
    assert r.returncode == 0, r.stdout
    assert _staged(root) == ["docs/architecture/domain-model.md"]


def test_stage_refuses_a_file_with_unstaged_edits(tmp_path):
    root = model_repo(tmp_path, extra={"Palace/Cart/CartReducer.swift": REDUCER}, commit=True)
    model = root / "docs/architecture/domain-model.md"
    model.write_text(model.read_text() + "\nA draft line.\n")
    r = _run(root, "--fix", "--allow-stubs", "--stage")
    assert r.returncode == 1
    assert "not staged: docs/architecture/domain-model.md" in r.stdout
    assert _staged(root) == []


def test_a_member_anchor_also_anchors_its_type(tmp_path):
    doc = (MODEL_DOC.replace("type: Shelf", "type: Shelf\nmember: CartReducer.reduce")
           + "\n`CartReducer.reduce` totals a cart.\n")
    root = model_repo(tmp_path, doc=doc, extra={"Palace/Cart/CartReducer.swift": REDUCER})
    r = run(root)
    assert r.returncode == 0, r.stdout


def test_plural_line_word_citation_is_counted(tmp_path):
    root = make_repo(
        tmp_path,
        docs={"docs/a.md": "See TPPAnnotations.swift lines 440, 830.\n"},
        baseline=[], citations={},
    )
    r = run(root)
    assert r.returncode == 1
    assert "docs/a.md:1: TPPAnnotations.swift lines 440" in r.stdout


def test_anchor_without_any_description_does_not_cover_a_type(tmp_path):
    """Deleting a stub line but keeping its anchor must still fail in CI."""
    doc = MODEL_DOC.replace("type: Shelf", "type: Shelf CartReducer")
    root = model_repo(tmp_path, doc=doc, extra={"Palace/Cart/CartReducer.swift": REDUCER})
    r = run(root)
    assert r.returncode == 1
    assert "  CartReducer" in r.stdout


def test_short_type_anchor_matching_many_declarations_is_red(tmp_path):
    swift = "enum A { enum State { case x } }\nenum B { enum State { case y } }\n"
    doc = MODEL_DOC.replace("type: Shelf", "type: Shelf State")
    root = model_repo(tmp_path, doc=doc, extra={"Palace/AB/AB.swift": swift})
    r = run(root)
    assert r.returncode == 1
    assert "type State matches more than one declaration" in r.stdout


def test_exact_type_path_wins_over_a_nested_namesake(tmp_path):
    swift = "enum Strings { enum Shelf { } }\n"
    root = model_repo(tmp_path, extra={"Palace/S/Strings.swift": swift})
    assert run(root).returncode == 0


def test_rename_leaves_prose_and_front_matter_alone(tmp_path):
    doc = ("---\npurpose: A test doc.\nread_when: Testing.\nrelated: [setState-notes.md]\n---\n\n"
           "# Domain model\n\nWe setState rarely. Call `Shelf.setState` to move it.\n"
           "`setState` is the seam.\n\n"
           "<!-- anchors\ntype: Shelf\nmember: Shelf.setState\n-->\n")
    root = model_repo(tmp_path, doc=doc, extra={"docs/architecture/setState-notes.md": "# n\n"},
                      commit=True)
    (root / "Palace/Model/Shelf.swift").write_text(
        "final class Shelf {\n    func moveState() {}\n}\n")
    r = _fix(root)
    text = (root / "docs/architecture/domain-model.md").read_text()
    assert "member: Shelf.moveState" in text
    assert "Call `Shelf.moveState` to move it." in text
    assert "We setState rarely." in text
    # A bare `setState` may name something else; it is listed, not rewritten.
    assert "`setState` is the seam." in text
    assert "left `setState` in docs/architecture/domain-model.md unchanged" in r.stdout
    assert "related: [setState-notes.md]" in text


def test_member_rename_needs_the_same_kind(tmp_path):
    doc = MODEL_DOC.replace("type: Shelf", "type: Shelf\nmember: Shelf.setState")
    root = model_repo(tmp_path, doc=doc, commit=True)
    (root / "Palace/Model/Shelf.swift").write_text(
        "final class Shelf {\n    var count = 0\n}\n")
    r = _fix(root)
    assert r.returncode == 1
    assert "member: Shelf.setState" in (root / "docs/architecture/domain-model.md").read_text()


def test_stage_skips_repair_when_swift_has_unstaged_edits(tmp_path):
    root = model_repo(tmp_path, commit=True)
    (root / "Palace/Model/Shelf.swift").write_text(
        "final class Bookshelf {\n    func setState() {}\n}\n")
    (root / "docs/architecture/README.md").write_text("# Index\n\nedited\n| [`domain-model.md`](./domain-model.md) | Model. |\n")
    subprocess.run(["git", "add", "docs/architecture/README.md"], cwd=root, check=True)
    r = _run(root, "--fix", "--allow-stubs", "--stage")
    assert "doc repair skipped" in r.stdout
    assert "type: Shelf" in (root / "docs/architecture/domain-model.md").read_text()
    assert _staged(root) == ["docs/architecture/README.md"]


def test_stage_refuses_a_temporary_index(tmp_path):
    root = model_repo(tmp_path, extra={"Palace/Cart/CartReducer.swift": REDUCER}, commit=True)
    import shutil
    temp_index = root / ".git" / "next-index-123.lock"
    shutil.copy(root / ".git" / "index", temp_index)  # git builds it from the real index
    env = dict(os.environ, GIT_INDEX_FILE=str(temp_index))
    r = subprocess.run([sys.executable, DETECTOR, "--root", str(root), "--fix",
                        "--allow-stubs", "--stage"], capture_output=True, text=True, env=env)
    assert r.returncode == 1
    assert "uses a temporary index" in r.stdout


def test_fix_never_writes_a_baseline_outside_the_tree(tmp_path):
    """A fixture that links scripts/ to another checkout (as the hook tests do)
    must not have --fix rewrite that checkout's baseline."""
    other = tmp_path / "other"
    (other / "scripts").mkdir(parents=True)
    baseline = other / "scripts" / "doc-references-baseline.json"
    baseline.write_text(json.dumps({"known_dangling": [
        {"doc": "docs/x.md", "kind": "script", "target": "scripts/gone.py"}],
        "line_citations": {"docs/x.md": 3}}))
    before = baseline.read_text()
    fixture = tmp_path / "fixture"
    (fixture / "docs").mkdir(parents=True)
    (fixture / "docs" / "a.md").write_text("plain\n")
    (fixture / "scripts").symlink_to(other / "scripts")
    subprocess.run(["git", "init", "-q"], cwd=fixture, check=True)
    subprocess.run(["git", "add", "docs"], cwd=fixture, check=True)
    r = _run(fixture, "--fix", "--allow-stubs")
    assert "doc repair skipped: scripts/ resolves outside this tree" in r.stdout
    assert baseline.read_text() == before
