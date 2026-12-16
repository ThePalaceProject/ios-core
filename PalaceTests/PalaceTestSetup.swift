import Foundation
import XCTest
@testable import Palace

/// Process-wide test bootstrap. Loaded via `NSPrincipalClass=PalaceTestSetup`
/// in `PalaceTests/Info.plist` at bundle-load time, BEFORE any XCTestCase
/// runs. Responsibilities:
///  1. Register `NoNetworkURLProtocol` (existing behaviour — preserved).
///  2. Install `PalaceSingletonResetObserver` on the shared
///     `XCTestObservationCenter` — the observer resets registered
///     singletons in `testCaseDidFinish(_:)`.
///  3. Register the built-in resetter list into
///     `SingletonResetRegistry.shared`.
///
/// Adding a new singleton resetter at runtime: call
/// `SingletonResetRegistry.shared.register(_:resetter:)` from a custom
/// XCTestCase `setUp` (or from another bootstrap-time hook). The
/// registry is process-wide; the new resetter fires after every
/// subsequent test in the run.
@objc(PalaceTestSetup)
class PalaceTestSetup: NSObject {
    private static let bootstrapLock = NSLock()

    /// Strong reference to the observer. XCTest holds it weakly; without
    /// our retain, ARC drops the observer immediately after
    /// `addTestObserver(_:)` returns and `testCaseDidFinish(_:)` never
    /// fires. This `static var` retain is load-bearing.
    private static let _observer = LockIsolated<PalaceSingletonResetObserver?>(nil)

    /// What this device held for the LCP-streaming override before the run
    /// pinned it, so `testBundleDidFinish` can put it back. `nil` means there
    /// was no override, and restoring that removes the key rather than
    /// writing a value the device never had.
    static let streamingOverrideAtLaunch = LockIsolated<Bool?>(nil)
    private static var observer: PalaceSingletonResetObserver? {
        get { _observer.value }
        set { _observer.value = newValue }
    }

    /// The auditor every test's requests go through: the one the
    /// host app installed at launch, so launch requests count too. Built here
    /// only if the app did not install one.
    static let egressAuditor: EgressAuditor = MainActor.assumeIsolated {
        let auditor = EgressAuditURLProtocol.auditor ?? EgressAuditor(knownAccounts: { [] })
        auditor.setAllowance({ EgressAuditAllowlist.allows($0) },
                             isWarnOnly: { EgressGatePolicy.isWarnOnly($0) })
        auditor.beginRun()
        EgressAuditing.install(auditor)
        return auditor
    }

    /// Held because XCTest holds observers weakly.
    private static let egressGate = EgressAuditBundleObserver()

    private static func installEgressAudit() {
        _ = egressAuditor
        XCTestObservationCenter.shared.addTestObserver(egressGate)
    }

    override init() {
        super.init()
        _ = Self.bootstrap()
    }

