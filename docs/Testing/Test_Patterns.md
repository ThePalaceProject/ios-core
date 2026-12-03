---
purpose: The test helpers and patterns PalaceTests uses today, each named by its real type or file.
read_when: You write or change a unit test, a mock, a contract snapshot or an async wait in PalaceTests.
related: [TESTING_POSTURE.md, ../architecture/testing-rules-rationale.md, ../architecture/mutation-testing.md, ../regressions/recurrence-classes.md]
---

# Test Patterns

Every test runs in one shared process, so isolation is the main design constraint. Build objects with injected test doubles: a fresh `AppContainer` from `makeTestAppContainer()`, books from `TPPBookMocker`, network replies from `HTTPStubURLProtocol`. Do not read `.shared`.
For work that a test starts but does not await, await a test-only join seam. A fixed timeout is not a fix (STARVE-001).
Pin the order of calls to dependencies with a contract snapshot (`CallLog` + `ContractSnapshot`). Pin a state machine with a pure reducer test.
Each section below names the helper to copy. Before you write a new helper, read the existing one.

## Where things live

| Path | What it holds |
|---|---|
| `PalaceTests/Mocks/` | Protocol mocks and spies, for example `TPPBookRegistryMock`, `TPPUserAccountMock`, `NetworkClientMock`, `MockFeatureFlagProvider`, `CatalogRepositoryMock.swift` (class `CatalogRepositoryTestMock`) |
| `PalaceTests/Support/` | Shared test infrastructure: `TestAppContainerFactory.swift`, `PalaceTestCase.swift`, `PalaceWiringTestCase.swift`, `SingletonResetRegistry.swift`, `TPPUserAccountTestFactory.swift`, `XCTestCase+testUserDefaults.swift` |
| `PalaceTests/Contract/` | Contract-snapshot suites, `CallLog.swift`, `ContractSnapshot.swift`, and the recorded JSON in `__Snapshots__/` |
| `PalaceTests/Fixtures/` | Recorded OPDS feeds and API payloads (`API/`, `OPDSFeeds/`). Some older fixtures sit at the top of `PalaceTests/` |
| `PalaceTests/Accessibility/` | Label and announcement tests, plus the in-process VoiceOver audit in `Runtime/` |
| `PalaceTests/TPPBookMock.swift` | `TPPBookMocker`, the book factory |
| `PalaceTests/PalaceTestSetup.swift` | The bundle bootstrap (see "Isolation between tests") |

Test names describe behavior: `test<Action>_<Condition>_<Result>`, for example `testSyncBegan_whenHoldsAlreadyOnScreen_keepsListVisible` in `HoldsReducerTests`.

## Isolation between tests

- `PalaceTestSetup` is the principal class of the test bundle (`PalaceTests/Info.plist`). It runs once before any test. It registers `NoNetworkURLProtocol`, which fails any request that would reach the real network. It also installs `PalaceSingletonResetObserver`, which runs every resetter in `SingletonResetRegistry` after each test.
- If you add process-wide state, register a resetter with `SingletonResetRegistry.shared.register(_:resetter:)`. A resetter must be fast, idempotent and must not register other resetters.
- `PalaceTestCase` is an opt-in base class. It checks in tear-down that the test left no live work and no changed selected library. Then a leak fails in the test that caused it, not in a later test. `PalaceWiringTestCase` adds fresh `AccountsManager` instances (`makeFreshAccountsManager`) for tests of account wiring.
- `Self.testUserDefaults()` returns a `UserDefaults` suite with a unique name. A registered resetter removes the suite. Do not write to `UserDefaults.standard`.
- `TPPUserAccountTestFactory.makeIsolated()` returns a `TPPUserAccount` whose keychain entries use a new library UUID. A resetter removes them after the test.
- To find the test that leaves state behind for another test, run `scripts/find-test-polluter.sh --victim <TestClass>`.

## A fresh dependency graph: `makeTestAppContainer()`

