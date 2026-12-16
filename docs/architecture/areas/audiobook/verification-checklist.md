---
name: audiobook-verification-checklist
type: evolving
status: active
created: 2026-05-28
last_refresh: 2026-05-28
freshness_window: 180d
owners: [audiobook]
description: Per-area verification reference; refresh before changing this area
---


# Audiobook area — verification checklist

**Owner area:** `Palace/Audiobooks/`, `Palace/CarPlay/`, plus the audiobook-touching auth surface at `Palace/Audiobooks/AudiobookSessionManager.swift` (SAML re-auth boundary) and the submodule at `ios-audiobooktoolkit/` (PalaceAudiobookToolkit SPM consumer).

**Purpose:** the first deliverable of any non-trivial change in this area is *update this file*. Audiobook is the highest-churn area in the project — the toolkit submodule has shipped 25+ revisions with several revert cycles. Cross-vendor regressions are the dominant failure mode and they're invisible without a checklist that names every vendor × scenario.

**Last refresh:** 2026-05-28 (initial baseline).
**Refreshing architect:** sign and date the next-refresh row at the bottom of this file.

---

## 1. Call-site map (decision points across audiobook orchestration)

| File | Lines | What it does | Notes |
|------|-------|-------------|-------|
| `Palace/Audiobooks/AudiobookSessionManager.swift` | 274-292 | `openAudiobook(_:startPlaying:)` — entry point. Validates preconditions, supersedes prior loads via `loadGeneration`, runs `AudiobookLoader.load`. | Dual-channel error surface (`errorPublisher.send` + `return .failure`) is INTENTIONAL — CarPlay subscribes to publisher, in-app return checks Result. See trap 6. |
| `Palace/Audiobooks/AudiobookSessionManager.swift` | 305-365 | Load-completion continuation with `loadGeneration` supersession guard + SAML re-auth branch. | `continuation.resume(returning:)` is single-shot. Generation guard at 313 drops superseded completions. |
| `Palace/Audiobooks/AudiobookSessionManager.swift` | 931-948 | `shouldTriggerSAMLReauthForLoadFailure` / `shouldTriggerSAMLReauthForPlaybackFailure` — boundary predicates routing audiobook failures through `TPPReauthenticator`. | Migrated through AuthCoordinator wrapper in PR #1018; predicates kept as-is. |
| `Palace/Audiobooks/AudiobookSessionManager.swift` | 1111-1149 | `.playbackFailed` PlayerEvent handler — mid-playback errors. Records Crashlytics non-fatal, then SAML re-auth boundary, then `errorPublisher`. | PP-3703 (HelpSpot 17727) lives here. Cold-load failure branch at 1160 dismisses player UI rather than offering retry. |
| `Palace/Audiobooks/AudiobookLoader.swift` | 70 | `load(_:completion:)` — callback-shaped public entry. | Callback shape is deliberate — the loader fans out across vendor adapters and merges results; an `async` rewrite is a contract change. |
| `Palace/Audiobooks/AudiobookLoader.swift` | `AudiobookLoader.load` | `refreshTokenIfNeeded` → `resolveSource` → `build` → `finalizeBuild` pipeline. | Token refresh happens BEFORE manifest fetch; this is the path PP-4276 / PR #910 hardened. With an expired token, a book whose content is on the device (`AudiobookSessionManager.audiobookContentIsLocal`) opens without the refresh when the device is offline, or when the refresh fails because it cannot reach the server (`AudiobookLoader.isNoNetworkRefreshFailure`). A refused or server-failed refresh still stops the open. |
| `Palace/Audiobooks/AudiobookLoader.swift` | 386 | `makeProductionAdapters()` — assembles the vendor dispatch chain. | First-match-wins ordering. Adding a new vendor = new adapter + insert into this array. |
| `Palace/Audiobooks/Vendors/AudiobookVendorAdapter.swift` | 42, 50, 62 | `AudiobookVendorAdapter` protocol — `canHandle(_:) → resolveManifest(...)`. | Callback-shaped (NOT `async`) to match the loader's public surface. |
| `Palace/Audiobooks/Vendors/Adapters+Production.swift` | 27-89 | Production wiring: `OpenAccessAdapter`, `BearerTokenAdapter` (MIME-gated wrapper), `LCPAdapter`, `LocalFileAdapter`. | OpenAccessAdapter is the fallback in the chain — see PR #979 (audiobook vendor extraction). |
| `Palace/Audiobooks/PlaybackBootstrapper.swift` | 147, 181, 203, 243-432 | `ensureInitialized` (phone) / `ensureInitializedForCarPlay`, `configureAudioSession`, `setupRemoteCommands`, MPRemoteCommandCenter handlers. | Independent of UI lifecycle — must run regardless of which surface (phone, CarPlay, lock screen) triggers playback. |
| `Palace/Audiobooks/NowPlayingCoordinator.swift` | 126, 172, 188, 208, 226 | `updateNowPlaying`, `setPlaybackState`, `updatePlaybackRate`, `updateArtwork`, `clearNowPlaying`. | "ONLY class that should update Now Playing info" (header comment) — guards against race conditions across phone/CarPlay/lock-screen. |
| `Palace/Audiobooks/LCP/LCPAudiobooks.swift` | (verify per refresh) | `canOpenBook`, `hasLCPAcquisition` (recursive predicate). | Recursive walker landed via PR #972 (PP-4407). See trap 4 — Marketplace LCP MIME nesting. |
| `Palace/CarPlay/CarPlayTemplateNavigator.swift` | (verify per refresh) | Every CarPlay template operation (`setRootTemplate`, `pushTemplate`, `popTemplate`, `popToRootTemplate`, `presentTemplate`, `dismissTemplate`), always with a completion that logs failures (PP-5276). `CarPlayTemplateManager` and `CarPlaySceneDelegate` call only the navigator. | CarPlay raises `NSGenericException` when a failing operation has a nil completion. `CarPlayTemplateCompletionLintTests` fails on a direct call outside the navigator, or on a `completion: nil` under `Palace/CarPlay/`. |
| `Palace/CarPlay/CarPlayAudiobookBridge.swift` | (verify per refresh) | Forwards `AudiobookSessionManager.errorPublisher` AND result returns into CarPlay UI. | The bridge is where dual-channel errors get deduped in PR #968 (CarPlayTemplateManager's `isPresentingAlert` flag). |

