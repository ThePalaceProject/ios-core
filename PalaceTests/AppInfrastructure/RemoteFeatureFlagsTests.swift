//
//  RemoteFeatureFlagsTests.swift
//  PalaceTests
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
import os
@testable import Palace

@MainActor
final class RemoteFeatureFlagsTests: XCTestCase {

    override func tearDown() {
        super.tearDown()
    }

    // MARK: - Shared Instance

    func testShared_isNotNil() {
        XCTAssertNotNil(RemoteFeatureFlags.shared)
        // Singleton identity: accessing shared twice must return the same object
        XCTAssertTrue(RemoteFeatureFlags.shared === RemoteFeatureFlags.shared,
                      "RemoteFeatureFlags.shared must always return the same instance")
    }

    func testShared_returnsSameInstance() {
        let a = RemoteFeatureFlags.shared
        let b = RemoteFeatureFlags.shared
        XCTAssertTrue(a === b)
        // Both references must agree on the same CarPlay cached value
        XCTAssertEqual(a.isCarPlayEnabledCached, b.isCarPlayEnabledCached,
                       "Both references to shared must return the same cached feature flag values")
    }

    // MARK: - Feature Flag Enum

    func testFeatureFlag_allCases_haveNonEmptyRawValues() {
        let flags: [RemoteFeatureFlags.FeatureFlag] = [
            .enhancedErrorLogging,
            .enhancedErrorLoggingDeviceSpecific,
            .downloadRetryEnabled,
            .circuitBreakerEnabled,
            .carPlayEnabled
        ]

        for flag in flags {
            XCTAssertFalse(flag.rawValue.isEmpty, "\(flag) should have a non-empty raw value")
        }
    }

    func testFeatureFlag_defaultValues_areDefined() {
        let flags: [RemoteFeatureFlags.FeatureFlag] = [
            .enhancedErrorLogging,
            .enhancedErrorLoggingDeviceSpecific,
            .downloadRetryEnabled,
            .circuitBreakerEnabled,
            .carPlayEnabled
        ]

        // All flags should have a default value and their raw values must be non-empty
        for flag in flags {
            let defaultValue = flag.defaultValue
            // Default values are Booleans — verify they're deterministic (calling twice same result)
            XCTAssertEqual(defaultValue, flag.defaultValue,
                           "\(flag).defaultValue must be deterministic across calls")
            XCTAssertFalse(flag.rawValue.isEmpty, "\(flag) must have a non-empty raw value")
        }
    }

    // MARK: - Feature Checks (Without Firebase)

    func testIsFeatureEnabled_withoutFirebase_returnsDefault() {
        // Without Firebase initialized, should return the default value
        let featureFlags = RemoteFeatureFlags.shared

        // In unit tests (no Firebase), isFeatureEnabled must equal the flag's defaultValue
        let enhancedLogging = featureFlags.isFeatureEnabled(.enhancedErrorLogging)
        let downloadRetry = featureFlags.isFeatureEnabled(.downloadRetryEnabled)

        XCTAssertEqual(enhancedLogging, RemoteFeatureFlags.FeatureFlag.enhancedErrorLogging.defaultValue,
                       "Without Firebase, isFeatureEnabled must equal the flag's defaultValue")
        XCTAssertEqual(downloadRetry, RemoteFeatureFlags.FeatureFlag.downloadRetryEnabled.defaultValue,
                       "Without Firebase, downloadRetry must equal the flag's defaultValue")
    }

    // MARK: - LCP audiobook streaming

    /// The in-app fallback has to agree with the shipped rollout. Remote Config
    /// carries this at 100%, so a `false` fallback meant every environment
    /// Firebase does not reach — a simulator, CI, this test bundle, the first
    /// launch before Remote Config answers — exercised download-first while
    /// every patron streamed, and a regression pass on such a build would
    /// qualify a path nobody is on.
    func testLCPAudiobookStreaming_defaultMatchesTheProductionRollout() {
        XCTAssertTrue(RemoteFeatureFlags.FeatureFlag.lcpAudiobookStreamingEnabled.defaultValue,
                      "Remote Config has LCP audiobook streaming at 100%; an unconfigured "
                      + "environment must resolve the same way patrons do")
    }

    /// The dev-menu override is the seam QA uses to reach the download-first
    /// path, and it must still win over the new default in both directions.
    func testLCPAudiobookStreaming_localOverrideStillWinsBothWays() {
        let defaults = Self.testUserDefaults()
        let flags = RemoteFeatureFlags(defaults: defaults)

        defaults.set(false, forKey: RemoteFeatureFlags.lcpAudiobookStreamingLocalOverrideKey)
        XCTAssertFalse(flags.isLCPAudiobookStreamingEnabled,
                       "an override of false must still reach the download-first path")

        defaults.set(true, forKey: RemoteFeatureFlags.lcpAudiobookStreamingLocalOverrideKey)
        XCTAssertTrue(flags.isLCPAudiobookStreamingEnabled)

        defaults.removeObject(forKey: RemoteFeatureFlags.lcpAudiobookStreamingLocalOverrideKey)
        XCTAssertTrue(flags.isLCPAudiobookStreamingEnabled,
                      "with no override the flag falls through to the default, which is now ON")
    }