    /// Idempotent. Safe to call from a custom test entry point or a unit
    /// test that needs to verify bootstrap state. Real entry is the
    /// principal-class `init()` above.
    ///
    /// A repeat call still re-registers the built-in resetters (registration is
    /// idempotent by name), so a test that emptied the registry can restore
    /// them by calling this — which is what several tearDowns already do.
    @discardableResult
    static func bootstrap() -> PalaceSingletonResetObserver {
        bootstrapLock.lock()
        defer { bootstrapLock.unlock() }
        if let existing = observer {
            registerBuiltInResetters()
            return existing
        }

        NoNetworkURLProtocol.enable()

        // #3 hermeticity: `NoNetworkURLProtocol.enable()` (above) registers the
        // stub for `URLSession.shared`, but the SHARED `TPPNetworkExecutor` builds
        // its own `URLSession(configuration:)`, which consults only
        // `config.protocolClasses` — so `AccountsManager.fallbackDirectRefresh`
        // (and any executor GET) would escape to the real
        // `registry.palaceproject.io` in tests. Install the stub onto the
        // executor's config via AppContainer's non-DEBUG test seam.
        AppContainer.testExecutorProtocolClasses = [NoNetworkURLProtocol.self]

        // Pin `deferInitialLoadCatalogsForTesting` to `true` before any test
        // can lazy-trigger `AppContainer.production()`. Otherwise the first
        // cached container's `AccountsManager.init` background `loadCatalogs`
        // writes the bundled registry to `accounts_catalog_<hash>.json`,
        // overwriting a fixture seed a wiring test later writes to the same
        // hash, so `account(currentUUID)` returns nil mid-test. Tests that
        // need the background load (e.g. `AppContainerResetTests`) flip the
        // flag back to `false` in their own setUp.
        #if DEBUG
        AccountsManager.deferInitialLoadCatalogsForTesting = true
        #endif

        // Pin the LCP-audiobook-streaming flag for the whole test run.
        // MyBooksDownloadCenter / LCPFulfillmentHandler / AudiobookSessionManager
        // default their streaming provider to `RemoteFeatureFlags.shared`, whose
        // value in the test host is otherwise non-deterministic (FirebaseManager
        // state + prior-run `.standard` residue) — which flaked the download-first
        // reconcile / fulfillment tests on unlucky shuffles. Streaming tests inject
        // their own provider (bypassing `.shared`) and are unaffected. Re-pinned
        // after every test by the registered resetter below.
        //
        // The value comes from `PALACE_TEST_LCP_STREAMING` (`on`|`off`, default
        // `off`). Production runs the flag ON; CI runs the flag consumers' suites a
        // second time with `on` so an ON-only regression is not hidden by the pin.
        // Read BEFORE the first pin, so the run can put the device back when
        // the bundle finishes: on a simulator `.standard` is the Palace app's
        // own container, and a pin left behind decides the flag for whoever
        // drives that device next.
        streamingOverrideAtLaunch.value = LCPStreamingTestPin.currentOverride(in: .standard)
        LCPStreamingTestPin.apply(LCPStreamingTestPin.selected, to: .standard)

        let obs = PalaceSingletonResetObserver()
        XCTestObservationCenter.shared.addTestObserver(obs)
        observer = obs

        installEgressAudit()

        registerBuiltInResetters()

        // #3 (cont.): the host Palace app has ALREADY built the cached
        // `AppContainer` (and its network executor) during app launch — which
        // happened BEFORE this test-bundle principal class loaded and set
        // `testExecutorProtocolClasses` above. So that launch-built executor does
        // NOT have NoNetworkURLProtocol installed; without a rebuild, the FIRST
        // test in any run (which has no prior `_resetForTesting` to rebuild the
        // graph) would use it and escape to the real network. Rebuild the cached
        // graph now, with the seam set, so EVERY test (including the first) gets
        // an executor routed through the stub. Subsequent per-test
        // `_resetForTesting` calls keep it. Runs on the main thread (principal
        // class load). NON-#if-DEBUG on purpose: the test build uses a config
        // WITHOUT `DEBUG` defined (PalaceTests' `SWIFT_ACTIVE_COMPILATION_CONDITIONS`
        // is `LCP FEATURE_OVERDRIVE`), so a `#if DEBUG` guard here would compile
        // out and skip the rebuild — measured: the executor then keeps the
        // launch-built session with no stub. `_rebuildCachedForTestProtocols()`
        // is a plain internal seam (no #if DEBUG), reachable via @testable import.
        AppContainer._rebuildCachedForTestProtocols()

        // Off unless the run asks for a test-impact map. Last, so the bundle
        // setup above is in the launch record, not the first class's.
        CoverageMapObserver.install()

        return obs
    }