---

## 2. Module ownership

| Module | Owner | Public surface (changes here are a contract break) |
|--------|-------|---------------------------------------------------------|
| `Palace/Audiobooks/` | Main target | `AudiobookSessionManager` (singleton-killed in PR #982), `AudiobookSessionManaging` protocol, `AudiobookSessionState` / `AudiobookSessionError` enums, `AudiobookLoader`, `AudiobookVendorAdapter` protocol, `PlaybackBootstrapper`, `NowPlayingCoordinator`, `AudiobookPositionPolicy`, `LCPAudiobooks` |
| `Palace/Audiobooks/Vendors/` | Main target | The 5 production adapters: `BearerTokenAdapter`, `LCPAdapter`, `LocalFileAdapter`, `OpenAccessAdapter`, plus the `Adapters+Production` wiring. Adding a vendor = new adapter + insert into `AudiobookLoader.makeProductionAdapters` chain. |
| `Palace/Audiobooks/Tracker/` | Main target | `AudiobookTimeTracker`, `AudiobookDataManager`, `AudiobookTimeEntry`, `DataManager`. `save(time:)` only queues the store write; at willTerminate the tracker saves, then calls `DataManager.flushPendingWrites(timeout:)` (1 s bound) so the last entry reaches disk. iPad-on-Mac exits in `applicationWillTerminate` before that notification. Position-write was unified to PalaceReadingPosition SPM in PR #980. |
| `Palace/CarPlay/` | Main target | `CarPlaySceneDelegate`, `CarPlayTemplateManager`, `CarPlayAudiobookBridge`, `CarPlayTemplateBuilder`, `CarPlayImageProvider`. iOS 26 requires non-nil completion on every state-mutating call (PR #968). |
| `ios-audiobooktoolkit/` (submodule → SPM `PalaceAudiobookToolkit`) | Upstream | `Player` protocol (async/await as of PR #177), `DefaultAudiobookManager`, `OpenAccessPlayer`, `LCPStreamingPlayer`, `OpenAccessTrack`. Cross-repo — every submodule bump is a cross-vendor regression risk (see trap 1). |

---

## 3. Vendor × scenario dispatch matrix

Verify before changing playback orchestration. Cross-vendor smoke tests live in `PalaceTests/Audiobooks/CrossVendorSmokeTests.swift` (4 vendor entries — LCP, BearerToken, OpenAccess, LocalFile).

| Vendor | First-open (cold) | Resume from pause | Network-loss mid-playback | CarPlay connect mid-playback | Background → foreground | Lock-screen controls |
|---|---|---|---|---|---|---|
| **Findaway / AudioEngine** | Player loads decrypted local manifest. F-046 (skip direction) + F-047 (TOC visibility) regression-prone. | Position restored from PalaceReadingPosition. | Local decode survives; no network needed post-license. | NowPlayingCoordinator hands off to CarPlay; PR #982 killed the singleton so explicit deps required. | OK if AVAudioSession survives backgrounding. | MPRemoteCommandCenter handlers in PlaybackBootstrapper.swift:279-432. |
| **OverDrive (OD)** | Manifest format quirks (F-053). Token refresh BEFORE open is mandatory — see `AudiobookLoader.refreshTokenIfNeeded` (a downloaded book offline is the one exception). 2.x regressed 25K Crashlytics non-fatals pre-fix. | Same as Findaway. | `x-overdrive-scope` + `x-overdrive-patron-authorization` headers required on 302 retry. | Same as Findaway. | OK. | OK. |
| **LCP (Marketplace)** | **F-011 / PP-4436 first-open hang** — engine doesn't start, nav-away-and-back fixes it. Suspect: PalaceAudiobookToolkit coordinator init race with PR #990 overhaul. | **HelpSpot 17964 — Carol mid-book resume failure** — broadened by E3-LCP-Resume row in regression matrix. | LCPStreamingPlayer.playCallback 30s timeout; **continuation-misuse crash on library-swap stress** — fixed via once-guard at LCP source + OpenAccessPlayer bridge (2026-05-26). | Same. | OK. | OK. |
| **OpenAccess (DPLA / no-DRM)** | Single-leg manifest fetch (no bearer dance). Fallback in the dispatch chain. | Same as Findaway. | **BiblioBoard cross-host token scoping bug** — bearer scoped to `manifest.originHost`, OPDS-for-Distributors splits manifest + media across hosts → 403 silent → lock-screen timer walks past playable range. | Same. | OK. | OK. |
| **BearerToken (BiblioBoard, two-leg manifest)** | MIME-gated wrapper around BearerTokenAdapter — only claims books where the acquisition chain MIME-matches. | Same. | Same BiblioBoard cross-host issue (see OpenAccess row). | Same. | OK. | OK. |
| **LocalFile (downloaded / sideloaded)** | Local manifest read; covers re-open after download completes. | Position from PalaceReadingPosition. | N/A. | Same. | OK. | OK. |

Additional scenario rows (apply to all vendors):

- **Audio-session interruption** (incoming phone call, Siri, other-app audio): MUST resume gracefully — see trap 7.
- **Bluetooth disconnect/reconnect**: F-060 regression-prone.
- **CarPlay SIGABRT path**: dual-channel error from AudiobookSessionManager + `completion: nil` on CPInterfaceController state-mutating call → NSException at CPInterfaceController.m:481 on iOS 26 (PR #968). Tests in `PalaceTests/CarPlay/`.

**F-011 / PP-4436 is the dominant 3.2.0 regression.** Cite explicitly in every audiobook PR until closed. Suspect surface: PR #990 touched AudiobookSessionManager + AudiobookLoader + NowPlayingCoordinator + PlaybackBootstrapper + AudiobookVendorAdapter against the new toolkit contract.

---

## 4. Acquisition-chain fixture catalog (subset)

For any predicate that asks "is this book an X audiobook?" — the chain MUST be walked recursively:

| Distributor | `defaultAcquisition.type` | Nesting depth to real type | Canonical fixture |
|---|---|---|---|
| Palace Marketplace LCP audiobook | `application/opds-publication+json` | 2 levels (`opds-publication → LCP license → audiobook+lcp`) | `Animal Farm` on Palace Marketplace. Recursive predicate `LCPAudiobooks.hasLCPAcquisition` landed PR #972. |
| Overdrive audiobook | varies | varies | `Catching Fire` on A1QA |
| Findaway / AudioEngine | varies | direct | Any Findaway-keyed title |
| OPDS-for-Distributors (BiblioBoard) | direct media URL | manifest + media on DIFFERENT hosts | BiblioBoard catalog titles; see trap 3. |
| Open access (DPLA) | direct | none | Any open-access audiobook |

**Recipe:** if a predicate is added, audit the chain — `OPDS2` nests arbitrarily; nothing caps it at 2. PP-4407 shipped a fix for the 2-level case; PP-4454 (PR #1008) ported the recursive predicate fix forward. Tests: `PalaceTests/Audiobook/AudiobookLoaderOPDSShapeMatrixTests.swift`, `LCPAcquisitionPredicateTests.swift`, `AudiobookLoaderPredicateTests.swift`.

---

## 5. Telemetry / observable surface points

| Surface point | File | Event / signal | Notes |
|---------------|------|---------|-------|
| Open audiobook | `AudiobookSessionManager.openAudiobook` | `Log.info` "Opening audiobook: '...' (id: ...)" + state transition `.idle → .loading` on `playbackStatePublisher` | Generation guard at 313 prevents superseded completions. |
| Load failure (cold) | `AudiobookSessionManager:326-330` | `errorPublisher.send(sessionError)` + `state = .error` + recordPlaybackFailure Crashlytics non-fatal | Cold-load failures dismiss player UI; no retry offer. |
| Playback failure (mid-stream) | `AudiobookSessionManager:1111-1149` | `Self.recordPlaybackFailure(error:position:bookId:)` → Crashlytics non-fatal (includes underlying error code, HTTP status, track URL, book id) | Replaces silent fall-through for 403 from BiblioBoard. |
| SAML re-auth boundary | `AudiobookSessionManager:336, 1128` | `Log.info` "SAML credentials stale ..." / "Bearer token refresh failed (session expired)" | PP-3703, HelpSpot 17727. |
| Now-playing UI updates | `NowPlayingCoordinator.applyUpdate` / `performUpdate` | MPNowPlayingInfoCenter updates; `checkForDryStream` watchdog | "ONLY class that should update Now Playing" — race-condition prevention. |
| Player events (toolkit upstream) | `PalaceAudiobookToolkit.Player` protocol | `playbackStarted` / `playbackStopped` / `playbackFailed` events | Async/await surface as of PR #177; bridge wraps in continuation with once-guard (LCP fix). |
| Position saves went dry (PP-4963) | `AudiobookPositionTraceRecorder.applicationDidBecomeActive` | `TPPErrorLogger` code **404** `audiobookPositionSaveDry` — metadata `drySeconds` / `applicationStateAtLastTick` / `tickGapCount` / `longestTickGapSeconds` / `clockRegressionCount` / `ticket` ONLY | Emits at most once per foreground return, and only for `.dry`. Two clocks: saves from `AudiobookBookmarkBusinessLogic`, liveness from `player.positionPublisher` (never `$currentLocation` — that carries the runloop timer under measurement). Key set pinned by `AudiobookPositionTraceReportTests`. **Reading rule: zero 404 events is not evidence that saves are healthy.** `.noPlayback`, `.playbackStale` and `.saving` return nil from `saveReportPayload`, so a recorder that was never wired, lost its `observe(player:)` call, or saw a suspended `positionPublisher` is silent in exactly the same way a healthy fleet is — and it is silent on 406 and 407 too, having no tick stream to find a gap in. Confirm liveness on a diagnostics-ON device before reading a null result. |
| Tick stream went quiet (PP-4963) | `AudiobookPositionTraceRecorder.applicationDidBecomeActive` | `TPPErrorLogger` code **406** `audiobookPositionTickGap` — the shared counters plus `gapSeconds` | Reported instead of `.saving` when a stretch was opened by a gap and has not saved since. A gap means the instrument went blind, not that the session was healthy: it is equally a pause and a suppressed delivery path, and the second is PP-4963's own hypothesis. The counters are what separates the two ACROSS the fleet — one session cannot. |
| Device clock stepped backwards (PP-4963) | `AudiobookPositionTraceRecorder.applicationDidBecomeActive` | `TPPErrorLogger` code **407** `audiobookPositionClockRegressed` — the shared counters plus `regressedBySeconds` | Every interval the policy computes is measured from the tick reference, so once that sits ahead of `now` none of them mean anything. A session that emits 407 is one whose other numbers should not be read. |
| Restored behind the last live position (PP-4963) | `AudiobookPositionTraceRecorder.evaluateRestoreGap`, called from `AudiobookSessionManager.issueFirstPlay` | `TPPErrorLogger` code **405** `audiobookPositionRestoreGap` — metadata `behindSeconds` / `ticket`, or `trackKeyLength` / `ticket` for an unresolvable marker | Observation only; never alters the restored position. Depends on the last-live marker, whose store is gated for READS as well as writes on `DebugSettings.isAudiobookPositionTraceEnabled` (default OFF) because a reading position is patron data persisted outside `TPPBookRegistry`'s deletion lifecycle. So in a default build this surface reports `.noMarker` and stays silent, and 405 speaks only from diagnostics-enabled builds. A track key is often the chapter title, so only its LENGTH travels. |
| Local position trace (PP-4963, opt-in) | `AudiobookPositionTraceRecorder.traceLine` → `AudiobookFileLogger` | per-book `[AUDIOPOS-TRACE]` lines: `save`, `live`, `verdict`, `restore`, `stretch boundary` | Writes on every save (~5s of playback) and every marker write (60s). Gated on `DebugSettings.isAudiobookPositionTraceEnabled`, default OFF; switching it off purges every marker. Never leaves the device unless the patron emails their logs. |
| Why playback stopped (PP-5801) | toolkit `PlaybackStopRecorder`, called from `OpenAccessPlayer` and `LCPStreamingPlayer` | one error-level `Playback stop: <cause>` line per cause: pause requested, audio route changed (port types only), interruption began, interruption ended without resume, end of the last track, player item failed (error domain and code), player unloaded, and "player stopped with no recorded cause" (LCP only, after a pause from playing or waiting holds 1 s with no cause recorded from 1 s before it) | Reaches the exported log through the toolkit log handler installed in `TPPAppDelegate` as `AudiobookToolkit` errors. Repeats of one cause within 1 s write once, because the audio-session observers are registered more than once per player. Lines carry no book, track address, URL or device name. A seek or queue rebuild on the LCP player that stays paused past 1 s also reads as "no recorded cause". |

---

## 6. Test surface

**Test files** (37 total across `PalaceTests/Audiobook/`, `PalaceTests/Audiobooks/`, `PalaceTests/CarPlay/` per `find ... | wc -l` on 2026-05-28):

`PalaceTests/Audiobook/` (36 files; main ones): AudiobookLoaderTests, AudiobookLoaderDispatchTests, AudiobookLoaderOPDSShapeMatrixTests, AudiobookLoaderPredicateTests, AudiobookSessionManagerTests, AudiobookPositionPolicyTests, AudiobookBookmarkBusinessLogicPositionWriteTests, AudiobookDataManagerSyncTests, AudiobookDataManagerModelsTests, AudiobookTimeEntryTests, AudiobookTrackerExtendedTests, AudiobookReliabilityTests, AudiobookIssueFixTests, AudiobookTOCTests, LCPAcquisitionPredicateTests + `Vendors/` subdir.

`PalaceTests/Audiobooks/` (14 files): AudiobookOpenStateRaceTests, AudiobookSessionManagerShutdownTests, AudiobookSessionStateTests, AudiobookLoadFailureSAMLReauthTests, AudiobookLoaderFinalizeBuildTests, AudiobookEventsTests, AudiobookTimeTrackerEdgeTests, AudioEngineWrapperTests, CrossVendorSmokeTests (4 vendor smoke tests — LCP, BearerToken, OpenAccess, LocalFile), NowPlayingCoordinatorTests, NowPlayingCoordinatorBackgroundTests, PlaybackBootstrapperTests, SAMLPlusBiblioBoardExpirationTests, TPPReturnPromptHelperTests + `Mocks/`.

`PalaceTests/CarPlay/` (2 files): CarPlayTests, CarPlayAuthHelperReadinessTests. Note: `CarPlayCrashRegressionTests` referenced in memory needs verification — search confirmed memory predates current tree.

Other audiobook-touching test files: `PalaceTests/AudiobookmarkTests.swift`, `AudiobookBookmarkBusinessLogicTests.swift`, `AudiobookPlaybackTests.swift`, `AudiobookTrackerTests.swift`, `LCP/LCPAudiobooksTests.swift`, `Logging/AudiobookFileLoggerTests.swift`, `Contract/AudiobookPositionAdapterContractTests.swift`, `Accessibility/AudiobookAccessibilityTests.swift`.

**Tests that test BEHAVIOR (must-survive any refactor):**
- `CrossVendorSmokeTests` — one smoke per vendor backend. Required by the toolkit-risk profile. Run on every audiobook PR.
- `AudiobookOpenStateRaceTests` — `loadGeneration` supersession contract.
- `AudiobookLoadFailureSAMLReauthTests` + `SAMLPlusBiblioBoardExpirationTests` — PP-3703 / HelpSpot 17727 boundary.
- `AudiobookPositionPolicyTests` + `Contract/AudiobookPositionAdapterContractTests` — position-write invariants (PalaceReadingPosition SPM contract).
- `LCPAcquisitionPredicateTests` + `AudiobookLoaderPredicateTests` + `OPDSShapeMatrixTests` — recursive MIME predicate (PP-4407 / PP-4454).
- `NowPlayingCoordinatorBackgroundTests` — backgrounding races.

**Tests that test IMPLEMENTATION (rewritable when underlying changes):**
- Tests asserting on specific call orders inside `AudiobookSessionManager` private methods (the contract is the dual-channel error surface + state-publisher transitions, not the internal sequencing).

**Sim-environment caveat:** none of these tests validate actual audio decode. The simulator plays a downloaded open-access track: `AudiobookPlayerSpeechTests` plays the fixture's silent track through the `journey_audiobook_playback` scenario and the position advances. Streamed, DRM and vendor audio are not covered there. Position-state drivers (skip ±30s, TOC seek, scrubber drag) are the appropriate UI-level checks on sim. Real-device runs required for decoder validation, audio-session interruption, background playback, and playback-rate audibility.

---

## 7. Known traps / anti-patterns (lessons from prior work)

1. **PalaceAudiobookToolkit submodule churn — 25+ revisions with revert cycles**. Findaway / OverDrive / LCP / open-access all share the same player infrastructure. Every audiobook PR — even single-vendor ones — must run `CrossVendorSmokeTests` and a manual smoke on the 4 backend types before merge. Specific historical regressions: 2.0.2→2.0.4 adaptive memory partial abandonment; 2.0.5→2.1.0 location race + concurrency crashes; 2.2.3→2.2.4 manifest fetch using wrong task type, skipping bearer dance — a contract violation that shipped to prod.
2. **LCP `play(at:)` continuation-misuse crash on library-swap stress** (2026-05-26 production crash, `lcp_player_continuation_misuse_2026_05_26.md`). `LCPStreamingPlayer.playCallback` 30s timeout DispatchWorkItem can fire before the underlying seek completes; both call the same completion handler. Once `OpenAccessPlayer.play(at:)` wraps in `withCheckedThrowingContinuation` (PR #177), the second resume traps. **Rule:** every `withCheckedContinuation` wrapping a multi-path callback needs a once-guard at the bridge (NSLock + `fired` flag, set under lock, fire outside lock). Fix the source AND guard the bridge. Audit every callback impl before wrapping in a continuation.
3. **BiblioBoard cross-host token scoping**. `OpenAccessTrack` scoped bearer to `manifest.originHost`. OPDS-for-Distributors puts manifest at `palaceproject.io` and chapter MP3s at the distributor CDN (`library.biblioboard.com`). Mismatch strips Authorization → 403 → `AVPlayerItem .failed` did NOT surface to `playbackStatePublisher` → lock-screen 2s timer walks past playable range with no error UI. **Rule:** auth scope must be "hosts CM authorizes me to talk to," not "the host this URL lives on." Applies to LCP license servers, OverDrive Marketplace, Findaway chunked downloads — every new vendor must answer the token-scoping question explicitly.
4. **Marketplace LCP MIME-nesting in acquisition chain** (PP-4407 / PP-4454). `canOpenBook` checked only `defaultAcquisition.type`, missed LCP MIME 2 levels deep in `indirectAcquisitions`. 639MB `.lcpa` ZIP saved as `.epub` → "Failed to parse local file as JSON." **Rule:** acquisition-chain predicates must be recursive by default. OPDS2 nests arbitrarily; nothing caps depth at 2. Audit any predicate that touches `defaultAcquisition.type` — almost always a bug; should walk the full `indirectAcquisitions` tree.
5. **Audio on the iOS sim is limited.** An open-access track served by the mock backend plays and the position advances (`AudiobookPlayerSpeechTests`, scenario `journey_audiobook_playback`; the mock answers byte ranges, without which AVFoundation stops with -11850). A track the simulator cannot fetch or decode leaves the position stuck while the icon shows playing. Drive position state via **skip ±30s / TOC seek / scrubber drag / bookmark navigation** — they exercise the same position-invariant code paths without the decoder. DRM activation, audio-session interruption, background playback, BT reconnect, and playback-rate audibility must be deferred to real device.
6. **CarPlay SIGABRT — dual-channel error + `completion: nil`** (PR #968, `carplay_crash_3_1_0_build_476.md`). Two compounding bugs: (a) `AudiobookSessionManager.openAudiobook` surfaces a single failure through `errorPublisher.send` AND `return .failure` (intentional — phone + CarPlay both need it), (b) every CarPlay state-mutating call (`presentTemplate`/`pushTemplate`/`popTemplate`/`popToRootTemplate`/`dismissTemplate`/`setRootTemplate`) used `completion: nil`. iOS 26 raises NSException at CPInterfaceController.m:481 when one of these calls fails with `completion: nil`. **Rule:** NEVER pass `completion: nil` to any CarPlay state-mutating call. Always provide `{ _, error in if let error = error { Log.warn(...) } }`. Dedup alerts via `interfaceController.presentedTemplate == nil` + local `isPresentingAlert` flag, reset in dismiss-via-OK AND `templateDidDisappear`. CarPlayCrashRegressionTests should enforce this with a globbed static scan (verify file exists in current tree).
7. **Audio-session interruption (phone call, Siri, other audio) must resume gracefully.** AVAudioSession.interruptionNotification fires on call-in/Siri/Music; the player MUST pause on `.began`; on `.ended`, `OpenAccessPlayer.handleAudioSessionInterruption` resumes when the options carry `.shouldResume` OR the player was playing when the interruption began (Siri and declined calls often omit `.shouldResume`). Regression-prone because sim can't reproduce — real-device only.
8. **`completion: nil` legacy paths still exist in CarPlay code.** `CarPlayTemplateManager.swift` lines 321, 448, 542, 560 still pass `completion: nil`. Verify on every refresh that these are not state-mutating-from-failure-prone-state paths (e.g., line 321 is `popToRootTemplate` in a guard-protected branch; line 542 is `pushTemplate` for chapter UI). If iOS bumps tighten the CPInterfaceController contract further, these need completion handlers too.

9. **Removing a blocking overlay is a change to everything it hid** (PP-5205, 2026-09-22). The full-screen "Downloading…" panel covered the player for several seconds after a chapter tap. Taking it away — correctly — exposed a chapter title that had been reading four seconds behind the timecodes printed on the same row, since before the panel existed. **Rule:** when a change makes part of the player visible that a blocking state previously covered, enumerate every value rendered in that area and name, per value, WHICH writer updates it and ON WHICH EVENT. A value whose only writer is an event stream the user's action suppresses is the defect; a seek pauses the player, and a pause is the absence of exactly the position stream most caches are written from.

10. **Two labels rendering one fact must share a writer, or the cached one must be written by the action too** (PP-5205). Chapter identity reaches the player row twice: the timecodes compute it live from the player's position (which prefers `queuedTrackPosition`, the optimistic seek target), while the title reads `AudiobookSessionManager.currentChapter`, a `@Published` cache written only from `handlePositionUpdate`. Both are individually correct; the bug is their RELATIVE latency. **Rule, and the diagnostic:** when a screen shows a stale value next to a fresh one, rank the readers of that fact by latency before reading any code — the split localises the producer in one step. `ChapterNavigationPolicy` (`Palace/Audiobooks/AudiobookPositionPolicy.swift`) now owns both halves: an explicit selection publishes immediately, and a content-keyed hold keeps an update for the track being left from flipping the label back during the fire-and-forget seek. Note that its `selectionNeedsImmediatePublish` deliberately DISAGREES with `ChapterChangeDetector` on same-track/different-title pairs — the reactive rule must stay quiet mid-track for anthologies, the explicit one must not.

11. **`LCPStreamingPlayer.playCallback` overrides the base seek path wholesale, so anything the base does there is silently absent for LCP** (PP-5205). `OpenAccessPlayer.playCallback` sets `queuedTrackPosition` (`:270`) precisely so `currentTrackPosition` can report where the patron is GOING; the LCP override replaced the method and never did, so for LCP every position-derived label fell through to `avQueuePlayer.currentItem` — the previous track. **Rule:** when auditing an LCP playback defect, diff the override against `OpenAccessPlayer`'s method before theorising. The same override is also where the loading state is decided, and gating it on `!isSeekWithinSameTrack` alone announced a download for a chapter already fully on disk; locality (`LCPTrack.hasLocalFiles()` minus `forceStreamingTrackKeys`), not track identity, is the question that path must ask.

12. **`.onChange` does not fire for the value a view is BORN with** (PP-5205). Centralising the player's load-timeout arming onto `.onChange(of: loadingOverlayCurrentState)` removed the `.onAppear` that armed it, and a cold open is born in `.skeleton` with no transition into it — so the 30s timer never armed and `.loadError`, which carries the only Retry button, was unreachable for the whole session. **Rule:** when a refactor centralises a lifecycle side effect, name every hook the old code ran from and say what fires the new one at BIRTH. `.onChange`, `.onReceive` and `.task(id:)` all answer "no" for the initial value; `.onAppear` and `.task` answer "yes". A pure rule plus a lifecycle hook is TWO things, and moving where the rule is consulted re-verifies neither.

13. **An override that replaces a base method wholesale drops the state that method maintained** (PP-5205). This happened twice to ONE property in one changeset: `LCPStreamingPlayer.playCallback` first never set `queuedTrackPosition` (so every label showed the previous track), then set it without clearing on a same-track seek (so the reported AND SAVED position froze — lost progress, lost bookmarks). Mutation is structurally blind: a property that is never assigned has no line to flip. **Rule:** diff the override against the base method and account for every instance property the base assigns. `scripts/check-override-drops-base-state.py` now does exactly that and is wired into `verify-pr.sh` — but it catches "never assigned", NOT "set without a matching clear", so it is a floor and not the answer. Where the state has a lifecycle, funnel the clear through a single exit rather than patching the exits you can see.

14. **Name the value the CONSUMER branches on before writing a predicate about it** (PP-5205). One guard on the LCP local-seek path was keyed three times and was wrong three times: `hasLocalFiles()` where `buildPlayerItem` gates on `assetFileStatus()`; playback state where the question was queue state; queue CONTENTS where the question was whether NAVIGATION landed — and the rebuild inserts the target item first, so that was already true before the seek ran. Every one compiles, reads true about the system, and answers a question one step away from the one the caller acts on. **Rule:** before writing a predicate that gates a user-visible outcome, name the exact value the consumer branches on, confirm you are reading THAT value rather than a neighbour usually equal to it, and write down a case where the two disagree. If you cannot construct one, you have not found the consumer. **Prefer a shape that cannot be wrong over a predicate that has to be right** — `OpenAccessPlayer.waitForItemReady` (:816-846) answers "did this item become usable" via `item.observe(\.status)` and cancels in the observer, so it is pause-independent by construction rather than by a condition someone has to get right. **And stop at two:** a second consecutive wrong keying on the same guard is evidence about the method, not the guard. Revert and file (PP-5213) rather than iterate on a release candidate.

15. **`LCPStreamingPlayer.playCallback` has NO direct test coverage, and the suite's green does not say otherwise.** The only tests are in `LCPStreamingPlayerAsyncContractTests`, whose stub OVERRIDES `playCallback` — so the routing tests never execute it. In PP-5205 that method took four of six toolkit commits and produced three of the ticket's regressions; its entire verification was reading. **Rule:** a change to that method is reviewed by reading and by device, and must say so rather than citing a toolkit suite tally. Building a `Player` harness that can drive `playCallback` deterministically is the standing gap.

---

## 8. Pre-change checklist

Before any non-trivial change in this area:

1. **Refresh sections 1-3** — confirm call-site map, module ownership, vendor × scenario matrix are still accurate. Add new vendors / scenarios; mark removed ones.
2. **Re-check toolkit submodule SHA** — `git submodule status ios-audiobooktoolkit`. If it moved since last refresh, the matrix in section 3 needs a cross-vendor re-validation. The toolkit is the most regression-prone dependency in the project.
3. **Re-run cross-vendor smoke test inventory** — `grep "func testSmoke_" PalaceTests/Audiobooks/CrossVendorSmokeTests.swift | wc -l` — should be ≥ 4 (LCP, BearerToken, OpenAccess, LocalFile). If a vendor was added without a smoke test, that's the first gap to close.
4. **Re-grep `completion: nil` in CarPlay** — `grep -rn "completion: nil" Palace/CarPlay/` — every match needs justification per trap 6 + 8.
5. **Re-check F-011 / PP-4436 status** — confirm first-open hang is still open or marked closed. If still open, every PR touching `AudiobookSessionManager` / `AudiobookLoader` / `PlaybackBootstrapper` / `NowPlayingCoordinator` must explicitly state whether it affects the suspected race window.
6. **Re-check critical-path tests pass against current develop BEFORE the change starts** — `CrossVendorSmokeTests`, `AudiobookOpenStateRaceTests`, `AudiobookLoadFailureSAMLReauthTests`, `LCPAcquisitionPredicateTests`. Regressions found after the change then become attributable.
7. **Update Section 9 (refresh history)** with date + your initials.

---

## 9. Refresh history

| Date | Refreshed by | Notes |
|------|-------------|-------|
| 2026-12-11 | PP-5801 (stop-reason lines) | §5 gains the `Playback stop:` device-log line. Trap 7 corrected: the resume on `.ended` also happens when the player was playing at `.began`, not only on `.shouldResume`. |
| 2026-09-28 | PP-4963 (position trace) | §5 gains the five position-trace surface points — codes 404/406/407 ungated, 405 and the local file trace gated on the developer switch — including the reading rule that zero 404 events is not evidence saves are healthy. |
| 2026-09-22 | PP-5205 rounds 3-5 | Added traps 14-15: name the value the consumer branches on before writing a predicate about it, and stop iterating at two wrong keyings; `playCallback` has no direct coverage so its suite tally means nothing. |
| 2026-09-22 | PP-5205 round 2 (reviewer blocks) | Added traps 12-13 from two independent review findings on the same changeset: `.onChange` has no birth fire; an override drops base-method state. |
| 2026-09-22 | PP-5205 (chapter-seek overlay + label latency) | Added traps 9-11: overlay removal exposes what it covered; two readers of one fact must not disagree on latency; `LCPStreamingPlayer.playCallback` diverges from the base seek path. Sections 1-3 NOT re-derived this pass — this refresh is scoped to section 7. |
| 2026-05-28 | PR #1019 (initial baseline) | Initial baseline derived from earlier audiobook fixes (3.2.0 first-open hang, LCP player continuation misuse, the 3.1.0 CarPlay crash, toolkit risk, BiblioBoard cross-host token scoping, simulator audio limits, Marketplace LCP MIME nesting) + regression matrix E3-* / B6 / X2 rows + `git log --oneline origin/develop -- Palace/Audiobooks/`. UNKNOWN items called out for follow-up: existence of `PalaceTests/CarPlay/CarPlayCrashRegressionTests`, current state of F-011 / PP-4436, exact line ranges in `LCPAudiobooks.swift` + `CarPlayAudiobookBridge.swift`. |

---

**This file is owned by the audiobook area.** If you change anything in the modules listed in Section 2, update the relevant section here before you commit. The Definition of Done (CLAUDE.md) treats out-of-date area checklists as scope debt. Audiobook regressions in this codebase are cross-vendor by default — when one player path breaks, the others are also at risk. The whole point of this checklist is that it's faster to refresh than to re-derive from a cold start.