    // MARK: - CarPlay

    func testIsCarPlayEnabledCached_returnsBool() {
        // Should not crash, return a real Bool, and be idempotent
        let enabled = RemoteFeatureFlags.shared.isCarPlayEnabledCached
        XCTAssertNotNil(enabled as Bool?, "isCarPlayEnabledCached must return a non-nil Bool")
        // Without Firebase in tests, the cached value must equal the feature flag default
        let defaultValue = RemoteFeatureFlags.FeatureFlag.carPlayEnabled.defaultValue
        XCTAssertEqual(enabled, defaultValue,
                       "In a test environment without Firebase, isCarPlayEnabledCached must equal the default value")
    }

    // MARK: - Device Info

    func testGetDeviceInfo_returnsNonEmptyDict() {
        let info = RemoteFeatureFlags.shared.getDeviceInfo()
        XCTAssertFalse(info.isEmpty, "Device info should not be empty")
        // All keys in the device info dict must be non-empty strings
        XCTAssertTrue(info.keys.allSatisfy { !$0.isEmpty },
                      "All device info keys must be non-empty strings")
    }

    func testGetDeviceInfo_containsVersionInfo() {
        let info = RemoteFeatureFlags.shared.getDeviceInfo()

        // Should contain some version-related info
        let hasVersion = info.keys.contains(where: { $0.lowercased().contains("version") || $0.lowercased().contains("model") || $0.lowercased().contains("device") })
        XCTAssertTrue(hasVersion, "Device info should contain version/model info")
        // Device info must be deterministic (calling twice must produce same keys)
        let info2 = RemoteFeatureFlags.shared.getDeviceInfo()
        XCTAssertEqual(Set(info.keys), Set(info2.keys),
                       "getDeviceInfo() must return the same set of keys across calls")
    }

    // The `reset_account_enabled` flag (HelpSpot 17716) was retired
    // when the account reset became a permanent Developer Settings feature
    // (init_401f1be1) — the flag, its accessor, and override key were removed,
    // so the tests that pinned them were removed with it.

    // MARK: - Fetch

    func testFetchIfNeeded_doesNotCrash() async {
        // Without Firebase, should gracefully handle and leave flags in a consistent state
        let flagsBefore = RemoteFeatureFlags.shared.isFeatureEnabled(.enhancedErrorLogging)
        await RemoteFeatureFlags.shared.fetchIfNeeded()
        // Flags must remain accessible and return consistent values after fetch
        let flagsAfter = RemoteFeatureFlags.shared.isFeatureEnabled(.enhancedErrorLogging)
        // In unit tests (no Firebase), values must be identical before and after the no-op fetch
        XCTAssertEqual(flagsBefore, flagsAfter,
                       "fetchIfNeeded() must not change flag values in a test environment without Firebase")
    }

    // MARK: - FirebaseManager.withTimeout (bounds the remote-config fetch hang)

    /// `withTimeout` must bound an operation that would otherwise hang
    /// indefinitely — this is what stops `fetchIfNeeded()` from hanging the
    /// caller (dead network in production / unconfigured Firebase in tests).
    /// A regression that removed the timeout race would let this run for the
    /// full inner 10s "hang" (or forever), so the elapsed-time assertion fails.
    // MARK: - End of a fetch

    /// The launch path learns the flag from this post, so a real attempt must post exactly once.
    func testRunExclusiveFetch_AfterARealAttempt_PostsFetchDidFinishOnce() async {
        let center = NotificationCenter()
        let posts = PostCounter(center: center)
        let lock = OSAllocatedUnfairLock(initialState: false)

        let result = await FirebaseManager.runExclusiveFetch(isFetching: lock, notificationCenter: center) { true }

        XCTAssertTrue(result)
        XCTAssertEqual(posts.count, 1)
        XCTAssertFalse(lock.withLock { $0 }, "the in-flight mark is cleared for the next fetch")
    }

    /// A call skipped while another fetch runs must not announce an end that has not happened.
    func testRunExclusiveFetch_WhileAFetchIsInFlight_SkipsAndPostsNothing() async {
        let center = NotificationCenter()
        let posts = PostCounter(center: center)
        let lock = OSAllocatedUnfairLock(initialState: true)
        let attempts = OSAllocatedUnfairLock(initialState: 0)

        let result = await FirebaseManager.runExclusiveFetch(isFetching: lock, notificationCenter: center) {
            attempts.withLock { $0 += 1 }
            return true
        }

        XCTAssertFalse(result)
        XCTAssertEqual(attempts.withLock { $0 }, 0)
        XCTAssertEqual(posts.count, 0)
    }

