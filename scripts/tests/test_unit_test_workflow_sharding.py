"""Wiring of the sharded Unit Tests workflow (.github/workflows/unit-testing.yml).

Follows test_ci_reporting_never_reddens_board.py, which reads the same workflow
as YAML.

The scripts have their own tests. These pin how the workflow connects them,
because each connection below is one whose loss would leave CI green while
testing less: a matrix that does not read the plan's shard count, a gate that
does not run the union check, a skipped build that the gate reads as a pass
when tests WERE required, a re-run that cannot replace its own artifacts.
"""
from __future__ import annotations

import json
import os
import re
import subprocess
from pathlib import Path

import pytest

yaml = pytest.importorskip("yaml")

REPO = Path(__file__).resolve().parents[2]
WF = REPO / ".github/workflows/unit-testing.yml"
DOC = yaml.safe_load(WF.read_text())
# PyYAML reads the bare key `on` as the boolean True.
TRIGGERS = DOC.get("on", DOC.get(True))
JOBS = DOC["jobs"]


def _steps(job):
    return JOBS[job]["steps"]


def _run_text(job):
    return "\n".join(s.get("run", "") for s in _steps(job))


def test_pull_requests_are_not_path_filtered_at_the_workflow_level():
    """A workflow skipped by paths-ignore never reports, so a required
    `build-and-test` would wait forever; the changes job decides instead."""
    pr = TRIGGERS["pull_request"] or {}
    assert "paths-ignore" not in pr and "paths" not in pr


def test_superseded_runs_are_cancelled():
    assert DOC["concurrency"]["cancel-in-progress"] is True
    assert "pull_request.number" in DOC["concurrency"]["group"]


def test_changes_job_runs_the_selection_script_and_exposes_its_decision():
    run = _run_text("changes")
    assert "scripts/ci-test-selection.py decide" in run and "--github-output" in run
    for key in ("run", "mode", "selected"):
        assert JOBS["changes"]["outputs"][key] == "${{ steps.decide.outputs.%s }}" % key
    # The relevance decision is the selection script's first guard on a PR.
    text = (REPO / "scripts/ci-test-selection.py").read_text()
    assert "ci-unit-test-relevance.py" in text


def _changes_step(name):
    found = [s for s in _steps("changes") if s.get("name") == name]
    assert len(found) == 1, name
    return found[0]


SELECTOR_ON = ("github.event_name == 'pull_request' && (env.SELECTION_SWITCH == 'package' "
               "|| env.SELECTION_SWITCH == 'impact')")


def test_the_switch_defaults_to_impact_and_every_step_reads_it_from_the_job():
    """Unset, the repository variable selects at `impact`; `off` stays the kill switch."""
    job = JOBS["changes"]
    assert job["env"]["SELECTION_SWITCH"] == "${{ vars.CI_TEST_SELECTION || 'impact' }}"
    assert "vars.CI_TEST_SELECTION" not in yaml.safe_dump(job["steps"])


def test_the_decide_step_runs_full_when_the_switch_is_off(tmp_path):
    step = next(s for s in _steps("changes") if s.get("id") == "decide")
    (tmp_path / "scripts").symlink_to(REPO / "scripts")
    (tmp_path / "changed.txt").write_text("Palace/Packages/PalaceBookModel/Sources/X.swift\n")
    (tmp_path / "labels.txt").write_text("")
    (tmp_path / "selection").mkdir()
    (tmp_path / "selection/proposal-impact.json").write_text(json.dumps(
        {"stage": "impact", "mode": "selected", "classes": {"PalaceTests/TPPBookTests": "x"},
         "reasons": ["x"]}))
    for name in ("out", "summary"):
        (tmp_path / name).write_text("")
    base = {**os.environ, "GITHUB_OUTPUT": str(tmp_path / "out"),
            "GITHUB_STEP_SUMMARY": str(tmp_path / "summary"), "EVENT": "pull_request",
            "BASE_REF": "develop", "HEAD_REF": "fix/x"}
    modes = {}
    for switch in ("off", "impact"):
        subprocess.run(["bash", "-c", step["run"]], cwd=tmp_path, check=True, capture_output=True,
                       env={**base, "SWITCH": switch})
        modes[switch] = json.loads((tmp_path / "selection/selection.json").read_text())["mode"]
    assert modes == {"off": "full", "impact": "selected"}


