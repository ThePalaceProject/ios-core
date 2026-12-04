---
purpose: The plan for splitting the large app classes into SwiftPM packages and smaller types, with what landed and what did not.
read_when: You change one of the large classes or a package boundary, or need to know why a file lives where it does.
related: [architectural-triad.md, state-management-doctrine.md, singleton-census.md]
---

# Palace iOS — Target Architecture & Decomposition Plan (ADR draft)

This plan splits the six largest app classes into smaller types and moves domain code into SwiftPM packages under `Palace/Packages/`, so the compiler blocks dependency cycles.
Waves 0, 1, 2, 3a and 5 landed. Waves 3b, 4 and 6 landed in part. Wave 7 is open.
Many type names in the original map below were not used. Read the status section first, and treat each name marked *(not built)* as a plan, not as code.

## Status

Checked against the code on 2026-12-02 by searching `Palace/` and `PalaceTests/` for each name. Line counts are physical lines.

**Packages that exist:** `PalaceAccounts`, `PalaceAuth`, `PalaceBookModel`, `PalaceBookRegistry`, `PalaceCatalog`, `PalaceDownloads`, `PalaceFeatureFlags`, `PalaceKeychain`, `PalaceLogging`, `PalaceNetwork`, `PalacePreferences`, `PalaceReadingPosition`, `PalaceTriageBot`, `PalaceUtilities`.

| Wave | State | What exists in the code |
|---|---|---|
| 0, ratchets | Landed | `scripts/check-file-size-ceiling.sh`, `scripts/check-shared-read-count.sh`, `scripts/check-appcontainer-locator-count.sh`, `scripts/check-package-tests-wired.sh`. The per-file god-class freeze was replaced by the file-size ceiling. |
| 1, leaves | Landed | `TPPSettings` is in `PalacePreferences`. `FeatureFlagProviding` is in `PalaceFeatureFlags`. `ErrorReporting` and `LogArchiveExporting` are in `PalaceLogging`. `TPPCirculationAnalytics` is in `Palace/OPDS2/Service/`. `DeviceContext` is in `Palace/ErrorHandling/ErrorDetail.swift`. |
| 2, book model and registry | Landed | `TPPBook` and `TPPBookState` are in `PalaceBookModel`. `TPPBookRegistry` is in `PalaceBookRegistry` and takes `AccountScopeProviding`. The registry contract tests are `TPPBookRegistryMutationContractTests`, `TPPBookRegistrySyncContractTests` and `TPPBookRegistryFacadeContractTests`. |
| 3a, accounts | Landed | `AccountsManager` (712 lines) composes `AuthDocumentLoader`, `AccountRegistryLoader` and `AccountCredentialResolver` (app target), and `AccountRegistryStore`, `AccountRegistryCaching` / `DiskAccountRegistryCache`, `CrawlState` and `AccountNetworking` (`PalaceAccounts`). `CurrentAccountStore` was not extracted, by decision. There is no `AccountStateMachine` type: account load state is `Account.LoadState`, held by `AccountStateStore`. |
| 3b, downloads | Partly landed | `PalaceDownloads` holds `ReturnReducer`, `RedirectPolicy`, `UserRetryTracker`, `LoanEvictionPolicy`, and the account protocols `DownloadAccountScopeProviding` and `DownloadCredentialsProviding`. `MyBooksDownloadCenter` (2,154 lines) and `BorrowOperation` stay in the app target. The download surface protocol is `MyBooksDownloadCenterProviding`. Not built: `DownloadEngine`, `BackgroundSessionReconciler`, `DownloadRetryPolicy`, `FulfillmentHandling`. |
| 4, sign-in | Partly landed | Steps (i) and (ii) are done: the characterization tests in `PalaceTests/Decomp/`, and `TPPSignInBusinessLogic.authState` driven by `AuthReducer`. Step (iii) is not done. None of `OAuthFlow`, `SAMLFlow`, `CleverFlow`, `SignInRequestService`, `AuthCapabilities`, `CredentialStore` or `DRMActivationPolicy` is a type. `SignInRequestServiceCharacterizationTests` and `CredentialStoreCharacterizationTests` are test classes named after two of them, and `TPPSignInCapabilitiesCharacterizationTests` covers the planned `AuthCapabilities` checks. `TPPSignInBusinessLogic` has 1,140 lines. |
| 5, book detail | Landed | `BookOpenRouter`, `BookMetadataService` and `RelatedBooksService`. `BookService` was removed. The cycle 7 navigation inversion is deferred to Wave 7. `BookDetailViewModel` has 1,181 lines, over its 600-line target. |
| 6, audiobook session | Partly landed, in the app target | `AudiobookPositionResolver`, `PlaybackReadinessGate`, `ChapterTOCNormalizer` and `AudiobookPlaybackRecoveryReducer`. Not built: `PalaceAudiobookSession`, `AudiobookOpenReducer`, `ProtectedPlaybackStarting`. `AudiobookSessionManager` has 1,939 lines. |
| 7, sweep | Open | See the Wave 7 notes in section 4. |

**Other planned names that are not in the code:** `MyBooksDownloadCenterProtocol` (the protocol is `MyBooksDownloadCenterProviding`), `CurrentAccountProviding`, `KeychainStoring`, `CrashReporting`, `PushMessaging`, `NotificationScheduling`, `PalaceImaging`, `TPPBookRegistryContractTests`. `RemoteConfigProviding` exists, in `Palace/FeatureFlags/RemoteFeatureFlags.swift`.