    /// Posts arrive synchronously on the posting thread, so no lock is needed.
    private final class PostCounter: @unchecked Sendable {
        private(set) var count = 0
        private var token: NSObjectProtocol?
        init(center: NotificationCenter) {
            token = center.addObserver(forName: .remoteConfigFetchDidFinish, object: nil, queue: nil) { [weak self] _ in
                self?.count += 1
            }
        }
    }

    func testWithTimeout_boundsAHangingOperation() async {
        let start = Date()
        do {
            _ = try await FirebaseManager.withTimeout(seconds: 0.2) { () async throws -> Bool in
                // Simulate a fetch that never completes within the bound.
                try await Task.sleep(nanoseconds: 10_000_000_000) // 10s
                return true
            }
            XCTFail("withTimeout must throw when the operation exceeds the bound")
        } catch is FirebaseManager.RemoteConfigFetchTimeout {
            // The bound this assertion must discriminate is the INNER hang (10s),
            // not a wall-clock ideal. 2.0s was tight enough to fail on a loaded
            // runner: measured 2026-09-11, this family produced one 4.851s
            // sample against a 0.217s median — 22x — and reddened a PR whose
            // diff contained no Swift at all.
            //
            // 8.0s still fails a regression that lets the inner sleep run to
            // completion, which is the only thing this can usefully detect, and
            // it no longer measures the machine. The tight bound is kept as an
            // opt-in below rather than deleted — it is the more sensitive
            // instrument, it just cannot gate CI.
            let elapsed = Date().timeIntervalSince(start)
            XCTAssertLessThan(elapsed, 8.0,
                              "withTimeout(0.2s) must return before the inner 10s sleep completes, got \(elapsed)s")
            assertPromptlyBounded(elapsed, label: "cancellable hang")
        } catch {
            XCTFail("Expected RemoteConfigFetchTimeout, got \(type(of: error)): \(error)")
        }
    }

    /// The case the `Task.sleep` test above CANNOT reproduce: `Task.sleep` honors
    /// cancellation, so a task-group `withTimeout` unblocks when it cancels the
    /// child. The real Firebase `fetchAndActivate()` ignores cancellation — and a
    /// task-group implementation re-awaits that child at scope exit, so the bound
    /// silently fails to fire (the 120s `testFetchIfNeeded_doesNotCrash` hang).
    /// This drives an operation that never completes AND ignores cancellation:
    /// `withTimeout` must still return promptly on the timeout, orphaning it.
    func testWithTimeout_boundsANonCancellableHangingOperation() async {
        let start = Date()
        do {
            _ = try await FirebaseManager.withTimeout(seconds: 0.2) { () async throws -> Bool in
                // Never resumes, and does not observe cancellation — mirrors the
                // non-cancellable Firebase fetch.
                await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
                return true
            }
            XCTFail("withTimeout must throw when a non-cancellable operation exceeds the bound")
        } catch is FirebaseManager.RemoteConfigFetchTimeout {
            // Reaching this catch is itself the proof. The inner operation never
            // resumes and ignores cancellation, so a task-group implementation
            // that re-awaited its child at scope exit would hang here forever
            // rather than throw — the 120s hang this test was written for. The
            // elapsed figure adds only "promptly", which is a property of the
            // machine as much as of the code, so it is reported rather than
            // gated at CI-hostile tightness.
            let elapsed = Date().timeIntervalSince(start)
            XCTAssertLessThan(elapsed, 8.0,
                              "withTimeout must orphan a NON-cancellable hang and return, got \(elapsed)s")
            assertPromptlyBounded(elapsed, label: "non-cancellable hang")
        } catch {
            XCTFail("Expected RemoteConfigFetchTimeout, got \(type(of: error)): \(error)")
        }
    }

    /// A fast operation must return its value, NOT be falsely timed out.
    func testWithTimeout_returnsResultOfFastOperation() async throws {
        let value = try await FirebaseManager.withTimeout(seconds: 5.0) { () async throws -> Int in
            42
        }
        XCTAssertEqual(value, 42, "withTimeout must return the operation's result when it completes within the bound")
    }

    // MARK: - In-App Playback Navigation (Firebase-gated, default OFF)
    //
    // The in-app playback-nav feature is OFF by default and enabled via
    // Firebase Remote Config (the team turns it on — globally or via a staged
    // rollout — without shipping a build). Precedence: local dev override
    // (QA) > Firebase Remote Config (registered default false).