def test_changes_job_reads_the_switch_the_labels_and_the_base():
    step = next(s for s in _steps("changes") if s.get("id") == "decide")
    env = step["env"]
    assert env["SWITCH"] == "${{ env.SELECTION_SWITCH }}"
    assert env["BASE_REF"] == "${{ github.base_ref }}" and env["HEAD_REF"] == "${{ github.head_ref }}"
    assert env["EVENT"] == "${{ github.event_name }}"
    run = step["run"]
    assert '--switch "${SWITCH:-off}"' in run
    # An absent list or labels file passes no flag, which the script reads as full.
    assert "[ -f changed.txt ] && ARGS+=(--changed changed.txt)" in run
    assert "[ -f labels.txt ] && ARGS+=(--labels labels.txt)" in run
    assert "--proposal selection/proposal-impact.json" in run
    listing = _changes_step("List the changed files and labels")["run"]
    # Labels are read live so a re-run after labelling sees `full-ci`, and a
    # failed read leaves no file behind (written to .tmp, moved on success).
    assert "/issues/$PR/labels" in listing and "mv labels.tmp labels.txt" in listing
    assert "/pulls/$PR/files" in listing and "mv changed.tmp changed.txt" in listing
    # A renamed file's old path is a changed path too.
    assert ".previous_filename // empty" in listing


def test_the_selector_runs_only_when_a_stage_is_switched_on_and_cannot_fail_the_job():
    propose = _changes_step("Propose a selection")
    assert propose["if"] == "${{ " + SELECTOR_ON + " }}"
    assert propose["continue-on-error"] is True
    run = propose["run"]
    assert "scripts/ci-test-impact.py propose" in run
    assert "--out selection/proposal-impact.json" in run
    # The merge commit's own diff joins the API list, and the project diff is taken.
    assert "git diff --name-only --no-renames HEAD^1 HEAD" in run
    assert "git diff HEAD^1 HEAD -- Palace.xcodeproj/project.pbxproj" in run
    full = _changes_step("Checkout for the selector")
    assert full["if"] == "${{ " + SELECTOR_ON + " }}" and full["with"]["fetch-depth"] == 2
    sparse = _changes_step("Checkout")
    assert sparse["if"] == "${{ !(" + SELECTOR_ON + ") }}"


def test_the_selection_is_uploaded_and_read_by_the_build_and_the_gate():
    up = [s for s in _steps("changes") if "upload-artifact" in s.get("uses", "")]
    assert len(up) == 1 and up[0]["with"]["name"] == "test-selection"
    assert up[0]["with"]["if-no-files-found"] == "error"
    for job in ("build", "build-and-test"):
        names = [s["with"].get("name") for s in _steps(job) if "download-artifact" in s.get("uses", "")]
        assert "test-selection" in names, job
    plan = _run_text("build")
    assert '--selection "$RUNNER_TEMP/selection/selection.json"' in plan
    # Each download lands where its reader looks.
    build_dl = next(s for s in _steps("build") if s.get("with", {}).get("name") == "test-selection")
    assert build_dl["with"]["path"] == "${{ runner.temp }}/selection"
    gate_dl = next(s for s in _steps("build-and-test") if s.get("with", {}).get("name") == "test-selection")
    assert gate_dl["with"]["path"] == "selection"
    assert "--selection selection/selection.json" in _run_text("build-and-test")