`makeTestAppContainer()` (in `PalaceTests/Support/TestAppContainerFactory.swift`) builds a new `AppContainer` each time it is called. It uses the same construction order as `AppContainer.production()`, and it does not touch the production cache. Pass only the dependencies the test controls (`accountsManager`, `bookRegistry`, `networkExecutor`, `defaults`, `userAccount`). The factory supplies the rest. It sets `AccountsManager.deferInitialLoadCatalogsForTesting`, so no catalog load runs in the background. `TestAppContainerFactoryTests` pins these properties.

For a smaller unit, inject the protocol directly, for example `TPPBookRegistryProvider` with `TPPBookRegistryMock`, or `TPPRequestExecuting` with `TPPRequestExecutorMock` (in `NYPLNetworkExecutorMock.swift`).

## Books: `TPPBookMocker`

`TPPBookMocker` (`PalaceTests/TPPBookMock.swift`) builds `TPPBook` values. Use `mockBook(distributorType:)` and its overloads for a book with a given format or acquisition. Use the `snapshotEPUB()`, `snapshotAudiobook()`, `snapshotPDF()`, `snapshotHoldBook()`, `snapshotReservedBook(...)` and `snapshotReadyBook(...)` helpers for stable values in UI and accessibility tests. Use `DistributorType.randomIdentifier()` (in the same file) for a unique identifier string, so two books do not collide in a registry.

## Network: `HTTPStubURLProtocol` and `URLSession.stubbedSession()`

- `HTTPStubURLProtocol.register { request in ... }` adds a handler that returns a `StubbedResponse` (status, headers, body) or `nil`. The handler registered last is tried first. A request that no handler matches gets HTTP 501. The reset observer clears the handlers after each test.
- `URLSession.stubbedSession()` (in `PalaceTests/URLSession+Stubbing.swift`) is a shared ephemeral session that routes through `HTTPStubURLProtocol`. Pass it to code that takes a `URLSession`, for example `TPPBookCoverRegistry(imageCache:urlSession:)`. Do not create a new `URLSession` for each test. Its delegate queue can call back into a later test after the first test has ended.
- `URLProtocol.registerClass` does not affect a custom `URLSession`. Set the stub protocol on the session configuration, which is what `stubbedSession()` does.
- Make the stub body match the bytes the server sends. A fixture that leaves out a field can make a test pass on a code path that production does not use.
- To assert that a request did not leave the process, use the interception count on `NoNetworkURLProtocol`. A failed request alone does not prove that the stub caught it.

## Async work: join it, do not wait for a deadline

Some production code starts a `Task` and returns. A test that waits for that work with `wait(for:timeout:)`, `fulfillment(of:timeout:)` or `waitForExpectations(timeout:)` can fail in CI. CI runs two simulator clones on a shared runner. Under that load, the task may not run before the timeout, on all three retries. This is the recurrence class `parallel-clone-starvation` in [`recurrence-classes.md`](../regressions/recurrence-classes.md). `scripts/lint-test-quality.py --changed` (the `flake-lint` job in `tooling-checks.yml`) fails a PR that adds one of these waits (rule STARVE-001).

The fix is a join seam. When it runs under XCTest, the production type keeps the handle of each task it starts. It exposes an `async` method that awaits those handles. The test awaits that method, so the test has no deadline to miss. Copy one of these seams:

- `AccountsManager._awaitAllCrawlTasksForTesting()` joins the first-run catalog load. `AccountsManager._awaitCatalogLoadForTesting()` joins a catalog load and the work it starts; `AccountsManagerCatalogLoadJoinTests` uses it.
- `CatalogRepository._awaitAllBackgroundRefreshesForTesting()` joins the background cache refreshes that `CatalogRepository` starts.
- `TokenRefreshInterceptor._awaitAuthDispatchForTesting()` joins the re-authentication chain that `TokenRefreshInterceptor` starts.

If no seam exists and the state can be observed, `awaitConditionAsync` (in `PalaceTests/XCTestCase+drainMainQueue.swift`) polls a predicate and fails if the predicate stays false. Before the action, assert that the predicate is false. A predicate that is already true makes the wait return at once, so the test cannot fail. A wait for a dependency that is bounded and can be cancelled can keep its timeout with the comment `// STARVE-001-OK: <reason>` on the line.