    /// Pins the Remote Config side so a test asserts the CODE's behaviour rather
    /// than whatever flag state the machine happens to hold. Before this seam
    /// existed, a flag getter falling through its local override read
    /// `FirebaseManager.shared`, which no test could reach — so "defaults off"
    /// was really "this machine never fetched Remote Config".
    private struct StubRemoteConfig: RemoteConfigProviding {
        var bools: [FirebaseManager.RemoteConfigKey: Bool] = [:]
        var doubles: [FirebaseManager.RemoteConfigKey: Double] = [:]
        /// Raw strings for keys whose value came from the server. Every other
        /// key reads as a registered default or a static zero, as Firebase
        /// reports them.
        var remoteStrings: [FirebaseManager.RemoteConfigKey: String] = [:]
        var enhancedLogging = false

        func fetchAndActivateRemoteConfig() async -> Bool { true }
        func getBoolValue(forKey key: FirebaseManager.RemoteConfigKey,
                          checkingDeviceSpecific: Bool) -> Bool {
            bools[key] ?? false
        }
        func getDoubleValue(forKey key: FirebaseManager.RemoteConfigKey) -> Double {
            doubles[key] ?? 0
        }
        func remoteStringValue(forKey key: FirebaseManager.RemoteConfigKey) -> String? {
            remoteStrings[key]
        }
        func isEnhancedLoggingEnabled() -> Bool { enhancedLogging }
        func getDeviceInfo() -> [String: String] { [:] }
        func setUserPropertiesForTargeting() {}
    }

    /// `remote` defaults to an all-false stub, which is the posture the existing
    /// callers assumed — but now it is PINNED by the test rather than inherited
    /// from the machine.
    ///
    /// Fresh, isolated UserDefaults suite so the local-override key can't bleed
    /// across tests or into `.standard`.
    private func makeInAppNavFlags(
        remote: StubRemoteConfig = StubRemoteConfig()
    ) -> (flags: RemoteFeatureFlags, suite: UserDefaults, name: String) {
        let name = "test.inAppPlaybackNav.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        return (RemoteFeatureFlags(defaults: suite, remoteConfig: remote), suite, name)
    }

    /// No local override, Remote Config says OFF: the feature is OFF.
    ///
    /// This assertion used to depend on ambient state. The test pinned
    /// the override in a throwaway suite, then the getter read
    /// `FirebaseManager.shared` — so it passed on CI's fresh simulators (which
    /// never fetch) and failed on any machine that had run the app since
    /// `in_app_playback_nav_enabled` was switched on. The Remote Config value is
    /// now pinned, so this asserts the code rather than the machine.
    func testInAppPlaybackNav_noOverride_remoteOff_isOff() {
        let (flags, suite, name) = makeInAppNavFlags(
            remote: StubRemoteConfig(bools: [.inAppPlaybackNavEnabled: false])
        )
        defer { suite.removePersistentDomain(forName: name) }

        XCTAssertFalse(flags.isInAppPlaybackNavEnabled,
                       "Absent a local override, an OFF Remote Config value must read OFF")
        XCTAssertEqual(flags.isInAppPlaybackNavEnabled,
                       flags.isFeatureEnabled(.inAppPlaybackNavEnabled),
                       "Without a local override, the getter must reflect the Remote Config flag, not a constant")
    }

    /// No local override, Remote Config says ON: the feature is ON.
    ///
    /// This is the case the old test could not express at all — the rolled-out
    /// production posture. Without it, a getter hardcoded to `return false`
    /// would have passed the whole suite.
    func testInAppPlaybackNav_noOverride_remoteOn_isOn() {
        let (flags, suite, name) = makeInAppNavFlags(
            remote: StubRemoteConfig(bools: [.inAppPlaybackNavEnabled: true])
        )
        defer { suite.removePersistentDomain(forName: name) }

        XCTAssertTrue(flags.isInAppPlaybackNavEnabled,
                      "Absent a local override, an ON Remote Config value must read ON — this is the shipped rollout state")
    }

    /// A local override of `true` forces the feature ON regardless of the OFF
    /// default — QA/dev can preview the in-app player before the rollout.
    func testInAppPlaybackNav_localOverrideTrue_forcesOn() {
        let (flags, suite, name) = makeInAppNavFlags()
        defer { suite.removePersistentDomain(forName: name) }

        suite.set(true, forKey: RemoteFeatureFlags.inAppPlaybackNavLocalOverrideKey)
        XCTAssertTrue(flags.isInAppPlaybackNavEnabled,
                      "A local override of true must force the feature ON")
    }

    /// Remote OFF + local `false` → OFF. The other half of the enable-only
    /// contract for the playback nav, kept as a getter test so the pair matches
    /// the continuation-cards pair below. main carried this row as
    /// `testInAppPlaybackNav_localOverrideFalse_withRemoteOff_staysOff`; it is
    /// preserved here rather than left to the pure table alone.
    func testInAppPlaybackNav_remoteOff_localFalse_staysOff() {
        let (flags, suite, name) = makeInAppNavFlags(
            remote: StubRemoteConfig(bools: [.inAppPlaybackNavEnabled: false])
        )
        defer { suite.removePersistentDomain(forName: name) }

        suite.set(false, forKey: RemoteFeatureFlags.inAppPlaybackNavLocalOverrideKey)
        XCTAssertFalse(flags.isInAppPlaybackNavEnabled,
                       "Remote OFF + local false → OFF")
    }