def test_the_shard_count_and_mode_come_from_the_plan():
    """A selected run may use fewer shards than UNIT_TEST_SHARDS; the matrix,
    verify-union and the gate all read the plan, not the variable."""
    run = _run_text("build")
    assert 'scripts/ci-test-shards.py shards --plan "$PLAN"' in run
    assert JOBS["build"]["outputs"]["mode"] == "${{ steps.plan.outputs.mode }}"
    assert "mode=" in run


def test_the_gate_checks_the_plan_against_the_selection():
    run = _run_text("build-and-test")
    assert ("scripts/ci-test-selection.py check-plan --selection selection/selection.json "
            "--plan plan/shard-plan.json") in run
    step = next(s for s in _steps("build-and-test") if "check-plan" in s.get("run", ""))
    assert step["if"] == "steps.eval.outputs.verify == 'true'"


@pytest.mark.parametrize("job,cond", [
    # The merge queue runs neither: the pull request's build and shards did.
    # The build starts at once; the shards wait for the cheap checks (preflight).
    ("build", "needs.changes.outputs.run == 'true' && github.event_name != 'merge_group'"),
    ("test", "needs.preflight.result == 'success' && needs.changes.outputs.run == 'true' && github.event_name != 'merge_group'"),
])
def test_build_and_test_run_only_when_the_changes_require_it(job, cond):
    assert JOBS[job]["if"] == cond
    assert "changes" in (JOBS[job]["needs"] if isinstance(JOBS[job]["needs"], list)
                         else [JOBS[job]["needs"]])


def test_the_matrix_is_the_plans_shard_list():
    assert JOBS["test"]["strategy"]["matrix"]["shard"] == "${{ fromJSON(needs.build.outputs.shards) }}"
    assert JOBS["test"]["strategy"]["fail-fast"] is False
    assert JOBS["build"]["outputs"]["shards"] == "${{ steps.plan.outputs.shards }}"


def test_the_build_plans_from_the_enumerated_bundle_with_the_configured_count():
    run = _run_text("build")
    assert "build-for-testing" in run
    assert "scripts/ci-test-shards.py plan" in run
    # The planner enumerates (and re-enumerates once) only when handed the
    # xctestrun and destination; with --enumeration alone it reads a file.
    plan = run[run.index("scripts/ci-test-shards.py plan"):]
    assert '--xctestrun "$XCTESTRUN"' in plan
    assert '--destination "id=${{ steps.sim.outputs.id }}"' in plan
    assert "UNIT_TEST_SHARDS" in run
    assert isinstance(DOC["env"]["UNIT_TEST_SHARDS"], int) and DOC["env"]["UNIT_TEST_SHARDS"] >= 1


def test_the_shards_use_the_builds_xcode():
    setup = _steps("test")[0]
    assert setup["uses"].startswith("maxim-lobanov/setup-xcode")
    assert setup["with"]["xcode-version"] == "${{ needs.build.outputs.xcode }}"


def test_each_shard_runs_its_plan_slice_without_rebuilding():
    run = _run_text("test")
    assert "scripts/ci-run-test-shard.sh" in run
    assert "xcodebuild build" not in run and "xcodebuild test " not in run


def test_the_gate_runs_the_union_check_and_reads_skips_narrowly():
    gate = JOBS["build-and-test"]
    run = _run_text("build-and-test")
    assert "scripts/ci-test-shards.py verify-union" in run
    # `skipped` is a pass ONLY when the changes job said nothing relevant changed.
    assert re.search(r'if \[ "\$RUN" = "false" \]; then\s+if \[ "\$BUILD" = "skipped" \] && '
                     r'\[ "\$TEST" = "skipped" \]', run)
    assert 'if [ "$TEST" != "success" ]' in run and 'if [ "$BUILD" != "success" ]' in run
    assert gate["if"] == "always()"


def test_per_shard_uploads_can_be_replaced_by_a_rerun():
    """A re-run shard uploads under the same artifact name as the attempt it
    replaces; without overwrite the upload fails and the gate reads the old
    report."""
    for s in _steps("test"):
        if "upload-artifact" in s.get("uses", ""):
            assert s["with"].get("overwrite") is True, s["name"]


