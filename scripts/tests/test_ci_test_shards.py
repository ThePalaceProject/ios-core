"""Tests for scripts/ci-test-shards.py — the CI test-shard planner and checks.

The failure this tooling must never have is a test class that runs in NO
shard. xcodebuild ignores an `-only-testing:` name that matches nothing, so a
class the split drops produces a green shard and simply never executes. Most
of this file pins that property from each side: the plan partitions the
classes, the per-shard check sees a class that did not run, and the gate's
union check sees a class that ran nowhere or twice. Each check also has a
clean-path assertion, because a check that fails everything is as useless as
one that passes everything.
"""
from __future__ import annotations

import importlib.util
import json
import random
import subprocess
import sys
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "scripts" / "ci-test-shards.py"
spec = importlib.util.spec_from_file_location("ci_test_shards", SCRIPT)
shards = importlib.util.module_from_spec(spec)
spec.loader.exec_module(shards)

TIMINGS = json.loads((REPO / "scripts" / "ci-test-timings.json").read_text())
ISOLATED = shards.read_isolated(REPO / "scripts" / "ci-isolated-serial-tests.txt")


def _realistic_classes() -> list[str]:
    """Every class the committed timings know, as PalaceTests, plus TenPrint."""
    names = sorted(TIMINGS["classes"])
    out = [f"PalaceTests/{n}" for n in names if n != "C64ConversionTests"]
    out.append("TenPrintCoverTests/C64ConversionTests")
    return out


def _enumeration(classes, methods=2, extra_ids=()):
    ids = [f"{c}/test{i}()" for c in classes for i in range(methods)]
    return {"errors": [], "values": [{"testPlan": "Palace", "disabledTests": [],
                                      "enabledTests": [{"identifier": i} for i in [*ids, *extra_ids]]}]}


def _plan(n, classes=None, timings=TIMINGS):
    """About ten tests per class, as in the real suite (12,352 tests in 1,304 classes)."""
    classes = classes or _realistic_classes()
    return shards.build_plan(classes, timings, n, ISOLATED, counts=_counts(classes))


# --------------------------------------------------------------------------
# Partition: every class exactly once
# --------------------------------------------------------------------------

@pytest.mark.parametrize("n", [1, 2, 3, 4, 5, 7])
def test_every_class_lands_in_exactly_one_shard(n):
    classes = _realistic_classes()
    plan = _plan(n, classes)
    union = []
    for k in range(n):
        union += shards.shard_classes(plan, k, "parallel")
        union += shards.shard_classes(plan, k, "serial")
    assert sorted(union) == sorted(classes)
    assert len(union) == len(set(union))


def test_isolated_classes_run_only_in_the_serial_pass():
    plan = _plan(3)
    for k in range(3):
        par = set(shards.shard_classes(plan, k, "parallel"))
        ser = set(shards.shard_classes(plan, k, "serial"))
        assert not par & set(ISOLATED)
        assert ser <= set(ISOLATED)
    placed = [c for k in range(3) for c in shards.shard_classes(plan, k, "serial")]
    assert sorted(placed) == sorted(ISOLATED)


def test_every_extra_is_placed_on_a_real_shard():
    for n in (1, 2, 4):
        plan = _plan(n)
        assert set(plan["extras"]) == set(shards.EXTRAS)
        assert all(0 <= k < n for k in plan["extras"].values())


def test_check_plan_rejects_a_dropped_class():
    classes = _realistic_classes()
    plan = _plan(3, classes)
    del plan["classes"][classes[10]]
    with pytest.raises(shards.PlanError, match="missing"):
        shards.check_plan(plan, classes)


def test_check_plan_rejects_an_out_of_range_shard():
    classes = _realistic_classes()
    plan = _plan(3, classes)
    plan["classes"][classes[0]] = 3
    with pytest.raises(shards.PlanError, match="out-of-range"):
        shards.check_plan(plan, classes)


def test_a_duplicated_class_in_the_enumeration_is_refused():
    classes = _realistic_classes()
    with pytest.raises(shards.PlanError, match="twice"):
        shards.build_plan(classes + classes[:1], TIMINGS, 2, ISOLATED)


def test_an_isolated_name_that_matches_nothing_is_refused():
    """A misspelt isolated class would be skipped by the parallel pass AND
    unmatched by the serial one — it would run in neither."""
    with pytest.raises(shards.PlanError, match="match no enumerated class"):
        shards.build_plan(_realistic_classes(), TIMINGS, 2, ISOLATED + ["PalaceTests/NoSuchTests"])


def test_an_empty_isolated_list_is_refused(tmp_path):
    f = tmp_path / "iso.txt"
    f.write_text("# only comments\n\n")
    with pytest.raises(shards.PlanError):
        shards.read_isolated(f)


# --------------------------------------------------------------------------
# Determinism
# --------------------------------------------------------------------------

def test_the_same_inputs_give_the_same_plan_whatever_their_order():
    classes = _realistic_classes()
    shuffled = classes[:]
    random.Random(7).shuffle(shuffled)
    assert _plan(4, classes) == _plan(4, shuffled)


def test_a_new_class_without_timing_does_not_move_any_other_class():
    classes = _realistic_classes()
    before = _plan(4, classes)
    after = _plan(4, classes + ["PalaceTests/BrandNewFeatureTests"])
    moved = {c for c in classes if before["classes"][c] != after["classes"][c]}
    assert moved == set()
    assert after["classes"]["PalaceTests/BrandNewFeatureTests"] == \
        shards.stable_shard("PalaceTests/BrandNewFeatureTests", 4)
    assert "PalaceTests/BrandNewFeatureTests" in after["hashed"]


def test_stable_shard_does_not_use_the_salted_builtin_hash():
    """hash() of a str changes per interpreter; the placement must not."""
    code = ("import importlib.util,sys;"
            f"s=importlib.util.spec_from_file_location('m',{str(SCRIPT)!r});"
            "m=importlib.util.module_from_spec(s);s.loader.exec_module(m);"
            "print(m.stable_shard('PalaceTests/SomeTests', 7))")
    outs = {subprocess.run([sys.executable, "-c", code], capture_output=True, text=True,
                           env={"PYTHONHASHSEED": seed}).stdout for seed in ("1", "2", "3")}
    assert len(outs) == 1 and outs != {""}


# --------------------------------------------------------------------------
# Balance
# --------------------------------------------------------------------------

@pytest.mark.parametrize("n", [2, 3, 4, 5])
def test_shards_are_balanced_on_the_committed_timings(n):
    plan = _plan(n)
    load = plan["estimated_seconds"]
    # Longest-first can miss the optimum by at most the largest single unit.
    scale = TIMINGS["class_scale"]
    biggest = max(max(TIMINGS["classes"].values()) * scale + 10 * shards.PER_TEST_OVERHEAD_SECONDS,
                  *TIMINGS["extras"].values(),
                  TIMINGS["serial_launch_seconds"])
    assert max(load) - min(load) <= biggest
    assert max(load) <= 1.10 * (sum(load) / n)


def test_balance_uses_the_timings_rather_than_the_hash():
    """Mutating the assignment to hash-only must visibly unbalance the shards."""
    classes = [f"PalaceTests/C{i}" for i in range(40)]
    timings = {"class_scale": 1.0, "extras": {"streaming-on": 1, "packages": 1},
               "classes": {f"C{i}": (100.0 if i < 4 else 1.0) for i in range(40)}}
    plan = shards.build_plan(classes + ["TenPrintCoverTests/T"], timings, 4, ["PalaceTests/C39"])
    heavy = {plan["classes"][f"PalaceTests/C{i}"] for i in range(4)}
    assert heavy == {0, 1, 2, 3}, "the four heavy classes must be spread one per shard"


def test_the_isolated_classes_share_one_shard_and_its_launch_is_counted():
    """#1912, #1918, #1922, #1924: the shard with the serial pass ran out of
    budget. The pass's xcodebuild launch (~250 s) was in no estimate, and with
    isolated classes spread by class, every shard holding one paid it."""
    classes = [f"PalaceTests/C{i}" for i in range(40)] + ["PalaceTests/I1", "PalaceTests/I2",
                                                          "TenPrintCoverTests/T"]
    timings = {"class_scale": 1.0, "extras": {"streaming-on": 0.0, "packages": 0.0},
               "serial_launch_seconds": 200.0,
               "classes": {**{f"C{i}": 20.0 for i in range(40)}, "I1": 5.0, "I2": 5.0}}
    plan = shards.build_plan(classes, timings, 4, ["PalaceTests/I1", "PalaceTests/I2"])
    k = plan["classes"]["PalaceTests/I1"]
    assert plan["classes"]["PalaceTests/I2"] == k, "one serial pass, on one shard"
    per_shard = [sum(1 for c, s in plan["classes"].items() if s == i and c.startswith("PalaceTests/C"))
                 for i in range(4)]
    # 1010 s over 4 shards: the serial shard carries 210 s of serial pass, so it
    # takes fewer of the 20 s classes than any other shard.
    assert per_shard[k] < min(n for i, n in enumerate(per_shard) if i != k)
    assert plan["estimated_seconds"][k] >= 210.0
    assert max(plan["estimated_seconds"]) - min(plan["estimated_seconds"]) <= 210.0
    assert shards.shard_classes(plan, k, "serial") == ["PalaceTests/I1", "PalaceTests/I2"]


def test_the_serial_pass_weighs_its_classes_test_counts():
    classes = ["PalaceTests/A", "PalaceTests/I", "TenPrintCoverTests/T"]
    timings = {"class_scale": 1.0, "extras": {}, "serial_launch_seconds": 100.0,
               "classes": {"A": 10.0, "I": 5.0, "T": 0.0}}
    counts = {"PalaceTests/A": 0, "PalaceTests/I": 50, "TenPrintCoverTests/T": 0}
    plan = shards.build_plan(classes, timings, 2, ["PalaceTests/I"], counts=counts)
    # 100 s launch + 5 s of tests + 50 x 0.24 s between them.
    assert max(plan["estimated_seconds"]) == 117.0


