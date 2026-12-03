---
name: ci-test-selection
type: evolving
status: active
created: 2026-12-02
last_refresh: 2026-12-02
freshness_window: 180d
owners: [general]
description: How the Unit Tests workflow decides between the full suite and a selected subset, and why every doubt runs the full suite
---

# CI test selection

**TL;DR:** The Unit Tests workflow runs in one of four modes: `full`,
`selected`, `lint-only` or `none`. The repository variable `CI_TEST_SELECTION`
is unset, so every pull request that can affect the tests runs `full`. A
selection can only remove tests when the variable switches its stage on, a
selector proposed it, and every guard passed. Every other path runs the full
suite.

## Modes

| Mode | What runs | Coverage floors |
|---|---|---|
| `full` | Every enumerated class, every extra leg (flag-ON leg, package tests), `UNIT_TEST_SHARDS` shards | Evaluated |
| `selected` | The selected classes and extras, on `ceil(estimate / 1200 s)` shards, at most `UNIT_TEST_SHARDS` | Not evaluated (they compare whole-suite coverage) |
| `lint-only` | The source-reading and lint classes, for a change that only edits comments | Not evaluated |
| `none` | Nothing; no changed path can affect the tests | - |

The estimate for a selected run is the class seconds from
`scripts/ci-test-timings.json` plus 0.24 s per test (the measured gap between
tests in the main pass) plus the extra legs. A shard with no class would run
xcodebuild with no `-only-testing` filter, which runs the whole bundle, so the
planner uses fewer shards rather than plan an empty one.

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

## Switches

- `CI_TEST_SELECTION`: `off` (or unset) < `lint-only` < `package` < `impact`.
  A value allows its own stage and every stage before it, in the order the
  stages are validated. Only the repository owner sets it.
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