    /// Built-in resetter list. Idempotent: every entry is registered by name,
    /// so calling this again overwrites in place and never reorders. The
    /// observer calls it at every test boundary, which is what keeps a test
    /// that empties the registry from disabling cleanup for the rest of the
    /// process. Order matters: AppContainer is rebuilt
    /// FIRST so subsequent resetters see a clean graph; the static
    /// resetters then clear residue that may have been written via
    /// direct singleton mutation in the just-finished test.
    ///
    /// The registration closure references `AppContainer._resetForTesting()`
    /// at the body, NOT at registration time — so as long as the symbol
    /// exists when the bundle loads (which is also when the closure
    /// would first run), the registry resolves. The `#if DEBUG` guard
    /// matches the symbol's own gate.
    static func registerBuiltInResetters() {
        let registry = SingletonResetRegistry.shared

        // Purge the on-disk catalog/auth caches after EVERY test — not just
        // `PalaceWiringTestCase` subclasses (which do their own purge). A test that
        // flips `deferInitialLoadCatalogsForTesting` back to `false` (e.g.
        // AppContainerResetTests) lets the background `loadCatalogs` write the
        // ~1142-account bundled catalog to `accounts_catalog_<hash>.json`. If that
        // file survives the boundary, the NEXT test's `preloadAccountsFromDiskCacheSync`
        // parses all 1142 under CPU starvation, holding the `accountSetsLock` barrier
        // long enough to hang a later `performRead` (`account(uuid:)`) to the 120s
        // execution allowance — the AccountsManager-suite lock-jam flakes that hit
        // even Accounts-unrelated PRs. Registered FIRST so the stale file is gone
        // before `AppContainer._resetForTesting` recreates + preloads. Mirrors the
        // prefix list `AccountsManager.clearCache()` uses at runtime.
        registry.register("AccountsDiskCache.purge") {
            let prefixes = [
                "library_list_", "accounts_catalog_", "accounts_catalog_metadata_",
                "authentication_document_", "crawl_state_",
            ]
            let fm = FileManager.default
            guard let appSupport = try? fm.url(for: .applicationSupportDirectory,
                                               in: .userDomainMask,
                                               appropriateFor: nil, create: false),
                  let files = try? fm.contentsOfDirectory(at: appSupport,
                                                          includingPropertiesForKeys: nil)
            else { return }
            for file in files where prefixes.contains(where: { file.lastPathComponent.hasPrefix($0) }) {
                try? fm.removeItem(at: file)
            }
        }

        // Sign-out tests that do not inject a ledger record failed Adobe
        // releases in the standard defaults; a later sign-in or activation test
        // for the same mock library would then see an extra release call.
        registry.register("AdobePendingReleaseLedger.standard") {
            UserDefaults.standard.removeObject(forKey: AdobePendingReleaseLedger.defaultsKey)
        }

        // Sign-out tests that do not inject a ledger may keep an offline
        // library logout in the standard store; a later test would send it.
        registry.register("PendingLibraryLogoutLedger.standard") {
            KeychainPendingLibraryLogoutStore().save(nil)
        }

        registry.register("AppContainer._resetForTesting") {
            #if DEBUG
            // `AppContainer._resetForTesting()` is `@MainActor`-isolated, so
            // hop synchronously via `MainActor.assumeIsolated` — the
            // observer's `testCaseDidFinish(_:)` already runs on the main
            // thread (XCTest dispatches it there), so the assumption is sound.
            MainActor.assumeIsolated {
                AppContainer._resetForTesting()
            }
            #endif
        }

        // Drain EVERY live AccountsManager's background work at the boundary —
        // not just the shared one AppContainer recreates. The root of the
        // order-dependent Accounts-suite flakes is a pending `DispatchQueue.main.async`
        // auth-doc drive (from `preloadAccountsFromDiskCacheSync`'s deferred
        // `driveCurrentAccountAuthDocIfNeeded()`) enqueued at EVERY AccountsManager
        // init — including foreign instances built by test helpers. It is NOT a
        // Task, so `cancelBackgroundWork()` can't stop it; left un-flushed it fires
        // on a later runloop turn INSIDE the next test and writes a fixture library
        // UUID's `.detailsLoading`/`.detailsFailed` into it. `cancelAndDrainBackgroundWork`
        // (invoked per live instance by `_drainAllLiveInstancesForTesting`) PUMPS
        // the main run loop (bounded) so every such pending hop fires NOW, inside
        // the boundary — after `AppContainer._resetForTesting` above (so the
        // just-recreated shared instance is included) and BEFORE the store reset
        // below (so any flushed late-write is then wiped). This is the missing wire:
        // the drain existed but ran only in one bespoke test, never per-boundary.
        registry.register("AccountsManager._drainAllLiveInstancesForTesting") {
            #if DEBUG
            AccountsManager._drainAllLiveInstancesForTesting()
            #endif
        }

        registry.register("AccountStateStore.shared._resetAllForTesting") {
            AccountStateStore.shared._resetAllForTesting()
        }

        registry.register("TPPUserAccountMock.resetShared") {
            TPPUserAccountMock.resetShared()
        }

        registry.register("HTTPStubURLProtocol.removeAllHandlers") {
            HTTPStubURLProtocol.removeAllHandlers()
        }

        // An egress test that aborts before tearDown would leave the recorder
        // injected into every session configuration.
        registry.register("EgressRecorder.resetForTesting") {
            EgressRecorder.resetForTesting()
        }

        // A test that swaps in its own auditor and aborts before tearDown
        // would leave the rest of the run unchecked.
        registry.register("EgressAuditURLProtocol.restore") {
            EgressAuditURLProtocol.auditor = PalaceTestSetup.egressAuditor
        }

        registry.register("URLSession._resetStubbedSession") {
            URLSession._resetStubbedSession()
        }

        // Restore ImageCache.shared's processing queue after every test.
        // ImageCacheContinuationTests suspends the shared queue; without this
        // fallback a mid-suspend abort would leave it suspended and hang every
        // later getAsync — a whole-suite test-isolation hazard.
        registry.register("ImageCache._resetForTesting") {
            ImageCache.shared._resetForTesting()
        }

        // Clear the process-global MockBackend config after every test.
        // `MockBackendTestHelper.activate(...)` sets these statics in setUp
        // and clears them in the test's own tearDown; a test that aborts
        // before tearDown leaks an `activeScenario`, and `canInit(with:)`
        // (gated on `activeScenario != nil`) then intercepts EVERY later
        // request — serving fixtures / canned 401s and corrupting
        // network-dependent tests. This is the un-reset twin of the
        // registered `HTTPStubURLProtocol.removeAllHandlers`. Pure,
        // synchronous clear (no `MockBackendService.shared.deactivate()`,
        // which would recreate the session on the MainActor).
        //
        // NOT `#if DEBUG`-gated: the PalaceTests target does not define
        // DEBUG (its compilation conditions are "LCP FEATURE_OVERDRIVE").
        // The protocol's `#if DEBUG` gate is on the *Palace* module, which
        // the test bundle links via `@testable import Palace` after Palace
        // is built in Debug — so these statics are always visible here.
        // `MockBackendTestHelper` already references them unconditionally.
        registry.register("MockBackendURLProtocol._resetForTesting") {
            MockBackendURLProtocol.activeScenario = nil
            MockBackendURLProtocol.scopedHost = nil
            MockBackendURLProtocol.fixtureDirectoryPath = nil
            MockBackendURLProtocol.fixtureBundle = .main
        }

        // Clear the process-global Chaos fault plan after every test. A
        // ChaosURLProtocol test that aborts before tearDown leaves a leaked
        // `_plan`, which then faults later requests. `reset()` is a fast,
        // synchronous clear that also invalidates any leaked chaos sessions.
        registry.register("ChaosURLProtocol.reset") {
            ChaosURLProtocol.reset()
        }

        // Re-pin the LCP-audiobook-streaming flag to the selected value
        // after every test, so a test that flips it (e.g. the DeveloperSettings
        // toggle) cannot leak into the next test's default streaming providers.
        // See the bootstrap-time pin above for the rationale.
        registry.register("RemoteFeatureFlags.lcpStreamingOverride.pin") {
            LCPStreamingTestPin.apply(LCPStreamingTestPin.selected, to: .standard)
        }
    }
}

