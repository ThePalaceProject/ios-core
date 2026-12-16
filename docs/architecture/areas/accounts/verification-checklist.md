---
name: accounts-verification-checklist
purpose: What to verify before changing library selection, the per-library load state, or per-library credential storage.
read_when: You change AccountsManager.currentAccount, Account.LoadState or its drivers, AccountLoadError, or how a TPPUserAccount is resolved for a library.
related: [../../account-state-machine.md, ../../domain-model.md, ../auth/verification-checklist.md]
type: evolving
status: active
created: 2026-05-28
description: Per-area verification reference; refresh before changing this area
---


# Accounts area — verification checklist

`AccountsManager` decides which library is current. `TPPUserAccount` stores one library's credentials.
`Account.LoadState`, kept per library UUID in `AccountStateStore`, is the readiness gate that other areas
wait on through `Account.awaitReady(timeout:)`, always time-limited, before they send an authenticated request. A library switch writes
`.detailsEvicted(.libraryDeselected(uuid:))` for the prior library, and switching back re-drives the
authentication document fetch. The anchors block at the end lists the symbols this page names.

**Owner area:** `Palace/Accounts/` — `Account.swift`, `Account+State.swift`, `Account+profileDocument.swift`, `Account+TPPLibraryAccountReadable.swift`, `AccountsManager.swift`, `AccountStateStore.swift`, `AuthDocumentLoader.swift`, `AccountRegistryLoader.swift`, `AccountCredentialResolver.swift`, `AccountSwitchDependencies.swift`, `BundledRegistrySnapshot.swift`, `CatalogPreloader.swift`, `CrawlableFeedAnalysis.swift`, `LibraryCatalogMerger.swift`, `LibraryRegistryCrawler.swift`, the User subtree (`TPPUserAccount.swift`, `TPPCredentials.swift`, `TPPAccountAuthState.swift`, `UserAccountAuthState.swift`, `UserAccountPublisher.swift` + extension, `UserProfileDocument.swift` + `+Links.swift`, `NYPLADEPT+TPPDRMAuthorizing.swift`), and `AgeCheck/` (`TPPAgeCheck.swift`, `TPPAgeCheckViewController.swift`).

**Purpose:** the first deliverable of any non-trivial change in this area is *update this file*. Verify what's still true, add what's changed, mark what's UNKNOWN. A regression here shows up late: a user's audiobook hangs, a sign-in modal opens for a signed-in user, or credentials from Library A reach a Library B request.

**Refreshing:** add a row to the refresh history at the bottom of this file.

---

## 1. Call-site map (sites that mutate `currentAccount`, drive `Account.LoadState`, write `TPPUserAccount` credentials, or read `CredentialSnapshot`)