    /// Remote ON + a STALE local `false` resolves ON. The local override can
    /// only ENABLE.
    ///
    /// This test asserted the opposite until the main->develop backfill. Both
    /// halves were right on their own branch: develop pinned the pre-existing
    /// contract, and main's `11b15e324` ("Firebase wins; the local override can
    /// only ENABLE", build 507) deliberately reversed it — a QA device holding a
    /// stale `false` silently opted itself out of the rollout and then read as
    /// "the rollout is broken". The production code shipped in 3.3.0 is
    /// `if remote { return true }`, so this is the contract.
    ///
    /// Worth keeping as a GETTER test rather than folding it into the pure
    /// precedence table below. main's note said this row was "unreachable
    /// through `isInAppPlaybackNavEnabled`" because the getter read
    /// `FirebaseManager.shared`, which a unit test cannot set true. Remote Config
    /// injection removed that limitation, so the row that actually matters is
    /// now exercised end-to-end instead of only as a pure function.
    func testInAppPlaybackNav_remoteOn_staleLocalFalse_staysOn() {
        let (flags, suite, name) = makeInAppNavFlags(
            remote: StubRemoteConfig(bools: [.inAppPlaybackNavEnabled: true])
        )
        defer { suite.removePersistentDomain(forName: name) }

        suite.set(false, forKey: RemoteFeatureFlags.inAppPlaybackNavLocalOverrideKey)
        XCTAssertTrue(flags.isInAppPlaybackNavEnabled,
                      "Remote ON + a stale local false must stay ON — a local opt-out must never silently remove a device from the rollout")
    }
    // MARK: - Precedence table (pure, exhaustive)
    //
    // Every cell of remote × local, asserted against the pure function.
    //
    // This block was written when the accessor read `FirebaseManager.shared`,
    // which a unit test cannot set to `true` — so the row that actually matters
    // (remote ON + a stale local `false`) was unreachable through
    // `isInAppPlaybackNavEnabled` and a pure function was the only way to reach
    // it. Remote Config injection removed that limitation, and that
    // row is now asserted through the real getter above as well. The table stays
    // because exhaustiveness over a 2x3 space is cheap and a getter test per
    // cell is not. Scenarios would leave the same hole the old contract hid
    // in: a QA device pinned `false` silently opted itself out of the rollout and
    // read as "the rollout is broken".
    //
    // Contract: Firebase ON wins outright; a local override can only ENABLE.

    func testResolveRemoteWinsOptIn_remoteOn_beatsEveryLocalValue() {
        XCTAssertTrue(RemoteFeatureFlags.resolveRemoteWinsOptIn(remote: true, localOverride: nil),
                      "remote ON + no override → ON")
        XCTAssertTrue(RemoteFeatureFlags.resolveRemoteWinsOptIn(remote: true, localOverride: true),
                      "remote ON + override true → ON")
        XCTAssertTrue(RemoteFeatureFlags.resolveRemoteWinsOptIn(remote: true, localOverride: false),
                      "remote ON + STALE override false → ON. A local opt-out must not silently remove a device from the rollout")
    }

    func testResolveRemoteWinsOptIn_remoteOff_localMayEnableOnly() {
        XCTAssertFalse(RemoteFeatureFlags.resolveRemoteWinsOptIn(remote: false, localOverride: nil),
                       "remote OFF + no override → OFF (the shipped default)")
        XCTAssertTrue(RemoteFeatureFlags.resolveRemoteWinsOptIn(remote: false, localOverride: true),
                      "remote OFF + override true → ON. QA can still preview ahead of the rollout")
        XCTAssertFalse(RemoteFeatureFlags.resolveRemoteWinsOptIn(remote: false, localOverride: false),
                       "remote OFF + override false → OFF")
    }



    /// The registered production default is OFF — pins the Firebase-gated
    /// posture so a regression to on-by-default is caught.
    func testInAppPlaybackNav_featureFlagDefault_isOff() {
        XCTAssertFalse(RemoteFeatureFlags.FeatureFlag.inAppPlaybackNavEnabled.defaultValue,
                       "in-app playback nav default must be OFF — Firebase Remote Config turns it on")
    }

    // MARK: - Continuation Cards (Firebase-gated, default OFF, independent flag)
    //
    // The Continue Reading/Listening hero rows are gated by their OWN flag,
    // split from in-app playback nav so the cards and the mini-player roll out
    // independently. Same posture: default OFF, Firebase enables, local override
    // wins.

