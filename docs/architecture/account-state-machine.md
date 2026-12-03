---
name: account-state-machine
purpose: Why library load state is a state machine kept per library UUID, and how readers wait for it.
read_when: You read AccountDetails, change Account.LoadState, or change what happens on a library switch.
related: [domain-model.md]
type: evolving
status: active
created: 2026-05-19
description: "Account State Machine — Systemic Fix for the Load-Readiness Race Class"
---

# Account State Machine — Systemic Fix for the Load-Readiness Race Class

**Status:** Accepted (2026-05-18); implemented in #961 (`AccountStateStore`), shipped in 3.2.0.
**Companion docs:** [architectural-triad.md](./architectural-triad.md)

## TL;DR

`Account` has no enforced load-readiness contract. Code reads `currentAccount?.details?.loansURL` and gets *populated, nil, or stale* — there is no invariant that says "if I'm reading this, details have loaded." That race class has produced **two confirmed in-field bugs in the last 30 days** (plus three related bugs in adjacent classes), each fixed with a workaround for its specific window rather than the underlying class.

This ADR proposes:

1. **`Account.LoadState`** enum (`notLoaded → basicInfoLoaded → detailsLoading → detailsLoaded(AccountDetails) | detailsFailed(AccountLoadError)`, plus `detailsEvicted(AccountEvictionReason)` written to the prior library on a library switch) as the authoritative readiness signal.
2. **`Account.awaitReady() async throws -> AccountDetails`** as the only correct way new code reads `details`.
3. **`AccountStateStore`** — process-wide external storage keyed by UUID, so the state machine survives Account instance swaps during `loadCatalogs`.
4. **`Account.stateStream: AsyncStream<LoadState>`** for display-only consumers to observe transitions without polling.
5. **Mutation-testing strict gate** on `Account.swift`, `AccountsManager.swift`, `AccountStateStore.swift`, and every migrated call site.

Migration is **additive, opportunistic, and swarm-coordinated** across ~15-25 `account.details` reader sites in the 3.2.0 cycle. Legacy `Account.details?` reads keep working alongside `awaitReady()` until each call site is migrated; the API stays dual-track through 3.2.x for tolerant call sites we don't touch.

## Context: the race class

`AccountsManager` loads accounts in two pieces, on two different schedules:

| Source | What it populates | Latency |
|---|---|---|
| `preloadAccountsFromDiskCacheSync()` (added in F-016 fix `eadfc500c`, 3.0.2) | `accountSets[hash]` — basic Account objects from on-disk OPDS2CatalogsFeed (library registry cache) | <10ms |
| `loadCatalogs()` (background, on every cold launch + library switch) | Per-library `authentication_document` fetch → `Account.details` (auth methods, `loansURL`, `annotationsURL`, etc.) | 500ms–10s (network) |

UI code reads `currentAccount?.details?.loansURL` (and friends) at unpredictable times in this window. Three outcomes:

1. **Lucky** — details already loaded; everything works.
2. **Unlucky** — details still nil; code silently takes the "no loans URL" path (different feed, different acquisitions parse, different file extension on disk).
3. **Stale** — details from a prior account that hasn't been updated yet on library switch.

### What this state machine actually fixes (honest accounting)