def test_the_committed_plan_puts_every_isolated_class_on_one_shard():
    plan = _plan(4)
    assert len({plan["classes"][c] for c in ISOLATED}) == 1


def test_regenerated_timings_keep_the_serial_launch_cost():
    doc = shards.timings_doc([{"A": 1.0}], [1], {"serial_launch_seconds": 260.0})
    assert doc["serial_launch_seconds"] == 260.0
    assert shards.timings_doc([{"A": 1.0}], [1], {})["serial_launch_seconds"] == 250.0


def test_class_scale_converts_class_seconds_before_extras_are_weighed():
    classes = ["PalaceTests/A", "PalaceTests/B", "TenPrintCoverTests/T"]
    t = {"classes": {"A": 10.0, "B": 10.0, "T": 0.0},
         "extras": {"streaming-on": 25.0, "packages": 0.0}}
    unscaled = shards.build_plan(classes, {**t, "class_scale": 1.0}, 2, ["PalaceTests/B"])
    scaled = shards.build_plan(classes, {**t, "class_scale": 3.0}, 2, ["PalaceTests/B"])
    # Unscaled, the 25 s ON leg outweighs either class and gets a shard to
    # itself; at 3x the classes are the heavy units and it rides with one.
    assert unscaled["estimated_seconds"] == [25.0, 20.0]
    assert scaled["estimated_seconds"] == [55.0, 30.0]


def test_test_counts_weigh_each_class_in_wall_time():
    """A class of many fast tests costs its per-test overhead; without the count the
    planner put the streaming-ON leg beside the shard that already took longest."""
    classes = ["PalaceTests/Many", "PalaceTests/Few", "TenPrintCoverTests/T"]
    t = {"class_scale": 1.0, "classes": {"Many": 10.0, "Few": 20.0, "T": 0.0},
         "extras": {"streaming-on": 30.0, "packages": 0.0}}
    counts = {"PalaceTests/Many": 100, "PalaceTests/Few": 2, "TenPrintCoverTests/T": 0}
    by_seconds = shards.build_plan(classes, t, 2, [])
    by_wall = shards.build_plan(classes, t, 2, [], counts=counts)
    # Durations alone: Few (20) and Many (10) share a shard, the 30 s leg has the other.
    assert by_seconds["classes"]["PalaceTests/Many"] == by_seconds["classes"]["PalaceTests/Few"]
    # Wall time: Many is 10 + 100 x 0.24 = 34 s, the heaviest unit, so it is alone.
    assert by_wall["classes"]["PalaceTests/Many"] != by_wall["classes"]["PalaceTests/Few"]
    assert by_wall["extras"]["streaming-on"] == by_wall["classes"]["PalaceTests/Few"]
    assert sorted(by_wall["estimated_seconds"]) == [34.0, 50.5]


def test_test_counts_leave_an_untimed_class_hashed():
    classes = ["PalaceTests/A", "PalaceTests/New", "TenPrintCoverTests/T"]
    t = {"classes": {"A": 5.0, "T": 1.0}, "extras": {}}
    plan = shards.build_plan(classes, t, 2, [], counts={"PalaceTests/New": 50})
    assert plan["hashed"] == ["PalaceTests/New"]
    assert plan["classes"]["PalaceTests/New"] == shards.stable_shard("PalaceTests/New", 2)


# A timings file of summed test durations, which has no per_test_overhead_seconds.
DURATION_TIMINGS = {k: v for k, v in TIMINGS.items() if k != "per_test_overhead_seconds"}


def test_the_full_plan_from_a_selection_weighs_test_counts():
    classes = _realistic_classes()
    counts = {c: (200 if i % 7 == 0 else 3) for i, c in enumerate(sorted(classes))}
    t = DURATION_TIMINGS
    plan = shards.plan_for_selection(classes, counts, t, 4, ISOLATED, None)
    assert plan["classes"] == shards.build_plan(classes, t, 4, ISOLATED, counts=counts)["classes"]
    assert plan["classes"] != shards.build_plan(classes, t, 4, ISOLATED)["classes"]


def test_a_selected_plan_weighs_test_counts():
    classes = _realistic_classes()
    wanted = [c for c in sorted(classes) if c not in ISOLATED][:300]
    counts = {c: (200 if i % 7 == 0 else 3) for i, c in enumerate(sorted(classes))}
    plan = shards.plan_for_selection(classes, counts, DURATION_TIMINGS, 4, ISOLATED, _select(wanted))
    assert plan["mode"] == "selected" and plan["shards"] > 1
    args = (wanted, DURATION_TIMINGS, plan["shards"], [], ())
    assert plan["classes"] == shards.build_plan(*args, check_bundles=False, counts=counts)["classes"]
    assert plan["classes"] != shards.build_plan(*args, check_bundles=False)["classes"]


# --------------------------------------------------------------------------
# Enumeration parsing
# --------------------------------------------------------------------------

def test_enumeration_yields_target_slash_class():
    doc = _enumeration(["PalaceTests/A", "TenPrintCoverTests/T"])
    assert shards.classes_from_enumeration(doc) == ["PalaceTests/A", "TenPrintCoverTests/T"]


def test_a_class_with_no_test_methods_is_not_planned():
    """PalaceTestCase and friends enumerate as bare "Target/Class"; they run
    nothing, so requiring a shard to show them running would fail every run."""
    doc = _enumeration(["PalaceTests/A"], extra_ids=["PalaceTests/PalaceTestCase"])
    assert shards.classes_from_enumeration(doc) == ["PalaceTests/A"]


def test_enumeration_errors_are_refused():
    doc = _enumeration(["PalaceTests/A"])
    doc["errors"] = ["could not launch"]
    with pytest.raises(shards.PlanError, match="errors"):
        shards.classes_from_enumeration(doc)


# xcodebuild lists a bundle whose test runner crashed before reporting its
# tests as a one-part identifier, sometimes with an empty `errors` list
# (reproduced by aborting the PalaceTests host at launch). Runs 37352420633,
# 37358674499 and 37366744068 failed on exactly that shape.
def _bare_bundle(classes, bundle, errors=()):
    doc = _enumeration(classes, extra_ids=[bundle])
    doc["errors"] = list(errors)
    return doc


def test_a_bare_bundle_without_its_classes_is_an_incomplete_enumeration():
    doc = _bare_bundle(["PalaceTests/A"], "TenPrintCoverTests")
    assert shards.enumeration_problems(doc) == [
        "test bundle 'TenPrintCoverTests' is listed without its tests"]
    with pytest.raises(shards.PlanError, match="'TenPrintCoverTests' is listed without its tests"):
        shards.classes_from_enumeration(doc)


def test_a_bare_bundle_alongside_its_classes_is_still_incomplete():
    """Some of the bundle's classes being present does not show all of them are."""
    doc = _bare_bundle(["PalaceTests/A", "TenPrintCoverTests/T"], "PalaceTests")
    assert shards.enumeration_problems(doc) == [
        "test bundle 'PalaceTests' is listed without its tests"]
    with pytest.raises(shards.PlanError, match="'PalaceTests' is listed without its tests"):
        shards.classes_from_enumeration(doc)


def test_a_complete_enumeration_has_no_problems():
    doc = _enumeration(["PalaceTests/A", "TenPrintCoverTests/T"],
                       extra_ids=["PalaceTests/PalaceTestCase"])
    assert shards.enumeration_problems(doc) == []


def test_enumeration_errors_are_a_problem_even_without_a_bare_bundle():
    doc = _enumeration(["PalaceTests/A", "TenPrintCoverTests/T"])
    doc["errors"] = ["xctest (1) encountered an error"]
    assert shards.enumeration_problems(doc) == [
        "xcodebuild reported errors: ['xctest (1) encountered an error']"]


def test_a_malformed_identifier_is_still_refused_as_unrecognised():
    doc = _enumeration(["PalaceTests/A"], extra_ids=["PalaceTests/A/b/c"])
    with pytest.raises(shards.PlanError, match="unrecognised"):
        shards.classes_from_enumeration(doc)


class _Runner:
    """Stands in for xcodebuild: writes the next canned document per call."""

    def __init__(self, docs, codes=None):
        self.docs, self.codes, self.calls = list(docs), list(codes or [0] * len(docs)), 0

    def __call__(self, path):
        # xcodebuild exits 64 when the output path already exists.
        assert not Path(path).exists(), "enumeration output path already exists"
        doc = self.docs[self.calls]
        self.calls += 1
        Path(path).write_text(json.dumps(doc))
        return self.codes[self.calls - 1]


GOOD = _enumeration(["PalaceTests/A", "TenPrintCoverTests/T"])


def test_an_incomplete_enumeration_is_retried_once_and_logged(tmp_path):
    out = tmp_path / "enumeration.json"
    run, log = _Runner([_bare_bundle(["PalaceTests/A"], "TenPrintCoverTests"), GOOD]), []
    doc = shards.enumerate_tests(run, out, log=log.append)
    assert run.calls == 2
    assert shards.classes_from_enumeration(doc) == ["PalaceTests/A", "TenPrintCoverTests/T"]
    assert json.loads(out.read_text()) == GOOD
    assert any("attempt 1 of 2" in m and "'TenPrintCoverTests'" in m for m in log)
    # The incomplete output is kept for diagnosis next to the good one.
    kept = json.loads((tmp_path / "enumeration.attempt1.json").read_text())
    assert {"identifier": "TenPrintCoverTests"} in kept["values"][0]["enabledTests"]


def test_a_complete_enumeration_runs_once(tmp_path):
    run, log = _Runner([GOOD]), []
    shards.enumerate_tests(run, tmp_path / "e.json", log=log.append)
    assert run.calls == 1
    assert log == []


def test_an_enumeration_incomplete_twice_fails_closed(tmp_path):
    bad = _bare_bundle(["PalaceTests/A"], "PalaceTests")
    run = _Runner([bad, bad, GOOD])
    with pytest.raises(shards.PlanError, match="incomplete after 2 attempts.*'PalaceTests'"):
        shards.enumerate_tests(run, tmp_path / "e.json", log=lambda m: None)
    assert run.calls == 2