def test_the_shard_runner_keeps_retry_scoping():
    """Same guard as test_xcode_test_retry_scoping.py, for the sharded runner."""
    text = (REPO / "scripts/ci-run-test-shard.sh").read_text()
    code = [ln for ln in text.splitlines() if not ln.strip().startswith("#")]
    retry = [ln for ln in code if ln.strip().startswith("RETRY_ITER_ARGS=(-retry")]
    assert retry and "-test-iterations" in retry[0]
    assert not [ln for ln in code if "-test-repetition-relaunch-enabled" in ln]


def _submodule_paths():
    text = (REPO / ".gitmodules").read_text()
    return re.findall(r"^\s*path\s*=\s*(\S+)\s*$", text, flags=re.M)


def _submodules_read_by_tests():
    """Submodule paths that a PalaceTests source names in a string literal,
    e.g. BookmarkSpecConformanceTests reading "mobile-specs/bookmarks" through
    #filePath. Those files exist at run time only if the job checked them out."""
    subs = _submodule_paths()
    found = set()
    for f in (REPO / "PalaceTests").rglob("*.swift"):
        text = f.read_text(errors="ignore")
        for s in subs:
            if re.search(r'"' + re.escape(s) + r'(/[^"]*)?"', text):
                found.add(s)
    return found


def test_the_census_of_submodules_read_by_tests_finds_the_spec_corpus():
    """Guards the census below against matching nothing and passing vacuously."""
    assert "mobile-specs" in _submodules_read_by_tests()


def test_each_shard_checks_out_every_submodule_the_tests_read():
    """The shard checkout has no submodules (the tests run from built products),
    so a test reading a submodule's files through #filePath fails on whichever
    shard it lands on. Run 36787452931: five BookmarkSpecConformanceTests failed
    all three iterations on shard 2 because mobile-specs was absent."""
    run = _run_text("test")
    for sub in sorted(_submodules_read_by_tests()):
        assert re.search(r"git\b.*\bsubmodule update --init\b.*\b" + re.escape(sub) + r"\b", run), sub


def _step(job, name):
    found = [s for s in _steps(job) if s.get("name") == name]
    assert len(found) == 1, f"{job}: expected one step named {name!r}, found {len(found)}"
    return found[0]


def test_the_report_job_checks_that_every_planned_class_ran():
    """Coverage measured over a run that lost classes reads as a coverage drop
    (run 36797084975: three floors 'failed' after a runner hang)."""
    step = next(s for s in _steps("report") if s.get("id") == "completeness")
    assert "scripts/ci-test-shards.py verify-union" in step["run"]
    assert "complete=" in step["run"] and "reason" in step["run"]
    downloads = {s["with"].get("name") or s["with"].get("pattern")
                 for s in _steps("report") if "download-artifact" in s.get("uses", "")}
    assert {"shard-plan", "shard-report-*"} <= downloads


def test_coverage_floors_are_not_evaluated_on_an_incomplete_run_and_say_why():
    """An incomplete run abstains and names the reason; the required check, not
    this step, is what then fails the run (test_coverage_workflow_wiring.py)."""
    step = _step("report", "Enforce Coverage Floors")
    run = step["run"]
    assert "steps.completeness.outputs.complete" in run
    assert "--incomplete-reason" in run and "${REASON:-unknown}" in run, \
        "an incomplete run must carry the reason into the enforcer, not drop it"
    assert "Coverage floors not evaluated" in run and "floors_status=abstained" in run, \
        "an incomplete run must report that the floors were not evaluated"
    assert "scripts/enforce_coverage_floors.py" in run


