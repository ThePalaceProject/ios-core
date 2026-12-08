# Palace iOS Core

Library reading app supporting EPUB, PDF, and audiobooks with multiple DRM systems.

## Contributing

- Fork, branch from `develop` (never `main`), open the PR back to `develop`. Tests are mandatory for production changes.
- **Multi-PR work goes through a feature branch.** An epic or a story with sub-tasks gets `feature/PP-XXXX-<slug>` from `develop`; each sub-task PR targets that branch and is squash-merged. Only the feature branch's PR into `develop` runs the macOS CI, so run `scripts/verify-pr.sh --quick` before a sub-task PR merges and on the feature tip before its PR into `develop`. Merge every sub-task PR into the feature branch before the feature PR merges; a PR retargeted onto `develop` gets no macOS run until it is pushed to or closed and reopened, so do one of those before merging it. Single-PR work goes straight to `develop`. Rationale: [`docs/architecture/feature-branch-workflow.md`](./docs/architecture/feature-branch-workflow.md).
- Maintainer-only local tooling is wired through hooks that no-op when it is not installed. Nothing extra is needed to build, test, or open a PR.
- **Pre-PR self-check:** `scripts/verify-pr.sh --quick` runs build, tests, lint, coverage and accessibility on the reference simulator (`scripts/reference-toolchain.ini`); the unit-test leg is a full-scheme single pass. `--report /tmp/v.json` writes JSON, with a build-input manifest; `python3 scripts/build_manifest.py check-stale /tmp/v.json` says whether a report (local, or a CI `shard-report.json`) still applies to the current tree.
- `--quick` skips exactly one leg: **mutation testing**. Drop the flag to include it, or use `--mutation-only`. A leg reported `skip` names its reason; a leg that recorded nothing fails the run.
- Design rationale lives in [`docs/architecture/`](./docs/architecture/). Start at [`docs/README.md`](./docs/README.md).

## Release & hotfix merge policy

- Merges into `main` use merge commits (`gh pr merge <num> --merge`), never squash. This covers `release/X.Y.Z` → `main`, `hotfix/X.Y.Z-*` → `main`, and forward-ports of those hotfixes into `develop`.
- Squash-merge is fine for single PRs into `develop` and for sub-task PRs into a `feature/**` branch.
- A `feature/**` branch PR into `develop` goes through the develop merge queue, which squashes it (`gh pr merge <num> --squash --auto`). The squash commit keeps the feature PR's `(#N)` suffix, which `scripts/check-release-fix-reconciliation.py` reads, and the feature PR body lists the sub-task PR numbers.
- `main` branch protection should allow only "Create a merge commit".
- Why, and the recovery recipe: [`docs/architecture/release-merge-policy.md`](./docs/architecture/release-merge-policy.md).

## Build & Test

```bash
# Use the xcodeproj, not the workspace (the workspace hits Firebase SPM issues).
xcodebuild -project Palace.xcodeproj -scheme Palace \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro' build

xcodebuild -project Palace.xcodeproj -scheme Palace \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro' test

# Single class: a spot check only, never "the suite".
xcodebuild -project Palace.xcodeproj -scheme Palace \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro' \
  -only-testing:PalaceTests/MyTestClass test
```

**Before calling a change verified, run the suite CI runs**: `scripts/xcode-test-optimized.sh` (CI parity: all test targets, `-test-iterations 3 -retry-tests-on-failure`) or `scripts/verify-pr.sh --quick`. Then:
- The run ends `** TEST SUCCEEDED **` with no `exceeded execution time allowance` or `Restarting after … test timeout` lines. A timeout is a failure even at 0 assertion failures.
- Read the count from the top-level `Test Suite 'All tests'` rollup; per-suite `Executed N` lines over-count.

Environment: Xcode 26, iOS 17.0+. Targets `Palace` (full DRM) and `Palace-noDRM` (open source). DRM builds run natively on Apple Silicon.