def test_an_xcodebuild_failure_is_not_retried(tmp_path):
    run = _Runner([GOOD, GOOD], codes=[65, 0])
    with pytest.raises(shards.PlanError, match="exited 65"):
        shards.enumerate_tests(run, tmp_path / "e.json", log=lambda m: None)
    assert run.calls == 1


def test_enumeration_without_values_is_refused():
    with pytest.raises(shards.PlanError, match="values"):
        shards.classes_from_enumeration({"errors": []})


def test_a_missing_test_bundle_is_refused():
    with pytest.raises(shards.PlanError, match="TenPrintCoverTests"):
        shards.check_targets(["PalaceTests/A"])


def test_an_unknown_test_bundle_is_refused():
    with pytest.raises(shards.PlanError, match="does not know"):
        shards.check_targets(["PalaceTests/A", "TenPrintCoverTests/T", "PalaceUITests/U"])


# --------------------------------------------------------------------------
# Result bundles: per-shard and union checks
# --------------------------------------------------------------------------

def _tests_doc(classes_to_results: dict[str, list[str]]) -> dict:
    bundles: dict[str, list] = {}
    for c, results in classes_to_results.items():
        target, cls = c.split("/")
        cases = [{"nodeType": "Test Case", "name": f"t{i}()", "result": r}
                 for i, r in enumerate(results)]
        bundles.setdefault(target, []).append(
            {"nodeType": "Test Suite", "name": cls, "children": cases})
    return {"testNodes": [{"nodeType": "Test Plan", "name": "Palace", "children": [
        {"nodeType": "Unit test bundle", "name": b, "children": suites}
        for b, suites in bundles.items()]}]}


def _small_plan():
    classes = ["PalaceTests/A", "PalaceTests/B", "PalaceTests/C", "TenPrintCoverTests/T"]
    timings = {"class_scale": 1.0, "extras": {"streaming-on": 1.0, "packages": 1.0},
               "classes": {"A": 5.0, "B": 4.0, "C": 3.0, "T": 1.0}}
    return shards.build_plan(classes, timings, 2, ["PalaceTests/C"])


def _report(plan, shard, drop=(), add=(), results=None):
    mine = [c for c in shards.shard_classes(plan, shard, "all") if c not in drop] + list(add)
    doc = _tests_doc({c: (results or {}).get(c, ["Passed"]) for c in mine})
    return shards.verify_shard(plan, shard, doc)


def test_verify_shard_clean_path():
    plan = _small_plan()
    for k in range(2):
        r = _report(plan, k)
        assert r["missing"] == [] and r["foreign"] == []
        assert sorted(r["executed"]) == shards.shard_classes(plan, k, "all")


def test_verify_shard_reports_a_class_that_did_not_run():
    plan = _small_plan()
    victim = shards.shard_classes(plan, 0, "all")[0]
    assert _report(plan, 0, drop=[victim])["missing"] == [victim]


def test_verify_shard_reports_a_class_from_another_shard():
    plan = _small_plan()
    other = shards.shard_classes(plan, 1, "all")[0]
    assert _report(plan, 0, add=[other])["foreign"] == [other]


def test_an_all_skipped_class_is_not_missing_but_is_not_executed_either():
    plan = _small_plan()
    c = shards.shard_classes(plan, 0, "all")[0]
    r = _report(plan, 0, results={c: ["Skipped", "Skipped"]})
    assert r["missing"] == []
    assert c in r["skipped_only"] and c not in r["executed"]


def test_a_failed_class_still_counts_as_run():
    plan = _small_plan()
    c = shards.shard_classes(plan, 0, "all")[0]
    r = _report(plan, 0, results={c: ["Failed", "Passed"]})
    assert c in r["executed"] and r["missing"] == []


def test_verify_union_clean_path():
    plan = _small_plan()
    assert shards.verify_union(plan, [_report(plan, 0), _report(plan, 1)]) == []


def test_verify_union_catches_a_missing_shard_report():
    plan = _small_plan()
    problems = shards.verify_union(plan, [_report(plan, 0)])
    assert any("expected one report" in p for p in problems)
    assert any("ran in no shard" in p for p in problems)


def test_a_missing_fifth_report_turns_the_gate_red():
    """Five shards: the gate expects a report from shard 4 too. Four reports
    covering shards 0-3 are not enough, whatever classes they carry."""
    timings = {"class_scale": 1.0, "extras": {"streaming-on": 1.0, "packages": 1.0},
               "classes": {f"C{i}": 10.0 for i in range(25)}}
    classes = [f"PalaceTests/C{i}" for i in range(25)] + ["TenPrintCoverTests/T"]
    plan = shards.build_plan(classes, timings, 5, ["PalaceTests/C0"])
    assert plan["shards"] == 5
    reports = [_report(plan, k) for k in range(4)]
    problems = shards.verify_union(plan, reports)
    assert any("expected one report from each of shards 0..4, got [0, 1, 2, 3]" in p for p in problems)
    assert shards.verify_union(plan, reports + [_report(plan, 4)]) == []


def test_the_workflow_runs_five_shards():
    """Five: at four, a balanced shard's test step used about 80% of its budget
    on a normal runner, and slow runners overran it with no failing test."""
    import yaml
    doc = yaml.safe_load((REPO / ".github/workflows/unit-testing.yml").read_text())
    assert doc["env"]["UNIT_TEST_SHARDS"] == 5


def test_verify_union_says_why_a_class_did_not_run():
    plan = _small_plan()
    victim = shards.shard_classes(plan, 1, "all")[0]
    r1 = _report(plan, 1, drop=[victim])
    r1["missing"], r1["missing_reason"] = [victim], "time-limit"
    problems = shards.verify_union(plan, [_report(plan, 0), r1])
    assert any(f"because the shard hit its time limit before it ran them: {victim}" in p
               for p in problems)
    r1["missing_reason"] = "runner-failure"
    problems = shards.verify_union(plan, [_report(plan, 0), r1])
    assert any("because a test runner failed before it ran them" in p for p in problems)


def test_verify_shard_records_the_reason_only_when_a_class_is_missing():
    plan = _small_plan()
    mine = shards.shard_classes(plan, 0, "all")
    full = shards.verify_shard(plan, 0, _tests_doc({c: ["Passed"] for c in mine}), "time-limit")
    assert full["missing"] == [] and full["missing_reason"] is None
    cut = shards.verify_shard(plan, 0, _tests_doc({c: ["Passed"] for c in mine[1:]}), "time-limit")
    assert cut["missing"] == [mine[0]] and cut["missing_reason"] == "time-limit"


def test_a_selected_run_names_the_classes_it_left_out_as_not_selected():
    plan = {**_small_plan(), "mode": "selected", "enumerated": 50}
    note = shards.unselected_note(plan)
    assert note.startswith(f"{50 - len(plan['classes'])} class(es) did not run, because they "
                           "were not selected for this change")
    assert shards.unselected_note({**_small_plan(), "mode": "full", "enumerated": 50}) is None


def test_verify_union_catches_a_class_run_twice():
    plan = _small_plan()
    dup = shards.shard_classes(plan, 1, "all")[0]
    problems = shards.verify_union(plan, [_report(plan, 0, add=[dup]), _report(plan, 1)])
    assert any("more than one shard" in p and dup in p for p in problems)


def test_verify_union_catches_a_class_dropped_inside_a_shard():
    plan = _small_plan()
    victim = shards.shard_classes(plan, 1, "all")[0]
    problems = shards.verify_union(plan, [_report(plan, 0), _report(plan, 1, drop=[victim])])
    assert any(victim in p for p in problems)


def test_verify_union_catches_a_class_the_plan_does_not_name():
    plan = _small_plan()
    problems = shards.verify_union(plan, [_report(plan, 0, add=["PalaceTests/Ghost"]),
                                          _report(plan, 1)])
    assert any("does not name" in p for p in problems)


# --------------------------------------------------------------------------
# Timings from CI logs
# --------------------------------------------------------------------------

LOG = "\n".join([
    "test (shard 0)\tRun test shard\t2026-09-30T20:31:14Z Test case 'FooTests.testA()' passed on 'Clone 1 of iPhone 16 Pro - Palace (1)' (1.500 seconds)",
    "test (shard 0)\tRun test shard\t2026-09-30T20:31:15Z Test case 'FooTests.testB()' failed on 'Clone 1 of iPhone 16 Pro - Palace (1)' (0.500 seconds)",
    "test (shard 0)\tRun test shard\t2026-09-30T20:31:16Z Test Case '-[PalaceTests.BarTests testC]' passed (2.000 seconds).",
    "test (shard 0)\tRun LCP-streaming flag consumers' suites with the flag ON\t2026 Test Case '-[PalaceTests.FooTests testA]' passed (9.000 seconds).",
])


def test_class_seconds_sum_both_log_forms_and_skip_the_on_leg():
    secs, depth = shards.class_seconds_from_log(LOG)
    assert secs == {"FooTests": 2.0, "BarTests": 2.0}
    assert depth == 1.0


