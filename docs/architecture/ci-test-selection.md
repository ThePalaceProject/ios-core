---
name: ci-test-selection
type: evolving
status: active
created: 2026-12-02
last_refresh: 2026-12-10
freshness_window: 180d
owners: [general]
description: How the Unit Tests workflow decides between the full suite and a selected subset, and why every doubt runs the full suite
---

# CI test selection

**TL;DR:** The Unit Tests workflow runs in one of four modes: `full`,
`selected`, `lint-only` or `none`. The `changes` job reads the repository
variable `CI_TEST_SELECTION` and uses `impact` when it is unset, so pull
requests into develop run selection. A selection can only remove tests when
the switch allows its stage, a selector proposed it, and every guard passed.
Every other path runs the full suite. `CI_TEST_SELECTION=off` turns selection
off.

## Modes

| Mode | What runs | Coverage floors |
|---|---|---|
| `full` | Every enumerated class, every extra leg (flag-ON leg, package tests), `UNIT_TEST_SHARDS` shards | Evaluated |
| `selected` | The selected classes and extras, on `ceil(estimate / 1200 s)` shards, at most `UNIT_TEST_SHARDS` | Not evaluated (they compare whole-suite coverage) |
| `lint-only` | The source-reading and lint classes, for a change that only edits comments | Not evaluated |
| `none` | Nothing; no changed path can affect the tests | - |

The estimate for a selected run is the class seconds from
`scripts/ci-test-timings.json` (scaled by `class_scale`) plus the serial
pass's launch when it holds an isolated class. A class's seconds are its suite
wall time in full runs, which already includes the time between its tests, so
`per_test_overhead_seconds` is 0; an older file of summed test durations
without that key falls back to 0.24 s per test. The planner balances the
shards on the same weight, for full and selected runs alike. The extra legs
(flag-ON leg, package tests) run in their own steps after the shard's test
step, outside its time limit, so they weigh 0 (`extras` in the timings file)
and each is placed on a shard of its own first. A shard with no class would
run xcodebuild with no `-only-testing` filter, which runs the whole bundle, so
the planner uses fewer shards rather than plan an empty one.

When a class does not run, the logs say why. A class the selection left out
is not in the plan; the gate's `verify-union` line counts those as "not
selected for this change". A planned class with no result is missing from its
shard report, and the report's `missing_reason` says whether the shard hit its
time limit or a test runner failed.

## Where each decision is made

1. The `changes` job runs `scripts/ci-test-selection.py decide`. It writes
   `selection.json` (uploaded as `test-selection`) and the `mode` output. The
   guards are listed in the script's docstring, in order. Each one that fails
   gives `full` and names the reason in `selection.json`.
2. The `build` job's planner (`scripts/ci-test-shards.py plan --selection`)
   plans only the selected classes. It falls back to `full` when a selected
   class is not in the built bundles or more than 60% of the classes are
   selected, and records the reason as `fallback` in the plan.
3. The required check `build-and-test` runs `ci-test-selection.py check-plan`.
   A selected plan must hold exactly the selected classes and extras. A full
   plan must hold every enumerated class. Then `verify-union` proves every
   planned class ran in exactly one shard.

## The lint-only stage

`scripts/ci-comment-only.py` proposes `lint-only` when every changed path is a
Swift file under `Palace/`, `PalaceTests/` or `PalaceUITests/` (not a
package manifest: `Package.swift` or `Package@swift-*.swift`) that exists on both sides with mode 100644, and its token
stream is unchanged. The tokens come from `scripts/swift-token-dump`, built on
swift-syntax 603.0.2: comments and whitespace are dropped; token kinds (`a -b`
against `a - b`), line breaks between tokens and whitespace inside string
literals are kept. A parse error, unusual trivia, a byte-order mark, a tool
failure or timeout, or any other changed file proposes `full`.

The run still builds both app targets (the noDRM build runs because `Palace/`
changed) and runs the classes that can see a comment: every XCTestCase subclass
with a test method in a `PalaceTests` file that uses `#filePath` or `#file`,
and every one under `PalaceTests/MetaTests`, plus the package tests when a
changed file is under `Palace/Packages/`. `#line` values move when lines are
added; no gate depends on them, and the nightly full run covers the rest.