**Status when last edited as a plan:** Accepted, in progress: Wave 3a (`AccountsManager`, #1361, #1363, #1366, #1367, #1368) is merged; Wave 5 (`BookDetailViewModel`) service extraction is merged (#1534), with the shell still above its 600-line target and the cycle 7 navigation inversion deferred to Wave 7; Wave 6 (`AudiobookSessionManager`) is in progress (#1539); see section 4 for remaining waves · **Date:** 2026-07-23 · **Extends:** `docs/architecture/architectural-triad.md` (Phases 6–7, which this document supersedes with a complete map) · **Vocabulary:** this doc reuses the triad's terms — AppContainer composition root, `Store<State,Action,Environment>`, reducer-as-pure-function, contract-snapshot tests, "load-bearing on day 1."

---

## Wave 3 / 3a — `AccountsManager` decomposition: COMPLETE (2026-07-31)

The `AccountsManager` god-class decomposition finished at **five injected in-target
collaborators** (2383 → 915 LOC, −62%), all merged to `develop`, each moving a cohesive
state + I/O + lock cluster out of the hub:

- `AccountRegistryCache` (3a-1, #1361) — on-disk catalog cache (FileManager I/O).
- `AccountRegistryStore` (3a-2, #1363) — registry state + the concurrent `accountSetsLock` barrier + the `accountByUUID` index.
- `AuthDocumentLoader` (3a-3, #1366) — auth-doc fetch state machine + the single-flight map/lock.
- `AccountRegistryLoader` (3a-4, #1367) — catalog load orchestration + owned-crawl registry + drain.
- `AccountCredentialResolver` (3a-5, #1368) — per-account `TPPUserAccount` cache/lock + the F-016 ride-out.

Preceded by the `AccountNetworking` seam (#1360, inverting the last concrete `TPPNetworkExecutor` type edge).

**Package step (PP-5546, started).** The first change moves `AccountRegistryCache`, `AccountRegistryStore`
(now generic over `AccountRegistryEntry`, which the app's `Account` adopts), `CrawlState` and the
`AccountNetworking` protocol into `Palace/Packages/PalaceAccounts`. The other collaborators stay in the
app target for now.

**3a-6 `CurrentAccountStore` *(not built)* — deliberately NOT extracted (STOP decision, 2026-07-31).** The
`currentAccount` get/set switch pipeline (~61 executable LOC; almost no state of its own —
`currentAccountId` is computed over `UserDefaults`, `isAccountSwitching` is one `Bool`) is the
**irreducible composition-root orchestration spine**, not a god-class remnant. Extracting it
would require an ~11–13 provider-closure fan-out (larger than 3a-4's) that conserves coupling
while adding an indirection hop; the `@objc` `currentAccount`/`account(_:)` witnesses cannot move
(the hub must keep forwarding facades regardless); and packageability is **already satisfied** —
the S1/S3 seams inverted every external singleton reach, so the setter now names only
`PalaceAccounts`-internal collaborators + `NotificationCenter` + `TPPErrorLogger`. A composition
root that names its collaborators to sequence an account switch is correct, not a smell. The hub
is at its irreducible core (~374 executable LOC, ~90 of it DEBUG-only test seams). **Do not
re-litigate 3a-6.** The `PalaceAccounts` SwiftPM package move is the next, separate step when desired.

---

## Wave 5 — `BookDetailViewModel` service extraction: COMPLETE (2026-09-29)

Three services out of the hub, app-target only, no new packages. Measured with the
ceiling gate's own code-line counter:

| file | before | after |
|---|---|---|
| `BookDetailViewModel.swift` | 971 | **867** |
| `BookService.swift` (retired 2026-10-12, see below) | 167 | **97** |
| `BookOpenRouter.swift` (new, AppInfrastructure) | — | 101 |
| `BookMetadataService.swift` (new) | — | 58 |
| `RelatedBooksService.swift` (new) | — | 54 |

**Cycle 8 (PDF↔Book) is closed.** The back-edge was `BookService` routing to PDF
opening. `grep -E 'PDFDocument|ReaderService\.openPDF|TPPPDFDocumentMetadata|presentPDF'`
across all of `Palace/Book/` now returns **zero**. Format routing lives in
`BookOpenRouter` in the Application layer, which is where a component that knows
every reader belongs.

**`BookService` is retired (2026-10-12).** Wave 5 left it two audiobook-domain
helpers and an `open` forwarder. The helpers moved to the audiobook layer: the
open-failure alert is `AudiobookOpenFailureAlert` (`Palace/Audiobooks/`), which
`AudiobookSessionManager` receives as an injected closure and whose Retry reopens
through `BookOpenRouter` with the manager's registry, and the second-leg
bearer-token manifest fetch is owned by `ProductionBearerTokenManifestFetcher`
(`Palace/Audiobooks/Vendors/Adapters+Production.swift`). Moving those helpers met the
forwarder's removal condition, so `BookDetailViewModel` and `BookCellModel` now
call `BookOpenRouter.open` with the registry they were built with, the router's
audiobook tests are `BookOpenRouterAudiobookOpenTests`, and the file is deleted.
In production both registries are the AppContainer's, so the open resolves the same
book as before; a test that injects a registry now gets its open resolved through
that registry, which `BookDetailOpenRoutingTests` and
`BookCellModelAudiobookOpenTests` pin.

**Cycle 7's navigation inversion is NOT done, and is deferred to Wave 7.** §6 risk 7
already concedes this cycle ends gate-enforced rather than compiler-enforced while
both sides stay app-target Presentation, so no compile-time win is available yet;
the destination-provider is a `NavigationCoordinatorHub` surface change, which is
composition-root work of the same category as Wave 7's locator sweep.

**Cycle 7 is two shapes, not one** — the §3b row describes only the first:

  1. *Navigation*: `BookDetailView` constructs
     `CatalogLaneMoreView` in two `NavigationLink`s. A destination provider addresses
     these.
  2. *Entry→model factory*: `RelatedBooksService` calls
     `CatalogViewModel.makeBook(from:bookRegistry:)`. A destination provider does
     **not** address this; it wants relocating to PalaceBookModel/PalaceCatalog.

Both are pre-existing, neither introduced by Wave 5, and the second changes the
next wave's estimate.

**Locator reads went down, not up.** `AppContainer.production()` is read four times
inside `BookOpenRouter`, but the gate counts 250 → **249**: the same resolutions
were previously spelled out twice in the Presentation layer, and are now spelled
once in the Application layer. `BookOpenRouter.swift` is **not** in
`scripts/godclass-appcontainer-locator-allowlist.txt`, which is file-specific, so
all four stay counted. Concentration without concealment; Wave 7 owns the
inversion.

## 1. Current-state review

### What is healthy (the target pattern is proven in-repo, not hypothetical)

- **Seven live SPM packages when the plan was written** (fourteen today, see Status) under `Palace/Packages/` — PalaceAuth, PalaceCatalog, PalaceKeychain, PalaceLogging, PalaceNetwork, PalaceReadingPosition, PalaceTriageBot. They are load-bearing (imported by `AppContainer.swift` itself), Swift-6-mode, and **cycle-free by construction**: SwiftPM rejects cyclic package graphs at manifest-resolution time. Their internal dependency DAG is already the embryo of the target: `PalaceAuth → {PalaceLogging, PalaceNetwork, PalaceCatalog}`, `PalaceCatalog → {PalaceLogging, PalaceNetwork}`, `PalaceNetwork → PalaceLogging`. None of the 24 dependency cycles touches a package. This is the single most important empirical fact in the codebase: **where a compile-time boundary exists, the cycle problem is already solved.**
- **AppContainer is a real composition root** (`Palace/AppInfrastructure/AppContainer.swift`): ~20 `let` services + ~12 lazy `@MainActor` cached seams, explicit hand-threaded construction in `_buildCachedAppContainer()` that documents every historical init-cycle deadlock, test seams (`withSignInModalSheetPresenter`, `_resetForTesting`, `testExecutorProtocolClasses`). The mechanism to replace every `.shared` read exists; adoption is the remaining work, not invention.
- **Reducers extracted on the critical paths**: `BorrowReducer` (integrated into `BookDetailViewModel` via snapshot/apply), `HoldsReducer`, `AuthReducer` (in the PalaceAuth package, integrated into `TPPSignInBusinessLogic` through `authState`), `AccountStateMachine` *(not built)*. `Store.swift` (~70 LOC, `Effect`-returning pure reduce) is the settled shape.
- **Contract-snapshot safety net exists and is populated**: `PalaceTests/Contract/` has `CallLog.swift` + `ContractSnapshot.swift` and **11 snapshot suites** — BorrowOperation, BookReturnService, DownloadStartCoordinator, BorrowReducer, AudiobookPositionAdapter, PositionWriter, three Reader2 suites, SideloadImport, StreamingReaderPresentation. Extraction can be gated on "snapshot unchanged."
- **MyBooksDownloadCenter is further decomposed than its LOC suggests.** `Palace/MyBooks/` already contains ~25 extracted collaborators (BackgroundDownloadHandler, DownloadQueueOrchestrator, DownloadThrottlingService, DownloadTaskPersistence, DownloadStartDispatcher/Coordinator, TokenRefreshInterceptor delegate wiring, BorrowErrorPresenter, CredentialPromptCoordinator, BookReturnService, LCPFulfillmentHandler, OverdriveDownloadHandler, DiskBudgetManager, …). MBDC's tail is fourteen `*Delegate` conformances that mostly forward. The remaining god-mass is the URLSession delegate plumbing, background-session identity/reconciliation (Reliability WS-A), and error-announcement glue — a **boundary problem, not a carving problem**.
- **A layer model already exists.** The layers are Infrastructure, Domain, Presentation and Application. Application may depend on Presentation and Domain, Presentation on Domain, and Domain on Infrastructure. A dependency-graph check in CI measured the app folders against these layers when the plan was written; that check and its configuration were removed from this repository on 2026-12-02. The target below uses the same layer names.

### What is broken

- **Folders are not modules.** ~567 Swift files in the app target share one namespace. `Palace/Book/` freely references `AccountsManager`; `Palace/Settings/` freely references `TPPUserAccount`; nothing stops it. That mutual visibility IS the 183-edge / 24-cycle graph. All cycles funnel through five hub folders (Accounts, Book, Settings, Audiobooks, Logging) precisely because those folders host the types everyone reaches for (`Account`, `TPPBook`, `TPPSettings`, `TPPErrorLogger`) *and* host high-level orchestrators that reach back out. The hub folders mix layers internally — that internal mixing is what each cycle's two directions actually are (verified per-cycle in §3b).
- **The god-orchestrators are accreting, not shrinking.** 19-day deltas: AudiobookSessionManager +529 (+24%), AccountsManager +549 (+33%), MyBooksDownloadCenter +328 (+18%). Every reliability fix (F-011 readiness gates, PP-4542 position resolve, WS-A durable downloads, CP-D1 launch hydration) lands *inside* the hub because the hub is where the seams are. Without a ratchet, decomposition is bailing a leaking boat.
- **39 declared singletons are the coupling substrate.** The triad cut `.shared` call sites 732→~564, but the highest-fan-in ambient reaches remain: TPPKeychain.shared (40), RemoteFeatureFlags.shared (32), FirebaseManager.shared (25), UserAccountPublisher.shared (16), ImageCache.shared (16), NotificationService.shared (12), AccountStateStore.shared (8). Notably, **several of these already have AppContainer seams that consumers bypass** (`imageCache`, `userAccountPublisher`, `bookRegistry` are container members; `AppContainer._buildCachedAppContainer()` itself still reads `ImageCache.shared` and `UserAccountPublisher.shared` to build them). Even `appRatingService` construction inside AppContainer reaches for `RemoteFeatureFlags.shared` / `FirebaseManager.shared` via closures. The pattern exists; enforcement doesn't.
- **`AppContainer.production()` is itself used as a service locator** — e.g. `Palace/ErrorHandling/ErrorDetail.swift` and `Palace/Book/UI/TPPProblemReportViewController.swift` call `AppContainer.production().accountsManager` in default args / bodies. That's a `.shared` read with extra steps: it preserves the ambient-reach graph and defeats testability the same way. The target must treat `AppContainer.production()` outside composition roots as a violation, not a win.
- **Known debt from the triad**: AuthReducer is integrated into TPPSignInBusinessLogic (`authState` is the source of truth and the legacy `@objc` properties compute from it), but its effects still run in the class — finish line in [state-management-doctrine.md](./state-management-doctrine.md#tracked-debt--allowed-each-with-a-finish-line). MBDC is de-singletonized but its body is intact. The `AppContainer` static cache cells (audiobook session, presenter and bootstrapper, sample preview, rating service and prompt, activity policy, play-time uploader, the side-load caches and the offline-queue slot) moved into one `ProcessServices` instance per built container in PP-5545 (`Palace/AppInfrastructure/ProcessServices.swift`). A test that builds its own container gets its own objects, and `_resetForTesting()` has no static cell left to clear.

**One-sentence diagnosis:** the architecture has the right *mechanisms* (packages, container, reducers, contracts) but the wrong *defaults* — inside the monolithic target, reaching sideways is free, so every fix accretes onto a hub; the fix is to make sideways reach a compile error by promoting the hub folders' lower halves into SPM packages with an enforced DAG, leaving thin app-target shells.

---

## 2. Target architecture

### 2.1 The destination in one paragraph

Palace becomes a **thin app target over a layered SPM package DAG**. Every *domain* concern (models, registries, engines, flow logic) lives in a package; the app target retains only Application-layer composition (AppContainer, app/scene delegates), Presentation (SwiftUI/UIKit screens, ViewModels), and the **irreducible Infrastructure adapters that cannot leave** (Adobe RMSDK / LCP DRM binaries, Firebase SDK wiring, CarPlay). Packages depend only downward; the app target depends on packages; **no package ever imports the app target** — which SwiftPM enforces mechanically, making every one of today's cycles a compile error rather than a lint warning. Ambient state dies with the folders: every current `.shared` read becomes an AppContainer `let`/lazy seam injected by constructor, and the container stops being callable as a locator outside composition roots (CI-gated).

### 2.2 Layers and packages

Names follow the established `Palace*` convention; layer names follow the layer model in section 1. **(exists)** = already in `Palace/Packages/`. **(new)** = created by this plan. Every new package must be load-bearing on day 1 (≥1 app-target import at the PR that creates it) — the triad's anti-PalaceFoundation rule.

```
LAYER 3 — Application (app target only)
  Palace app target: TPPAppDelegate, SceneDelegate, AppContainer,
  ModuleComposition, CarPlay templates, Firebase/DRM/notification wiring,
  developer settings
        │ imports everything below
LAYER 2 — Presentation (app target now; packages optional/later)
  SwiftUI screens + ViewModels + reducer integrations:
  CatalogUI, Book/UI, MyBooks UI, Settings UI, Holds UI, Reader2/PDF UI,
  Audiobook player shells   (+ external: ios-audiobooktoolkit, PalaceUIKit)
        │
LAYER 1 — Domain (packages)
  PalaceBookModel   (new)  TPPBook, registry records, book-state enums,
                           acquisition/format model
  PalaceBookRegistry(new)  TPPBookRegistry engine (account-scoped book state)
  PalaceAccounts    (new)  Account, AccountsManager (decomposed), auth-doc
                           loading, AccountStateStore, UserAccountPublisher
  PalaceDownloads   (new)  download engine: queue orchestration, throttling,
                           task persistence, background reconciliation,
                           progress publishing, borrow orchestration core
  PalaceAuth        (exists) AuthCoordinator, AuthReducer, flow engines
                           (grows: sign-in flow logic from TPPSignInBusinessLogic)
  PalaceCatalog     (exists) OPDS2 models, catalog API/repository
  PalaceReadingPosition (exists)
  PalaceAudiobookSession (new, conditional — see §3a caveat)
        │
LAYER 0 — Infrastructure (packages + irreducible app-target adapters)
  PalaceNetwork     (exists)   PalaceLogging (exists)   PalaceKeychain (exists)
  PalacePreferences (new)  TPPSettings key-value store (no domain knowledge)
  PalaceFeatureFlags(new)  FeatureFlagProviding protocol + typed flag surface
                           (impl stays app target — Firebase Remote Config)
  App-target-only adapters (permanent): AdobeDRMService/LCP (private binaries,
  FEATURE_DRM_CONNECTOR), FirebaseManager (SDK), NotificationService (FCM +
  UNUserNotificationCenter), ImageCache (candidate to package later)
```

### 2.3 The enforced DAG

Package manifests declare exactly these dependencies (SwiftPM rejects anything cyclic; anything not listed is unimportable):

```
PalaceLogging          → (nothing)
PalacePreferences      → (nothing)
PalaceFeatureFlags     → (nothing)
PalaceKeychain         → (nothing)                        [as today]
PalaceNetwork          → PalaceLogging                    [as today]
PalaceCatalog          → PalaceLogging, PalaceNetwork, PalaceFeatureFlags
PalaceBookModel        → PalaceLogging                    (models only — near-leaf)
PalaceBookRegistry     → PalaceBookModel, PalaceCatalog, PalaceLogging
                         [as shipped in Wave 2b — deviates from this ADR's
                         original DAG, which named PalacePreferences instead
                         of PalaceCatalog: the extracted cluster (TPPBookRegistry
                         + BookRegistryStore/Sync + BookmarkManager +
                         RegistryFileRecovery) has zero TPPSettings references,
                         so PalacePreferences was dropped; it DOES need
                         PalaceCatalog for TPPOPDSFeed/TPPOPDSEntry + the
                         OPDSFeedFetching seam, which already live there
                         (PalaceBookModel already depends on PalaceCatalog, so
                         this stays layer-clean). See
                         Palace/Packages/PalaceBookRegistry/Package.swift.]
PalaceAuth             → PalaceLogging, PalaceNetwork, PalaceCatalog,
                         PalaceKeychain                   [+Keychain vs today]
PalaceAccounts         → PalaceAuth, PalaceCatalog, PalaceNetwork,
                         PalacePreferences, PalaceKeychain, PalaceLogging
PalaceReadingPosition  → (as today)
PalaceDownloads        → PalaceBookModel, PalaceBookRegistry, PalaceNetwork,
                         PalaceAuth (AuthCoordinator surface), PalaceLogging
                         [as first shipped (PP-5547): no dependencies. It holds
                         the Foundation-only cores (ReturnReducer,
                         RedirectPolicy, UserRetryTracker, LoanEvictionPolicy,
                         the DownloadAccountContext protocols), and CI runs
                         its tests with macOS `swift test`. PalaceBookModel
                         imports UIKit and declares no macOS platform, so
                         adding it as a dependency ends the macOS test run;
                         the package tests then need an iOS Simulator run.
                         Cores that need `TPPBookState` (DownloadStartReducer,
                         DownloadReconciliation) stay in the app target until
                         that trade is made. See
                         Palace/Packages/PalaceDownloads/Package.swift.]
PalaceAudiobookSession → PalaceBookModel, PalaceReadingPosition,
                         PalacePreferences, PalaceLogging (+ toolkit, see caveat)
App target             → all of the above
```

Key inversions that make this acyclic (each is a protocol defined *in the lower package*, implemented/injected *from above* — the pattern PalaceAuth already uses with `CoordinatorAccountProvider` / `AuthDecisionRecording`, and PalaceCatalog with `FeatureFlagProvider`):

- **PalaceBookRegistry must not know PalaceAccounts.** Today `TPPBookRegistry.init(accountsManager:imageLoader:)` takes the whole AccountsManager. Target: `init(accountScope: AccountScopeProviding, …)` where `AccountScopeProviding` (`currentAccountID`, `accountDidChange` publisher) is a protocol in PalaceBookRegistry; the app target adapts AccountsManager to it. This single inversion is what keeps Book/Accounts permanently acyclic.
- **PalaceDownloads must not know DRM.** Fulfillment dispatch is `FulfillmentHandling` *(not built)* protocols declared in PalaceDownloads; Adobe/LCP/Overdrive handlers stay app-target and register at composition time (exactly how `drmAuthorizerProvider: () -> TPPDRMAuthorizing?` already works in AppContainer).
- **Nothing below Application knows Firebase.** Capability protocols (`CrashReporting` *(not built)*, `RemoteConfigProviding`, `PushMessaging` *(not built)*) live in the package that needs them; `FirebaseManager`/`NotificationService` implement them app-side. Precedent: `AuthDecisionRecording` in PalaceAuth wrapping Crashlytics.

### 2.4 How the compiler + CI enforce it

1. **SwiftPM (hard, structural):** cyclic package dependencies are a manifest-resolution error; a package cannot import the app target at all. Once code is in a package, the cycle it participated in *cannot recur*.
2. **Layer check (soft, for the shrinking app-target remainder):** the layer rules were meant to keep the in-target folders in line during transition (the dependency-graph check that enforced them no longer runs); each wave moves a folder's Domain half out and re-tags the remainder Presentation/Application. Name-inferred edges get a confidence tag (see §3b cycle 9).
3. **New ratchet gates (Wave 0):** god-class LOC freeze per file (**RETIRED 2026-09-25** — see the Wave 0 note below; replaced by a generic file-size ceiling, `scripts/check-file-size-ceiling.sh`); `.shared`-read count monotone-down; `AppContainer.production()` call-site count outside an allowlist (composition roots, `@Environment` default, test bootstrap) monotone-down. All three are dumb greps — cheap, ungameable, wired into `verify-pr.sh` + a tooling-checks-style workflow per CLAUDE.md's "don't land a gate faster than you can verify it."

### 2.5 Why each root 2-cycle becomes structurally impossible (summary; full map in §3b)

The pattern in every case is the same: each cycle's two directions live at *different layers* inside the hub folders. The down-direction (X uses Y's *model/store*) becomes a package dependency; the up-direction (Y's *orchestrator/UI* reaches into X) either moves up to the app target with X, or inverts into a protocol the lower package declares. After that, the "cycle" is two one-way edges at different layers — which is just layering.

---

## 3. THE MAP

### 3a. God-classes → responsibility clusters → target homes

Clusters are read from the files' own `// MARK:` structure (read from the source when the plan was written). "Shell" = what remains in the app target after the wave completes.

#### 1. `Palace/Audiobooks/AudiobookSessionManager.swift` (2,761 LOC when planned)

| Cluster (MARK-verified) | What it does | Target home |
|---|---|---|
| `AudiobookSessionState` + `AudiobookSessionError` | session lifecycle enum + error taxonomy | **PalaceAudiobookSession** *(not built)* (pure types) |
| Published state + internal state + external publishers | `@Published` mirrors + Combine surface | **Shell** (`@MainActor ObservableObject` facade) |
| Public API + Manager Binding | open/close/play session; bind toolkit `AudiobookManager` | split: orchestration decision logic → `AudiobookOpenReducer` *(not built)* (pure, **PalaceAudiobookSession** *(not built)*); toolkit binding glue → **Shell** (toolkit types are Presentation-layer, see caveat) |
| Position resolve before play, PP-4542 + position restoration helpers | reconcile local/remote listening position | `AudiobookPositionResolver` → **PalaceAudiobookSession** *(not built)*, consuming **PalaceReadingPosition** (an adapter + contract test — `AudiobookPositionAdapterContractTests` — already exist) |
| Readiness-gate wiring, F-011 | injection points gating play until player ready | `PlaybackReadinessGate` type → **PalaceAudiobookSession** *(not built)*; injection stays Shell |
| LCP first-open reliable start, WS-5 | DRM-specific start dance | **app target** (LCP = private DRM); behind `ProtectedPlaybackStarting` *(not built)* protocol declared in PalaceAudiobookSession |
| Chapter TOC normalization | pure transform of toolkit TOC | `TOCNormalizer` *(not built)* pure func → **PalaceAudiobookSession** *(not built)* |
| Private methods | mixed glue | dissolves into the above during extraction |

**Shell:** `AudiobookSessionManager` remains as the `AudiobookSessionManaging` facade AppContainer already vends — publishes state, forwards to the reducer/services. Target ≤400 LOC.
**Caveat (honest):** the package form is **conditional** on `PalaceAudiobookToolkit` (git submodule, tagged Presentation in the layer model, with a known layer violation) exposing a usable non-UI core API. If it doesn't by Wave 6, the same decomposition happens **in-target** (separate files, same seams) and the package is deferred. The decomposition is mapped either way; only its compile-enforcement is conditional.

#### 2. `Palace/Accounts/Library/AccountsManager.swift` (2,235 LOC when planned)

| Cluster (MARK-verified) | What it does | Target home |
|---|---|---|
| Cache metadata + disk cache helpers | account-list disk cache, TTLs | `AccountRegistryCache` → **PalaceAccounts** |
| Config/state + thread-safe `accountSets` access | registry state + `accountSetsLock` barrier | `AccountRegistryStore` (actor or lock-boxed store) → **PalaceAccounts** |
| Account retrieval | lookup by UUID/URL, current account | `AccountRegistryStore` + thin `CurrentAccountStore` *(not built)* (owns `currentAccount` + change publication, feeds `UserAccountPublisher`) → **PalaceAccounts** |
| Per-account user credentials | credential resolution per account | `AccountCredentialResolver` → **PalaceAccounts**, storing via **PalaceKeychain** |
| Load logic, CP-D1 slim hydration + background crawl | registry fetch, `loadCatalogs`, the background Task that pollutes tests | `AccountRegistryLoader` (explicitly owned, cancellable, injectable-scheduler) → **PalaceAccounts**. This is where `cancelAndDrainBackgroundWork` / `_drainAllLiveInstancesForTesting` become structured concurrency instead of drain heuristics |
| Auth-document fetch with state-machine wiring | per-account auth doc fetch + `AccountStateStore` transitions | `AuthDocumentLoader` → **PalaceAccounts** (consumes AuthenticationDocument parsing already in **PalaceCatalog**; drives `AccountStateMachine` *(not built)*) |
| Parsing & notifying | feed parse + NotificationCenter posts | parse → loader; notification posts → typed Combine publishers on the store (Shell adapts to legacy NotificationCenter names during transition) |

**Shell:** `AccountsManager` becomes a facade composing the five collaborators, preserving its current API for the ~100 call sites; AppContainer constructs the pieces. Target ≤300 LOC. `Account` + `Account+profileDocument` move to PalaceAccounts with it (their `TPPErrorLogger` reads become the injected `ErrorReporting` protocol — see cycle 2).

#### 3. `Palace/MyBooks/MyBooksDownloadCenter.swift` (2,155 LOC when planned)

| Cluster (MARK-verified) | What it does | Target home |
|---|---|---|
| URLSession delegate plumbing + download info map | task↔book bookkeeping, delegate callbacks | `DownloadEngine` *(not built)* (URLSession broker + `DownloadTaskLifecycleService` + `DownloadTaskPersistence`, which already exist as files) → **PalaceDownloads** |
| Reliability WS-A: background session identity + completion handler + durable downloads + launch reconciliation | background-session adoption, INV-4/6/7 invariants | `BackgroundSessionReconciler` *(not built)* → **PalaceDownloads** (the WS-A invariant comments move with it as doc) |
| PP-4114 mid-flight network drop | pause/resume on reachability | `DownloadRetryPolicy` *(not built)* → **PalaceDownloads** (consumes `Reachability` from **PalaceNetwork**) |
| Error announcements | a11y + user-facing error surfacing | **Shell** / DownloadAnnouncementService (already extracted, stays app target — Presentation concern) |
| Throttling + disk budget | `DownloadThrottlingService` + `DiskBudgetManager` glue | services already exist as files → move both to **PalaceDownloads**; glue dissolves |
| 14 `*Delegate` conformances | forwarding hub for the extracted collaborators | **Shell**: MBDC remains the app-target coordinator implementing these protocols, forwarding into the engine; DRM-specific delegates (LCPFulfillmentHandler, OverdriveDownloadHandler, AdobeDRMHandler) stay app target behind `FulfillmentHandling` *(not built)* |

**Shell:** MBDC keeps `MyBooksDownloadCenterProviding` (already exists) as its surface; borrow entry-points route to `BorrowOperation`. Target ≤500 LOC. **This is the money path — its wave has the strictest test gate (§5).**

#### 4. `Palace/Book/UI/BookDetail/BookDetailViewModel.swift` (1,375 LOC when planned)

| Cluster (MARK-verified) | What it does | Target home |
|---|---|---|
| Book state binding + BorrowReducer round-trip | registry state → button state | **Shell** (this IS the VM's job; reducer already extracted) |
| Metadata hydration + Related books / series row | fetch full OPDS entry, related-works lanes | `BookMetadataService` + `RelatedBooksService` → app-target **Domain-in-transit**, backed by **PalaceCatalog**'s repository (candidate to fold into PalaceCatalog once TPPBook lives in PalaceBookModel) |
| Button actions + Download/Return/Cancel | dispatch to downloadCenter/borrow | **Shell** (thin dispatch through injected `MyBooksDownloadCenterProviding`) |
| Authentication helper | reauth-then-retry glue | delete in place — route through **PalaceAuth**'s `AuthCoordinator` (this is exactly what AuthCoordinator was built for; the VM-local copy is pre-coordinator legacy) |
| Reading + Audiobook opening + Streaming HTML reader PP-4161 | open EPUB/PDF/audio/streaming | `BookOpenRouter` (app-target Application service; the format routing that `BookService.swift` used to hold was consolidated there, see cycle 8). **DONE 2026-09-29 (Wave 5)** |
| Samples | sample playback | **Shell** dispatch to existing `SamplePreviewManager` (AppContainer seam exists) |
| Error alerts + LCP streaming ext | present errors | **Shell** |

**Shell:** the VM itself, ≤600 LOC, purely `@Published` + reducer + dispatch. Note: BookDetailViewModel is *not* extracted to a package — VMs are Presentation and stay app-target; its *service work* is what moves.

#### 5. `Palace/SignInLogic/TPPSignInBusinessLogic.swift` (1,110 LOC when planned)

| Cluster (MARK-verified) | What it does | Target home |
|---|---|---|
| Auth state machine | drive `AccountStateMachine` *(not built)* | replaced by **AuthReducer integration** (done: `authState` drives the legacy properties; the reducer lives in **PalaceAuth**) |
| OAuth/SAML/Clever info + SAML triad | per-IdP endpoints, SAML helper/context/presenter | `OAuthFlow` *(not built)* / `SAMLFlow` *(not built)* / `CleverFlow` *(not built)* engine types → **PalaceAuth** (presenter part stays app-target Presentation) |
| Library accounts info | account/authDoc lookups | thin reads via injected **PalaceAccounts** surfaces |
| Network requests logic | token requests, profile doc, error mapping | `SignInRequestService` *(not built)* → **PalaceAuth** (uses **PalaceNetwork**; error mapping joins `AuthErrorClassifier` already in the package) |
| User account management | persist credentials, update `TPPUserAccount` | `CredentialStore` *(not built)* → **PalaceAccounts** (+ **PalaceKeychain**) |
| Available-features checks | barcode/pin/card-creator gating | pure `AuthCapabilities` *(not built)* derivation → **PalaceAuth** |
| Adobe DRM activation skip logic | DRM activation decisions | **app target** (DRM), behind `DRMActivationPolicy` *(not built)* protocol declared in PalaceAuth |

**Shell:** the `@objc`-bridged class remains as facade while UIKit callers exist (it's ObjC-visible; full removal is gated on migrating those callers). Target ≤300 LOC. **Order is fixed: characterization tests → AuthReducer integration → engine extraction.** The first two steps are done (`PalaceTests/Decomp/TPPSignIn*CharacterizationTests`, `authState`); engine extraction is the remaining step.

#### 6. `Palace/MyBooks/BorrowOperation.swift` (989 LOC when planned)

| Cluster (MARK-verified) | What it does | Target home |
|---|---|---|
| Pure helpers + re-auth circuit breaker | decision functions | **PalaceDownloads** (pure, trivially portable) |
| Dependencies + closure-injected seams + init | DI surface | already clean — moves with the class |
| Borrow orchestration | fetchBook → startDownload sequence | `BorrowOperation` core → **PalaceDownloads** (contract-pinned: `BorrowOperationContractTests` exists) |
| Auth-error handling + OIDC silent re-auth + coordinator-routed retry + sign-in-modal retry | 401/403 recovery ladder | routes through **PalaceAuth** `AuthCoordinator` (already injected); modal presentation stays app target via existing presenter protocols |
| Error presentation | alert composition | **Shell** (`BorrowErrorPresenter` already a separate file, stays Presentation) |

**Honest assessment:** BorrowOperation is the *least* god-like of the six — closure seams, pure helpers, circuit breaker, contract tests all already in place. It moves largely intact in the PalaceDownloads wave; no internal decomposition needed. It's on this list for LOC, not for architecture debt.

### 3b. The 9 root 2-cycles → dissolving boundary

Each row names the *verified* code behind both directions (found by search when the plan was written) and the specific mechanism that removes it.

| # | Cycle | Down-direction (becomes package dep) | Back-direction (the edge that dies) | Dissolved by |
|---|---|---|---|---|
| 1 | **Book↔Accounts** | Accounts code touches book-registry sync surfaces (`TPPBookRegistry.syncAsync` refs in AccountsManager) | `Palace/Book/UI/*` reads `AccountsManager.currentAccount` (e.g. `TPPProblemReportViewController` via `AppContainer.production()`) | `TPPBook`/records → **PalaceBookModel**; registry → **PalaceBookRegistry** taking `AccountScopeProviding` (protocol in the registry package, adapter in app target) instead of AccountsManager. Book *UI* stays app-target Presentation and injects `CurrentAccountProviding` *(not built)*. Neither package can import the other's package — SwiftPM enforced |
| 2 | **Accounts↔ErrorHandling** | `Account+profileDocument`/`Account.swift` call `TPPErrorLogger.logError` | `ErrorDetail.swift` / `ProblemReportEmail.swift` default-arg `AppContainer.production().accountsManager` for device context | `ErrorReporting` protocol → **PalaceLogging** (beside the existing `CrashlyticsLogBridge`); PalaceAccounts logs through it; TPPErrorLogger implements it app-side. ErrorHandling's back-reach becomes a passed-in `DeviceContext` value (caller snapshots account info) — ErrorHandling stops importing Accounts entirely |
| 3 | **Logging↔Network** | `Palace/Network/TPPNetworkQueue` uses `Log.*` — legitimate, already acyclic as **PalaceNetwork→PalaceLogging** | `Palace/OPDS2/Service/TPPCirculationAnalytics.swift` uses `NetworkQueue`, `TPPNetworkExecutor`, `AccountsManager` | **File misfiled, not a real layering conflict.** TPPCirculationAnalytics is a circulation-domain network client, not logging. Move it out of `Palace/Logging/` (home: app-target Domain beside OPDS services; later PalaceCatalog). The folder-cycle vanishes with the move |
| 4 | **Accounts↔OPDS2** | Accounts parses feeds/auth docs (`CrawlableFeedAnalysis` uses `OPDS2Feed`/`OPDS2CatalogsFeed`) | `OPDSFeedService` reads `Account.LoadState`/`currentAccount?.loansUrl` (param already "widened from AccountsManager" per its own comment — inversion half-done) | OPDS2 models already live in **PalaceCatalog** (`OPDS2Feed.swift`, `OPDS2AuthenticationDocument.swift` in the package). Finish it: delete in-target duplicates, PalaceAccounts→PalaceCatalog one-way; OPDSFeedService keeps its protocol-widened account param (protocol declared feed-side) |
| 5 | **Accounts↔Settings** | `AccountsManager` stores `private let settings: TPPSettings` | `Palace/Settings/` UI (`AccountDetailViewModel`, `AdvancedSettingsView`, `TPPSettings+SE`) reads `AccountsManager`/`TPPUserAccount` | Split the Settings folder by layer: `TPPSettings` (pure prefs store) → **PalacePreferences** (Layer 0); Settings *screens* are Presentation and legitimately depend on PalaceAccounts one-way. The cycle existed only because store and screens shared a folder. (`TPPSettings+SE`'s hardcoded `AccountsManager.TPPAccountUUIDs` constant moves to PalaceAccounts as data) |
| 6 | **Settings↔Audiobooks** | `AudiobookSessionManager` stores `private let settings: TPPSettings` | `DeveloperSettingsViewModel.emailAudiobookLogs` + `AudiobookMailComposeDelegate` (dev tooling — the only Settings→Audiobooks reach) | Same PalacePreferences split kills the down-edge's folder-coupling; the dev-tools log-email consumes a `LogArchiveExporting` protocol (declared in **PalaceLogging**, implemented by the audiobook stack) instead of importing audiobook types. Thinnest cycle of the nine |
| 7 | **Book↔CatalogUI** | `CatalogState`/`CatalogSortService` operate on `[TPPBook]` | `BookDetailView` constructs `CatalogLaneMoreView` (series carousel / related lanes NavigationLinks) | `TPPBook` → **PalaceBookModel** makes CatalogUI→model a down-edge. The back-edge is Presentation-internal navigation: route via a destination-provider closure / `NavigationCoordinatorHub` (already an AppContainer member) instead of direct view construction. Both view folders stay app-target Presentation initially, so this one is gate-enforced (layer check) before it is compiler-enforced — flagged honestly |
| 8 | **PDF↔Book** | `TPPPDFDocumentMetadata` uses `TPPBook` + `TPPBookRegistryProvider` (already protocol-typed) | Before Wave 5, `Palace/Book/.../BookService.swift` routed to PDF opening (`PDFDocument(url:)` path) | PDF→**PalaceBookModel**/**PalaceBookRegistry** is a clean down-edge (it already consumes the registry via protocol). The back-edge dies by *relocating* `BookService`'s format-routing to the Application layer (`BookOpenRouter`, §3a-4): a router that knows all readers is composition, not Book-domain code. **CLOSED 2026-09-29 (Wave 5)** — the PDF-routing grep across `Palace/Book/` returns zero |
| 9 | **TriageBotUI↔Palace** | — | — | **False positive** (name-based inference; PalaceTriageBot is an SPM package that cannot import the app target). Action: Wave 0 annotates it in the dependency-graph check's configuration as a known false positive / adds a confidence field for name-inferred edges, so the trend gate doesn't count it. No code change |

**Sanity check on completeness:** hubs named by the dependency-graph check = Accounts (cycles 1,2,4,5), Book (1,7,8), Settings (5,6), Audiobooks (6), Logging (3), Downloads (dissolved via PalaceDownloads even though it appears in longer paths, all of which thread the nine back-edges above). All 15 longer DFS cycles reuse these same back-edges, so dissolving the nine dissolves all 24.

### 3c. High-fan-in singletons → target home + injection mechanism

| Singleton (fan-in) | Today | Target home | Injection mechanism (the AppContainer seam that replaces `.shared`) |
|---|---|---|---|
| `TPPKeychain.shared` (40) | already in **PalaceKeychain** package; consumers still read `.shared`; `TPPKeychainManager` (app, ObjC) wraps it | stays PalaceKeychain | new `let keychain: TPPKeychain` (or `KeychainStoring` *(not built)* protocol) on AppContainer; credential paths reach it via `CredentialStore` *(not built)* (PalaceAccounts) rather than raw keychain reads. `.shared` retained solely for the ObjC bridge until those call sites die |
| `RemoteFeatureFlags.shared` (32) | app target `Palace/FeatureFlags/`; protocol precedent exists (`FeatureFlagProvider` in PalaceCatalog); AppContainer already closure-wraps it for `appRatingService` and hands it to `catalogAPI` | protocol + typed flag names → **PalaceFeatureFlags** (Layer 0); Firebase-Remote-Config-backed impl stays app target | `let featureFlags: FeatureFlagProviding` on AppContainer; packages declare only the flags they consume. Consolidates the per-package protocol copies into one |
| `FirebaseManager.shared` (25) | app target `AppInfrastructure/` | **permanent app-target Infrastructure** (Firebase SDK cannot go in packages that want to stay SDK-free) | split by capability: `CrashReporting` *(not built)*, `RemoteConfigProviding`, crash-free-probe closures — protocols declared in consuming packages, Firebase impls injected at composition (existing precedent: `AuthDecisionRecording`/`AuthDecisionRecorder`). No package ever names Firebase |
| `UserAccountPublisher.shared` (16) | app target `Accounts/User/`; **already an AppContainer `let`** — the builder itself still reads `.shared` to obtain it | **PalaceAccounts** (it is the account-change broadcast surface of `CurrentAccountStore` *(not built)*) | existing `container.userAccountPublisher` seam; migrate the 16 `.shared` reads to injected refs; builder constructs it instead of reading `.shared` |
| `ImageCache.shared` (16) | app target `Utilities/ImageCache/`; **already an AppContainer `let imageCache: ImageCacheType`** (protocol-typed); builder reads `.shared` | app target for now; optional `PalaceImaging` *(not built)* package later (zero cycle pressure — not in any cycle) | existing `container.imageCache` / `container.imageLoader`; migrate reads; builder constructs the instance |
| `NotificationService.shared` (12) | app target `Notifications/` — UNUserNotificationCenter + FCM (`MessagingDelegate`) | **permanent app-target Infrastructure** (Firebase Messaging + app-lifecycle delegate wiring) | `let notifications: NotificationScheduling` (narrow protocol: schedule/clear/badge) on AppContainer; the delegate-registration half stays wired in TPPAppDelegate as composition |
| `AccountStateStore.shared` (8) | app target `Accounts/Library/` (`public final class`, has `_resetAllForTesting`) | **PalaceAccounts** (state store beside `AccountStateMachine` *(not built)*) | `let accountStateStore: AccountStateStore` on AppContainer, constructed with the accounts graph, injected into `AuthDocumentLoader`/consumers; the test-resetter attaches to the container reset instead of a global |
| `TPPBookRegistry` (registry fan-in) | `.shared` killed in triad Phase 6.6; AppContainer constructs it and vends `bookRegistry: TPPBookRegistryProvider`; residual direct references remain | **PalaceBookRegistry** package | existing `container.bookRegistry` seam — already the pattern; the wave moves the type and inverts the AccountsManager constructor dep (`AccountScopeProviding`, §3b-1) |
| `UIApplication.shared` (79) | system | **out of scope by design** — platform shim (triad already exempts platform shims) | wrap only the few testability-relevant uses (badge count, open-URL) behind tiny protocols as touched; no separate effort |

**Explicitly not-yet-mapped (findings, not hidden gaps):**
1. **The other ~31 declared singletons** below this fan-in tier (e.g. `AdobeDRMService.shared`, `ErrorActivityTracker.shared`, sim/debug helpers) are not individually mapped here. Disposition rule: each wave's checklist includes "any `.shared` in files the wave touches gets a container seam or a written exemption." A full 39-row census is a Wave 0 deliverable, not an ADR blocker.
2. **AppContainer's static lazy caches** are resolved: the sign-in sheet presenter, book cell cache and catalog API/repository are owned per container (`AppContainerOwnedServices`), and the process-lifetime cells are owned by one `ProcessServices` instance per built container (PP-5545).
3. **`AppContainer.production()` as service locator** (default args in ErrorHandling, Book/UI, Settings, Logging): mapped to the Wave 0 ratchet (count monotone-down) + per-wave cleanup, since each occurrence dies naturally when its file gets constructor injection.

---

## 4. Sequenced plan

Ordering principle: **leaf-inward** — extract what the hubs depend ON before touching the hubs, so each hub wave finds its down-dependencies already package-shaped. Waves marked ∥ can run in parallel (disjoint files); ⊸ must serialize.

### Wave 0 — Ratchet + census (1 PR-week; prerequisite for everything)
No extraction. Land the gates so the problem stops growing while the extraction work runs:
- **God-class LOC freeze:** script + CI check — the 6 files' line counts may not exceed a checked-in baseline (decreases auto-rebaseline). Fires in `verify-pr.sh` + PR workflow.

  > **RETIRED 2026-09-25, replaced by `scripts/check-file-size-ceiling.sh`.** This
  > was the right idea with two holes, both of which were exercised in practice.
  > (a) A named list only sees files someone already noticed, and *decomposition
  > mints god-classes*: `AccountRegistryLoader.swift` was created at 693 code
  > lines by the Wave 3a extraction and had no baseline entry, so it was born
  > unwatched. (b) "decreases auto-rebaseline" reads as a ratchet but the
  > mechanism also permitted *increases* with a justifying paragraph, and that
  > became the accretion channel: the 3.2.1/3.2.2/3.2.3 hotfix forward-port
  > (PR #1348) raised four hubs by +528 physical lines. (Those are the
  > baseline's physical counts, not the code-line metric the replacement gate
  > uses; the two are not comparable, and a wider total across the baseline's
  > whole history is not quotable because its entries mix the two.) The
  > baseline had stopped being a ratchet and become a changelog.
  >
  > The replacement is a generic 800-code-line ceiling over every app-target
  > Swift file **including `Palace/Packages/*/Sources`**, with a DOWN-only
  > allowlist and deliberately no upward path. This **extends** the Wave 7 exit
  > criterion below ("ratchet thresholds converted from trend-down to hard
  > ceiling") rather than contradicting it — the conversion simply happened in
  > Wave 0 instead, because the hatch was actively in use.
  >
  > Wave 0 also gained a gate the original plan did not anticipate:
  > `scripts/check-package-tests-wired.sh`. Extraction creates
  > `Palace/Packages/*/Tests`, and nothing ran them — 144 passing tests across
  > PalaceAuth, PalaceReadingPosition and PalaceLogging had executed zero times
  > in CI, PalaceAuth's since 2026-05-12. Moving code into a package silently
  > moved its tests out of the suite, which would have made every later wave
  > look safer than it was.
- **Coupling trend-down:** dependency-graph average-coupling and cycle-count thresholds pinned at current values (183 edges / 24 cycles), must be ≤ baseline per PR.
- **`.shared`-read + `AppContainer.production()`-locator counts** monotone-down (grep-based, allowlisted composition roots).
- **Dependency-graph hygiene:** annotate TriageBotUI↔Palace as known-false-positive; add confidence tags for name-inferred edges.
- **Singleton census:** the full 39-row disposition table (mechanical; fills §3c gap 1).
- Per CLAUDE.md gate rules: each new detector ships with a pytest in `scripts/tests/`, hook-fixture wiring incl. clean-diff pass, and a zero-false-positive dry run.

### Wave 1 ∥ — Layer-0 leaves (3 independent lanes, parallel-safe: disjoint files)
- **1a `PalacePreferences`:** move `TPPSettings` (+`TPPSettings+SE` minus the AccountsManager constant, which stays behind) into a new leaf package. Consumers: AccountsManager, AudiobookSessionManager, Settings UI. *Pre-tests:* characterization of key round-trips (UserDefaults-backed). *Dissolves the down-halves of cycles 5 and 6.*
- **1b `PalaceFeatureFlags`:** protocol + typed flags package; consolidate `FeatureFlagProvider` (PalaceCatalog) into it; `let featureFlags` on AppContainer; migrate the 32 `.shared` reads. *Pre-tests:* none beyond compile + existing suites (protocol move).
- **1c misfiles + inversions:** move `TPPCirculationAnalytics` out of `Palace/Logging/` (cycle 3); `ErrorReporting` protocol into PalaceLogging + ErrorHandling `DeviceContext` inversion (cycle 2); `LogArchiveExporting` for dev-tools audiobook logs (cycle 6 back-edge). *Pre-tests:* snapshot the analytics request shape (1 contract test).
- **CI gate for all of Wave 1:** the dependency-graph check shows cycles 2, 3, 5, 6 gone (24→~13 incl. their DFS echoes); new packages imported ≥1× (load-bearing rule).

### Wave 2 ⊸ — The keystone: `PalaceBookModel`, then `PalaceBookRegistry` (serial within, blocks 3/4/7)
- **2a `PalaceBookModel`:** `TPPBook`, `TPPBookRegistryRecord`, book-state/format enums, acquisition model. Near-leaf (→PalaceLogging only). Biggest mechanical churn (hundreds of import-free references become `import PalaceBookModel`) but semantically inert.
- **2b `PalaceBookRegistry`:** `TPPBookRegistry` moves; constructor inverted to `AccountScopeProviding` (§3b-1); app-target adapter over AccountsManager. `container.bookRegistry` unchanged for consumers.
- *Pre-tests:* **registry contract suite** (new — `TPPBookRegistryContractTests` *(not built)*: state-transition call order for add/update/sync/remove against a spy persistence layer; the CLAUDE.md contract-test guidance already names "BookRegistry mutation paths" as a candidate) + existing `TPPBookRegistryMigrationTests`.
- **CI gate:** cycles 1, 7, 8's model-directions dead; PDF/CatalogUI/Accounts compile against packages; layer gate re-tagged.

### Wave 3 ∥(a/b) after Wave 2 — the mutually-coupled hub pair (the careful part)
- **3a `PalaceAccounts`:** AccountsManager decomposition per §3a-2 (RegistryStore, RegistryLoader, RegistryCache, AuthDocumentLoader, CurrentAccountStore *(not built)* / CredentialResolver), `Account` types, `AccountStateStore`, `UserAccountPublisher`. Kills the background-crawl test-pollution root cause as a structured-concurrency rewrite of `loadCatalogs`.
- **3b `PalaceDownloads`:** DownloadEngine + WS-A reconciler + throttling/persistence collaborators + `BorrowOperation` per §3a-3/6; DRM handlers stay app-side behind `FulfillmentHandling` *(not built)*.
- **Parallelism ruling:** 3a and 3b are ∥ **only because Wave 2 already cut their mutual edge** (downloads reach accounts solely via `AuthCoordinator` (PalaceAuth, exists) + `AccountScopeProviding` (Wave 2)). If any new Accounts↔Downloads edge is found mid-wave, 3b serializes behind 3a — the plan for that wave must say so.
- *Pre-tests:* 3a — **AccountsManager characterization pack** (crawl happy-path/cancellation/drain, auth-doc state transitions against `AccountStateMachine` *(not built)*, disk-cache TTL) + `AuthDocumentLoader` contract test. 3b — existing `BorrowOperationContractTests`, `BookReturnServiceContractTests`, `DownloadStartCoordinatorContractTests` **must be green and re-recorded==identical post-move**; new `BackgroundReconciliationContractTests` (INV-4/6/7 pinned).
- **CI gate:** cycles 1, 4 fully dead; dependency-graph cycle count ≤ the TriageBot false positive; money-path mutation kill-rate on moved files ≥ pre-move.

### Wave 4 ⊸ (after 3a) — Sign-in: tests → integrate → extract
Strictly ordered, critical path: **(i)** characterization tests for `TPPSignInBusinessLogic` (done: `PalaceTests/Decomp/TPPSignIn*CharacterizationTests`); **(ii)** integrate `AuthReducer` (done: `authState` is the source of truth); **(iii)** extract flow engines + `SignInRequestService` *(not built)* + `AuthCapabilities` *(not built)* into PalaceAuth, `CredentialStore` *(not built)* into PalaceAccounts; DRM-activation stays app-side. Shell stays ObjC-visible.

### Wave 5 ∥ — Presentation slimming (parallel with Wave 4; disjoint files)
`BookDetailViewModel` service extraction per §3a-4 (MetadataService/RelatedBooksService, BookOpenRouter consolidation into the Application layer — closes cycle 8's back-edge; navigation inversion for cycle 7's back-edge). App-target refactor only, no new packages.

**Status 2026-09-29: the extraction and cycle 8 are COMPLETE; the cycle 7 navigation inversion is DEFERRED to Wave 7.** See the Wave 5 section at the top for the measured evidence, the reason for the deferral, and the two distinct shapes cycle 7 turns out to have.

### Wave 6 — Audiobook session split (after 4; package conditional)
In-target decomposition per §3a-1 first (reducer, position resolver, readiness gate, TOC normalizer as separate injected files); `PalaceAudiobookSession` *(not built)* package **only if** the toolkit-API caveat resolves. The session and bootstrapper cells already live in `ProcessServices` (PP-5545).

### Wave 7 — Sweep + declare
Remaining `.shared` census rows dispositioned; `AppContainer.production()` locator count → allowlist-only; the dependency-graph check's component roots updated to package-first; ratchet thresholds converted from "trend-down" to "hard ceiling"; ADR finalized into `docs/architecture/` with before/after dependency-graph runs as evidence.

**Status bf7b12d82: two of the five criteria are met; the two counting criteria and
the ADR are not.**

*Hard ceiling — met.* Both count ratchets now fail on slack, not just on growth.
`check-file-size-ceiling.sh` already had `test_live_allowlist_has_zero_slack`;
the `.shared` and locator gates printed a "Ratchet baseline down to N" advisory
that touched nothing, so a baseline could sit above the tree indefinitely. Each
now has a `test_live_baseline_has_zero_slack` arm asserting that advisory empty.
Both baselines were carrying slack and are ratcheted to the measured values:
`.shared` 167 → 162, locator 256 → 249.

That also closes a direction that had already been used. Commit `a0968e652`
raised the `.shared` baseline 164 → 167 in the same commit as the code that
needed it — the one edit to that file with no rationale line — after the gate
failed and told the author to inject the dependency instead. Later waves removed
more than it added, so the debt nets out at 162 rather than needing to be repaid.
The **two-sided** edit is still open: add reads and raise the baseline to exactly
match, and nothing in the tree objects, because every in-tree record of the old
value is editable in the same commit. Closing it needs the baseline compared
against the base branch's committed copy. Not done, for the reason already
written up in `test_check_file_size_ceiling.py::test_live_allowlist_has_zero_slack`
— a ratchet that silently skips when the ref is missing is worse than none.

*Component roots of the dependency-graph check — met.* It listed 29 app-target paths and none of the
twelve extracted packages, so the instrument measuring the decomposition could
not see anything the decomposition produced. Now package-first: the twelve
`Palace/Packages/*` roots lead, app-target paths follow. The layer overrides are
deliberately left alone — the real package DAG has same-layer edges
(`PalaceBookModel → PalaceCatalog`, `PalaceBookRegistry → both`) and
the layer rules permit none, so hand-assigning layers would either invent
violations or show the layer model needs an intra-layer rule. That is a question
for an analysis run.

*The two counts — not met, and they are the wave.* Measured on bf7b12d82:
**162** `.shared` reads and **249** out-of-allowlist locator uses across 93 files,
the largest single file holding 16. "Allowlist-only" means driving the second to
roughly zero. This is the plan's own "4+ weeks combined" category and no cheap
win exists in the distribution; it is a long tail, not a few hot spots.

*ADR — not written, deliberately.* It is the "declare" half of "sweep + declare"
and the sweep is not done; an ADR written now would record an incomplete state
and be rewritten. The before/after dependency-graph evidence it calls for also does not
exist yet.

*Inherited from Wave 5:* cycle 7's navigation inversion, in the two shapes
described above — the destination provider, and relocating the
`CatalogViewModel.makeBook(from:bookRegistry:)` reach out of `RelatedBooksService`.

**Rough shape of effort:** Waves 0–1 ≈ 2 weeks; Wave 2 ≈ 2–3 weeks (churn-heavy); Wave 3 ≈ 3–4 weeks (the risky middle); Waves 4–6 ≈ 4+ weeks combined; about a quarter of engineering time in total. Consistent with the triad's observed pace (Phases 1–5 took ~a month of comparable scope).

---

## 5. How test coverage gates each wave

**This table names artifacts, not counts, and that is deliberate.** It previously carried an "Exists today" column of test tallies. Audited 2026-09-30 against `9dc551a75`: of six rows, three carried counts the tree contradicted and two prerequisite columns asked for packs that already existed. One row was **false when written** — 115 tests existed at the commit that authored "0 dedicated tests", and that same commit added the characterization files its own column requested.

The counts were removed rather than corrected. A tally decays on every PR and nothing fails when it does: the repo gates cited *paths* (`check-doc-references-resolve.py`) and gates no numbers at all, so a wrong count survives indefinitely while the gate stays green. A named artifact is checkable by that existing gate and by `grep`. Where a count genuinely matters — a mutation bar, a coverage floor — measure it at the moment of use and state the method, rather than reading it here.

The recurring mechanism, recorded so the next reader recognises it: counting one FILE and reporting it as a class's coverage. In this repo a file name is not a class name, and three of these rows did exactly that. A related trap in the same audit — four `PalaceTests/Decomp/*ContractTests` are *named* as contracts but contain **zero** `ContractSnapshot.assert` calls; every reference is a comment, and `PalaceTests/Decomp/__Snapshots__` does not exist. They are ordinary assertion tests, and a grep for `ContractSnapshot` counts the comments.

General contract: **no extraction PR merges unless the target's pre-wave test pack existed BEFORE the move and passes identically AFTER it.** "Identically" for contract snapshots means byte-equal JSON under `PalaceTests/Contract/__Snapshots__/` (re-record only with `CONTRACT_SNAPSHOT_RECORD=1` + reviewed diff). Coverage is measured per CLAUDE.md: full-scheme runs only (`scripts/xcode-test-optimized.sh` / `verify-pr.sh --quick`), mutation verification via `scripts/palace_mutate.py --file <moved file> --tests <class>` with `--diff-only` on wave branches; kill-rate on moved critical-path files must be ≥ the pre-move baseline (record the baseline in the wave's first PR).

| Target | Prerequisite artifacts — named, not counted | Wave |
|---|---|---|
| **AccountsManager** | BUILT: `AccountsManagerLaunchSnapshotTests` (slim-vs-full hydration, CP-D1); disk-cache **TTL** across `AccountsManagerCacheTests` / `AccountsManagerCacheReadTests` / `AccountRegistryCacheSeamTests`; `Decomp/AccountsManagerAuthDocContractTests` (auth-doc → `AccountStateStore`); `Decomp/AccountsManagerCurrentAccountSwitchContractTests` (publication order). **REMAINS:** crawl-lifecycle join seams — `AccountsManagerCatalogLoadJoinTests` is the sleep-free pattern, but `AccountsManagerCancellationTests` and `CatalogCrawlSchedulerTests` still use `Task.sleep`/`sleep`, which this row's own de-flake requirement excludes; and disk-cache **corruption** (no test drives a corrupt/truncated cache file) | 3a |
| **MyBooksDownloadCenter** | **ALL BUILT** — nothing here to build. `Decomp/BackgroundReconciliationContractTests` pins INV-4 on the pure `DownloadReconciliation` engine and routes INV-6 → `DownloadTransferRetryTests`, INV-7 → `BackgroundSessionRoutingTests`. Throttling/disk-budget: `DownloadThrottlingServiceTests`, `Decomp/DownloadThrottlingContractTests`, `DiskBudgetManagerTests`, `DownloadFreeSpaceExhaustionTests`, `MyBooksDownloadCenterEvictionTests`. PP-4114 mid-flight-drop: `MyBooksDownloadCenterOfflineTests`. DRM dispatch: `Decomp/RightsManagementDispatchContractTests` pins that `RightsManagementDispatcher` routes each rights-management kind to exactly one handler. No test spies `FulfillmentHandling` *(not built)*, because the protocol does not exist | 3b |
| **BorrowOperation** | Nothing new — `BorrowOperationContractTests`, `BorrowReducerContractTests`, `BorrowReducerCoreContractTests` all present with committed snapshots. Suites re-run green post-move (snapshot byte-equal) | 3b |
| **TPPSignInBusinessLogic** | BUILT: `Decomp/TPPSignInBusinessLogicCharacterizationTests`, `Decomp/TPPSignInCapabilitiesCharacterizationTests`, and the token-error pack `Decomp/TPPSignInFlowCharacterizationTests`. **`AuthReducer` is already integrated** — `TPPSignInBusinessLogic.authState` is the documented single source of truth, driven by 13 `dispatch(_:)` sites across 4 files, with every legacy `@objc` property computed from it. The "integration parity tests (reducer output == legacy state machine)" this row used to demand are **not buildable as specified**: there is no separate legacy machine left to compare against, so such a test would assert a value against itself. **REMAINS:** the flip-clause half of the mutation bar (measured 90.0% on decided cmp/bool/retval, not 100%), and the SAML cookie duplication in `TPPSignInBusinessLogic`: `cookies` duplicates `samlHelper.cookies`, both written by `LegacySAMLAuthContext.handleSAMLRedirect` | 4 |
| **BookDetailViewModel** | **ALL BUILT**, wave merged 2026-09-30 (`461dd6a55`): metadata-hydration via `ViewModels/BookDetailMetadataHydrationTests` + `Decomp/BookDetailMetadataHydrationGuardTests` + `Decomp/BookDetailMetadataMergeContractTests`; related-books via `Decomp/RelatedBooksServiceTests`; open-routing decision table via `Decomp/BookDetailOpenRoutingDecisionTableTests` + `Decomp/BookOpenRouterTests`, asserted over every `TPPBookContentType` case | 5 |
| **AudiobookSessionManager** | BUILT, wave merged 2026-09-30 (`d09ef5c49`): `Decomp/AudiobookPositionResolverDecisionTableTests` (PP-4542 cells); `Decomp/AudiobookReadinessPlaybackContractTests` (F-011); TOC-normalizer units as `AudiobookChapterTOCNormalizationTests`, which live inside `AudiobookSessionManagerTests.swift` — a filename search for them finds nothing. **REMAINS:** the full session-state contract. `Decomp/AudiobookSessionPresenterLifecycleContractTests` pins `bind → present` and `teardown → dismiss` and says in its own header that it covers only the reachable subset; toolkit-manager `bind/play/teardown` ordering is not yet pinned | 6 |

Each wave's PR carries (a) the §3a cluster table row, (b) the required test list above, (c) the CI gate definition. Test work can run **ahead** of extraction waves in parallel (tests against current code are wave-independent) — the sign-in characterization pack in particular should start immediately, since it gates Wave 4 and depends on nothing.

---

## 6. Risks & honest caveats

1. **Money-path exposure is concentrated in Wave 3b and Wave 4.** Borrow/download/DRM-fulfillment and sign-in are where a regression costs users access. Mitigations are structural (contract snapshots byte-equal across the move; mutation kill-rate ratchet; independent review by two reviewers on those waves) — but the honest statement is that moving 2,000+ LOC of fulfillment plumbing is never risk-free, and the wave should land early in a release cycle, never near a cut.
2. **CI is the only full build gate for DRM.** There is no local DRM build; `@Sendable`/isolation ripples from package extraction can surface only in CI (documented prior incident: completion-param Sendable ripple). Budget for CI-round-trip iteration on every extraction PR; keep PRs small enough that a red CI bisects trivially. The noDRM target additionally isn't in CI — build-green ≠ launch-green there; sim-launch spot-checks after waves that touch linking.
3. **Package extraction changes access control, not just location.** Everything moved needs `public`/`package` annotations and loses `@testable` visibility from PalaceTests unless tests move too or surfaces widen deliberately. This is real per-wave engineering, and it is also the point — the narrowed surface is the architecture. Watch for the ObjC constraint specifically: `@objc` types (TPPSignInBusinessLogic facade, legacy OPDS parsing) cannot move into Swift-only packages; shells stay behind.
4. **Swift 6 strict concurrency compounds the churn.** New packages inherit the v6-mode convention (per existing manifests); code that was tolerated in the app target's mode may need real isolation fixes when moved. Treat each move as move+annotate, and use the known traps list (off-main @MainActor closures, `#filePath`) for Swift 6 test infrastructure.
5. **Dependency-graph measurement caveats.** Edge inference is name-based; one confirmed invented edge (TriageBotUI↔Palace) means other low-confidence edges may exist, and cycle-count gates must run on import-verified edges or carry confidence weighting (Wave 0 item). Also "hotspots" = fan-in×churn, not complexity — high fan-in on Layer-0 packages is *desired*; the gate must not punish it.
6. **The systemic test-pollution debt intersects Wave 3a.** The AccountsManager background-crawl is the documented root of much of the flake pollution; the decomposition is the durable fix but also destabilizes the fragile drain/reset choreography in `AppContainer._resetForTesting` mid-wave. The wave's PRs must include updating the reset seams in the same PRs, and full-suite (not subset) verification per CLAUDE.md is non-negotiable there.
7. **Two cycles end gate-enforced, not compiler-enforced, in the medium term:** Book↔CatalogUI's view-navigation back-edge (both sides remain app-target Presentation) and anything else Presentation-internal. Compiler enforcement for those arrives only if/when the UI itself is packaged — out of scope here; the layer check is the enforcement in the interim. Similarly `PalaceAudiobookSession` *(not built)* is conditional on the toolkit (§3a-1); its decomposition happens regardless, its compile-enforcement may lag.
8. **Timeline realism.** This is about a quarter of engineering time, longer in calendar time if release cycles interleave (release-freeze windows exclude Waves 3b/4 landings). The ratchet (Wave 0) is what makes a long effort survivable: even if later waves slip, the problem stops compounding — the 19-day +1,400-LOC accretion trend is the strongest argument that Wave 0 lands this week regardless of everything else.

<!-- anchors
type: AccountsManager AuthDocumentLoader AccountRegistryLoader AccountCredentialResolver AccountRegistryStore AccountRegistryCaching DiskAccountRegistryCache CrawlState AccountNetworking AccountStateStore TPPSettings FeatureFlagProviding ErrorReporting LogArchiveExporting TPPCirculationAnalytics DeviceContext TPPBook TPPBookState TPPBookRegistry AccountScopeProviding ReturnReducer RedirectPolicy UserRetryTracker LoanEvictionPolicy DownloadAccountScopeProviding DownloadCredentialsProviding MyBooksDownloadCenter MyBooksDownloadCenterProviding BorrowOperation TPPSignInBusinessLogic AuthReducer BookOpenRouter BookMetadataService RelatedBooksService BookDetailViewModel AudiobookSessionManager AudiobookPositionResolver PlaybackReadinessGate ChapterTOCNormalizer AudiobookPlaybackRecoveryReducer RemoteConfigProviding ProcessServices AppContainerOwnedServices
member: TPPSignInBusinessLogic.authState
test: TPPBookRegistryMutationContractTests TPPBookRegistrySyncContractTests TPPBookRegistryFacadeContractTests BorrowOperationContractTests BookReturnServiceContractTests DownloadStartCoordinatorContractTests BackgroundReconciliationContractTests SignInRequestServiceCharacterizationTests AccountsManagerCacheReadTests
-->