# `gh run view --log` names every step "UNKNOWN STEP" on current runners, so the
# ON leg is found by the env block GitHub prints at the start of its step.
# Real lines from run 46464747448, shards 0 and 1: the same test once in the main
# pass and once in the ON leg.
UNKNOWN_STEP_LOG = "\n".join([
    'test (shard 0)\tUNKNOWN STEP\t2026-11-30T18:03:13.2663110Z ##[group]Run set -o pipefail',
    "test (shard 0)\tUNKNOWN STEP\t2026-11-30T18:13:35.8079950Z Test case 'AudiobookSAMLReauthTests.testShouldNotTriggerSAMLReauthForWrongDomain()' passed on 'Clone 1 of iPhone 17 Pro - Palace (4636)' (0.008 seconds)",
    'test (shard 1)\tUNKNOWN STEP\t2026-11-30T17:47:58.9397500Z ##[group]Run set -euo pipefail',
    'test (shard 1)\tUNKNOWN STEP\t2026-11-30T17:47:58.9575240Z env:',
    'test (shard 1)\tUNKNOWN STEP\t2026-11-30T17:47:58.9575400Z   UNIT_TEST_SHARDS: 4',
    'test (shard 1)\tUNKNOWN STEP\t2026-11-30T17:47:58.9575600Z   MD_APPLE_SDK_ROOT: /Applications/Xcode_26.6.app',
    'test (shard 1)\tUNKNOWN STEP\t2026-11-30T17:47:58.9575820Z   BUILD_CONTEXT: ci',
    'test (shard 1)\tUNKNOWN STEP\t2026-11-30T17:47:58.9576000Z   TEST_RUNNER_PALACE_TEST_LCP_STREAMING: on',
    'test (shard 1)\tUNKNOWN STEP\t2026-11-30T17:47:58.9576240Z ##[endgroup]',
    "test (shard 1)\tUNKNOWN STEP\t2026-11-30T17:50:20.5952840Z Test Case '-[PalaceTests.AudiobookSAMLReauthTests testShouldNotTriggerSAMLReauthForWrongDomain]' passed (0.026 seconds).",
    'test (shard 1)\tUNKNOWN STEP\t2026-11-30T17:59:29.3295670Z ##[group]Run mkdir -p snapshot-failures',
])


def test_the_on_leg_is_skipped_when_every_step_is_unknown():
    secs, depth = shards.class_seconds_from_log(UNKNOWN_STEP_LOG)
    assert secs == {"AudiobookSAMLReauthTests": 0.008}
    assert depth == 1.0


def test_the_on_leg_ends_at_the_next_step():
    # A test line from shard 1's main pass, placed after the step that follows
    # the ON leg: it counts again.
    later = ("test (shard 1)\tUNKNOWN STEP\t2026-11-30T17:30:28.6098850Z Test case "
             "'TPPProblemDocumentCacheManagerTests.testClearCachedDoc_nonexistentKey_doesNotCrash()' "
             "passed on 'Clone 1 of iPhone 17 Pro - Palace (6619)' (0.016 seconds)")
    secs, _ = shards.class_seconds_from_log(UNKNOWN_STEP_LOG + "\n" + later)
    assert secs == {"AudiobookSAMLReauthTests": 0.008, "TPPProblemDocumentCacheManagerTests": 0.016}


# Run 48495730188, shard 2: two classes whose summed test durations were about
# 2 s and 0.3 s took 28 s and 40 s from suite start to suite end.
SUITE_LOG = "\n".join([
    "2026-12-10T07:52:32.8618350Z Test Suite 'Selected tests' started at 2026-12-10 07:52:32.199.",
    "2026-12-10T07:52:32.8794840Z Test Suite 'PalaceTests.xctest' started at 2026-12-10 07:52:32.201.",
    "2026-12-10T07:52:32.8915670Z Test Suite 'BarTests' started at 2026-12-10 07:52:32.202.",
    "2026-12-10T07:52:33.7585010Z Test Case '-[PalaceTests.BarTests testC]' passed (2.000 seconds).",
    "2026-12-10T07:53:01.2091240Z Test Suite 'BarTests' passed at 2026-12-10 07:53:00.202.",
    "2026-12-10T07:53:01.2681680Z Test Suite 'BazTests' started at 2026-12-10 07:53:00.500.",
    "2026-12-10T07:53:01.7585010Z Test Case '-[PalaceTests.BazTests testD]' failed (0.300 seconds).",
    "2026-12-10T07:53:41.2091240Z Test Suite 'BazTests' failed at 2026-12-10 07:53:40.500.",
    "2026-12-10T07:53:41.3091240Z Test Suite 'PalaceTests.xctest' failed at 2026-12-10 07:53:40.600.",
    "2026-12-10T07:53:41.4091240Z Test Suite 'Selected tests' failed at 2026-12-10 07:53:40.700.",
])


def test_a_class_weighs_its_suite_wall_time_not_its_test_durations():
    secs, depth = shards.class_seconds_from_log(SUITE_LOG)
    assert secs == {"BarTests": 28.0, "BazTests": 40.0}
    assert depth == 1.0


def test_a_suite_with_no_end_line_keeps_its_test_durations():
    cut = "\n".join(SUITE_LOG.splitlines()[:7])  # BazTests never ends
    secs, _ = shards.class_seconds_from_log(cut)
    assert secs == {"BarTests": 28.0, "BazTests": 0.3}


def test_the_on_leg_suites_do_not_add_to_the_class():
    on_leg = "\n".join([
        'test (shard 0)\tUNKNOWN STEP\t2026-12-10T08:00:00.0Z ##[group]Run set -euo pipefail',
        'test (shard 0)\tUNKNOWN STEP\t2026-12-10T08:00:00.1Z   TEST_RUNNER_PALACE_TEST_LCP_STREAMING: on',
        "test (shard 0)\tUNKNOWN STEP\t2026-12-10T08:00:01.0Z Test Suite 'BarTests' started at 2026-12-10 08:00:01.000.",
        "test (shard 0)\tUNKNOWN STEP\t2026-12-10T08:00:02.0Z Test Case '-[PalaceTests.BarTests testC]' passed (1.000 seconds).",
        "test (shard 0)\tUNKNOWN STEP\t2026-12-10T08:09:00.0Z Test Suite 'BarTests' passed at 2026-12-10 08:09:00.000.",
    ])
    secs, _ = shards.class_seconds_from_log(SUITE_LOG + "\n" + on_leg)
    assert secs["BarTests"] == 28.0


def test_regenerated_timings_hold_suite_walls_so_add_no_per_test_overhead():
    doc = shards.timings_doc([{"A": 1.0, "EgressAuditGateCase": 1.0}], [1], {})
    assert doc["classes"] == {"A": 1.0}, "a per-run class is never planned"
    assert doc["per_test_overhead_seconds"] == 0.0
    assert shards.per_test_overhead(doc) == 0.0
    assert shards.per_test_overhead({}) == shards.PER_TEST_OVERHEAD_SECONDS


def test_with_suite_walls_the_test_count_adds_nothing():
    classes = ["PalaceTests/Many", "PalaceTests/Few", "TenPrintCoverTests/T"]
    t = {"class_scale": 1.0, "per_test_overhead_seconds": 0.0, "extras": {},
         "classes": {"Many": 10.0, "Few": 20.0, "T": 0.0}}
    counts = {"PalaceTests/Many": 100, "PalaceTests/Few": 2, "TenPrintCoverTests/T": 0}
    plan = shards.build_plan(classes, t, 2, [], counts=counts)
    assert sorted(plan["estimated_seconds"]) == [10.0, 20.0]


def test_extra_legs_that_weigh_nothing_still_get_a_shard_each():
    """Weighed at 0, longest-first would put both legs on the lightest shard,
    and that job would run the flag-ON leg and the package tests back to back."""
    classes = [f"PalaceTests/C{i}" for i in range(20)] + ["TenPrintCoverTests/T"]
    t = {"class_scale": 1.0, "extras": {"streaming-on": 0.0, "packages": 0.0},
         "classes": {**{f"C{i}": 10.0 for i in range(20)}, "T": 10.0}}
    plan = shards.build_plan(classes, t, 5, [])
    assert plan["extras"] == {"streaming-on": 0, "packages": 1}
    assert max(plan["estimated_seconds"]) - min(plan["estimated_seconds"]) <= 10.0


def test_with_one_shard_both_extra_legs_share_it():
    classes = ["PalaceTests/A", "TenPrintCoverTests/T"]
    t = {"classes": {"A": 1.0, "T": 1.0}, "extras": {"streaming-on": 0.0, "packages": 0.0}}
    plan = shards.build_plan(classes, t, 1, [])
    assert plan["extras"] == {"streaming-on": 0, "packages": 0}


def test_the_committed_timings_are_suite_walls_with_weightless_extras():
    assert TIMINGS["per_test_overhead_seconds"] == 0.0
    assert set(TIMINGS["extras"].values()) == {0.0}


def test_a_retried_run_reports_its_depth():
    retried = LOG + "\n" + LOG.splitlines()[1].replace("failed", "passed")
    _, depth = shards.class_seconds_from_log(retried)
    assert depth == pytest.approx(4 / 3)


def test_a_retried_or_thin_run_is_not_used_for_timings():
    big = {f"C{i}": 1.0 for i in range(shards.MIN_CLASSES_PER_RUN)}
    assert shards.usable_run(big, 1.0)
    assert not shards.usable_run(big, 1.3)
    assert not shards.usable_run({"C": 1.0}, 1.0)


def test_timings_doc_takes_the_median_and_scales_to_a_typical_run():
    runs = [{"A": 1.0, "B": 10.0}, {"A": 3.0, "B": 10.0}, {"A": 2.0, "B": 40.0}]
    doc = shards.timings_doc(runs, [1, 2, 3], {})
    assert doc["classes"] == {"A": 2.0, "B": 10.0}
    # run totals 11, 13, 42 against a median sum of 12 -> median ratio 13/12
    assert doc["class_scale"] == pytest.approx(13 / 12, abs=1e-3)


def test_the_committed_timings_file_is_well_formed():
    assert TIMINGS["class_scale"] > 0
    assert set(TIMINGS["extras"]) == set(shards.EXTRAS)
    assert TIMINGS["serial_launch_seconds"] > 0
    assert len(TIMINGS["classes"]) > 500
    assert len(TIMINGS["runs"]) >= shards.MIN_RUNS


# --------------------------------------------------------------------------
# Allowance kills (the shard's second chance)
# --------------------------------------------------------------------------

KILL = "Test exceeded execution time allowance of 2 minutes"


def _case(ident, result, messages=(), repetitions=None):
    node = {"nodeType": "Test Case", "name": ident.split("/")[1], "nodeIdentifier": ident,
            "result": result,
            "children": [{"nodeType": "Failure Message", "name": m} for m in messages]}
    if repetitions:
        node["children"] = [{"nodeType": "Repetition", "name": f"R{i}", "result": r,
                             "children": [{"nodeType": "Failure Message", "name": m} for m in ms]}
                            for i, (r, ms) in enumerate(repetitions)]
    return node