    /// This test carried the SAME defect as the in-app-nav one and was
    /// passing only because `continuation_cards_enabled` has not been switched
    /// on yet — the identical failure waiting for its own rollout, not a
    /// different one. Remote Config is pinned now.
    func testContinuationCards_noOverride_remoteOff_isOff() {
        let (flags, suite, name) = makeInAppNavFlags(
            remote: StubRemoteConfig(bools: [.continuationCardsEnabled: false])
        )
        defer { suite.removePersistentDomain(forName: name) }

        XCTAssertFalse(flags.isContinuationCardsEnabled,
                       "Absent a local override, an OFF Remote Config value must read OFF")
        XCTAssertEqual(flags.isContinuationCardsEnabled,
                       flags.isFeatureEnabled(.continuationCardsEnabled),
                       "Without a local override, the getter must reflect the Remote Config flag, not a constant")
    }

    /// The rolled-out posture for the cards — previously inexpressible.
    func testContinuationCards_noOverride_remoteOn_isOn() {
        let (flags, suite, name) = makeInAppNavFlags(
            remote: StubRemoteConfig(bools: [.continuationCardsEnabled: true])
        )
        defer { suite.removePersistentDomain(forName: name) }

        XCTAssertTrue(flags.isContinuationCardsEnabled,
                      "Absent a local override, an ON Remote Config value must read ON")
    }

    /// The two flags were split so they roll out independently. Turning one on
    /// in Remote Config must not drag the other with it — a real risk, since
    /// both read the same provider through the same code path.
    func testContinuationCardsAndInAppNav_rollOutIndependently() {
        let (flags, suite, name) = makeInAppNavFlags(
            remote: StubRemoteConfig(bools: [.inAppPlaybackNavEnabled: true,
                                             .continuationCardsEnabled: false])
        )
        defer { suite.removePersistentDomain(forName: name) }

        XCTAssertTrue(flags.isInAppPlaybackNavEnabled,
                      "in-app nav ON must not be affected by the cards flag")
        XCTAssertFalse(flags.isContinuationCardsEnabled,
                       "cards OFF must survive in-app nav being ON — the flags were split to roll out independently")
    }

    func testContinuationCards_localOverrideTrue_forcesOn() {
        let (flags, suite, name) = makeInAppNavFlags()
        defer { suite.removePersistentDomain(forName: name) }

        suite.set(true, forKey: RemoteFeatureFlags.continuationCardsLocalOverrideKey)
        XCTAssertTrue(flags.isContinuationCardsEnabled,
                      "A local override of true must force the continuation cards ON")
    }

    /// Remote OFF + local `false` → OFF. This is the half the old name claimed
    /// in general ("forces OFF"), which held only because the default stub is
    /// all-false. Under the enable-only contract the override is not what
    /// decides this row; the remote value is. Named for the row it pins.
    func testContinuationCards_remoteOff_localFalse_staysOff() {
        let (flags, suite, name) = makeInAppNavFlags()
        defer { suite.removePersistentDomain(forName: name) }

        suite.set(false, forKey: RemoteFeatureFlags.continuationCardsLocalOverrideKey)
        XCTAssertFalse(flags.isContinuationCardsEnabled,
                       "Remote OFF + local false → OFF")
    }

    /// The continuation cards share `resolveRemoteWinsOptIn` with the playback
    /// nav, so they inherit enable-only too. Asserted separately because "both
    /// call the same helper" is a fact about today's code, not a contract — and
    /// this is the row a reader is most likely to assume still works the old way.
    func testContinuationCards_remoteOn_staleLocalFalse_staysOn() {
        let (flags, suite, name) = makeInAppNavFlags(
            remote: StubRemoteConfig(bools: [.continuationCardsEnabled: true])
        )
        defer { suite.removePersistentDomain(forName: name) }

        suite.set(false, forKey: RemoteFeatureFlags.continuationCardsLocalOverrideKey)
        XCTAssertTrue(flags.isContinuationCardsEnabled,
                      "Remote ON + a stale local false must stay ON, same as the playback nav")
    }

    func testContinuationCards_featureFlagDefault_isOff() {
        XCTAssertFalse(RemoteFeatureFlags.FeatureFlag.continuationCardsEnabled.defaultValue,
                       "continuation cards default must be OFF — Firebase Remote Config turns it on")
    }