## Call order: contract snapshots

Use a contract snapshot when a type calls two or more dependencies in an order that callers rely on. Examples are `BorrowOperation`, `BookReturnService`, the download-start reducer and coordinator, and the `TPPBookRegistry` mutation paths. Spy dependencies record into a `CallLog` with `record(_:args:)`. The test drives the scenario and calls `ContractSnapshot.assert(log, named:)`.

The first run writes `PalaceTests/Contract/__Snapshots__/<TestFile>/<name>.json` and fails. Commit the JSON. A later change to the call order fails with a diff. Record again only on purpose, with `CONTRACT_SNAPSHOT_RECORD=1`, and review the diff. `BorrowOperationContractTests` and `TPPBookRegistryMutationContractTests` are models to copy. The README in `PalaceTests/Contract/` has the full guide. A test file whose name ends in `ContractTests` but that has no `ContractSnapshot.assert` call is an ordinary assertion test, and some exist under `PalaceTests/Decomp/`.

Do not use contract snapshots for pure transformations, for methods that make one call, or for code that touches a real network, the keychain or `UserDefaults`.

## State machines: pure reducer tests

Critical-path state lives in pure reducers: `reduce(state, action)` returns the new state and an `Effect`. Examples are `HoldsReducer`, `BorrowReducer`, `AuthReducer`, `ReturnReducer` and `DownloadStartReducer`. Test the function directly. You do not need a view model, a timer or any I/O. `HoldsReducerTests` and `StoreTests` (for `Store`) show the shape. When more than one action changes a state enum, write the states-by-events table and assert every cell. A mutation run must kill a mutant in each branch (see [`mutation-testing.md`](../architecture/mutation-testing.md)).

## Accessibility

- Label and announcement tests sit beside the screen's other tests in `PalaceTests/Accessibility/`, for example `TPPBookAccessibilityLabelTests` and `StatusAnnouncementTests`.
- `AccessibilityTraversalAudit` (in `Runtime/`) walks a live view hierarchy as VoiceOver does. It activates every element that can take an action and checks that the activation reaches the element's own control. `CriticalScreensVoiceOverAuditTests` runs it on the critical screens. It does not model swipe order, rotors, focus or web content. Coverage is listed in [`accessibility-audit-coverage.md`](./accessibility-audit-coverage.md).
- An audit witness reads a lasting record of what the double-tap asked for, such as the EPUB reader's `requestPageTurn` calls. A flag that a later callback clears (for example `manualNavigationPending`, which the first page load resets) makes the witness depend on WebKit timing.

## Fixtures

Load fixtures from the test bundle: `Bundle(for: type(of: self)).url(forResource:withExtension:)`. Put new fixtures in `PalaceTests/Fixtures/API/` or `PalaceTests/Fixtures/OPDSFeeds/`, and add each one to the test target's resources. Fail with `XCTUnwrap` if the file is missing. Do not use a force unwrap.

## What a test must not do

The rules in `CLAUDE.md` ("TDD & Test Quality") apply. In short: test behavior and not a value the test just set, always include a real Act step, and do not use real singletons, the network, the keychain or `UserDefaults.standard`. `scripts/lint-test-quality.py` reports the common low-value test patterns.

<!-- anchors
type: AppContainer AccountsManager CatalogRepository TokenRefreshInterceptor Store HoldsReducer BorrowReducer AuthReducer ReturnReducer DownloadStartReducer
member: TPPBaseReaderViewController.requestPageTurn AppContainer.production AccountsManager._awaitAllCrawlTasksForTesting AccountsManager._awaitCatalogLoadForTesting AccountsManager.deferInitialLoadCatalogsForTesting CatalogRepository._awaitAllBackgroundRefreshesForTesting TokenRefreshInterceptor._awaitAuthDispatchForTesting
test: HoldsReducerTests StoreTests TestAppContainerFactoryTests AccountsManagerCatalogLoadJoinTests BorrowOperationContractTests TPPBookRegistryMutationContractTests CriticalScreensVoiceOverAuditTests TPPBookAccessibilityLabelTests StatusAnnouncementTests
-->