def _doc(*cases, bundle="PalaceTests"):
    return {"testNodes": [{"nodeType": "Test Plan", "children": [
        {"nodeType": "Unit test bundle", "name": bundle, "children": [
            {"nodeType": "Test Suite", "name": "S", "children": list(cases)}]}]}]}


def test_kills_only_gets_a_second_chance_with_method_level_ids():
    doc = _doc(_case("S/testA()", "Failed", [KILL]), _case("S/testB()", "Passed"))
    status, ids = shards.kill_rerun_candidates(doc)
    assert status == shards.KILLS_ONLY
    assert ids == ["PalaceTests/S/testA"]


def test_any_ordinary_failure_withholds_the_second_chance():
    doc = _doc(_case("S/testA()", "Failed", [KILL]),
               _case("S/testB()", "Failed", ["XCTAssertTrue failed"]))
    assert shards.kill_rerun_candidates(doc) == (shards.KILLS_MIXED, [])


def test_a_test_that_failed_an_assertion_and_was_then_killed_is_not_a_kill():
    doc = _doc(_case("S/testA()", "Failed", repetitions=[
        ("Failed", ["S.swift:9: XCTAssertEqual failed"]), ("Failed", [KILL])]))
    assert shards.kill_rerun_candidates(doc)[0] == shards.KILLS_MIXED


def test_a_test_that_passed_after_retry_is_not_a_failure():
    doc = _doc(_case("S/testA()", "Passed", repetitions=[("Failed", ["boom"]), ("Passed", [])]))
    assert shards.kill_rerun_candidates(doc) == (shards.KILLS_NONE, [])


def test_the_real_ci_bundle_shape_is_recognised():
    """Run 36769109335: an allowance kill and a retried-then-passed test, in the
    shape `xcresulttool get test-results tests` printed them."""
    doc = {"testNodes": [{"nodeType": "Test Plan", "name": "Palace", "children": [
        {"nodeType": "Unit test bundle", "name": "PalaceTests", "children": [
            {"nodeType": "Test Suite", "name": "TPPBookRegistryLargeCorpusTests", "children": [
                {"children": [{"name": KILL, "nodeType": "Failure Message"}], "duration": "2m",
                 "durationInSeconds": 120, "name": "testRoundTrip_5000Books_AllFieldsPreserved()",
                 "nodeIdentifier": "TPPBookRegistryLargeCorpusTests/testRoundTrip_5000Books_AllFieldsPreserved()",
                 "nodeType": "Test Case", "result": "Failed"}]},
            {"nodeType": "Test Suite", "name": "BookReturnServiceTests", "children": [
                {"children": [
                    {"children": [{"name": "BookReturnServiceTests.swift:591: failed",
                                   "nodeType": "Failure Message"}],
                     "name": "First Run", "nodeType": "Repetition", "result": "Failed"},
                    {"name": "Retry 1", "nodeType": "Repetition", "result": "Passed"}],
                 "details": "Passed after 1 retry", "name": "testReturnService()",
                 "nodeIdentifier": "BookReturnServiceTests/testReturnService()",
                 "nodeType": "Test Case", "result": "Passed"}]}]}]}]}
    status, ids = shards.kill_rerun_candidates(doc)
    assert status == shards.KILLS_ONLY
    assert ids == ["PalaceTests/TPPBookRegistryLargeCorpusTests/"
                   "testRoundTrip_5000Books_AllFieldsPreserved"]


def test_rerun_outcome_requires_every_id_to_have_run_and_passed():
    ids = ["PalaceTests/S/testA", "PalaceTests/S/testB"]
    both = _doc(_case("S/testA()", "Passed"), _case("S/testB()", "Passed"))
    assert shards.rerun_outcome(ids, both) == []
    only_a = _doc(_case("S/testA()", "Passed"))
    assert shards.rerun_outcome(ids, only_a) == ["PalaceTests/S/testB did not run on the second chance"]
    a_killed = _doc(_case("S/testA()", "Failed", [KILL]), _case("S/testB()", "Passed"))
    assert shards.rerun_outcome(ids, a_killed) == ["PalaceTests/S/testA failed on the second chance"]


def test_rerun_outcome_counts_an_expected_failure_as_a_pass():
    """Run 37993767978: a test wrapped in XCTExpectFailure reports "Expected
    Failure" when it behaves, so its second chance must count as a pass."""
    ids = ["PalaceTests/S/testA"]
    expected = _doc(_case("S/testA()", "Expected Failure"))
    assert shards.rerun_outcome(ids, expected) == []


def test_rerun_outcome_still_fails_a_failed_or_skipped_second_chance():
    ids = ["PalaceTests/S/testA"]
    failed = _doc(_case("S/testA()", "Failed"))
    assert shards.rerun_outcome(ids, failed) == ["PalaceTests/S/testA failed on the second chance"]
    skipped = _doc(_case("S/testA()", "Skipped"))
    assert shards.rerun_outcome(ids, skipped) == ["PalaceTests/S/testA skipped on the second chance"]


# --------------------------------------------------------------------------
# CLI wiring: plan -> args covers the enumeration exactly
# --------------------------------------------------------------------------

def _cli(*args):
    return subprocess.run([sys.executable, str(SCRIPT), *args], capture_output=True, text=True)


def test_cli_plan_then_args_cover_every_enumerated_class_once(tmp_path):
    classes = _realistic_classes()
    enum = tmp_path / "enum.json"
    enum.write_text(json.dumps(_enumeration(classes, extra_ids=["PalaceTests/PalaceTestCase"])))
    plan = tmp_path / "plan.json"
    r = _cli("plan", "--enumeration", str(enum), "--shards", "3", "--out", str(plan))
    assert r.returncode == 0, r.stdout + r.stderr
    got = []
    for k in range(3):
        for kind in ("parallel", "serial"):
            out = _cli("args", "--plan", str(plan), "--shard", str(k), "--kind", kind)
            assert out.returncode == 0
            got += [ln.removeprefix("-only-testing:") for ln in out.stdout.splitlines()]
    assert sorted(got) == sorted(classes)
    assert len(got) == len(set(got))


def _fake_xcodebuild(tmp_path, docs):
    """An executable that answers each -enumerate-tests call with the next doc."""
    for i, d in enumerate(docs):
        (tmp_path / f"canned{i}.json").write_text(json.dumps(d))
    fake = tmp_path / "xcodebuild"
    fake.write_text(f"""#!{sys.executable}
import pathlib, shutil, sys
a = sys.argv[1:]
assert a[:3] == ["test-without-building", "-xctestrun", "R.xctestrun"], a
assert "-enumerate-tests" in a and a[a.index("-destination") + 1] == "id=SIM", a
n = pathlib.Path({str(tmp_path / "calls")!r})
k = int(n.read_text()) if n.exists() else 0
n.write_text(str(k + 1))
out = a[a.index("-test-enumeration-output-path") + 1]
if pathlib.Path(out).exists():
    sys.exit(64)
shutil.copy({str(tmp_path)!r} + f"/canned{{k}}.json", a[a.index("-test-enumeration-output-path") + 1])
""")
    fake.chmod(0o755)
    return fake


def _cli_plan_enumerating(tmp_path, docs):
    fake = _fake_xcodebuild(tmp_path, docs)
    r = _cli("plan", "--xctestrun", "R.xctestrun", "--destination", "id=SIM",
             "--xcodebuild", str(fake), "--enumeration", str(tmp_path / "enum.json"),
             "--shards", "2", "--out", str(tmp_path / "plan.json"))
    return r, int((tmp_path / "calls").read_text())


def test_cli_plan_reenumerates_once_after_a_bare_bundle(tmp_path):
    classes = _realistic_classes()
    r, calls = _cli_plan_enumerating(
        tmp_path, [_bare_bundle(classes[:10], "TenPrintCoverTests"), _enumeration(classes)])
    assert r.returncode == 0, r.stdout + r.stderr
    assert calls == 2
    assert "::warning::" in r.stdout and "'TenPrintCoverTests'" in r.stdout
    plan = json.loads((tmp_path / "plan.json").read_text())
    assert sorted(plan["classes"]) == sorted(classes)


def test_cli_plan_fails_when_the_retry_is_incomplete_too(tmp_path):
    bad = _bare_bundle(_realistic_classes(), "PalaceTests")
    r, calls = _cli_plan_enumerating(tmp_path, [bad, bad])
    assert r.returncode == 1
    assert calls == 2
    assert "::error::" in r.stdout
    assert not (tmp_path / "plan.json").exists()


def test_cli_plan_needs_xctestrun_and_destination_together(tmp_path):
    r = _cli("plan", "--xctestrun", "R.xctestrun", "--enumeration", str(tmp_path / "e.json"),
             "--shards", "2", "--out", str(tmp_path / "p.json"))
    assert r.returncode != 0
    assert "--destination" in r.stdout + r.stderr


def test_cli_plan_fails_closed_on_a_bad_isolated_name(tmp_path):
    enum = tmp_path / "enum.json"
    enum.write_text(json.dumps(_enumeration(["PalaceTests/A", "TenPrintCoverTests/T"])))
    iso = tmp_path / "iso.txt"
    iso.write_text("PalaceTests/Misspelt\n")
    r = _cli("plan", "--enumeration", str(enum), "--shards", "2", "--isolated", str(iso),
             "--out", str(tmp_path / "p.json"))
    assert r.returncode == 1
    assert "::error::" in r.stdout


def test_cli_verify_union_exit_codes(tmp_path):
    plan = _small_plan()
    (tmp_path / "plan.json").write_text(json.dumps(plan))
    for k in range(2):
        (tmp_path / f"r{k}.json").write_text(json.dumps(_report(plan, k)))
    ok = _cli("verify-union", "--plan", str(tmp_path / "plan.json"),
              str(tmp_path / "r0.json"), str(tmp_path / "r1.json"))
    assert ok.returncode == 0, ok.stdout
    missing = _cli("verify-union", "--plan", str(tmp_path / "plan.json"), str(tmp_path / "r0.json"))
    assert missing.returncode == 1
    none = _cli("verify-union", "--plan", str(tmp_path / "plan.json"))
    assert none.returncode == 1, "no reports at all must fail, not pass vacuously"