A cold build of the tool takes about 6 minutes on an Ubuntu runner. A cache a
pull request saves serves only that pull request, so the `changes` job also
builds the tool on `workflow_dispatch` (the nightly run on `develop`), and pull
requests restore that cache. In tooling-checks the tool and its tests run in
the `comment-only-classifier` job, not in the required `tooling-integrity`,
which the macOS workflows wait for.

`scripts/ci-comment-only-validate.py` checks the classifier offline: comments
stripped from tracked files must be accepted, `scripts/palace_mutate.py`
mutants must be refused, and every pair accepted in a replay of merged pull
requests is listed for review.

## What always runs the full suite

`scripts/ci-test-impact.py` sorts every changed path into a kind. Any path of
kind `full` makes the proposal `full`, with the path and the reason:

- `Palace.xcodeproj/project.pbxproj`, unless its diff only adds Swift files:
  added lines may be a `PBXBuildFile` in a Sources phase, a `PBXFileReference`
  of type `sourcecode.swift`, an entry for one of those, or a whole new
  `PBXGroup`. Every entry must name an object the same diff creates, so adding
  an existing file to another target is `full`. Any removed line is `full`,
  and so is a new file reference whose file is not among the changed paths.
  Over the 200 pull requests merged into develop from 2026-10-14 to 2026-12-02,
  86 changed the project file and 76 of those diffs only added Swift files.
- Any other file under `Palace.xcodeproj/` (schemes, `Package.resolved`), any
  `Package.swift` or `Package.resolved`, and any submodule.
- The workflow, its composite actions, and the scripts they run.
- `PalaceTests/Mocks/`, a test file that declares no test class, a file that
  declares a test base class, and any non-Swift file under `PalaceTests/`.
- A test file other test files depend on: it declares a non-private top-level
  name (a mock, fixture or helper) that another test file names, or it extends
  a type it does not declare. On develop at 2026-12-02 that is 36 of 915 test
  files.
- Any other non-Swift file that can affect the tests: resources, `.strings`,
  plists, xcconfig, Objective-C sources and headers.
- A path the selector does not know.

`PalaceUITests/` Swift files are kind `build`: every selected run still builds
them, and they hold no unit-test class.

## The safety set

`scripts/ci-test-safety-set.txt` names the classes every selected run adds,
whatever changed: the sign-in suites (everything in `PalaceTests/SignInLogic/`
and the `SignIn`, `SignOut`, `Login`, `Auth`, `Credential`, `OIDC` and `SAML`
names), the borrow, return, download, DRM fulfillment, audiobook playback and
migration suites (by class name), everything in `PalaceTests/Contract/`, the
two accessibility audits, the lint tests, and every test that reads source
files through `#filePath`. A pytest pins the rule list and each rule's class
count as a floor, so deleting a rule or narrowing a pattern goes red.

On develop at 2026-12-02 the set holds 553 of 1,285 `PalaceTests` classes and
377 of 730 class-seconds in `scripts/ci-test-timings.json`. With the 60%
limit, a selected run has room for about 220 more classes.

## Stage 1: changes inside packages

With `CI_TEST_SELECTION=package`, the `changes` job checks out the whole tree
and runs `ci-test-impact.py propose`. When every changed path is a package
source, a package test, a test file with test classes, a UI-test source, or a
project-file diff that only adds Swift files, the proposal is the union of:

1. the test classes declared in each changed test file;
2. for each changed package and every package that depends on it (the
   `.package(path:)` edges in each `Package.swift`): the test classes in files
   that import one of their modules, and the test classes in files that name a
   top-level type declared or extended in an app file importing one of them (the app is one
   module, so a test reaches a package through `@testable import Palace`
   without importing it; the name match over-selects on purpose);
3. the safety set.