// MARK: - PalaceSingletonResetObserver

/// `XCTestObservation` that invokes every entry in
/// `SingletonResetRegistry.shared` after each test, plus audits
/// `NotificationCenter.default` observer-count drift.
///
/// Hook points used:
///  - `testCaseWillStart(_:)`: samples current observer count.
///  - `testCaseDidFinish(_:)`: invokes registry; resamples observer
///    count; if delta > 0 emits an `XCTContext.runActivity` warning so
///    the test report carries the residue evidence.
///
/// The observer is held strongly by `PalaceTestSetup.observer` because
/// XCTest retains test observers only weakly.
class PalaceSingletonResetObserver: NSObject, XCTestObservation {
    /// Baseline NotificationCenter observer count sampled at
    /// `testCaseWillStart`. The audit compares against this on
    /// `testCaseDidFinish`. Best-effort — if the runtime-private API
    /// isn't reachable, this is nil and the audit is silently skipped.
    private var preCount: Int?

    /// Last computed `post - pre` delta. Exposed for the observation
    /// tests; the regular reset path does NOT depend on this value.
    /// Nil if the audit was skipped (regex parse returned nil for either
    /// sample).
    internal var lastObservedDeltaForTesting: Int?

    /// The run is over, so stop imposing its flag choice on this device and delete the
    /// empty preference files its throwaway suites left.
    func testBundleDidFinish(_ testBundle: Bundle) {
        // MISSING-001-OK: XCTestObservation callback, not a test method.
        LCPStreamingTestPin.restore(PalaceTestSetup.streamingOverrideAtLaunch.value, to: .standard)
        let clock = ContinuousClock()
        var deleted = 0
        let duration = clock.measure { deleted = LeftoverTestDefaultsSweep.run() }
        print("Deleted \(deleted) empty test preference files in \(duration)")
    }