# --------------------------------------------------------------------------
# The egress gate: one test case every PalaceTests bundle run appends to itself
# --------------------------------------------------------------------------

GATE = "PalaceTests/EgressAuditGateCase"


def test_the_egress_gate_class_in_a_shard_is_not_foreign_or_executed():
    plan = _small_plan()
    r = _report(plan, 0, add=[GATE])
    assert r["foreign"] == [] and r["missing"] == []
    assert GATE not in r["executed"]
    assert r["per_run"] == [GATE]


def test_the_egress_gate_in_every_shard_passes_the_union_check():
    plan = _small_plan()
    reports = [_report(plan, k, add=[GATE]) for k in range(2)]
    assert shards.verify_union(plan, reports) == []


def test_only_the_named_gate_class_is_exempt():
    plan = _small_plan()
    r = _report(plan, 0, add=["PalaceTests/EgressAuditGateCaseLookalike"])
    assert r["foreign"] == ["PalaceTests/EgressAuditGateCaseLookalike"]


def test_a_failing_egress_gate_is_still_a_test_failure_of_the_shard():
    doc = _tests_doc({"PalaceTests/A": ["Passed"], GATE: ["Failed"]})
    assert len(shards.final_failures(doc)) == 1
    assert shards.kill_rerun_candidates(doc)[0] == shards.KILLS_MIXED


def test_the_egress_gate_in_the_enumeration_is_not_planned():
    doc = _enumeration(["PalaceTests/A", "TenPrintCoverTests/T", GATE])
    assert GATE not in shards.classes_from_enumeration(doc)


def test_a_palacetests_shard_without_the_egress_gate_is_warned():
    plan = _small_plan()
    mine = shards.shard_classes(plan, 0, "all")
    assert any(c.startswith("PalaceTests/") for c in mine), "precondition"
    r = _report(plan, 0)
    assert r["per_run"] == []
    assert any("EgressAuditGateCase" in w for w in r["warnings"])
    assert r["missing"] == [] and r["foreign"] == []


def test_a_shard_with_the_egress_gate_or_without_palacetests_has_no_warning():
    plan = _small_plan()
    assert _report(plan, 0, add=[GATE])["warnings"] == []
    only_tenprint = {"testNodes": [{"nodeType": "Test Plan", "name": "Palace", "children": []}]}
    tp_plan = shards.build_plan(["PalaceTests/A", "TenPrintCoverTests/T"],
                                {"class_scale": 1.0, "extras": {"streaming-on": 1.0, "packages": 1.0},
                                 "classes": {"A": 5.0, "T": 5.0}}, 2, [])
    k = next(k for k in range(2) if shards.shard_classes(tp_plan, k, "all") == ["TenPrintCoverTests/T"])
    assert shards.verify_shard(tp_plan, k, only_tenprint)["warnings"] == []


def test_cli_verify_shard_prints_the_missing_gate_warning_and_passes(tmp_path):
    plan = _small_plan()
    mine = shards.shard_classes(plan, 0, "all")
    (tmp_path / "plan.json").write_text(json.dumps(plan))
    (tmp_path / "tests.json").write_text(json.dumps(_tests_doc({c: ["Passed"] for c in mine})))
    r = _cli("verify-shard", "--plan", str(tmp_path / "plan.json"), "--shard", "0",
             "--tests-json", str(tmp_path / "tests.json"), "--out", str(tmp_path / "r.json"))
    assert r.returncode == 0, r.stdout
    assert "::warning::" in r.stdout and "EgressAuditGateCase" in r.stdout


def test_cli_verify_shard_accepts_the_egress_gate(tmp_path):
    plan = _small_plan()
    mine = shards.shard_classes(plan, 0, "all")
    (tmp_path / "plan.json").write_text(json.dumps(plan))
    (tmp_path / "tests.json").write_text(json.dumps(
        _tests_doc({**{c: ["Passed"] for c in mine}, GATE: ["Passed"]})))
    r = _cli("verify-shard", "--plan", str(tmp_path / "plan.json"), "--shard", "0",
             "--tests-json", str(tmp_path / "tests.json"), "--out", str(tmp_path / "r.json"))
    assert r.returncode == 0, r.stdout


# --------------------------------------------------------------------------
# Runner failures: a test host that never connected, or died
# --------------------------------------------------------------------------
#
# Verbatim from `xcresulttool get test-results tests` on run 36797084975
# (PR #1562): xcodebuild files a test runner that never connected under a
# pseudo-suite "System Failures" in the bundle it was meant to run. The classes
# that runner was given are simply absent from the tree.

SYSTEM_FAILURES_SUITE = {
    "nodeType": "Test Suite", "name": "System Failures", "children": [
        {"name": "Palace (36741) encountered an error",
         "nodeIdentifier": "Palace (36741) encountered an error",
         "nodeType": "Test Case", "result": "Failed",
         "children": [{"name": "The test runner hung before establishing connection.",
                       "nodeType": "Failure Message"}]}]}


def _with_system_failure(doc: dict, bundle="PalaceTests") -> dict:
    for plan in doc["testNodes"]:
        for b in plan["children"]:
            if b["name"] == bundle:
                b["children"].append(json.loads(json.dumps(SYSTEM_FAILURES_SUITE)))
                return doc
    raise AssertionError(f"no bundle {bundle}")


def test_system_failures_are_read_as_runner_failures_with_their_reason():
    doc = _with_system_failure(_tests_doc({"PalaceTests/A": ["Passed"]}))
    assert shards.system_failures(doc) == [{
        "bundle": "PalaceTests", "name": "Palace (36741) encountered an error",
        "message": "The test runner hung before establishing connection."}]


def test_a_bundle_without_system_failures_reports_none():
    assert shards.system_failures(_tests_doc({"PalaceTests/A": ["Failed"]})) == []


def test_the_system_failures_suite_is_not_a_class_the_shard_ran():
    """Before: verify-shard listed it as a class 'assigned elsewhere', which
    named the wrong cause."""
    plan = _small_plan()
    mine = shards.shard_classes(plan, 0, "all")
    doc = _with_system_failure(_tests_doc({c: ["Passed"] for c in mine}))
    r = shards.verify_shard(plan, 0, doc)
    assert r["foreign"] == [] and r["missing"] == []
    assert r["system_failures"] == shards.system_failures(doc)


def test_a_runner_failure_is_not_a_test_failure_for_the_second_chance():
    """A kill beside a runner failure still gets its second chance; the runner
    failure is handled by relaunching what never ran, not by re-running a test."""
    doc = _with_system_failure(_doc(_case("S/testA()", "Failed", [KILL])))
    assert shards.kill_rerun_candidates(doc) == (shards.KILLS_ONLY, ["PalaceTests/S/testA"])
    only_runner = _with_system_failure(_doc(_case("S/testA()", "Passed")))
    assert shards.kill_rerun_candidates(only_runner) == (shards.KILLS_NONE, [])


def test_lost_classes_are_the_assigned_ones_absent_from_the_bundle_split_by_pass():
    timings = {"class_scale": 1.0, "extras": {"streaming-on": 1.0, "packages": 1.0},
               "classes": {"A": 5.0, "B": 4.0, "C": 3.0, "T": 1.0}}
    plan = shards.build_plan(["PalaceTests/A", "PalaceTests/B", "PalaceTests/C",
                              "TenPrintCoverTests/T"], timings, 1, ["PalaceTests/C"])
    par = shards.shard_classes(plan, 0, "parallel")
    ser = shards.shard_classes(plan, 0, "serial")
    assert len(par) == 3 and ser == ["PalaceTests/C"]
    doc = _with_system_failure(_tests_doc({par[0]: ["Passed"]}))
    assert shards.lost_classes(plan, 0, doc, "parallel") == par[1:]
    assert shards.lost_classes(plan, 0, doc, "serial") == ser
    everything = _tests_doc({c: ["Passed"] for c in par + ser})
    assert shards.lost_classes(plan, 0, everything, "parallel") == []
    assert shards.lost_classes(plan, 0, everything, "serial") == []


def test_cli_lost_prints_only_testing_args_and_runner_failures_print_their_reason(tmp_path):
    plan = _small_plan()
    par = shards.shard_classes(plan, 0, "parallel")
    (tmp_path / "plan.json").write_text(json.dumps(plan))
    (tmp_path / "tests.json").write_text(json.dumps(_with_system_failure(_tests_doc({par[0]: ["Passed"]}))))
    r = _cli("lost", "--plan", str(tmp_path / "plan.json"), "--shard", "0",
             "--tests-json", str(tmp_path / "tests.json"), "--kind", "parallel")
    assert r.returncode == 0, r.stderr
    assert r.stdout.split() == [f"-only-testing:{c}" for c in par[1:]]
    r = _cli("runner-failures", "--tests-json", str(tmp_path / "tests.json"))
    assert r.returncode == 0, r.stderr
    assert r.stdout.strip() == ("PalaceTests: Palace (36741) encountered an error: "
                                "The test runner hung before establishing connection.")


# --------------------------------------------------------------------------
# A pass the shard budget interrupted
# --------------------------------------------------------------------------

MARK = "** TEST EXECUTE INTERRUPTED **"
CUT_OFF = "Test case 'S.testA()' failed on 'Clone 1 of iPhone 16 Pro - Palace (1)' (0.000 seconds)"


def test_the_test_logged_failed_after_the_marker_is_in_flight_not_a_failure():
    doc = _doc(_case("S/testA()", "Failed"), _case("S/testB()", "Passed"))
    assert shards.interrupted_pass_failures(doc, f"{MARK}\n{CUT_OFF}\n") == ([], ["S/testA"])


def test_a_bundle_failure_of_another_test_still_counts():
    doc = _doc(_case("S/testA()", "Failed"), _case("S/testB()", "Failed", ["XCTAssertTrue failed"]))
    failures, in_flight = shards.interrupted_pass_failures(doc, f"{MARK}\n{CUT_OFF}\n")
    assert failures == ["PalaceTests/S/testB"] and in_flight == ["S/testA"]