The `packages` leg runs when one of those packages has `swift test` wired in
the workflow; it runs every wired package, not only the changed ones. The
flag-ON leg runs when `PalaceFeatureFlags` is among them or an app file using
them reads the streaming flag. At this stage an app source change makes the
proposal `full`; the impact stage below selects for it.

Measured on develop at 2026-12-02 (safety set included): TriageBot 557 of
1,285 classes, ReadingPosition 645, Downloads 683. Every other package selects
more than 60% and runs full: the safety set is 553 classes, and an app file
that extends a widely used type (for example `TPPUserAccount`) pulls in every
test naming that type.

`scripts/ci-test-selection-replay.py` replays the selector over merged pull
requests (the merge commit's tree, the pull request's file list) and, with
`--failures`, checks every test that failed all iterations of a first attempt
against the selection.

## Stage 2: changes to app files

The impact stage selects tests for an app source change from two maps.

**The coverage map** records what each test class ran.
`PalaceTests/Coverage/CoverageMapObserver.swift` is installed by
`PalaceTestSetup` and does nothing unless the test process has
`PALACE_COVERAGE_MAP_DIR` (xcodebuild passes `TEST_RUNNER_PALACE_COVERAGE_MAP_DIR`
through). When it is set, the observer finds the app image (the app's code is
in `Palace.debug.dylib` in a debug build, and each instrumented image keeps its
own `__llvm_prf_cnts`) and, at the end of each test class, appends to
`<dir>/<Class>.idx` the index of every counter that changed since the previous
class ended. `_launch.idx` holds the counters that moved before the first
class. The counters are compared with a copy, not reset, so the run's code
coverage report is unchanged. Each record is one append, so parallel test
processes writing the same file keep every record.