| File | Symbol | What it does | Status |
|------|--------|--------------|--------|
| `Palace/Accounts/Library/AccountsManager.swift` | `AccountsManager.currentAccount` (setter) | Hops to main. On a real switch: sends `.willSwitch`, runs `cleanupActiveContentBeforeAccountSwitch`, evicts decoded cover images, resets the cover circuit breaker. Then stores the new UUID, calls `invalidateCredentialCaches()` on the newly current `TPPUserAccount`, writes `.detailsEvicted(.libraryDeselected(uuid:))` for the **prior** UUID, calls `driveCurrentAccountAuthDocIfNeeded()` for the new UUID, and sends `.selected`. | **WIRED** |
| `Palace/Accounts/Library/AccountRegistryLoader.swift` | `AccountRegistryLoader.preloadAccountsFromDiskCacheSync` (called from `AccountsManager.init`) | Synchronously hydrates the registry from the slim launch snapshot or the full disk cache; moves each still-`.notLoaded` account to `.basicInfoLoaded`. The slim path also drives the current account's auth document on the next main-queue turn. | **WIRED** |
| `Palace/Accounts/Library/AccountRegistryLoader.swift` | `AccountRegistryLoader.loadCatalogs` | Stale-while-revalidate entry (memory, disk cache, bundled snapshot, network). The bundled snapshot is a copy of the public registry: it seeds only that registry (never the hidden-libraries or a custom one), and seeding it clears the crawl record so the next crawl is a full one. The in-memory path calls the current-account auth-doc drive so cold-launch `awaitReady()` callers resolve (PR #975). | **WIRED** |
| `Palace/Accounts/Library/AuthDocumentLoader.swift` | `AuthDocumentLoader.fetchAuthDocumentWithStateMachine` | Per-UUID single-flight fetch (`inflightAuthDocFetches`, reclaimed after `authDocInflightTimeout`). `.detailsLoading` → `.detailsLoaded` / `.detailsFailed(.authDocumentFetchFailed)`. A completion does not overwrite a `.detailsEvicted` marker (`fetchCompletionMayWriteTerminal`). | **WIRED** |
| `Palace/Accounts/Library/AuthDocumentLoader.swift` | `AuthDocumentLoader.driveCurrentAccountAuthDocIfNeeded` | Fetches for the current account when its state is `.notLoaded`, `.basicInfoLoaded` or `.detailsLoading`, **or** `.detailsEvicted(.libraryDeselected)` (the account is current again, so the marker is stale). Returns on `.detailsLoaded` and `.detailsFailed`. | **WIRED** — re-entry decision lives here. |
| `Palace/Accounts/Library/AuthDocumentLoader.swift` | `AuthDocumentLoader.driveCurrentAccountAuthDocAfterReconnect` | On each reconnect (`AccountsManager.bindAuthDocDriveToReconnect`), also refetches after `.detailsFailed(.authDocumentFetchFailed)`. | **WIRED** |
| `Palace/Accounts/Library/AccountRegistryLoader.swift` | `AccountRegistryLoader.loadAccountSetsAndAuthDoc` | Parses the OPDS2 feed, carries `authenticationDocument` forward from old to new instances, moves each new account to `.detailsLoaded` (carry-over) or, if still `.notLoaded`, `.basicInfoLoaded`. A refused bucket write skips all of this. | **WIRED** |
| `Palace/Accounts/Library/Account+State.swift` | `Account.LoadState`, `Account.awaitReady`, `Account._setState`, `AccountLoadError`, `AccountEvictionReason` | `LoadState` enum (6 cases), `awaitReady()` and `awaitReady(timeout:)` gates, internal transition seam, `AccountLoadError` (5 cases). | **CANONICAL** — see Section 4. |
| `Palace/Accounts/Library/AccountStateStore.swift` | `AccountStateStore` | `[UUID: CurrentValueSubject<LoadState, Never>]` store. State is keyed by UUID because the registry replaces `Account` instances on every catalog load. | **CANONICAL** |
| `Palace/Accounts/Library/AccountCredentialResolver.swift` | `AccountCredentialResolver.userAccount`, `AccountCredentialResolver.currentUserAccount` | Per-library `TPPUserAccount` factory (one cached instance per UUID). `currentUserAccount` returns `lastKnownCurrentUserAccount` while `currentAccountId` is nil, and `noAccountPlaceholder` only on a fresh install. `AccountsManager.userAccount(for:)` and `AccountsManager.currentUserAccount` forward here. | **MIGRATED** — per-account isolation since PR #822. |
| `Palace/Accounts/Library/AccountsManager.swift` | `AccountsManager._seedAccountForTesting` | DEBUG-only seam for integration tests. Not compiled into release. | Test-only. |
| `Palace/Accounts/User/TPPUserAccount.swift` | `TPPUserAccount` | `@objcMembers class TPPUserAccount: NSObject, TPPUserAccountProvider` — per-library credential store. Keychain keys derived from `libraryUUID`. | **CANONICAL** |
| `Palace/Accounts/User/TPPUserAccount.swift` | `TPPUserAccount.credentials` | Getter and setter run on `accountInfoQueue`. | Never read through `sharedAccount()` in new code. |
| `Palace/Accounts/User/TPPUserAccount.swift` | `TPPUserAccount.sharedAccount` | Deprecated class-level delegates; route through `AppContainer.production().accountsManager`. Known debt: three production Swift callers remain (`Account.fetchProfileDocument`, `AccountsManagerAccountScopeAdapter.hasCredentials`, `TriageBotFactory.currentPalaceFields`) and no Obj-C callers. | **Do not extend** (PR #822). |
| `Palace/Accounts/User/TPPUserAccount.swift` | `TPPUserAccount.CredentialSnapshot`, `TPPUserAccount.credentialSnapshot` | Snapshot read under `accountInfoQueue.sync`. It does not invalidate the keychain caches on each read; caches are invalidated on sign-out (`removeAll()`) and on account switch (`invalidateCredentialCaches()`). The class method `credentialSnapshot(for:)` returns a no-credentials snapshot for an empty UUID. | **CANONICAL** — read sites in Section 5. |
| `Palace/Accounts/User/UserAccountAuthState.swift` | `UserAccountAuthHelper` | Pure static helpers for token and credential predicates (`isTokenExpired`, `isTokenNearExpiry`, `hasCredentials`, `resolveAuthState`, `needsAuth`, etc.). | Pure; safe to extend. |
| `Palace/Accounts/User/UserAccountPublisher.swift` | `UserAccountPublisher` | `UserAccountPublisher.shared` — Combine bridge for auth-state observation. `TPPUserAccount` writes to it through `updateState(from:)` and `signOut()`. `HoldsViewModel`, `MyBooksViewModel` and `NotificationService` read `authStateDidChangePublisher`; `AccountDetailViewModel` reads `$hasCredentials`. | Observer only; does not own state. |
| `Palace/Accounts/AgeCheck/TPPAgeCheck.swift` | `TPPAgeCheck.verifyCurrentAccountAgeRequirement`, `TPPAgeCheck.checkCurrentAccountAge` | Age-check flow; every request completes once, with `TPPAgeCheckOutcome` (`.aboveAgeLimit`, `.belowAgeLimit`, or `.unanswered` for a dismissed sheet or a check that could not run). The Bool form, `true` only above the limit, is called from `AccountRegistryLoader.loadAccountSetsAndAuthDoc` after the current account's auth document loads and from `TPPUserAccount`. `AccountDetailViewModel.performAgeCheck` calls the outcome form and removes a library's downloads and shelf only on `.belowAgeLimit`. | Reached through `AccountsManager.ageCheck`. |

> **Decomposition note (2026-07-31):** the `currentAccount` switch pipeline is the
> composition-root orchestration spine and is deliberately not extracted into a `CurrentAccountStore`
> (about 61 executable lines, almost no state, a fan-out of 11-13 closures that would keep the coupling,
> and `@objc` witnesses that cannot move). The five state and I/O clusters (cache, store, auth-doc,
> loader, credentials) were extracted; the switch sequencing stays on `AccountsManager`.

**`currentAccount` setter call sites** (production code that picks a new library; each runs the switch pipeline in the `AccountsManager.currentAccount` setter). Found with `grep -rnE "currentAccount\s*=[^=]" Palace/ --include='*.swift'`:
- `ProductionLibrariesSectionEnvironment.switchToAccount` (`Palace/Settings/NewSettings/LibrariesSectionViewModel.swift`) — Settings → Libraries, reached from `LibrariesSectionViewModel.switchToAccount` through `environment.switchToAccount`. It replaced the removed `TPPSettingsAccountsList` screen (PR #1033).
- `ManagedLibraryApplyDependencies.production` (`Palace/AppInfrastructure/ManagedLibraryPreconfigurator.swift`) — the `selectLibrary` closure. Reached only through `ManagedLibraryLaunchCoordinator` (launch step, fetch re-check, watcher, registry retry) and the Testing screen's Apply, each behind the managed-library flag ([managed-library-launch.md](../../managed-library-launch.md)).
- `TPPAppDelegate.presentLibraryPicker` (`Palace/AppInfrastructure/TPPAppDelegate.swift`)
- `HoldsViewModel.updateFeed` (`Palace/Holds/HoldsViewModel.swift`)
- `MyBooksViewModel.updateFeed` (`Palace/MyBooks/MyBooks/MyBooksViewModel.swift`)

**`awaitReady(timeout:)` consumer call sites** (must not regress to direct `details?` reads; every call is bounded; a call with no argument gets `Account.defaultReadinessTimeout`). Found with `grep -rn "awaitReady(" Palace/ --include='*.swift'`:
- `CarPlayAuthHelper.isAuthenticated`
- `TPPReaderBookmarksBusinessLogic.postBookmark`, `TPPReaderBookmarksBusinessLogic.didDeleteBookmark`
- `LCPPassphraseAuthenticationService.loansURLForPassphrase`
- `AudiobookSessionManager.isUserAuthenticated`
- `TPPSignInBusinessLogic.startRegularCardCreation`, `TPPSignInBusinessLogic.awaitReadyThenRetryLogIn`
- `TPPAgeCheck.verifyCurrentAccountAgeRequirement`
- `NotificationService.updateToken`, `NotificationService.decideHoldNavigation`
- `TPPBookRegistry.syncAsync`, `AccountsManagerAccountScopeAdapter.loansURL`

---

## 2. Module ownership

| Module | Owner | Public surface (what changes here is a contract break) |
|--------|-------|---------------------------------------------------------|
| `Palace/Accounts/Library/` | Main target | `Account`, `AccountDetails`, `AccountsManager` (`TPPLibraryAccountsProvider` + `TPPUserAccountResolving` conformance), `Account.LoadState`, `AccountLoadError`, `AccountEvictionReason`, `AccountStateStore.shared`, `awaitReady(timeout:)`, `AuthDocumentLoader`, `AccountRegistryLoader`, `AccountCredentialResolver`, `LibraryRegistryCrawler`, `CatalogPreloader`, `LibraryCatalogMerger`, `BundledRegistrySnapshot`, `CrawlableFeedAnalysis`, `AccountSwitchDependencies` |
| `Palace/Packages/PalaceAccounts/` | `PalaceAccounts` package (PP-5546) | `AccountRegistryCache` (`AccountRegistryCaching`, `DiskAccountRegistryCache`), `AccountRegistryStore<Entry>` + `AccountRegistryEntry`, `CrawlState`, `AccountNetworking` (executor seam) |
| `Palace/Accounts/User/` | Main target | `TPPUserAccount` (per-library instance + deprecated `sharedAccount()` delegates), `TPPUserAccountProvider`, `TPPCredentials`, `TPPAccountAuthState`, `UserAccountAuthHelper`, `UserAccountPublisher`, `CredentialSnapshot`, `UserProfileDocument` |
| `Palace/Accounts/AgeCheck/` | Main target | `TPPAgeCheck` (`TPPAgeCheckVerifying` conformance), `TPPAgeCheckViewController` |
| `AppContainer` cross-cutting | `Palace/AppInfrastructure/AppContainer.swift` | Owns the single live `AccountsManager` instance. New consumers read `appContainer.accountsManager`; do not call `AccountsManager()` directly outside tests. |

---

## 3. `Account.LoadState` state machine (verify before changing transition logic)

**States** (`Account.LoadState` in `Palace/Accounts/Library/Account+State.swift`):
- `.notLoaded` — initial; nothing has driven this UUID yet.
- `.basicInfoLoaded` — OPDS2 catalog row present (display-only); auth document not yet fetched.
- `.detailsLoading` — auth-document fetch in flight.
- `.detailsLoaded(AccountDetails)` — terminal success.
- `.detailsFailed(AccountLoadError)` — terminal failure from the load pipeline.
- `.detailsEvicted(AccountEvictionReason)` — terminal eviction marker written for the prior library on a switch. Not a load failure. `awaitReady()` throws `AccountLoadError.evicted(reason:)` on it.

**Driver transitions** (forward-only on cold launch; cycles on library re-entry, a reconnect after a failed fetch, or a user retry):

| Trigger | Driver | Transition |
|---------|--------|------------|
| Init / cold launch | `AccountRegistryLoader.preloadAccountsFromDiskCacheSync` | `.notLoaded` → `.basicInfoLoaded` |
| Catalog load (disk, bundled or network) | `AccountRegistryLoader.loadAccountSetsAndAuthDoc` | New instance → `.detailsLoaded` (carry-over) **or**, if still `.notLoaded`, `.basicInfoLoaded` |
| Current account needs details | `AuthDocumentLoader.fetchAuthDocumentWithStateMachine` | → `.detailsLoading` → `.detailsLoaded` / `.detailsFailed(.authDocumentFetchFailed)` |
| Warm launch (registry already in memory) | `AccountRegistryLoader.loadCatalogs` → `AuthDocumentLoader.driveCurrentAccountAuthDocIfNeeded` | Non-terminal → terminal |
| Library switch (prior UUID) | `AccountsManager.currentAccount` setter | Prior UUID → `.detailsEvicted(.libraryDeselected(uuid:))`; its awaiters throw `AccountLoadError.evicted` |
| Library switch (new UUID) | `AccountsManager.currentAccount` setter → `driveCurrentAccountAuthDocIfNeeded()` | New UUID drives past `.basicInfoLoaded` |
| Library re-entry (returning to a UUID that holds the eviction marker) | `AuthDocumentLoader.driveCurrentAccountAuthDocIfNeeded` | `.detailsEvicted` → `.detailsLoading` → terminal |
| Network reconnect | `AuthDocumentLoader.driveCurrentAccountAuthDocAfterReconnect` | `.detailsFailed(.authDocumentFetchFailed)` → `.detailsLoading` → terminal |

The `Account.LoadState` doc comment in code says the marker is "overwritten via `.basicInfoLoaded`" on re-entry. The re-entry path above goes straight to `.detailsLoading`; the catalog loaders write `.basicInfoLoaded` only for a UUID still at `.notLoaded`.

**Single-flight invariant:** `fetchAuthDocumentWithStateMachine` claims the UUID in `inflightAuthDocFetches` under `inflightAuthDocLock`. Concurrent `awaitReady()` callers do not cause duplicate HTTP requests; the `CurrentValueSubject` in `AccountStateStore` broadcasts to every observer. A fetch older than `AuthDocumentLoader.authDocInflightTimeout` is treated as wedged and re-fired.

**Round-trip tests** (`PalaceTests/Accounts/AccountsManagerStateMachineWiringTests.swift`): `testLibraryReselect_priorAccount_terminatesWithLibraryDeselected` drives A → B through the production setter and asserts A's awaiter ends. `testDriveCurrentAccountAuthDoc_staleEvictionMarker_redrives` asserts the re-entry drive. `testLibraryReselect_reentry_resetsState_andRedrives` asserts that the store rebroadcasts a write after the eviction terminal.

---

## 4. Eviction marker vs `.accountNotFound`

The eviction marker and the "unknown UUID" error are separate cases (PR #1022):

1. **Eviction marker** — `Account.LoadState.detailsEvicted(.libraryDeselected(uuid:))`. The `AccountsManager.currentAccount` setter writes it to the store for the **prior** UUID on a library switch. `awaitReady()` throws `AccountLoadError.evicted(reason:)`. `AuthDocumentLoader.driveCurrentAccountAuthDocIfNeeded` re-drives it when that UUID is current again. `AuthDocumentLoader.fetchCompletionMayWriteTerminal` returns false for it, so a cancelled in-flight fetch does not replace the marker with `.detailsFailed`.
2. **Real failure** — `AccountLoadError.accountNotFound(uuid:)`: the load pipeline does not know this UUID. No code under `Palace/` writes it today (`grep -rn "accountNotFound" Palace/` finds the declaration, comments, and a read in `NotificationService`; the `PalaceError.authentication(.accountNotFound)` hits are a different enum).

**Sign-in on a library that is not the selected one.** Settings signs in and out for any library, and the marker is never re-driven while that library stays deselected, so `awaitReady()` cannot pass there. `TPPSignInBusinessLogic.signInTargetDetails` falls back to the parsed document under the marker, and `TPPSignInBusinessLogic.logIn` needs a named method (`selectedAuthentication`), or it waits on readiness and reports "We can't get your library right now". While the patron is signed in, the stored auth definition names it. On the selected library, the stored-definition fallback in `TPPUserAccount.authDefinition` names the first method, but it reads only `.detailsLoaded`. `TPPSignInBusinessLogic.selectPreferredAuthIfNeeded` names it for any library: the sole method, a SAML or OIDC method, or the first method when the default method is a token (the page then shows no chooser). It runs when the Account page opens. Sign-out removes the stored definition, so `completeLogOutProcess` first holds the method in use, taken from the library's current document when it lists the same method: the identity-provider logout routes on it, and the next sign-in on the page uses it. Pinned by `TPPSignInDeselectedLibraryTests.testSignIn_AfterSignOutOnADeselectedTokenFirstLibrary_StartsTheSignIn`.

`driveCurrentAccountAuthDocIfNeeded` switches over the state with no `default`: a new `AccountEvictionReason` case does not compile until its author decides whether it re-drives on re-entry.

**Reviewer checklist:** any new `.detailsEvicted` write site, or a new `AccountEvictionReason` case, needs a test for its re-entry behaviour. Any new `awaitReady()` consumer that catches `AccountLoadError` decides how it treats `.evicted` (library no longer current) apart from the load failures, and tests that decision.

---

## 5. Credential isolation surface (per-account `TPPUserAccount` instances)

| Boundary | Symbol | Invariant |
|----------|--------|-----------|
| Per-library instance factory | `AccountCredentialResolver.userAccount` | One cached `TPPUserAccount` per UUID; keys derived from `libraryUUID` and fixed for that instance's lifetime. |
| Current-account resolver | `AccountCredentialResolver.currentUserAccount` | Returns `lastKnownCurrentUserAccount` while `currentAccountId` is nil during a switch, so consumers do not see a signed-in account as signed out (the spurious sign-in modal). Falls back to `noAccountPlaceholder` (`noAccountSentinelUUID`) only on a fresh install. |
| Legacy delegate | `TPPUserAccount.sharedAccount` | Deprecated; routes through the per-account path (PR #822). Known debt: three production callers (`Account.fetchProfileDocument`, `AccountsManagerAccountScopeAdapter.hasCredentials`, `TriageBotFactory.currentPalaceFields`); no new ones. |
| Snapshot | `TPPUserAccount.credentialSnapshot` | Reads under `accountInfoQueue.sync` from the write-through keychain cache. Caches are invalidated on events, not on each read. |
| Snapshot class delegate | `TPPUserAccount.credentialSnapshot(for:)` | Forwards to `accountsManager.userAccount(for: id).credentialSnapshot()`. An empty UUID returns a no-credentials snapshot instead of touching shared state. |
| Cache invalidation on switch | `AccountsManager.currentAccount` setter | Calls `invalidateCredentialCaches()` on the newly current account when the UUID changes, so its first snapshot reads the keychain. |
| Cross-account contamination guard | `AccountsManager.cleanupActiveContentBeforeAccountSwitch` | Cancels non-essential network tasks and calls `clearAllBorrowReauthState()` before the new UUID is stored; pops navigation stacks on main. Audiobook playback continues across the switch. |
| Decoded-image eviction on switch | `AccountsManager.currentAccount` setter | `switchDeps.imageCache.evictDecodedImages()`; compressed images stay on disk. |

**Read sites that must remain per-account:** code that takes an `accountId` captures it when the request starts and threads it through, instead of re-reading `currentAccountId` mid-flight. `TPPNetworkExecutor.refreshTokenAndResume` is the reference: `capturedAccountId` is bound at refresh start and used for the snapshot, the retry queue and `markCredentialsStale()`.

---

## 6. Test surface

**Test files:**
- `PalaceTests/Accounts/AccountsManagerStateMachineWiringTests.swift` — round-trip wiring tests for preload, the warm-path driver, the library-switch driver, reselect and re-entry, single-flight, the wedged-fetch reclaim, and the eviction marker.
- `PalaceTests/Accounts/AccountStateMachineTests.swift` — `LoadState` and `awaitReady` unit tests, including `.detailsEvicted` → `AccountLoadError.evicted`.
- `PalaceTests/Accounts/AccountReconnectReloadTests.swift` — reconnect re-drive after an offline launch.
- `PalaceTests/Accounts/AccountsManagerTests.swift` — broader `AccountsManager` surface.
- `PalaceTests/Accounts/AccountsManagerCacheTests.swift` — disk-cache hydration and carry-over.
- `PalaceTests/Accounts/AccountSwitchCleanupTests.swift` — network-task cancellation and per-UUID isolation around a switch.
- `PalaceTests/Accounts/AccountCredentialResolverTests.swift` — per-UUID instance cache and the nil-window ride-out.
- `PalaceTests/Accounts/CredentialSnapshotInvalidationTests.swift` — snapshot cache invalidation on sign-out and account switch.
- `PalaceTests/Accounts/AccountDetailsTests.swift` + `AccountDetailsURLTests.swift` + `AccountProfileDocumentTests.swift` — auth-document parsing.
- `PalaceTests/Accounts/AccountModelTests.swift` — `Account` model basics.
- `Palace/Packages/PalaceAccounts/Tests/PalaceAccountsTests/CatalogCacheMetadataTests.swift` — cache-freshness predicates.
- `PalaceTests/Accounts/UserAccountPublisherTests.swift` — Combine bridge.
- `PalaceTests/Accounts/TPPPerAccountIsolationTests.swift` — per-account `TPPUserAccount` cache stability, credential isolation, concurrent access (8 tests).
- `PalaceTests/Accounts/TPPCredentialIsolationE2ETests.swift` — multi-library scenarios (sign-in A → switch B → sign-in B → verify A intact; 500-iteration rapid-switching contamination check) (5 tests).
- `PalaceTests/Accounts/AgeCheck/TPPAgeCheckStateMachineTests.swift` — age-check flow.

**Tests that test behaviour (must survive any refactor):**
- Library switch end to end (cleanup → eviction marker → new-account driver)
- Library switch-away and switch-back (the `.detailsEvicted` marker re-drives instead of staying terminal)
- Per-account credential isolation (writes to A are not visible in B's snapshot)
- Rapid-switch contamination (`TPPCredentialIsolationE2ETests`)
- `awaitReady()` single-flight under concurrent callers
- Cold-launch warm-path driver (PR #975 — the auth-doc fetch fires when the registry is already in memory)
- `currentUserAccount` stability across the transient `currentAccountId == nil` window

**Tests that test implementation (can be rewritten when the code underneath changes):**
- Direct `_setState(...)` assertions in non-round-trip tests — those prove storage works, not wiring.
- Assertions on call order inside the deprecated `sharedAccount()` delegate.
- The AgeCheck `.notLoaded`/`.basicInfoLoaded` Task branch may be unreachable now that the state machine is wired (PR #961) — re-verify before deleting.

---

## 7. Known traps

- **Wiring-suite test isolation.** `AccountsManager.init` starts a background catalog load (`AccountRegistryLoader.spawnInitialBackgroundLoad`) that can outlive a test and write to `AccountStateStore.shared` during the next one. The DEBUG-only `AccountsManager.deferInitialLoadCatalogsForTesting` flag skips it; the wiring suite sets it. Re-run a failing wiring test alone (`-only-testing:PalaceTests/AccountsManagerStateMachineWiringTests/testFooBar`) before assuming a regression.
- **`TPPUserAccount.sharedAccount()` is a deprecated delegate, not a singleton to extend.** PR #822 was an incomplete migration; its fallback caused spurious sign-in modals. New code reads credentials through `accountsManager.userAccount(for: capturedId).credentialSnapshot()`.
- **Per-account `TPPUserAccount` instances are isolated by fixed keys.** The race returns as soon as a caller changes `libraryUUID` on a shared instance. `TPPCredentialIsolationE2ETests` (PP-4020) is the contract; do not weaken it.
- **`currentUserAccount` ride-out window** (`AccountCredentialResolver.currentUserAccount`): during a switch, `currentAccountId` can be nil for a moment. `lastKnownCurrentUserAccount` keeps consumers (`MyBooksDownloadCenter` and others) from reading `hasCredentials == false` on a signed-in account. Removing it brings back the spurious sign-in modal.
- **Re-entry depends on the `.detailsEvicted` arm** in `AuthDocumentLoader.driveCurrentAccountAuthDocIfNeeded`. Dropping it leaves a returning library's awaiters throwing `.evicted`. `testDriveCurrentAccountAuthDoc_staleEvictionMarker_redrives` fails if it is removed.
- **The background catalog load at init runs in every production launch** (`AccountRegistryLoader.spawnInitialBackgroundLoad`). It hydrates auth documents after the synchronous disk-cache preload; re-verify every cold-launch consumer before removing it.
- **Registry buckets are replaced wholesale** by `AccountRegistryLoader.loadAccountSetsAndAuthDoc`. `Account` instance identity is not stable across loads, which is why `AccountStateStore` is keyed by UUID. Code that holds an `Account` for a long time re-fetches it with `AccountsManager.account(_:)`.
- **`UserAccountPublisher.shared` is an observer**, not a state owner. View models and `NotificationService` read it; writes go through the per-account `TPPUserAccount`.
- **`AccountStateStore` accessors are internal.** `state(for:)` and `stateStream(for:)` are `internal` although the class is `public`, because `Account.LoadState` would otherwise need `Account` to be public.

---

## 8. Pre-change checklist

Before any non-trivial change in this area:

1. **Refresh sections 1-3** — confirm the call-site map and driver table. Add new `currentAccount` setter sites or `awaitReady()` consumers.
2. **Re-run the setter search** — `grep -rnE "currentAccount\s*=[^=]" Palace/ --include='*.swift'` (5 production sites today, plus the main-thread hop inside the setter). Triage new matches.
3. **Re-run the `awaitReady()` consumer search** — `grep -rn "awaitReady(" Palace/ --include='*.swift'` — confirm each consumer either tolerates `AccountLoadError` or has a recovery path.
4. **Run the state-machine wiring tests alone** — `AccountsManagerStateMachineWiringTests` (see Section 7), in particular the three round-trip tests named in Section 3.
5. **Run the credential-isolation tests** — `TPPCredentialIsolationE2ETests` (5 tests) and `TPPPerAccountIsolationTests` (8 tests). The 500-iteration rapid-switch test is the stress case.
6. **Check eviction write sites** — `grep -rn "detailsEvicted" Palace/`. Today the only production write is the `AccountsManager.currentAccount` setter (the other write is the DEBUG test reset in `AccountStateStore`). A new write site needs a re-entry test (Section 4).
7. **Confirm `sharedAccount()` call sites have not grown** — `grep -rn "TPPUserAccount.sharedAccount" Palace/`. No new callers beyond the three listed in Section 1 (`Account+profileDocument.swift`, `AccountsManagerAccountScopeAdapter.swift`, `Support/TriageBotFactory.swift`).
8. **Run the must-survive behaviour tests against current `develop`** before the change starts, so later regressions are attributable.
9. **Add a row to Section 9.**

---

## 9. Refresh history

| Date | Refreshed by | Notes |
|------|-------------|-------|
| 2026-12-09 | Sign-in after sign-out on a deselected library | Section 4: how sign-in names its method on a library under the eviction marker, and why sign-out names it again. |
| 2026-12-02 | PP-5708 | Line numbers replaced with symbol names and an anchors block. Eviction marker text updated to `.detailsEvicted(.libraryDeselected(uuid:))` and `AccountLoadError.evicted` (PR #1022); `.accountNotFound` is described as the unknown-UUID error. Driver rows moved to `AuthDocumentLoader`, `AccountRegistryLoader` and `AccountCredentialResolver`. The removed Settings accounts list is replaced by `LibrariesSectionViewModel.switchToAccount`. Snapshot reads no longer invalidate caches on each read. |
| 2026-07-30 | feat/pp-decomp-3a-account-networking | Wave 3 / 3a seam: `AccountsManager.networkExecutor` retyped to `any AccountNetworking` (new `AccountNetworking.swift`; app-side `TPPNetworkExecutor+AccountNetworking.swift` conformance), so `AccountsManager` no longer names `Palace/Network` app-target types. Behaviour unchanged. |
| 2026-05-28 | PR #1019 (initial baseline) | Derived from the state-machine PoC (PR #961), the Phase 2 migration (PR #967), the warm-path driver (PR #975), the `currentAccount` setter driver (PR #985), the library swap-back redrive (PR #996), and the wiring-suite isolation flag (PR #995). |

---

**This file is owned by the accounts area.** If you change anything in the modules listed in Section 2 — in particular `AccountsManager.currentAccount`, the `Account.LoadState` drivers, `AccountLoadError`, or the per-account `TPPUserAccount` factory — update the relevant section here before you commit.

<!-- anchors
type: Account AccountsManager AccountStateStore AuthDocumentLoader AccountRegistryLoader AccountCredentialResolver AccountSwitchDependencies AccountEvictionReason
type: TPPUserAccount UserAccountAuthHelper UserAccountPublisher TPPAgeCheck LibrariesSectionViewModel AccountsManagerAccountScopeAdapter
member: AccountsManager.currentAccount AccountsManager.currentUserAccount AccountsManager.userAccount AccountsManager.account AccountsManager.ageCheck
member: AccountsManager.cleanupActiveContentBeforeAccountSwitch AccountsManager.bindAuthDocDriveToReconnect AccountsManager.deferInitialLoadCatalogsForTesting AccountsManager._seedAccountForTesting
member: AuthDocumentLoader.fetchAuthDocumentWithStateMachine AuthDocumentLoader.driveCurrentAccountAuthDocIfNeeded AuthDocumentLoader.driveCurrentAccountAuthDocAfterReconnect
member: AuthDocumentLoader.fetchCompletionMayWriteTerminal AuthDocumentLoader.authDocInflightTimeout AuthDocumentLoader.inflightAuthDocFetches
member: AccountRegistryLoader.preloadAccountsFromDiskCacheSync AccountRegistryLoader.loadCatalogs AccountRegistryLoader.loadAccountSetsAndAuthDoc AccountRegistryLoader.spawnInitialBackgroundLoad
member: AccountCredentialResolver.userAccount AccountCredentialResolver.currentUserAccount AccountCredentialResolver.lastKnownCurrentUserAccount AccountCredentialResolver.noAccountPlaceholder
member: Account.awaitReady Account._setState Account.loadState Account.stateStream AccountStateStore.state AccountStateStore.stateStream AccountStateStore.setState
member: TPPUserAccount.credentials TPPUserAccount.sharedAccount TPPUserAccount.credentialSnapshot TPPUserAccount.CredentialSnapshot TPPUserAccount.invalidateCredentialCaches
member: TPPUserAccount.authDefinition TPPSignInBusinessLogic.signInTargetDetails TPPSignInBusinessLogic.selectPreferredAuthIfNeeded TPPSignInBusinessLogic.selectedAuthentication TPPSignInBusinessLogic.logIn
member: TPPAgeCheck.verifyCurrentAccountAgeRequirement LibrariesSectionViewModel.switchToAccount ProductionLibrariesSectionEnvironment.switchToAccount Account.fetchProfileDocument AccountsManagerAccountScopeAdapter.hasCredentials TriageBotFactory.currentPalaceFields TPPNetworkExecutor.refreshTokenAndResume
cases: Account.LoadState = notLoaded basicInfoLoaded detailsLoading detailsLoaded detailsFailed detailsEvicted
cases: AccountLoadError = authDocumentFetchFailed malformedAuthDocument accountNotFound evicted readinessTimedOut
cases: AccountEvictionReason = libraryDeselected
test: AccountsManagerStateMachineWiringTests.testLibraryReselect_priorAccount_terminatesWithLibraryDeselected
test: AccountsManagerStateMachineWiringTests.testDriveCurrentAccountAuthDoc_staleEvictionMarker_redrives
test: AccountsManagerStateMachineWiringTests.testLibraryReselect_reentry_resetsState_andRedrives
test: AccountsManagerStateMachineWiringTests.testLibrarySwitch_drivesNewCurrentAccountPastBasicInfoLoaded
test: AccountsManagerStateMachineWiringTests.testLoadCatalogs_warmPath_drivesCurrentAccountPastBasicInfoLoaded
test: AccountsManagerStateMachineWiringTests.testSingleFlight_secondCallerDuringInflightFetch_doesNotFetchAgain
test: AccountsManagerStateMachineWiringTests.testWedgedInflightAuthDoc_stale_isReclaimedAndRefired
test: AccountStateMachineTests.testDetailsEvicted_libraryDeselected_throwsEvictionError_fromAwaitReady
test: TPPSignInDeselectedLibraryTests.testSignIn_AfterSignOutOnADeselectedLibrarysPage_PostsToThatLibrary
test: TPPSignInDeselectedLibraryTests.testSignIn_AfterSignOutOnADeselectedTokenFirstLibrary_StartsTheSignIn
test: TPPSignInDeselectedLibraryTests.testSignOut_OnADeselectedOIDCLibrarysPageOpenedSignedIn_SendsTheOIDCLogout
test: TPPSignInDeselectedLibraryTests.testSignOut_WhenTheStoredMethodIsOlderThanTheDocument_UsesTheDocumentsLogout
test: AccountReconnectReloadTests.testOfflineLaunch_WhenConnectionReturns_CurrentAccountLoadsDetails
test: AccountCredentialResolverTests.testCurrentUserAccount_ridesOutNilWindow_returnsLastKnownNotPlaceholder
test: CredentialSnapshotInvalidationTests.testAccountSwitch_invalidatesNewlyCurrentAccountCredentialCache
test: TPPCredentialIsolationE2ETests.testRapidSwitching_500Iterations_noContamination TPPPerAccountIsolationTests AccountSwitchCleanupTests
-->