**`nearly matches optional requirement` on an `@objc` delegate is never benign.** The method is not registered as the protocol witness, so the callback is skipped at runtime with no error (this broke web-sheet sign-in when `WKNavigationDelegate` became `@MainActor`, #1205). Match the SDK requirement's isolation exactly, e.g. a `@MainActor` method with an `@escaping @MainActor` handler. Check this warning first when a delegate callback does not fire. Gated by `scripts/check-objc-witness-nearly-matches.sh`.

## CI: keep the board trustworthy

A board that is usually red from flakes hides real failures. Rationale and incidents: [`docs/architecture/testing-rules-rationale.md`](./docs/architecture/testing-rules-rationale.md).

1. **Retries absorb flakes, not regressions.** CI retries each test up to 3 times; a real failure fails all 3.
2. **Fix test pollution at its source** (`.shared` singletons, background tasks outliving a test, off-main layout, keychain/UserDefaults bleed). Find the polluter with `scripts/find-test-polluter.sh --victim <TestClass>`. Exit 0 is clean, 1 is a finding, 3 means no usable verdict — never read 3 as either of the others.
3. **Tooling is gated too.** `tooling-checks.yml` runs `bash -n` on every shell script, the pytests in `scripts/tests/`, and the hook fixture tests.
4. **A new gate lands only when** it has a pytest in `scripts/tests/`, its wiring is tested end to end (the hook fixture test `scripts/tests/test_pre_commit_phase35_detectors.sh` must exercise it, including a clean-diff pass), and it has been dry-run on the current tree.
5. **A red test is a question about history.** Before theorising, establish whose it is:
   ```bash
   python3 scripts/ci-test-history.py --scan [--run <id>]     # which tests failed an iteration, even on a green run
   python3 scripts/ci-test-history.py <TestClass>[.method]    # new here, pre-existing, or retry-masked?
   scripts/find-test-polluter.sh --victim <TestClass>         # passes alone? then who dirties it?
   ```
   Read per-iteration results and the sampling depth the scan prints; "passed · FAILED · passed" is a finding. A test that flips with machine load should assert a property of the code instead.
6. **Red means stop.** `--admin` over a red check only for a specific, named, already-tracked flake that passes in isolation and has a de-flake item.
7. **A green re-run is an unblock, not a verdict.** It shows the failure is not deterministic; it cannot separate an environment flake from a one-in-N race, because both pass sometimes. First check your own delta can even reach the test — a comments-only diff cannot change timing. Then measure a rate instead of assuming one: run the test alone with `-test-iterations` under the lane that failed. ThreadSanitizer slows execution several-fold, so a fixed wall-clock `fulfillment(of:timeout:)` is the usual culprit; the fix is the condition-based wait, per rule 5.

## Writing conventions

Write for a colleague opening the repo cold, not for tooling. These are enforced by `scripts/check-pr-hygiene.py` (PR title/body, `pr-hygiene.yml`) and `scripts/check-comment-hygiene.py` (source comments; `tooling-checks.yml`, `verify-pr.sh`, pre-commit).

**Voice.** Describe the change, not a verdict on the code you found: "refresh the Adobe licensor before device activation", not "the Adobe licensor went stale". No epigrams ("a redactor that is not called is not a redactor"), no reconstructing someone's reasoning to grade it, no scornful emphasis (ALL CAPS, "silently", "nobody", "never once"). Keep the precision: exact mechanism, measured evidence, what was not fixed.

**PR titles and commit subjects.** Imperative, 72 characters max. A Jira key is fine as prefix or suffix. No internal run or campaign identifiers (swarm/wave/phase IDs, `rev_<hex>`, changeset IDs).

**PR bodies.** Use the template: What (1-3 sentences), Why (1-3 sentences, Jira link), How verified (one line per test and what it asserts, 4 bullets max, plus manual checks), Evidence, optional Not done. About 20 lines, hard limit ~1,500 characters; screenshots, HTML comments and the Evidence section do not count.
- **Evidence** (required when the PR changes `Palace/` or `PalaceTests/`, ~600 characters): one line each for `Red first:`, `Mutation:`, `Simulator:`, `Reviews:`, `Known behavior kept:`, in the template's format. `not run: <reason>`, `not applicable: <reason>` or `none; <reason>` is fine when you lack the tools; the reason is required.
- Keep Jira links, `Closes #N`, related PRs, screenshots.
- Leave out AI footers and `Co-Authored-By` trailers, reviewer transcripts and role names, score tables, command transcripts and logs, retro prose, and internal tooling vocabulary. The one-line Evidence keys are the place for results and review counts.

**Commit bodies.** Optional; at most ~10 lines with the same content as What/Why. No AI trailer. A single `Scope: ...` or `Not done: ...` line is allowed where a local hook asks for it.

**Source comments** (`Palace/`, `PalaceTests/`). Explain why: an invariant, a platform quirk, a non-obvious constraint. The code says what.
- Allowed references: GitHub PR/issue numbers, Apple docs or radar URLs, `docs/architecture/` pages. No Jira keys: write the reason itself in the comment (PR titles, PR bodies and commit subjects may still carry keys). The one exception is the `// Known:` marker below.
- Not allowed: run/campaign IDs, reviewer names or rounds, citations of this file, incident diaries, mutation-run narratives, ALL-CAPS section headings.
- File headers at most ~10 lines (the check fails at 15). Design essays go in `docs/architecture/` with a link.
- Test doc comments: one or two lines on the behavior pinned and why it matters.

**Adding a detector.** A new `check-*` script needs at least one real instance in the tree, or a near-miss that reached review or production. Prefer replacing or extending an existing check over adding another. Follow CI rule 4 above.

## Documentation

- Search order: this file → `docs/README.md` → [`docs/architecture/domain-model.md`](./docs/architecture/domain-model.md) (vocabulary and state machines) → the area's `verification-checklist.md` → the ADR → the code.
- **Docs anchor to the code.** A doc names types and members, never `File.swift:NNN`. Its claims go in an `<!-- anchors -->` block at the end (`type:`, `member:`, `cases: Enum = a b c`, `test:`); diagrams are Mermaid, and a state diagram may declare `%% transitions: Type.table` or `%% states: Enum` so it is checked against the code. Front matter carries `purpose:`, `read_when:` and `related:`; under the title, a 3-5 line summary, then the body.
- `scripts/check-doc-references-resolve.py` enforces this on every PR. `--fix` (run by the repo's pre-commit hook, `scripts/git-hooks/pre-commit`, once the hooks are on with `git config core.hooksPath scripts/git-hooks`; see [`CONTRIBUTING.md`](./CONTRIBUTING.md)) rewrites the mechanical parts from the code: case lists, transition diagrams, clear renames, index rows, shrinking baselines. It never writes prose; a new reducer or critical-path state enum gets a stub in the domain model that you describe before merge.
- Every PR leaves its area's doc better: update the anchored doc when you change a state, reducer or flow, and fix one stale fact you find.
- Write a doc only if someone would make a materially worse decision without it: a road not taken, an invisible constraint, a failure whose cause is not recoverable from the diff. Plans, run logs, review dumps and reports on shipped versions do not belong in the tree.
- Gates: `scripts/check-doc-hygiene.sh` (no process/generated artifacts), `scripts/check-doc-references-resolve.py` (every path and anchor a doc names exists and matches), `scripts/check-doc-index-complete.py` (every doc is in its index). Each baselines pre-existing breakage and fails on new breakage.
- A doc you will not maintain is worse than none. Delete it.

## Project Structure

```
Palace/
  AppInfrastructure/   # App launch, Firebase, navigation, AppContainer DI root
  Accounts/            # Library account management
  Book/                # Book models and detail views
  MyBooks/             # Downloaded books management
  Catalog/, CatalogDomain/, CatalogUI/   # Catalog UI (legacy), API/parsing, SwiftUI views
  Audiobooks/          # Audiobook playback management
  Reader2/             # EPUB reader (Readium 3.x, SwiftUI)
  Reader3/             # PDF reader
  OPDS/, OPDS2/        # OPDS 1.x parsing (Objective-C), OPDS 2.0
  SignInLogic/         # Authentication flows (OAuth, SAML, basic, OIDC)
  Network/             # HTTP networking layer
  Keychain/            # Secure credential storage
  Holds/               # Reservations flows + HoldsReducer
  Utilities/           # Extensions, helpers, concurrency
  Migrations/          # App upgrade migrations
PalaceTests/           # Mocks/, ViewModels/, Network/, Snapshots/, by feature area
PalaceConfig/          # Assets, certs, plists
scripts/               # Build, test, release automation
docs/                  # Architecture decisions + testing posture
```

## Architecture

- **MVVM + Services + Reducers.** ViewModels are `@MainActor ObservableObject`; critical-path state machines are pure `Reducer.reduce(state, action) -> Effect` functions.
- **`AppContainer`** (`Palace/AppInfrastructure/AppContainer.swift`) is the composition root. `AppContainer.production()` for the live graph; pass an explicit container in tests and previews. Avoid `.shared` reads in new code.
- **`Store<State, Action, Environment>`** (`Palace/AppInfrastructure/Store.swift`): a small closure-based reducer store, not TCA.
- SwiftUI for new UI, UIKit for legacy screens; Combine for reactive state; manual DI through protocols and constructors; Objective-C for legacy OPDS parsing.
- Rationale: [`docs/architecture/architectural-triad.md`](./docs/architecture/architectural-triad.md).

Dependencies: Readium 3.x (SPM), Firebase, Adobe RMSDK / LCP (private repos), PalaceAudiobookToolkit (submodule), Carthage for some binaries.

Key patterns:
- Network: `TPPNetworkExecutor` → `TPPNetworkResponder` → domain models; `TPPNetworkQueue` retries offline requests.
- `TPPBookRegistry` is the single source of truth for book state.
- Test mocks live in `PalaceTests/Mocks/`; `TPPBookMocker` builds books; stub HTTP with `HTTPStubURLProtocol` + `URLSession.stubbedSession()`.
- Triage bot (`Palace/Packages/PalaceTriageBot/`): read [`docs/architecture/triage-bot-v1-as-built.md`](./docs/architecture/triage-bot-v1-as-built.md) before changing it; where package comments disagree with it, the document is correct.

## TDD & Test Quality — MANDATORY

Write the failing test first, then the minimum code to pass, then refactor. Never commit production code without a test.

Every test must:
- **Test behavior, not implementation.** `XCTAssertEqual(cart.total, 15.99)`, not asserting a flag you just set.
- **Arrange → Act → Assert** with a real Act step.
- **Use mocks/stubs.** Never real singletons (`.shared`), network, keychain, or `UserDefaults`; inject via protocol.
- **Cover edge cases:** empty, nil, concurrent access, error responses, expired tokens, malformed data.
- **Be named as a behavior spec:** `testBorrow_WhenNotSignedIn_ShowsAuthPrompt`.

Banned: set-then-assert, asserting enum raw values, `XCTAssertNotNil(MyClass())`, toggle-and-check, asserting initial state with no action, tautologies (`x == true || x == false`, `XCTAssertNotNil(Singleton.shared)`, `x is SomeType`, `XCTAssertEqual(x, x)`), and coverage-only tests. Replace fluff 1:1 with a test that could fail if the code regressed.

**Known behavior kept.** When a test or snapshot keeps behavior you suspect is wrong (to change it later, not now), put `// Known: PP-1234 <what is kept and why it may be wrong>` on or right above the assertion, and list the key on the PR's `Known behavior kept:` line. `scripts/list-known-behaviors.py` lists them; without the marker a passing test reads as an endorsement.

**Critical paths** (sign-in, borrow, download, DRM fulfillment, payment): every branch and error path has a test, and every test kills at least one mutant.

### Mutation testing

A test must fail if you flip a conditional, negate a return, or change `+=` to `-=` in the code it covers.

```bash
python3 scripts/palace_mutate.py --file Palace/Path/ChangedFile.swift --tests PalaceTests/ChangedFileTests --dry-run
python3 scripts/palace_mutate.py --file Palace/Path/ChangedFile.swift --tests PalaceTests/ChangedFileTests
python3 scripts/palace_mutate.py --file Palace/Path/ChangedFile.swift --tests PalaceTests/ChangedFileTests --diff-only [--diff-base origin/develop]
```

- `--tests` is `<TestBundle>/<XCTestCase class>`, not a directory. "0 tests executed" is a misconfiguration, not a pass.
- Derive mutants with `palace_mutate.py`, never from a hand-written list; label any hand-authored mutant as illustration.
- A mutant that fails to compile is not a kill. Count a mutant dead only with a named failing test; `errored` is reported separately.
- A kill rate is not coverage. Also ask which reachable (state, event) pairs have no test.
- **State machines:** when a state enum is mutated by more than one method, write the states × events table and assert every cell. When a fix adds a state dimension, say what it does to every existing cell.
- **Shared helpers:** a behavior change needs a census of every caller and what each now does differently.
- Mutate the audiobook toolkit with `--repo-root <toolkit checkout>`, `--project PalaceAudiobookToolkit.xcodeproj` and `--scheme PalaceAudiobookToolkit`. It builds from its own checkout (PalaceUIKit was vendored into it, PP-4953); its one outside input is `AudioEngine.xcframework` in `../Carthage/Build` relative to that checkout, which `scripts/fetch-audioengine.sh` fills when run from this repo's root. Without it every mutant errors.

### Contract-snapshot tests

For classes that call 2+ dependencies in an order callers rely on (`BorrowOperation`, `BookReturnService`, `DownloadStart`, `BorrowReducer`; `SignIn`/OIDC callbacks and `BookRegistry` mutations are good candidates), lock the call order and argument shape as a JSON snapshot.
- Lives in `PalaceTests/Contract/` (`CallLog.swift`, `ContractSnapshot.swift`). Baselines are at `__Snapshots__/<TestClass>/<name>.json`; the first run records and fails. Re-record deliberately with `CONTRACT_SNAPSHOT_RECORD=1` and review the diff.
- Pattern: spy dependencies record into a `CallLog`, drive the scenario, `ContractSnapshot.assert(log, named:)`.
- Not for pure transformations, single-call methods, or anything touching a real network/keychain/UserDefaults.

## pbxproj

New source files need entries in both targets' Sources phases. Don't hand-edit `Palace.xcodeproj/project.pbxproj`; use:

```bash
ruby scripts/pbxproj_add_swift.rb [--targets Palace,Palace-noDRM] [--group <path>] FILE [FILE ...]
```

It is idempotent and routes `PalaceTests/...` files to the test target.

## Secrets & signing

- Never commit `APIKeys.swift`, `GoogleService-Info.plist`, `TPPSecrets.swift`, or `.env` files.
- `CODE_SIGN_STYLE = Manual` on every config. `DEVELOPMENT_TEAM` and `PROVISIONING_PROFILE` come from a gitignored `*.local.xcconfig` or a CI secret, never git (`DEVELOPMENT_TEAM = ""` is fine). Enforced by `scripts/check-no-committed-signing.sh`; allowlist entries go in that script.