| Bug | Race surface | Race-class? | State-machine prevents? |
|---|---|---|---|
| **F-016** Settings/Libraries blank on cold launch | `accountSets` empty during async load | ✅ Yes | ✅ Yes — `basicInfoLoaded` blocks display-only reads from running on `.notLoaded` |
| **Marketplace audiobook open fails (3.0.3 hotfix #957/#959)** | `Account.details.loansURL` nil → wrong feed source → wrong acquisition shape → wrong file extension | ✅ Yes | ✅ Yes — `awaitReady()` blocks the audiobook borrow path until `.detailsLoaded` |
| F-017 Inverted-filter cleanup hid libraries | `accountsToRemove` filter `==` should be `!=`; only fired once accountSets non-empty | ❌ Logic bug (race masked it) | ❌ Not prevented; state machine is orthogonal |
| PP-4329 Library-selector stacking on first launch | 8 `TPPCatalogDidLoad` NotificationCenter observers leaked on re-entrant call | ❌ NotificationCenter observer leak | ❌ Different surface; state-stream observers are AsyncStream so they self-clean, but the leaked observers in PP-4329 weren't state-stream observers |
| First-open audiobook spinner | State transition fires before AudiobookPlaybackPresenter subscribes | ❌ UI subscription timing | ❌ Out of scope for Account state machine |

**Real count: 2 race-class bugs.** Worth fixing systemically because (a) the next one in this class is statistically near-certain given the existing API shape, and (b) the F-016 → audiobook regression chain demonstrated that fixing one race in this class can *open* another.

The shape of every previous fix has been the same: detect that we read past nil, then either (a) wait/retry, (b) fall through to a default, or (c) recover at the symptom site. None of them fix the underlying assumption ("details is loaded by the time I read it").

## Decision

Introduce a state machine on `Account` that makes load-readiness **observable, awaitable, and type-enforced**.

### API surface (as shipped, with the later eviction and timeout cases)

```swift
extension Account {
    /// Authoritative load state.
    enum LoadState: Sendable {
        case notLoaded
        case basicInfoLoaded
        case detailsLoading
        case detailsLoaded(AccountDetails)
        case detailsFailed(AccountLoadError)
        /// Written to the prior library's UUID on a library switch.
        /// Not a load failure; awaiters throw `AccountLoadError.evicted`.
        case detailsEvicted(AccountEvictionReason)
    }

    /// Current load state. Returns `.notLoaded` until AccountsManager
    /// drives a transition. Backed by `AccountStateStore.shared`.
    var loadState: LoadState { get }

    /// AsyncStream of state transitions for this account. Emits the
    /// current state immediately on subscribe, then each transition.
    var stateStream: AsyncStream<LoadState> { get }

    /// Async readiness gate. Blocks until terminal state.
    /// - Returns: `AccountDetails` on success.
    /// - Throws: `AccountLoadError` on `.detailsFailed`; `CancellationError`
    ///   on Task cancellation.
    /// - Single-flight per UUID (AccountsManager is responsible for
    ///   single-flighting the underlying network fetch).
    /// - Cancelling one awaiter does NOT abort the load.
    func awaitReady() async throws -> AccountDetails
}

public final class AccountStateStore {
    /// Process-wide singleton — state is single-instance per UUID.
    public static let shared: AccountStateStore

    func state(for uuid: String) -> Account.LoadState
    func stateStream(for uuid: String) -> AsyncStream<Account.LoadState>

    // Internal-access transition seam (AccountsManager + tests):
    func setState(_ state: Account.LoadState, for uuid: String)
    func reset(for uuid: String)
}

public enum AccountLoadError: Error, Equatable, Sendable {
    case authDocumentFetchFailed(underlyingDescription: String)
    case malformedAuthDocument(reason: String)
    case accountNotFound(uuid: String)
    case evicted(reason: AccountEvictionReason)
    case readinessTimedOut(timeout: TimeInterval)
}

public enum AccountEvictionReason: Equatable, Sendable {
    case libraryDeselected(uuid: String)
}
```

`AccountLoadError.evicted` and `.readinessTimedOut` came after the PoC: the
first with the library-switch eviction marker (`AccountsManager.currentAccount`'s
setter writes `.detailsEvicted` for the prior UUID), the second with the bounded
`awaitReady(timeout:)` described in the amendments below.

### Why state lives in `AccountStateStore`, not on `Account`

**Account instance identity is not stable.** `AccountsManager.account(_ uuid:)` looks up from `accountSets[hash]`, and `loadCatalogs()` **replaces** that array with newly-constructed Account objects from the network response (see `AccountRegistryLoader.loadAccountSetsAndAuthDoc` and the F-016 fix `eadfc500c`).

If state lived on the Account instance, the transition from `.detailsLoading → .detailsLoaded` would land on the new instance constructed by `loadCatalogs`, but every consumer holding the old instance from the disk preload would never observe the transition. `awaitReady()` would hang forever.

`AccountStateStore` keys storage by UUID instead. UUID stays stable across Account instance swaps; the state machine survives `loadCatalogs` replacing the instance.

### State transitions

```
notLoaded ─────preloadAccountsFromDiskCacheSync────→ basicInfoLoaded
basicInfoLoaded ─loadCatalogs.fetchAuthDoc(uuid)──→ detailsLoading
detailsLoading ──auth doc parse success──────────→ detailsLoaded(Details)
detailsLoading ──auth doc fetch fails────────────→ detailsFailed(Error)
detailsFailed ──user-initiated retry─────────────→ detailsLoading
detailsFailed(authDocumentFetchFailed) ──network reconnect──→ detailsLoading
prior account ──library switch (currentAccount set)──→ detailsEvicted(libraryDeselected)
detailsEvicted ──UUID becomes current again──────→ detailsLoading
any but detailsLoading/detailsEvicted ──direct loadAuthenticationDocument success──→ detailsLoaded(Details)
```

A direct `Account.loadAuthenticationDocument` call (sign-in's retry, library
switches, holds and first-run library selection) records its details too, so a
successful load leaves `details` and `loadState` in agreement. It leaves
`detailsLoading` to the in-flight state-machine fetch and never overwrites
`detailsEvicted`; in those two states they can still differ until that fetch
finishes or the account becomes current again. This edge is not limited to
user-initiated retries.

**Invariant:** monotonic forward under the cold-launch path; cycles only on user-initiated retry, a library switch (eviction, then re-entry), or a network reconnect after a failed fetch (`AuthDocumentLoader.driveCurrentAccountAuthDocAfterReconnect`, PP-5492).

**Single-flight ownership:** `AccountsManager` is responsible for ensuring only one in-flight `fetchAuthDoc(uuid)` per UUID. `Account.awaitReady()` does not enforce single-flight at the gate — it just observes the store's stream. Multiple concurrent `awaitReady()` calls per UUID share the same in-flight fetch via the store's broadcast semantics.

### Call-site migration policy

The full migration sprint (3.2.0 swarm) covers ~15-25 `account.details`-reader sites. The "60 files" figure in the initial scoping was based on `AccountsManager.shared|currentUserAccount` references, which is a broader surface. Re-measure during architect triage in Phase 1.

Each call site falls into one of four buckets:

| Bucket | Call site pattern | Migration |
|---|---|---|
| **A** Critical-path readers of `details` | Audiobook open path (`AudiobookLoader.resolveManifestAndDecryptor`), MyBooks borrow/sync trigger, `/loans/` URL builder in `BookRegistrySync`, `TPPNetworkResponder` SAML reauth coordinator | Migrate to `await account.awaitReady()` — must succeed or surface error to user (see UX contract below) |
| **B** Display-only reads | Settings → Libraries list, account-detail header strings, library logo | Migrate to `stateStream` observation — show skeleton/loading on `.detailsLoading`, error affordance on `.detailsFailed` |
| **C** Tolerant of nil | Analytics, breadcrumbs, error-log userInfo, debug screens | Leave on legacy `details?` API; document the tolerance |
| **D** Tests | All `PalaceTests` references to `account.details` | Migrate to inject pre-loaded mock state via `AccountStateStore.shared.setState(.detailsLoaded(mockDetails), for: uuid)` |

The architect agent triages every call site into a bucket before the swarm dispatches.

### UX contract for Bucket A awaits

`awaitReady()` blocks for up to the duration of the auth-doc fetch (500ms–10s typical, longer on cold network). Each Bucket A consumer must declare its UX policy for the await window:

| Call site | UX during await | Timeout |
|---|---|---|
| Audiobook open (`AudiobookSessionManager.isUserAuthenticated`) | Existing audiobook open spinner stays up — already covers the blocking window | **Bounded 30s** (`accountReadinessTimeout`); a timeout takes the stored-credentials fallback — see PP-5707 amendment |
| MyBooks borrow trigger | Borrow button enters processing state; row spinner; cancel reverts state | 30s — surface `.borrowFailed` on timeout |
| `/loans/` URL builder in `BookRegistrySync` | Silent (sync runs in background); registry stays in `.unloaded` until ready | **Bounded 30s** via `awaitReady(timeout:)` — see amendment below (HelpSpot #18414) |
| `TPPNetworkResponder` SAML reauth | Already has its own reauth modal; await happens before modal presents | 15s — fall through to existing reauth-coordinator path on timeout |
| FCM push-token registration (`NotificationService.updateToken`) | Silent — runs from a Firebase callback at launch and on library switch; nothing is user-visible and nothing is watching | **Bounded 45s** via `awaitReady(timeout:)` — see amendment below (PP-4958) |

**Single timeout policy:** prefer a caller's own pipeline timeout over stacking a second `withTimeout` on `awaitReady()`. This is a *default*, not an absolute: a call site with **no** enclosing timeout of its own MUST bound its own await (below). Since PP-5707 the gate itself is bounded, so no call site can wait forever (amendment below).

**Amendment (3.2.3, HelpSpot #18414 — `BookRegistrySync` gets a bounded `awaitReady(timeout:)`).** The `/loans/` URL builder row above originally read "No additional timeout — `BookRegistrySync` already has its own retry policy." Field forensics (#18414) proved that rationale wrong for this one call site: `BookRegistrySync`'s retry policy only re-*triggers* a sync; it does not interrupt an in-flight `awaitReady()`. When the account's `authentication_document` fetch dropped its completion (account stuck at `.detailsLoading`), the **unbounded** `awaitReady()` inside the sync Task hung forever — registry sync never completed, My Books showed empty, and an incidental empty save could then persist over the good on-disk shelf (permanent data loss + a wedged borrow). `BookRegistrySync` therefore now calls `awaitReady(timeout: authReadinessTimeout /* 30s */)` and, on `AccountLoadError.readinessTimedOut`, reverts to `.loaded` so its retry policy drives the next attempt without ever reaching the reconciliation/save block with an empty shelf. This is a deliberate, forensics-driven exception to the "no additional timeout" default — the engineering call is that a background sync with no other timeout must bound its own await rather than risk an unbounded wedge. The code (`BookRegistrySync.authReadinessTimeout`, the `awaitReady(timeout:)` call, and the `.readinessTimedOut` revert) is the source of truth; this table now matches it.

**Amendment (3.3.0, PP-4958 — FCM push-token registration gets a bounded `awaitReady(timeout:)`).** `NotificationService.updateToken()` ran with no readiness gate at all: it fired from the Firebase registration callback at launch, 200–400ms *before* the authentication document landed, so `Account.details` was nil and `Account.getProfileDocument` returned on its first guard with no network call and no log. Push registration was silently skipped and never retried, because the existing recovery (PP-4275) requires a transition *into* `.loggedIn` and refreshing state does not produce one. Crashlytics recorded ~53,000 occurrences across ~6,600 patrons in 30 days; the patron-visible effect is that "your hold is ready" never arrives and the hold expires unseen. This call site now awaits readiness before registering.

Its timeout is **45s — deliberately longer than every other row, and longer than `authDocInflightTimeout` (30s)**. Two reasons. First, this is a background path with no enclosing pipeline timeout and no UI, so the "prefer the caller's own timeout" default does not apply — it must bound its own await. Second, at exactly 30s the wait would expire in the same instant the wedge reclaim becomes available, so it could never benefit from the reclaim its rationale depends on. Nothing re-fires registration after a timeout — the auth-doc drive resolves the *account*, not the attempt — so this budget has to be the last word. Readiness failures are routed three ways rather than silenced together. A library switch (`.evicted`) is silent, because it is a normal patron action that the auth-document loader re-drives, and filing non-fatals on every switch would corrupt the metric used to verify the fix. A genuine load failure is reported. The timeout is reported under its own summary: before this amendment "not ready yet" was read at t=0 and was pure noise, but after a 45s bounded wait it means the authentication document is genuinely wedged, which is a small, real population that this call site does not help. Keeping it visible is what makes the amendment falsifiable — silencing it would drive the verifying metric to near-zero whether registration now succeeds or the account is never driven at all.

**Amendment (3.3.0, PP-5135 — the audiobook open path's Bucket-A readiness failure falls back to stored credentials).** Bucket A above says a critical-path reader "must succeed or surface error to user". For `AudiobookSessionManager.isUserAuthenticated()` that produced a patron-facing lie. `awaitReady()` resolves the AUTHENTICATION DOCUMENT, which answers whether a library requires auth and how; it is not the credential store. Offline, that fetch cannot complete, the account parks at `.detailsFailed`, and "surface the error" rendered as *"Please sign in to your library account to play this audiobook"* — shown to a patron who was signed in, holding a book already downloaded to the device. Measured on device in airplane mode (build 505): three `Authentication Document request failed to load Code=700`, then seven consecutive `Validation failed: notAuthenticated`. Not a race — every tap was refused until a relaunch on wifi re-resolved the account.

This call site now falls back to `hasCredentials()`, a keychain read needing no network. With no stored credentials it still returns false, so a genuinely signed-out patron is unaffected. The Bucket-A rule is not repealed: the failure IS still surfaced when it is real. What changed is the recognition that for a LOCAL open, auth-document readiness is not the question being asked — offline is precisely the case downloading exists for, so a network-dependent gate must not be what blocks local playback.

Following the PP-4958 amendment's principle that readiness failures are routed **by kind**, the credential lookup is scoped to the library uuid captured BEFORE the await, via `accountsManager.userAccount(for:)` rather than `currentUserAccount`. `.evicted` is thrown by exactly the event that also moves `currentAccountId` — a library switch — so a fallback reading the *live* current account would answer with the NEW library's credentials and open the old library's book against them. Scoping to the captured uuid keeps the question "is the patron signed in to the library whose book this is".

**Amendment (PP-5707 — the readiness gate is always bounded).** The census for PP-5707 found nine production call sites using the no-argument `awaitReady()`, which had no deadline: LCP passphrase lookup, bookmark save and delete, CarPlay's auth check, the audiobook open's auth check, sign-in, card creation, the age check, and the hold-notification tap. None had an enclosing timeout. The "20s session-manager timeout" this document cited for the audiobook path does not exist; `AudiobookOpenMonitor` only reports a stalled open. With the account stuck at `.detailsLoading`, each of these waited with no error, and the bookmark save never reached the registry, so the bookmark was lost.

The unbounded form is removed. `awaitReady(timeout:)` defaults to `Account.defaultReadinessTimeout`, which is `AuthDocumentLoader.authDocInflightTimeout` (30s), so a new caller that passes no bound still gets one. Each call site takes an injected bound (tests pass 0) and handles `.readinessTimedOut` on its existing failure path: CarPlay shows its auth-required alert, LCP open fails with the reader's error, the bookmark is saved locally, the audiobook open uses stored credentials, the age check completes `false`, and the notification tap skips navigation and calls the system completion handler. Two paths now show an error where they showed nothing: sign-in reports "Login Failed" with the library-load message, and Sign Up reports the library-load message instead of "sign-up not supported". The two loans-feed helpers on `OPDSFeedService` and `UnifiedOPDSService` had no production caller and were removed.

### Test strategy

1. **Contract-snapshot tests** for the load order (Phase 1 deliverable, NOT in this PoC). Pin:
   - `AccountsManager.init` → `preloadAccountsFromDiskCacheSync` → state[uuid] == `.basicInfoLoaded`
   - `loadCatalogs` → `fetchAuthDoc(uuid)` → state[uuid] == `.detailsLoading`
   - Auth doc success → state[uuid] == `.detailsLoaded(Details)`
   - Auth doc failure → state[uuid] == `.detailsFailed(Error)`
   - Library switch → state[prior uuid] == `.detailsEvicted(.libraryDeselected)`
2. **API-level tests** (this PoC, `PalaceTests/Accounts/AccountStateMachineTests.swift`):
   - Initial state is `.notLoaded`
   - `awaitReady()` fast paths on terminal states
   - `awaitReady()` blocks during `.detailsLoading`, unblocks on transition (F-016 → audiobook regression repro converted to positive test)
   - Multiple concurrent awaiters all resolve on single transition (single-flight observability)
   - Cancellation isolation (one cancelled awaiter doesn't abort others)
   - `stateStream` emits current-then-transitions in order
3. **Mutation-testing strict gate** on `Account.swift`, `AccountStateStore.swift`, `AccountsManager.swift` (loadCatalogs changes), and every migrated call site. **Threshold: 50% kill rate** — matches Palace's existing standard, no special elevation needed for this surface.
4. **Regression repro**: a test constructing the F-016/audiobook scenario (sync preload completes, async details still pending, audiobook borrow path triggered) and asserting `awaitReady()` blocks until details load. This test passing means the audiobook race is unrepresentable in the new API.

### Migration sequence (3.2.0 swarm)

```
Phase 0 (this PoC, complete)
  ├── Architecture doc (this file)
  ├── Account.LoadState enum + AccountStateStore (additive, no behavior change)
  ├── Account.awaitReady() readiness gate
  └── 7 API-level contract tests

Phase 1 — Wiring + Bucket A (5 days, 3 swarm agents in parallel)
  ├── Wire: AccountsManager.preloadAccountsFromDiskCacheSync calls
  │   AccountStateStore.shared.setState(.basicInfoLoaded, for: uuid)
  ├── Wire: loadCatalogs.fetchAuthDoc transitions through .detailsLoading
  │   to .detailsLoaded / .detailsFailed
  ├── Wire: AccountsManager single-flights per-UUID auth doc fetches
  ├── Agent: Audiobooks + MyBooks (estimated 5-8 call sites)
  ├── Agent: SignInLogic + Settings (estimated 4-6 call sites)
  └── Agent: Network + OPDS (estimated 3-5 call sites)
  After: every critical-path read goes through awaitReady()

Phase 2 — Bucket B (3 days, 2 swarm agents in parallel)
  ├── Agent: Settings/Libraries + Account detail UI (estimated 3-5 call sites)
  └── Agent: Reader2 + Holds (estimated 2-3 call sites)
  After: display sites observe state transitions, show skeletons during load

Phase 3 — Bucket D + Mutation gate (2 days, 1 agent)
  └── Migrate tests; enable strict mutation gate on changed files
```

(AccountsManager actor isolation is a separate initiative for 3.2.x — out of scope here.)

## Consequences

### What this fixes

- **The F-016 → audiobook regression chain.** `awaitReady()` blocks the audiobook borrow path until details load; the book record is built from the correct feed; file saves with the correct extension; open succeeds.
- **The F-016 launch race.** Settings/Libraries display code observes `stateStream` and renders skeletons during `.detailsLoading` rather than blank lists.
- **The next race in this class.** Code that needs details must declare it via `awaitReady()`; reading raw `details?` becomes a documented opt-in for Bucket C tolerance.

### What this does NOT fix

- **F-017 inverted-filter logic bug.** State machine is orthogonal to logic-bug class.
- **PP-4329 NotificationCenter observer leak.** Different surface; idempotency-and-cleanup pattern is a separate fix shape.
- **First-open audiobook spinner.** UI subscription timing on `AudiobookPlaybackPresenter`, not load readiness.
- **`BookRegistry` race class.** Same disease shape, different organ. Should adopt the same state-machine pattern in 3.3.0 as a separate initiative.
- **`TPPNetworkResponder` auth-state race.** Tangentially related — auth state is owned by `TPPUserAccount`, not `Account`. Could adopt the same pattern but out of scope here.

### Risks and mitigations

| Risk | Mitigation |
|---|---|
| Migration leaves the codebase in a mixed state where some readers use new API, some old | Bucket policy (A migrate, B migrate, C stays) documented; **aspirational lint rule** to warn on new code using `account.details?` outside Bucket C files — needs to be built; if not built before Phase 1, accept silent-drift risk |
| `awaitReady()` introduces unbounded wait if auth doc fetch hangs | The gate is bounded by default (PP-5707); call sites inject their bound |
| State stream backpressure on a hot library-switch loop | AsyncStream defaults to unbounded buffering; if a hot loop emerges, configure `bufferingOldest(1)` so subscribers always get the latest state, not a history |
| Test surface grows substantially | Phase 0 PoC adds 7 tests (~180 LOC); Phase 1 adds ~10 integration contract tests; Phase 2-3 add per-migrated-site tests. Estimated total: +30-40 new test cases, +10-15% PalaceTests run-time |
| Account instance swaps during `loadCatalogs` would break per-instance storage | Fixed: state lives in `AccountStateStore` keyed by UUID, decoupled from Account instance identity |

## Non-goals

- **3.1.0 changes.** Release branch is cut and stable; will not touch.
- **Removing legacy `account.details?` API.** Stays available; Bucket C call sites keep using it. Removal is a 3.3.0+ consideration.
- **Actor-isolating `AccountsManager.accountSets`.** Bigger refactor; deferred to a separate initiative once the state machine is proven.
- **`BookRegistry` or `AudiobookSession` state machines.** Same shape, separate initiatives.
- **Feature flag for the rollout.** Per direction, ship enabled. Trust the tests + mutation gate.
- **Building the `account.details?` lint rule.** Aspirational — flagged as a risk if not built before Phase 1; not a Phase 0 deliverable.

## Open questions (Phase 1 must resolve)

1. **Single-flight enforcement** lives in `AccountsManager.fetchAuthDoc`, not in `Account.awaitReady`. Phase 1 must verify a single-flight policy when wiring the transition seam. Concretely: if two callers ask for the same UUID's details concurrently while `.detailsLoading`, only one HTTP request fires.
2. **Library reselect.** Resolved: the `AccountsManager.currentAccount` setter writes `.detailsEvicted(.libraryDeselected)` for the previous UUID, so its awaiters throw `AccountLoadError.evicted` instead of hanging. `.detailsFailed(.accountNotFound)` was not used because it reads as a real 404. Pinned by `AccountsManagerStateMachineWiringTests.testLibraryReselect_priorAccount_terminatesWithLibraryDeselected` and `AccountStateMachineTests.testDetailsEvicted_libraryDeselected_throwsEvictionError_fromAwaitReady`.
3. **`Account.details` legacy backing** stays available unchanged — Phase 1 wiring writes to BOTH `Account.details` (legacy backing) AND `AccountStateStore` so Bucket C consumers see no behavior change.

<!-- anchors
type: Account AccountStateStore AccountsManager AccountLoadError AccountEvictionReason BookRegistrySync NotificationService AudiobookSessionManager
member: Account.awaitReady Account.loadState Account.stateStream AccountStateStore.setState AccountStateStore.reset AccountsManager.currentAccount
cases: Account.LoadState = notLoaded basicInfoLoaded detailsLoading detailsLoaded detailsFailed detailsEvicted
cases: AccountLoadError = authDocumentFetchFailed malformedAuthDocument accountNotFound evicted readinessTimedOut
cases: AccountEvictionReason = libraryDeselected
test: AccountStateMachineTests AccountsManagerStateMachineWiringTests.testLibraryReselect_priorAccount_terminatesWithLibraryDeselected
-->