def test_runner_failures_are_named_separately_in_the_summary_and_the_pr_comment():
    for name in ("Generate GitHub Step Summary", "Post PR Comment with Results"):
        s = _step("report", name)
        text = s.get("run") or s["with"]["script"]
        assert "steps.parse_results.outputs.runner_failures" in text, name
        assert "steps.completeness.outputs.complete" in text, name


def test_partial_results_of_a_crashed_shard_are_uploaded():
    """Run 36961391002: xcodebuild crashed mid-pass, no TestResults.xcresult was
    written, and the failure text was lost. The shard keeps the unmerged
    bundles and pass logs in shard-out/partial; the workflow must upload them."""
    steps = _steps("test")
    check = next(s for s in steps if s.get("id") == "partial")
    assert check["if"] == "always()"
    assert "shard-out/partial" in check["run"] and "present=true" in check["run"]
    upload = next(s for s in steps
                  if "upload-artifact" in s.get("uses", "")
                  and "partial-test-results" in s["with"]["name"])
    assert upload["if"].startswith("always()")
    assert "steps.partial.outputs.present == 'true'" in upload["if"]
    assert upload["with"]["path"].rstrip("/").endswith("shard-out/partial")
    assert upload["with"]["if-no-files-found"] == "warn"
    assert upload.get("continue-on-error") is True


def test_the_report_job_prints_each_shards_overhead_share():
    step = _step("report", "Per-shard fixed overhead")
    assert step.get("if") == "always()"
    assert step.get("continue-on-error") is True, "a measurement must never redden the run"
    assert "scripts/ci-test-shards.py overhead" in step["run"]
    assert "shard-reports" in step["run"]


def test_the_impact_stage_fetches_the_coverage_map_and_its_distance_from_the_base():
    """A map the selector cannot read, or a distance it cannot prove, must
    leave the flag off, so an app change runs the full suite."""
    fetch = _changes_step("Fetch the coverage map")
    assert fetch["if"] == ("${{ github.event_name == 'pull_request' && "
                           "env.SELECTION_SWITCH == 'impact' }}")
    assert fetch["continue-on-error"] is True
    run = fetch["run"]
    # Only a completed dispatched run on develop in this repository, newest first.
    assert fetch["env"]["WORKFLOW_FILE"] == "unit-testing.yml"
    assert "actions/workflows/$WORKFLOW_FILE/runs?branch=develop&event=workflow_dispatch&status=completed" in run
    assert "sort_by(.created_at) | reverse" in run
    assert 'select(.head_repository.full_name == "\'"$REPO"\'" and .conclusion == "success")' in run
    assert 'select(.name == "test-coverage-map" and .expired == false)' in run
    assert "-n test-coverage-map -D coverage-map" in run
    # The map must be the one that run built.
    assert 'if [ "$MAP_COMMIT" != "$HEAD" ]; then' in run and "rm -rf coverage-map" in run
    # Only an ancestor of the base has a distance; any other status writes none.
    assert "BASE=$(git rev-parse HEAD^1)" in run
    assert 'compare/$MAP_COMMIT...$BASE' in run
    assert 'if .status == "ahead" or .status == "identical" then .ahead_by else empty end' in run
    assert "&& [ -s map-behind.tmp ]; then" in run and "mv map-behind.tmp map-behind.txt" in run
    steps = [s.get("name") for s in _steps("changes")]
    assert steps.index("Fetch the coverage map") < steps.index("Propose a selection")
    propose = _changes_step("Propose a selection")["run"]
    assert "[ -f coverage-map/coverage-map.json ] && MAP+=(--coverage-map coverage-map/coverage-map.json)" in propose
    assert '[ -f map-behind.txt ] && MAP+=(--map-behind "$(cat map-behind.txt)")' in propose
    assert '"${MAP[@]}"' in propose


DISPATCH_ON_DEVELOP = "github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/develop'"