def test_a_failure_logged_before_the_marker_counts_even_if_the_bundle_lost_it():
    log = "Test Case '-[PalaceTests.S testB]' failed (0.010 seconds).\n" + MARK + "\n"
    assert shards.interrupted_pass_failures(_doc(), log) == (["S/testB"], [])


def test_a_test_that_failed_before_the_marker_is_not_excused_by_failing_again_after_it():
    log = "\n".join([CUT_OFF.replace("0.000", "0.200"), MARK, CUT_OFF])
    failures, in_flight = shards.interrupted_pass_failures(_doc(_case("S/testA()", "Failed")), log)
    assert failures == ["PalaceTests/S/testA", "S/testA"] and in_flight == []


def test_without_the_marker_every_logged_failure_counts():
    assert shards.interrupted_pass_failures(_doc(), CUT_OFF) == (["S/testA"], [])


def test_module_qualified_and_nested_names_are_parsed_on_both_sides_of_the_marker():
    log = "\n".join(["Test case 'PalaceTests.Outer.testB()' failed on 'Clone 1' (0.010 seconds)",
                     MARK, "Test case 'PalaceTests.S.testA()' failed on 'Clone 1' (0.000 seconds)"])
    assert shards.interrupted_pass_failures(_doc(), log) == (["Outer/testB"], ["S/testA"])


def test_a_failure_line_in_an_unknown_shape_counts_as_a_failure_on_either_side():
    log = "Test Case 'weird name' failed\n" + MARK + "\nTest case 'other thing' failed\n"
    failures, in_flight = shards.interrupted_pass_failures(_doc(), log)
    assert failures == ["unparsed:other thing", "unparsed:weird name"] and in_flight == []


# Run 48463658455, shard 2: the bundle could not be finalized, so Xcode logged
# no result for the test in flight; its last line is "started", interleaved with
# the interrupt's stack dump, and the bundle records it as failed.
UNFINALIZED_LOG = "\n".join([
    " 15   -[Xcode3CommandLineBuildTool run] (in Xcode3CTest Case '-[PalaceTests.TPPReaderFootnoteAccessibilityTests "
    "testNoteReturn_secondLinkWithNothingToOffer_dropsTheFirstOffer]' passed (0.001 seconds).",
    "Test Case '-[PalaceTests.TPPReaderFootnoteAccessibilityTests testLabel_referenceWithMarker_includesMarker]' "
    "started (Iteration 1 of 3).",
    "ore)",
    MARK,
    'Error saving invocation record to resultBundlePath:Error Domain=IDEFoundationErrorDomain Code=12 "The result '
    "bundle could not be saved due to an error: Could not write the 1_Test action log because the log hasn't "
    'finished recording after waiting 30 seconds."',
])
IN_FLIGHT = "TPPReaderFootnoteAccessibilityTests/testLabel_referenceWithMarker_includesMarker"


def test_the_last_test_started_with_no_result_is_in_flight_when_the_bundle_was_not_finalized():
    doc = _doc(_case(IN_FLIGHT + "()", "Failed"))
    assert shards.interrupted_pass_failures(doc, UNFINALIZED_LOG) == ([], [IN_FLIGHT])


def test_a_started_test_that_logged_a_result_is_not_in_flight():
    log = UNFINALIZED_LOG.replace("started (Iteration 1 of 3).",
                                  "started (Iteration 1 of 3).\nTest Case '-[PalaceTests."
                                  "TPPReaderFootnoteAccessibilityTests testLabel_referenceWithMarker_"
                                  "includesMarker]' failed (0.300 seconds).")
    failures, in_flight = shards.interrupted_pass_failures(_doc(_case(IN_FLIGHT + "()", "Failed")), log)
    assert failures == ["PalaceTests/" + IN_FLIGHT, IN_FLIGHT] and in_flight == []


def test_only_the_last_test_started_can_be_in_flight():
    earlier = "Test Case '-[PalaceTests.S testEarly]' started (Iteration 1 of 3).\n"
    doc = _doc(_case("S/testEarly()", "Failed"), _case(IN_FLIGHT + "()", "Failed"))
    failures, in_flight = shards.interrupted_pass_failures(doc, earlier + UNFINALIZED_LOG)
    assert failures == ["PalaceTests/S/testEarly"] and in_flight == [IN_FLIGHT]


# Run 48463658455, shard 3: a test failed its first iteration and passed the
# retry long before the interrupt; LogTests was in flight with no result line.
RETRIED = "CriticalScreensVoiceOverAuditTests/testEPUBReaderChrome_withVoiceOverChromeShown_everyControlIsReachableLabeledAndActivates"
_R = ("Test Case '-[PalaceTests.CriticalScreensVoiceOverAuditTests testEPUBReaderChrome_withVoiceOverChromeShown_"
      "everyControlIsReachableLabeledAndActivates]' ")
RETRY_LOG = "\n".join([
    _R + "started (Iteration 1 of 3).",
    _R + "failed (9.683 seconds).",
    _R + "started (Iteration 2 of 3).",
    _R + "passed (9.304 seconds).",
    "  9   -[IDEScheme buildAndActionTaskForSchemeOperationParameters:shouldBuild:onlyBuild:buildParameters:buildLog:"
    "deviceAvailableChecker:restorePersistedBuildResults:dontActuallyRunCommands:error:comTest Case '-[PalaceTests.LogTests ",
    "Test Case '-[PalaceTests.LogTests testDebug_doesNotCrash]' started (Iteration 1 of 3).",
    "pletionBlock:] (in IDEFoundation)",
    MARK,
])


def test_a_failure_whose_retry_passed_before_the_marker_is_reported_as_retry_passed():
    doc = _doc(_case("LogTests/testDebug_doesNotCrash()", "Failed"))
    verdict = shards.interrupted_pass_verdict(doc, RETRY_LOG)
    assert verdict == {"failures": [], "in_flight": ["LogTests/testDebug_doesNotCrash"],
                       "retry_passed": [RETRIED]}


def test_a_failure_whose_last_retry_also_failed_still_counts():
    log = RETRY_LOG.replace(_R + "passed (9.304 seconds).", _R + "failed (9.304 seconds).")
    failures, _ = shards.interrupted_pass_failures(_doc(), log)
    assert failures == [RETRIED]


def test_cli_interrupted_failures_prints_retry_passed_and_exits_0(tmp_path):
    (tmp_path / "tests.json").write_text(json.dumps(_doc()))
    (tmp_path / "pass.log").write_text(RETRY_LOG)
    r = _cli("interrupted-failures", "--tests-json", str(tmp_path / "tests.json"),
             "--log", str(tmp_path / "pass.log"))
    assert r.returncode == 0, r.stdout + r.stderr
    assert r.stdout.splitlines() == ["in-flight LogTests/testDebug_doesNotCrash",
                                     f"retry-passed {RETRIED}"]


# --------------------------------------------------------------------------
# Phase timestamps and the per-shard overhead share
# --------------------------------------------------------------------------

MARKS = """\
shard_start 1000
warmup_start 1001
warmup_end 1098
parallel.start 1100
parallel.first_test 1640
parallel.last_test 2090
parallel.end 2100
serial.start 2100
serial.first_test 2150
serial.last_test 2160
serial.end 2214
merge_start 2214
merge_end 2230
report 2240
"""


def test_phases_name_the_six_points_of_a_shard():
    doc = shards.shard_phases(MARKS.splitlines())
    p = doc["phases"]
    assert (p["warmup_start"], p["warmup_end"]) == (1001.0, 1098.0)
    assert p["xcodebuild_start"] == 1100.0
    assert (p["first_test"], p["last_test"]) == (1640.0, 2090.0)
    assert (p["serial_start"], p["serial_end"]) == (2100.0, 2214.0)
    assert (p["merge_start"], p["merge_end"]) == (2214.0, 2230.0)


def test_overhead_is_the_wall_time_outside_first_to_last_test_of_each_pass():
    o = shards.shard_phases(MARKS.splitlines())["overhead"]
    assert o["wall_seconds"] == 1240.0
    assert o["test_seconds"] == 450.0 + 10.0
    assert o["overhead_seconds"] == 780.0
    assert o["share"] == round(780 / 1240, 3)


def test_a_pass_with_no_test_line_adds_no_test_time():
    lines = [l for l in MARKS.splitlines() if not l.startswith("serial.")]
    doc = shards.shard_phases(lines)
    assert doc["overhead"]["test_seconds"] == 450.0
    assert doc["phases"]["serial_start"] is None


def test_unreadable_mark_lines_are_ignored():
    doc = shards.shard_phases(["garbage", "parallel.start notanumber", "", *MARKS.splitlines()])
    assert doc["phases"]["xcodebuild_start"] == 1100.0


def test_with_no_report_mark_there_is_no_overhead_share():
    lines = [l for l in MARKS.splitlines() if not l.startswith("report")]
    assert shards.shard_phases(lines)["overhead"] is None


def test_the_crash_retry_of_the_parallel_pass_stands_in_for_it():
    lines = MARKS.replace("parallel.", "parallel-crash-retry.").splitlines()
    lines.append("parallel.start 1099")
    p = shards.shard_phases(lines)["phases"]
    assert p["xcodebuild_start"] == 1099.0, "the first xcodebuild start, crashed or not"
    assert p["first_test"] == 1640.0


def test_the_overhead_lines_print_each_shard_and_the_total():
    doc = shards.shard_phases(MARKS.splitlines())
    lines = shards.overhead_lines([{"shard": 1, **doc}, {"shard": 0, **doc}, {"shard": 2}])
    assert lines[0].startswith("shard 0: wall 1240s, tests 460s, overhead 780s (63%)")
    assert "warm-up 97s" in lines[0] and "xcodebuild start to first test 540s" in lines[0]
    assert "serial pass 114s" in lines[0] and "merge 16s" in lines[0]
    assert lines[1].startswith("shard 1:")
    assert lines[2] == "shard 2: no phase timestamps in its report"
    assert lines[-1] == "all shards: wall 2480s, tests 920s, overhead 1560s (63%)"