    /// The split's core guarantee: the two flags are independent. Forcing the
    /// continuation cards ON while forcing in-app playback nav OFF (and vice
    /// versa) must be honored — one does not leak into the other, so a getter
    /// reading the wrong override key fails here.
    func testFlags_continuationAndInAppNav_areIndependent() {
        let (flags, suite, name) = makeInAppNavFlags()
        defer { suite.removePersistentDomain(forName: name) }

        suite.set(true, forKey: RemoteFeatureFlags.continuationCardsLocalOverrideKey)
        suite.set(false, forKey: RemoteFeatureFlags.inAppPlaybackNavLocalOverrideKey)
        XCTAssertTrue(flags.isContinuationCardsEnabled,
                      "continuation ON must not be suppressed by in-app-nav OFF")
        XCTAssertFalse(flags.isInAppPlaybackNavEnabled,
                       "in-app-nav OFF must be honored independently of continuation ON")

        suite.set(false, forKey: RemoteFeatureFlags.continuationCardsLocalOverrideKey)
        suite.set(true, forKey: RemoteFeatureFlags.inAppPlaybackNavLocalOverrideKey)
        XCTAssertFalse(flags.isContinuationCardsEnabled,
                       "continuation OFF must be honored independently of in-app-nav ON")
        XCTAssertTrue(flags.isInAppPlaybackNavEnabled,
                      "in-app-nav ON must not be suppressed by continuation OFF")
    }

    /// The tight timing bound, kept as an opt-in rather than deleted.
    ///
    /// `withTimeout(0.2s)` should return in well under a second on an idle
    /// machine, and a regression that widened the bound without breaking it
    /// entirely would show up here first. But a wall-clock assertion at that
    /// tightness measures the runner (one 4.851s sample against a 0.217s
    /// median), and a test that flips with unrelated load cannot gate CI.
    ///
    /// So the sensitive instrument is preserved and made deliberate. Run it with
    /// `TEST_RUNNER_PALACE_STRESS_TIMING=1`, the same shape
    /// `AccountRegistryStorePoolStarvationTests` uses for its load-sensitive
    /// variant. Off by default it reports rather than fails, so a drift toward
    /// the bound is still visible in the log.
    private func assertPromptlyBounded(_ elapsed: TimeInterval,
                                       label: String,
                                       file: StaticString = #filePath,
                                       line: UInt = #line) {
        let tight: TimeInterval = 2.0
        guard ProcessInfo.processInfo.environment["PALACE_STRESS_TIMING"] == "1" else {
            if elapsed >= tight {
                print("[timing] \(label): \(elapsed)s exceeded the \(tight)s opt-in bound "
                      + "— load, or a real widening. Re-run with "
                      + "TEST_RUNNER_PALACE_STRESS_TIMING=1 on an idle machine to tell them apart.")
            }
            return
        }
        XCTAssertLessThan(elapsed, tight,
                          "\(label): withTimeout must return promptly; got \(elapsed)s",
                          file: file, line: line)
    }

    // MARK: - Flags Remote Config cannot reach

    /// Answers `true` for every Remote Config key, so a flag that reads OFF
    /// against it reads OFF because the lookup never happened.
    private struct AllOnRemoteConfig: RemoteConfigProviding {
        func fetchAndActivateRemoteConfig() async -> Bool { true }
        func getBoolValue(forKey key: FirebaseManager.RemoteConfigKey,
                          checkingDeviceSpecific: Bool) -> Bool { true }
        func getDoubleValue(forKey key: FirebaseManager.RemoteConfigKey) -> Double { 1 }
        func remoteStringValue(forKey key: FirebaseManager.RemoteConfigKey) -> String? { "1" }
        func isEnhancedLoggingEnabled() -> Bool { true }
        func getDeviceInfo() -> [String: String] { [:] }
        func setUserPropertiesForTargeting() {}
    }

    /// `advancedTypographyEnabled` has no `managerKey`, so `isFeatureEnabled`
    /// never consults Remote Config for it and resolves from the in-app default
    /// alone. The control it gates — the reader toolbar's typography button —
    /// therefore cannot be turned on from Firebase.
    /// Wiring the key later means updating this test deliberately.
    func testAdvancedTypography_staysOffAgainstAnAllOnRemoteConfig() {
        let name = "test.advancedTypography.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        defer { suite.removePersistentDomain(forName: name) }
        let flags = RemoteFeatureFlags(defaults: suite, remoteConfig: AllOnRemoteConfig())

        XCTAssertTrue(flags.isFeatureEnabled(.opds2Enabled),
                      "Control: a mapped flag does read the stub, so the assertion below is not vacuous")
        XCTAssertFalse(flags.isFeatureEnabled(.advancedTypographyEnabled),
                       "An unmapped flag resolves from its in-app default, which is OFF")
    }

    // MARK: - App rating thresholds

    /// `remote` holds the server's raw strings; `doubles` is what Firebase's
    /// `numberValue` reports for each key, which is 0 for a non-numeric string.
    private func ratingConfig(doubles: [FirebaseManager.RemoteConfigKey: Double],
                              remote: [FirebaseManager.RemoteConfigKey: String]) -> RatingConfig {
        let name = "test.appRatingConfig.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        defer { suite.removePersistentDomain(forName: name) }
        let stub = StubRemoteConfig(doubles: doubles, remoteStrings: remote)
        return RemoteFeatureFlags(defaults: suite, remoteConfig: stub).appRatingConfig
    }