    func testCaseWillStart(_ testCase: XCTestCase) {
        // MISSING-001-OK: XCTestObservation callback, not a test method.
        preCount = Self.sampleObserverCount()
        // Pin the LCP-streaming flag at the start of every test as well as in the
        // after-each-test resetter, so the value a test starts with does not
        // depend on what ran at the previous boundary (e.g. a later-registered
        // resetter, or a registry a suite emptied mid-test).
        LCPStreamingTestPin.apply(LCPStreamingTestPin.selected, to: .standard)
    }

    func testCaseDidFinish(_ testCase: XCTestCase) {
        // Diagnostic breadcrumb (NOT a gate): if a test left the suite
        // non-quiescent, name it loudly in the run log BEFORE the reset below
        // scrubs the evidence. This is intentionally NOT an enforcement point —
        // `XCTestCase.record(_:)` from testCaseDidFinish is empirically inert
        // (it does not fail an already-finished test; verified by the WS-0
        // synthetic-polluter wiring proof), and a non-failing "gate" is the
        // canonical inert-gate anti-pattern this codebase has been burned by.
        // The REAL, deterministic enforcement lives in
        // `PalaceTestCase.tearDownWithError` (runtime XCTFail, order-independent)
        // plus `RuntimeQuiescenceLintTests` (structural — forces any test that
        // sets the defer flag false onto a quiescence-gated base). This line
        // only helps a human reading CI logs spot a polluter that somehow
        // slipped both — it claims nothing it cannot deliver.
        for violation in RuntimeQuiescenceAuditor.auditLiveState() {
            NSLog("[WS0-QUIESCENCE-DIAG] %@ left the suite non-quiescent [%@] — see PalaceTestCase / RuntimeQuiescenceLintTests for the enforcing gates.",
                  testCase.name, violation.invariant)
        }

        // WS-0 pool-responsiveness DIAGNOSTIC (warn-only, NOT a gate yet).
        // Measures, off the cooperative pool, how long it takes the pool to
        // schedule a high-priority probe Task right after this test. A free
        // pool answers in <5ms; a pool saturated by a prior test's leaked
        // blocking/un-drained Tasks answers slowly or times out — the
        // accumulation pool-starvation class (class 4) that reds CI on unlucky
        // shuffles. Logging EVERY test's latency lets the analysis find the
        // ONSET of the latency climb (closer to the actual leaker than the
        // eventual hung victim). Captured BEFORE invokeAll() so it reflects the
        // state THIS test left. The probe adds a single Task — it does not
        // perturb the pool it measures. Promotion to a hard PalaceTestCase
        // tearDown gate happens only after this confirms no false positives.
        let poolProbe = Self.measureCooperativePoolProbe(budget: 2.0)
        if !poolProbe.completed || poolProbe.latencyMs >= 20 {
            NSLog("[WS0-POOL-DIAG] %@ pool-probe latencyMs=%d completed=%@",
                  testCase.name, poolProbe.latencyMs, poolProbe.completed ? "true" : "false")
        }

        // Re-assert the built-ins before running them. Suites that observe the
        // registry in isolation empty it, and a tearDown that tries to restore
        // it can be skipped by a failure. Without this, one such test turns off
        // every built-in cleanup for the rest of the test process.
        PalaceTestSetup.registerBuiltInResetters()
        SingletonResetRegistry.shared.invokeAll()

        guard let pre = preCount, let post = Self.sampleObserverCount() else {
            preCount = nil
            lastObservedDeltaForTesting = nil
            return
        }
        preCount = nil
        let delta = post - pre
        lastObservedDeltaForTesting = delta
        if delta > 0 {
            // Swift 6: capture the name (Sendable String) so the runActivity
            // closure doesn't send the non-Sendable `testCase` across a boundary.
            let testCaseName = testCase.name
            XCTContext.runActivity(named: "NotificationCenter observer leak (\(delta) net adds)") { activity in
                let attachment = XCTAttachment(string:
                    "Test \(testCaseName) added \(delta) NotificationCenter.default observer(s) without paired remove. " +
                    "Pre=\(pre), Post=\(post). Route through an injected NotificationCenter or call " +
                    "removeObserver in tearDown."
                )
                activity.add(attachment)
            }
        }
    }