def test_a_dispatched_run_on_develop_records_coverage_and_builds_the_map():
    """The nightly dispatch is the only run that writes class records; the
    map job joins every shard's records, and the changes job reads the map
    by the artifact name this job uploads."""
    shard = next(s for s in _steps("test") if s.get("id") == "tests")
    env = shard["env"]["TEST_RUNNER_PALACE_COVERAGE_MAP_DIR"]
    assert DISPATCH_ON_DEVELOP in env and "coverage-records" in env and "|| ''" in env
    observer = (REPO / "PalaceTests/Coverage/CoverageMapObserver.swift").read_text()
    assert 'directoryKey = "PALACE_COVERAGE_MAP_DIR"' in observer
    up = next(s for s in _steps("test") if s.get("name") == "Upload coverage records")
    assert DISPATCH_ON_DEVELOP in up["if"] and "!cancelled()" in up["if"]
    assert up["with"]["name"] == "coverage-records-${{ matrix.shard }}"
    assert up["with"]["path"] == "${{ runner.temp }}/coverage-records/"

    job = JOBS["coverage-map"]
    assert set(job["needs"]) >= {"build", "test", "build-and-test"}
    # A failed run still gets a map (marked not passed); a cancelled one does not.
    assert "!cancelled()" in job["if"] and "always()" not in job["if"] and DISPATCH_ON_DEVELOP in job["if"]
    assert "needs.build.result == 'success'" in job["if"]
    names = {s.get("with", {}).get("name") or s.get("with", {}).get("pattern")
             for s in job["steps"] if "download-artifact" in s.get("uses", "")}
    assert names == {"test-products", "coverage-records-*"}
    build = next(s for s in job["steps"] if s.get("name") == "Build the coverage map")
    assert build["env"]["PASSED"] == "${{ needs.build-and-test.result == 'success' }}"
    run = build["run"]
    assert "scripts/ci-coverage-map.py build" in run and '--suite-passed "$PASSED"' in run
    assert '--commit "$GITHUB_SHA"' in run and "--out coverage-map/coverage-map.json" in run
    assert 'RECORDS+=(--records "$d")' in run
    assert '[ "${#BINS[@]}" -eq 1 ]' in run
    upload = next(s for s in job["steps"] if "upload-artifact" in s.get("uses", ""))
    assert upload["with"]["name"] == "test-coverage-map"
    assert upload["with"]["if-no-files-found"] == "error"
    fetch = _changes_step("Fetch the coverage map")["run"]
    assert ".name == \"test-coverage-map\"" in fetch and "coverage-map/coverage-map.json" in fetch


def test_the_coverage_map_job_is_not_a_required_input_of_the_gate():
    """It runs after the gate on the nightly only; a pull request never waits on it."""
    assert "coverage-map" not in JOBS["build-and-test"]["needs"]


def test_the_coverage_map_job_cannot_turn_the_nightly_red():
    """The audit and the nightly history read the run's conclusion as the tests'
    result; a map that fails to build must leave it to the tests, and say so."""
    job = JOBS["coverage-map"]
    assert job.get("continue-on-error") is True
    last = job["steps"][-1]
    assert last["name"] == "Say that no map was built"
    # A failed upload continues on error, so it is named here explicitly.
    assert last["if"] == "${{ failure() || steps.upload_map.outcome == 'failure' }}"
    upload = next(s for s in job["steps"] if s.get("name") == "Upload the coverage map")
    assert upload["id"] == "upload_map" and upload["continue-on-error"] is True
    assert "GITHUB_STEP_SUMMARY" in last["run"] and "::warning" in last["run"]
    assert "coverage-map" not in JOBS["build-and-test"]["needs"]


def test_the_shard_step_runs_one_worker_so_the_main_pass_needs_no_clone():
    """ci-run-test-shard.sh runs the main pass on the warmed template only when it
    is given one worker; a larger default brings back the clone's start-up."""
    step = next(s for s in _steps("test") if s.get("name") == "Run test shard")
    assert step["env"]["CI_TEST_WORKERS"] == "${{ github.event.inputs.workers || '1' }}"