    /// A 0 set on the server lets a borrow alone qualify.
    func testAppRatingConfig_minBooksSetToZeroRemotely_isZero() {
        let config = ratingConfig(doubles: [.appRatingMinBooksCompleted: 0],
                                  remote: [.appRatingMinBooksCompleted: "0"])
        XCTAssertEqual(config.minBooksCompleted, 0)
    }

    /// Firebase reads an unset key with no registered default as a static 0. That
    /// 0 is not a choice anyone made, so the default of 1 applies.
    func testAppRatingConfig_minBooksUnsetStaticZero_usesDefault() {
        let config = ratingConfig(doubles: [:], remote: [:])
        XCTAssertEqual(config.minBooksCompleted, RatingConfig.fallback.minBooksCompleted)
        XCTAssertEqual(config.minBooksCompleted, 1)
    }

    /// Before a fetch, or with Remote Config unavailable, the registered
    /// default is served with a default source.
    func testAppRatingConfig_minBooksFromRegisteredDefault_isOne() {
        let config = ratingConfig(doubles: [.appRatingMinBooksCompleted: 1], remote: [:])
        XCTAssertEqual(config.minBooksCompleted, 1)
    }

    /// The same number, 0, from a non-server source must not count as set: the
    /// decision rests on the source, not the value.
    func testAppRatingConfig_minBooksZeroFromNonRemoteSource_usesDefault() {
        let config = ratingConfig(doubles: [.appRatingMinBooksCompleted: 0], remote: [:])
        XCTAssertEqual(config.minBooksCompleted, 1)
    }

    func testAppRatingConfig_minBooksNegativeRemotely_usesDefault() {
        let config = ratingConfig(doubles: [.appRatingMinBooksCompleted: -1],
                                  remote: [.appRatingMinBooksCompleted: "-1"])
        XCTAssertEqual(config.minBooksCompleted, 1)
    }

    /// Firebase reads a non-numeric server string as 0. A typo in the console
    /// must not turn the books rule off, so only a string that parses as 0 counts.
    func testAppRatingConfig_minBooksNonNumericRemotely_usesDefault() {
        for raw in ["", "abc", "zero"] {
            let config = ratingConfig(doubles: [.appRatingMinBooksCompleted: 0],
                                      remote: [.appRatingMinBooksCompleted: raw])
            XCTAssertEqual(config.minBooksCompleted, 1, "server string \"\(raw)\"")
        }
    }

    func testAppRatingConfig_minBooksZeroWithWhitespaceOrDecimalRemotely_isZero() {
        for raw in [" 0 ", "0.0"] {
            let config = ratingConfig(doubles: [.appRatingMinBooksCompleted: 0],
                                      remote: [.appRatingMinBooksCompleted: raw])
            XCTAssertEqual(config.minBooksCompleted, 0, "server string \"\(raw)\"")
        }
    }

    func testAppRatingConfig_minBooksPositiveRemotely_isThatValue() {
        let config = ratingConfig(doubles: [.appRatingMinBooksCompleted: 3],
                                  remote: [.appRatingMinBooksCompleted: "3"])
        XCTAssertEqual(config.minBooksCompleted, 3)
    }

    /// Only the books threshold accepts 0. A server 0 for sessions, cooldown or
    /// the lifetime cap still falls back, so a mis-set key cannot remove a guard.
    func testAppRatingConfig_otherThresholdsSetToZeroRemotely_useDefaults() {
        let keys: [FirebaseManager.RemoteConfigKey] =
            [.appRatingMinSessions, .appRatingCooldownDays, .appRatingLifetimePromptCap]
        let config = ratingConfig(doubles: Dictionary(uniqueKeysWithValues: keys.map { ($0, 0) }),
                                  remote: Dictionary(uniqueKeysWithValues: keys.map { ($0, "0") }))
        XCTAssertEqual(config.minSessions, RatingConfig.fallback.minSessions)
        XCTAssertEqual(config.cooldownDays, RatingConfig.fallback.cooldownDays)
        XCTAssertEqual(config.lifetimePromptCap, RatingConfig.fallback.lifetimePromptCap)
    }

    func testAppRatingConfig_otherThresholdsPositiveRemotely_areThoseValues() {
        let config = ratingConfig(
            doubles: [.appRatingMinSessions: 2, .appRatingCooldownDays: 30, .appRatingLifetimePromptCap: 2],
            remote: [.appRatingMinSessions: "2", .appRatingCooldownDays: "30", .appRatingLifetimePromptCap: "2"])
        XCTAssertEqual(config.minSessions, 2)
        XCTAssertEqual(config.cooldownDays, 30)
        XCTAssertEqual(config.lifetimePromptCap, 2)
    }
}