    /// WS-0 pool-responsiveness probe. Measures, from the MAIN thread, how long
    /// the cooperative thread pool takes to schedule a high-priority probe Task.
    ///
    /// `XCTWaiter().wait` blocks the MAIN thread (not a pool worker), so if the
    /// pool has any free thread the probe Task runs and we get the latency; if
    /// the pool is fully saturated by leaked blocking Tasks the probe never runs
    /// and we time out at `budget`. One probe Task adds negligible pressure — it
    /// does not perturb what it measures. Returns whether the probe completed
    /// and its latency in milliseconds (== budget on timeout).
    static func measureCooperativePoolProbe(budget: TimeInterval) -> (completed: Bool, latencyMs: Int) {
        let start = DispatchTime.now()
        let probe = XCTestExpectation(description: "WS0 cooperative-pool probe")
        Task.detached(priority: .high) { probe.fulfill() }
        let result = XCTWaiter().wait(for: [probe], timeout: budget)
        let elapsedNs = DispatchTime.now().uptimeNanoseconds &- start.uptimeNanoseconds
        return (result == .completed, Int(elapsedNs / 1_000_000))
    }

    /// Returns the current observer count from `NotificationCenter.default`
    /// when reachable. Best-effort — returns nil if the runtime-private
    /// API is unavailable. Audit-only — used for delta warnings here and by
    /// `PalaceTestCase`'s per-test observer-leak gate (warn-only until the
    /// false-positive audit clears promotion to a hard XCTFail).
    static func sampleObserverCount() -> Int? {
        // The implementation uses a `debugDescription` parse — the
        // `debugDescription` of NSNotificationCenter contains a line of
        // the form `<NSNotificationCenter: 0x...> observers: <N>` on
        // current Apple platforms. If the parse fails we return nil and
        // skip the audit for that test.
        let desc = (NotificationCenter.default as NSObject).debugDescription
        guard let regex = Self.observerCountRegex else { return nil }
        let nsRange = NSRange(desc.startIndex..., in: desc)
        if let match = regex.firstMatch(in: desc, range: nsRange),
           let range = Range(match.range(at: 1), in: desc),
           let n = Int(desc[range]) {
            return n
        }
        return nil
    }

    private static let observerCountRegex: NSRegularExpression? = {
        return try? NSRegularExpression(pattern: #"observers:\s*(\d+)"#)
    }()
}

// MARK: - LCPStreamingTestPin

/// Selects the value `PalaceTestSetup` pins `lcp_audiobook_streaming_enabled`
/// to, from the `PALACE_TEST_LCP_STREAMING` environment variable.
///
/// `xcodebuild` forwards it to the test host when set with the runner prefix:
/// `TEST_RUNNER_PALACE_TEST_LCP_STREAMING=on xcodebuild test …`.
enum LCPStreamingTestPin {
    static let environmentKey = "PALACE_TEST_LCP_STREAMING"

    /// `nil` (unset) selects off. Anything other than `on`/`off` returns `nil`,
    /// so a misspelt value cannot quietly run an ON leg with the flag off.
    static func parse(_ raw: String?) -> Bool? {
        guard let raw else { return false }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "on": return true
        case "off": return false
        default: return nil
        }
    }

    /// Read once per process. An unrecognised value stops the run at bootstrap
    /// rather than testing the wrong flag state.
    static let selected: Bool = {
        let raw = ProcessInfo.processInfo.environment[environmentKey]
        guard let value = parse(raw) else {
            fatalError("\(environmentKey) must be 'on' or 'off' (got '\(raw ?? "")')")
        }
        return value
    }()

    static func apply(_ enabled: Bool, to defaults: UserDefaults) {
        defaults.set(enabled, forKey: RemoteFeatureFlags.lcpAudiobookStreamingLocalOverrideKey)
    }

    /// Whatever `defaults` holds for the override right now — `nil` when the
    /// key is absent, which is a different state from `false` and has to stay
    /// that way through a restore.
    static func currentOverride(in defaults: UserDefaults) -> Bool? {
        defaults.object(forKey: RemoteFeatureFlags.lcpAudiobookStreamingLocalOverrideKey) as? Bool
    }

    /// Put `original` back, removing the key when there was none.
    ///
    /// On a simulator, `.standard` for the test host IS the Palace app's own
    /// container, so an override left behind pins the APP — every later
    /// simdrive session or manual pass on that device silently exercises the
    /// path the tests chose rather than the one patrons get. Found on
    /// 2026-10-21, when a regression simulator still read
    /// `lcpAudiobookStreamingLocalOverride = false` hours after the run that
    /// wrote it, while production serves that flag ON at 100%.
    static func restore(_ original: Bool?, to defaults: UserDefaults) {
        if let original {
            defaults.set(original, forKey: RemoteFeatureFlags.lcpAudiobookStreamingLocalOverrideKey)
        } else {
            defaults.removeObject(forKey: RemoteFeatureFlags.lcpAudiobookStreamingLocalOverrideKey)
        }
    }
}