The record is not exact in two ways. Background work that runs while a class
runs is credited to that class, which only adds classes. Code that runs once
per process (a lazy static, a singleton's setup) is credited only to the first
class that reaches it, so a later class that depends on it has no record of
it. The reference map (a test that names the type) and the full nightly run
cover that case; the injected-regression check in the design measures it.

`scripts/ci-coverage-map.py build` turns the records into the map offline,
from the same app binary: `__llvm_prf_data` gives each function's counters and
name hash, `__llvm_covfun` and `__llvm_covmap` give the files the function's
code is in. Paths are relative to the source root, the compilation directory
that holds most of the files (Xcode compiles some files from the checkout and
some from `Palace.xcodeproj`); package checkouts outside it are left out. The
map lists every file the binary compiled, with an empty list for a file no
class reached, plus `launch_files`, the classes, the commit, the date and
whether the run passed. A record from another binary, an index out of range,
a records directory without `_launch.idx` or no class record writes no map.
One full local run gave 1,286 classes and 672 files: 532 reached by a class,
180 run at launch.

**The reference map** (`ci-test-impact.py reference-map`; the impact stage
builds it from the pull request's own tree) lists, for each app file outside
`Palace/Packages/`, the test classes whose file names a top-level type,
extension, function, constant or variable the app file declares, or names a
declaration of a test support file (a mock, a helper, a test file other tests
depend on) that names one. It is a whole-word match: one hop through support
files and none through app files, because a second hop by name selects a
large part of the suite for a typical file. The coverage map, built from a
run, covers chains of app code.

Its limits: an extension of a framework type (`UILabel+...`) is keyed by that
type's name only, and code the compiler generates (`Codable`, raw values) is
reached only by name. A file that declares no name, or has a top-level
declaration the patterns cannot read (an indented declaration inside `#if`,
`nonisolated(unsafe)`, `private(set)`, `package`), is left out of the map, so a
change to it runs the full suite. On develop at 2026-12-02, 643 of 644 app files
are in the map, with a median of 7 classes per file; 99 are named by no test.

**Where the map is built.** A dispatched Unit Tests run on develop (the
nightly, which `nightly.yml` starts) sets `TEST_RUNNER_PALACE_COVERAGE_MAP_DIR`
on every shard, and each shard uploads `coverage-records-<n>`. The
`coverage-map` job then joins the records with `Palace.debug.dylib` from the
test products and uploads `test-coverage-map` (the coverage map and the
reference map at that commit), with `suite_passed` taken from `build-and-test`.
It is not a required check and no pull request runs it. The job is
`continue-on-error`, so a map that fails to build leaves the run's
conclusion to the tests (which the audit reads) and says in the run summary
that no map was built; the selector keeps using the newest earlier map from a
passed run while it is within its age and distance limits. `nightly.yml` is
scheduled from `main` and dispatches develop's copy of this workflow, so the
map is built from the first nightly after this job reaches develop. Without a
map from a passed run, every app change runs full.

**The impact stage** (`CI_TEST_SELECTION=impact`) selects for an app source
change the union of: the classes the coverage map lists for each changed app
file, the classes the reference map lists for it, every test class the
coverage map does not hold (new since it was built), the classes of changed
test files, the package selection for changed packages, and the safety set.
The flag-ON leg runs when a changed app file reads the streaming flag, or an
app file that reads it names a declaration of a changed file (the map is
recorded with the flag off). Every stage 1 trigger still runs the full suite,
and so does any of these:

- the coverage map is absent or unreadable, is not a schema-1 coverage map,
  holds no files or no classes, was built from a run that did not pass, names
  no commit, has no readable date with a time zone, is older than 72 hours or
  dated in the future, or is more than 150 commits behind the base. The
  `changes` job takes the map from the newest passed dispatched Unit Tests
  run on develop in this repository, requires the map's commit to equal that
  run's head, and asks the compare API how far the base is ahead of it; a map
  commit that is not an ancestor of the base gives no distance, which runs
  full. A map up to 150 commits old does not know calls added since;
- a changed app file is missing from the coverage map (a new file, or one with
  no compiled code) or from the reference map;
- a changed app file ran at app launch (`launch_files`): launch code sets the
  state every test starts from, and the map credits it to no class.

Replayed over the 200 pull requests merged into develop from 2026-10-14 to
2026-12-02 with one map from 2026-12-02 (age and distance set to pass): 108
changed an app file. Of those, 15 were selected (485 to 696 classes of 1,122
to 1,281, median 535), 8 selected more than 60%, 26 changed only launch files
besides allowed paths, 24 were feature-branch heads, and 35 ran full for a
stage 1 trigger. The safety set (553 classes) is most of each selection.

## The audit after each nightly

The nightly full run on develop is the safety net: a test that a selected run
left out and that fails shows as a red nightly. The audit below does not
decide selection; the `changes` job does not read it.

`.github/workflows/test-selection-audit.yml` is written to run after each
nightly full Unit Tests run on develop (`workflow_run`), and by hand. It reads the tests that
failed every iteration of the nightly and the `selection.json` of every pull
request merged since the previous green nightly (48 hours when there is
none), found by a merge-date search; a list that comes back at its limit ends
the audit red rather than audit part of the window. A failing test whose class a `selected` or `lint-only` run left out is a
miss, and a selection that cannot be found is unproven; either ends the audit
red. A test that failed some iterations only is listed, not counted.

GitHub starts `workflow_run` and `workflow_dispatch` only for a workflow on
the default branch. The file is not on `main`, so today it does not run at all.
`ci-test-selection-audit.py state` still reads the audit's runs, for a person
who wants the verdict.

## Switches

- `CI_TEST_SELECTION`: `off` < `lint-only` < `package` < `impact`. Unset
  reads as `impact` in the workflow (the job-level `SELECTION_SWITCH`). A
  value allows its own stage and every stage before it, in the order the
  stages are validated. It is set in the repository's Actions variables;
  `off` is the kill switch.
- The `full-ci` label runs the full suite. The labels are read from the API
  when the job runs, so a re-run after adding the label sees it.
- Pull requests into anything other than `develop`, pull requests from a
  `feature/**` branch, the merge queue, `workflow_dispatch` and the nightly
  always run `full`.

## Why every doubt runs the full suite

A wrong `full` costs macOS minutes. A wrong `selected` lands a change whose
failing test never ran, and the board stays green. So an unreadable label list,
an unlisted file set, an unknown switch value, a missing or malformed proposal,
an empty selection and a selector exception all give `full`.