def test_the_phases_command_adds_to_an_existing_report(tmp_path):
    marks = tmp_path / "phases.txt"
    marks.write_text(MARKS)
    report = tmp_path / "shard-report.json"
    report.write_text(json.dumps({"shard": 0, "executed": ["A"]}))
    r = subprocess.run([sys.executable, str(SCRIPT), "phases", "--marks", str(marks),
                        "--into", str(report)], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    doc = json.loads(report.read_text())
    assert doc["executed"] == ["A"] and doc["phases"]["first_test"] == 1640.0
    assert "overhead 780s (63%)" in r.stdout


def test_the_overhead_command_reads_report_files(tmp_path):
    doc = {"shard": 0, **shards.shard_phases(MARKS.splitlines())}
    (tmp_path / "r.json").write_text(json.dumps(doc))
    r = subprocess.run([sys.executable, str(SCRIPT), "overhead", str(tmp_path / "r.json")],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    assert r.stdout.splitlines()[0].startswith("shard 0: wall 1240s")


# --------------------------------------------------------------------------
# Selected runs: plan_for_selection
# --------------------------------------------------------------------------

def _counts(classes, n=10):
    return {c: n for c in classes}


def _select(classes, mode="selected", extras=()):
    return {"mode": mode, "classes": {c: "r" for c in classes}, "extras": list(extras)}


def test_plan_for_selection_WithoutASelection_IsTheFullPlan():
    classes = _realistic_classes()
    plan = shards.plan_for_selection(classes, _counts(classes), TIMINGS, 4, ISOLATED, None)
    full = _plan(4, classes)
    assert plan["classes"] == full["classes"] and plan["extras"] == full["extras"]
    assert plan["mode"] == "full" and plan["enumerated"] == len(classes)
    assert "fallback" not in plan


def test_plan_for_selection_AFullSelection_IsTheFullPlan():
    classes = _realistic_classes()
    plan = shards.plan_for_selection(classes, _counts(classes), TIMINGS, 4, ISOLATED,
                                     {"mode": "full", "classes": None})
    assert plan["classes"] == _plan(4, classes)["classes"] and plan["mode"] == "full"


def test_plan_for_selection_PlansExactlyTheSelectedClasses():
    classes = _realistic_classes()
    wanted = classes[:30] + [ISOLATED[0]]
    plan = shards.plan_for_selection(classes, _counts(classes), TIMINGS, 4, ISOLATED,
                                     _select(wanted, extras=["packages"]))
    assert plan["mode"] == "selected"
    assert set(plan["classes"]) == set(wanted)
    assert plan["isolated"] == sorted(set(ISOLATED) & set(wanted)) and ISOLATED[0] in plan["isolated"]
    assert plan["extras"]["streaming-on"] is None
    assert 0 <= plan["extras"]["packages"] < plan["shards"]
    assert plan["enumerated"] == len(classes)


def test_plan_for_selection_ASelectedClassNotInTheBundles_FallsBackToFull():
    classes = _realistic_classes()
    plan = shards.plan_for_selection(classes, _counts(classes), TIMINGS, 4, ISOLATED,
                                     _select(classes[:3] + ["PalaceTests/NoSuchTests"]))
    assert plan["mode"] == "full" and "NoSuchTests" in plan["fallback"]
    assert set(plan["classes"]) == set(classes)


def test_plan_for_selection_MoreThanSixtyPercent_FallsBackToFull():
    classes = _realistic_classes()
    over = classes[: int(len(classes) * 0.6) + 1]
    plan = shards.plan_for_selection(classes, _counts(classes), TIMINGS, 4, ISOLATED, _select(over))
    assert plan["mode"] == "full" and "more than 60%" in plan["fallback"]
    at = classes[: int(len(classes) * 0.6)]
    assert shards.plan_for_selection(classes, _counts(classes), TIMINGS, 4, ISOLATED,
                                     _select(at))["mode"] == "selected"


@pytest.mark.parametrize("sel", [
    {"mode": "selected", "classes": {}},
    {"mode": "lint-only", "classes": None},
    {"mode": "none"},
    {"mode": "partial", "classes": {"PalaceTests/A": "r"}},
])
def test_plan_for_selection_AnUnplannableSelection_FallsBackToFull(sel):
    classes = _realistic_classes()
    plan = shards.plan_for_selection(classes, _counts(classes), TIMINGS, 4, ISOLATED, sel)
    assert plan["mode"] == "full" and plan["fallback"]
    assert set(plan["classes"]) == set(classes)


def test_plan_for_selection_ASmallSelectionRunsOnOneShard():
    classes = _realistic_classes()
    plan = shards.plan_for_selection(classes, _counts(classes, 5), TIMINGS, 4, ISOLATED,
                                     _select(classes[:5]))
    assert plan["shards"] == 1 and set(plan["classes"].values()) == {0}


def test_plan_for_selection_ShardCountFollowsTheEstimateAndIsCapped():
    """ceil(estimate / 800 s), here driven by the per-test overhead alone."""
    classes = [f"PalaceTests/C{i:03d}" for i in range(400)] + ["TenPrintCoverTests/T"]
    timings = {"classes": {}, "extras": {}}
    wanted = classes[:100]
    assert shards.SHARD_TARGET_SECONDS == 800.0
    for per_class, expected in [(10, 1), (40, 2), (80, 3), (1000, 4)]:
        plan = shards.plan_for_selection(classes, _counts(classes, per_class), timings, 4, [],
                                         _select(wanted))
        assert plan["shards"] == expected, (per_class, plan["estimated_total_seconds"])
    plan = shards.plan_for_selection(classes, _counts(classes, 1000), timings, 2, [], _select(wanted))
    assert plan["shards"] == 2


def test_plan_for_selection_NeverPlansAShardWithNothingToRun():
    """A shard with no class would run xcodebuild with no -only-testing filter,
    which runs the whole bundle."""
    classes = [f"PalaceTests/C{i}" for i in range(50)] + ["TenPrintCoverTests/T"]
    timings = {"classes": {}, "extras": {}}    # every class placed by hash
    for n in range(1, 6):
        wanted = classes[:n]
        plan = shards.plan_for_selection(classes, _counts(classes, 20000), timings, 4, [],
                                         _select(wanted))
        assert set(plan["classes"].values()) == set(range(plan["shards"])), n


def test_plan_for_selection_StillChecksTheIsolatedListAgainstTheWholeEnumeration():
    classes = _realistic_classes()
    with pytest.raises(shards.PlanError):
        shards.plan_for_selection(classes, _counts(classes), TIMINGS, 4,
                                  ISOLATED + ["PalaceTests/Misspelt"], _select(classes[:3]))


def test_plan_for_selection_ALintOnlyRunKeepsItsMode():
    classes = _realistic_classes()
    plan = shards.plan_for_selection(classes, _counts(classes), TIMINGS, 4, ISOLATED,
                                     _select(classes[:4], mode="lint-only"))
    assert plan["mode"] == "lint-only" and plan["extras"] == {"streaming-on": None, "packages": None}


def test_tests_per_class_CountsEnabledTests():
    doc = _enumeration(["PalaceTests/A", "PalaceTests/B"], methods=3)
    assert shards.tests_per_class(doc) == {"PalaceTests/A": 3, "PalaceTests/B": 3}


def test_cli_plan_WithASelection_WritesASelectedPlan(tmp_path):
    classes = _realistic_classes()
    enum = tmp_path / "enum.json"
    enum.write_text(json.dumps(_enumeration(classes)))
    selection = tmp_path / "selection.json"
    selection.write_text(json.dumps(_select(classes[:3])))
    out = tmp_path / "plan.json"
    r = subprocess.run([sys.executable, str(SCRIPT), "plan", "--enumeration", str(enum),
                        "--shards", "4", "--selection", str(selection), "--out", str(out)],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    plan = json.loads(out.read_text())
    assert plan["mode"] == "selected" and set(plan["classes"]) == set(classes[:3])
    r = subprocess.run([sys.executable, str(SCRIPT), "shards", "--plan", str(out)],
                       capture_output=True, text=True)
    assert json.loads(r.stdout) == list(range(plan["shards"]))
    r = subprocess.run([sys.executable, str(SCRIPT), "extra", "--plan", str(out), "--shard", "0",
                        "streaming-on"], capture_output=True, text=True)
    assert r.stdout.strip() == "false"


def test_plan_for_selection_APerRunClassInTheSelection_FallsBackToFull():
    """It is never enumerated, so the planner cannot plan it; full runs more."""
    classes = _realistic_classes()
    plan = shards.plan_for_selection(classes, _counts(classes), TIMINGS, 4, ISOLATED,
                                     _select(classes[:3] + ["PalaceTests/EgressAuditGateCase"]))
    assert plan["mode"] == "full" and "EgressAuditGateCase" in plan["fallback"]


def test_plan_for_selection_AShardHoldingOnlyAnExtraLegIsNotPlanned():
    """The shard runner refuses a shard with no class, extra or not."""
    classes = [f"PalaceTests/C{i}" for i in range(50)] + ["TenPrintCoverTests/T"]
    timings = {"classes": {}, "extras": {"packages": 5000.0, "streaming-on": 5000.0}}
    plan = shards.plan_for_selection(classes, _counts(classes, 1), timings, 4, [],
                                     _select(classes[:2], extras=["packages", "streaming-on"]))
    assert set(plan["classes"].values()) == set(range(plan["shards"]))
    assert all(k in set(plan["classes"].values()) for k in plan["extras"].values() if k is not None)


def test_plan_for_selection_ExactlySixtyPercentIsStillSelected():
    classes = [f"PalaceTests/C{i}" for i in range(9)] + ["TenPrintCoverTests/T"]
    timings = {"classes": {}, "extras": {}}
    at = shards.plan_for_selection(classes, _counts(classes), timings, 4, [], _select(classes[:6]))
    over = shards.plan_for_selection(classes, _counts(classes), timings, 4, [], _select(classes[:7]))
    assert at["mode"] == "selected" and over["mode"] == "full"
