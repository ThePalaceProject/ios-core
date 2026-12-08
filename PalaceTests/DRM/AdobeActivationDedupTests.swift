//  AdobeActivationDedupTests.swift
//
//  Pins that the activation gate is wired into
//  `AdobeDRMService.ensureDeviceActivated`, the method borrows call, by counting
//  entries into the RMSDK seam (`TPPDRMAuthorizing.authorize`).
//  `AdobeActivationCoordinatorTests` covers the gate alone. Only the SDK seam is
//  mocked; guard order, licensor parsing and account write-back are real.

import XCTest
@testable import Palace

final class AdobeActivationDedupTests: XCTestCase {

    /// In-memory stand-in for the user account.
    ///
    /// Deliberately NOT a real `TPPUserAccount`: tests stay off the real
    /// keychain, and a concurrency test has a specific
    /// reason to care: `TPPUserAccount` serializes its credentials through a
    /// synchronous `accountInfoQueue.sync(flags: .barrier)`, so 10 racing
    /// activations would sit in blocking dispatch work on cooperative-pool
    /// threads. Plain locked storage here — no keychain, no dispatch, no
    /// blocking, so the test measures the coalescing and nothing else.
    private final class StubActivationAccount: AdobeActivationAccount, @unchecked Sendable {
        private let lock = NSLock()
        var libraryUUID: String? { nil }
        private var _userID: String?
        private var _deviceID: String?
        private var _licensor: [String: Any]?

        init(licensor: [String: Any]?, userID: String? = nil, deviceID: String? = nil) {
            self._licensor = licensor
            self._userID = userID
            self._deviceID = deviceID
        }

        var userID: String? { lock.withLock { _userID } }
        var deviceID: String? { lock.withLock { _deviceID } }
        var licensor: [String: Any]? { _licensor }
        private var _generation: Int?
        var adobeActivationConnectorGeneration: Int? { lock.withLock { _generation } }
        func setAdobeActivation(userID: String, deviceID: String, generation: Int) {
            lock.withLock { _userID = userID; _deviceID = deviceID; _generation = generation }
        }
        // Activation now re-mints the licensor before use, so the
        // double must be able to record the write.
        func setLicensor(_ licensor: [String: Any]) { lock.withLock { _licensor = licensor } }
    }

    private var drm: TPPDRMAuthorizingMock!
    private var account: StubActivationAccount!
    private var coordinator: AdobeActivationCoordinator!
    private var service: AdobeDRMService!

    override func setUpWithError() throws {
        try super.setUpWithError()
        drm = TPPDRMAuthorizingMock()
        account = StubActivationAccount(
            licensor: ["vendor": "palace-vendor", "clientToken": "token-user|token-password"]
        )
        coordinator = AdobeActivationCoordinator()
        service = AdobeDRMService(activationCoordinator: coordinator)
    }

    override func tearDownWithError() throws {
        drm.reset()
        drm = nil
        account = nil
        coordinator = nil
        service = nil
        try super.tearDownWithError()
    }


    /// Runs `body` under a hard deadline.
    ///
    /// A concurrency test that can hang is worse than no test: it wedges the
    /// whole CI run instead of reporting a failure. Anything in this file that
    /// awaits a cross-task edge goes through here, so a lost wake-up surfaces as
    /// a named failure with the coordinator/mock state attached rather than as a
    /// silent park.
    /// Polls `condition` until true, or fails after `seconds`. A yield-loop on
    /// observable state cannot lose a wake-up the way a continuation barrier
    /// can, and on timeout it fails fast instead of parking the CI run.
    private func waitUntil(_ what: String,
                           seconds: Double = 10,
                           file: StaticString = #filePath,
                           line: UInt = #line,
                           _ condition: @escaping @Sendable () async -> Bool) async {
        let limit = Date().addingTimeInterval(seconds)
        while Date() < limit {
            if await condition() { return }
            await Task.yield()
        }
        XCTFail("timed out after \(seconds)s waiting for \(what)", file: file, line: line)
    }


    /// Thread-safe one-shot outcome holder, so a call can be awaited under a
    /// deadline instead of unbounded. Without this the wedge test PARKS when its
    /// guard regresses — verified: deleting the deadline hangs the run — and a
    /// hung CI job reports nothing at all.
    private final class OutcomeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        private var _error: Error?
        var isSet: Bool { lock.withLock { done } }
        var error: Error? { lock.withLock { _error } }
        func set(_ e: Error?) { lock.withLock { done = true; _error = e } }
    }

    // MARK: - The crash this fixes

    func test_ensureDeviceActivated_whileOneBorrowIsActivating_aSecondBorrowNeverEntersAdobe() async throws {
        // The reported crash: DownloadStartCoordinator started the same borrow
        // twice 2.3s apart and both reached `authorize`, corrupting RMSDK's
        // shared C++ heap. This is that scenario, deterministically.
        drm.shouldDeferAuthorize = true
        let service = self.service!
        let drm = self.drm!
        let account = self.account!
        let coordinator = self.coordinator!

        let first = Task {
            try await service.ensureDeviceActivated(authorizer: { [drm] in drm }, userAccount: account, isDRMAvailable: true)
        }
        await waitUntil("the first borrow to reach Adobe RMSDK") { drm.authorizeCallCount == 1 }

        let second = Task {
            try await service.ensureDeviceActivated(authorizer: { [drm] in drm }, userAccount: account, isDRMAvailable: true)
        }
        await waitUntil("the second borrow to coalesce") { await coordinator.coalescedCount == 1 }

        drm.completeDeferredAuthorize(success: true)
        try await first.value
        try await second.value

        XCTAssertEqual(drm.authorizeCallCount, 1,
                       "a borrow arriving during an in-flight activation must never enter Adobe RMSDK a second time")
        let attempts = await coordinator.activationAttemptCount
        XCTAssertEqual(attempts, 1)
    }

    func test_ensureDeviceActivated_whenActivationFails_theCoalescedBorrowSeesTheFailure() async throws {
        drm.shouldDeferAuthorize = true
        let service = self.service!
        let drm = self.drm!
        let account = self.account!
        let coordinator = self.coordinator!

        let first = Task {
            try await service.ensureDeviceActivated(authorizer: { [drm] in drm }, userAccount: account, isDRMAvailable: true)
        }
        await waitUntil("the first borrow to reach Adobe RMSDK") { drm.authorizeCallCount == 1 }

        let second = Task {
            try await service.ensureDeviceActivated(authorizer: { [drm] in drm }, userAccount: account, isDRMAvailable: true)
        }
        await waitUntil("the second borrow to coalesce") { await coordinator.coalescedCount == 1 }

        drm.completeDeferredAuthorize(success: false)

        var secondError: Error?
        do { try await second.value } catch { secondError = error }
        _ = try? await first.value

        XCTAssertEqual(drm.authorizeCallCount, 1,
                       "a failed activation must not be retried by the coalesced caller — that reintroduces the concurrent RMSDK entry")
        // `.adobeError`, not `.authenticationFailed`. The mock fails with an
        // NSError in domain "AdobeDRM" — the same shape production synthesises
        // when RMSDK reports failure with no error object — and the single Adobe
        // mapping table (`PalaceError.drmError`) answers `.adobeError` for
        // anything outside the ADEPT domain. It used to answer
        // `.authenticationFailed`, whose recovery hint is "Please sign out and
        // sign in again" — the one piece of advice that spends ANOTHER
        // activation, which is the resource patrons at the activation limit have run out of.
        // What this test is FOR is that the coalesced caller sees the failure at
        // all rather than a silent success; which DRM case it carries is pinned
        // by `AdobeDRMErrorMappingTests`.
        guard case .drm(.adobeError)? = secondError as? PalaceError else {
            return XCTFail("the coalesced borrow must surface the activation failure, got \(String(describing: secondError))")
        }
    }


    // MARK: - The wedge guard, against its REAL shape

    func test_ensureDeviceActivated_whenRMSDKNeverCallsBack_timesOutAndFreesTheSlot() async throws {
        // The defect this reproduces: RMSDK accepts the call and never invokes
        // the completion block. An earlier revision "bounded" this by racing the
        // work inside a task group, which CANNOT unwind a non-resuming
        // continuation — the group awaits its children on exit. That guard
        // passed its test only because the test stood in a cancellable
        // `Task.sleep`. Here the completion is genuinely never fired, which is
        // the production shape.
        drm.shouldDeferAuthorize = true          // captured, and never drained
        let service = self.service!
        let drm = self.drm!
        let account = self.account!
        let coordinator = self.coordinator!

        let outcome = OutcomeBox()
        let call = Task {
            do {
                try await service.ensureDeviceActivated(authorizer: { drm },
                                                        userAccount: account,
                                                        isDRMAvailable: true,
                                                        timeout: 0.3)
                outcome.set(nil)
            } catch { outcome.set(error) }
        }
        // Bounded: if the deadline guard regresses this call never returns, and
        // an unbounded await here would wedge CI instead of failing it.
        await waitUntil("the timed-out activation to return", seconds: 10) { outcome.isSet }
        call.cancel()
        guard outcome.isSet else { return }
        guard case .drm(.adobeError)? = outcome.error as? PalaceError else {
            return XCTFail("expected PalaceError.drm(.adobeError), got \(String(describing: outcome.error))")
        }

        // The decisive assertion — the one the old guard could never have made.
        // The slot must be free afterwards, or every later borrow in the process
        // coalesces onto a dead task and hangs forever.
        drm.shouldDeferAuthorize = false
        try await service.ensureDeviceActivated(authorizer: { [drm] in drm },
                                                userAccount: account,
                                                isDRMAvailable: true)
        let attempts = await coordinator.activationAttemptCount
        XCTAssertEqual(attempts, 2, "a timed-out activation must release the single-flight slot for the next borrow")
    }

    // MARK: - Success write-back

    func test_ensureDeviceActivated_onSuccess_persistsTheUserAndDeviceIDs() async throws {
        // Without this, deleting the setUserID/setDeviceID write-back leaves the
        // whole suite green — and a lost deviceID means the next borrow
        // re-activates, re-opening the very race this PR closes.
        try await service.ensureDeviceActivated(authorizer: { [drm] in drm },
                                                userAccount: account,
                                                isDRMAvailable: true)

        // The write hops through TPPMainThreadRun.asyncIfNeeded, so it can land
        // after the call returns; poll rather than assert instantaneously.
        await waitUntil("the activation credentials to be persisted") { [account, drm] in
            account?.userID == drm?.userID && account?.deviceID == drm?.deviceID
        }
        XCTAssertEqual(account.userID, drm.userID)
        XCTAssertEqual(account.deviceID, drm.deviceID)
    }

    // MARK: - Guard order (the coalescer must sit BEHIND these)

    func test_ensureDeviceActivated_whenDeviceAlreadyActivated_neverEntersAdobe() async throws {
        // Seeded as a CURRENT-generation activation: the gate skips only when the
        // recorded connector matches, so a record stamped with an older
        // generation would re-activate and this test would no longer be
        // measuring deduplication.
        account.setAdobeActivation(userID: "existing-user",
                                   deviceID: "existing-device",
                                   generation: AdobeConnectorGeneration.current)
        drm.isUserAuthorizedReturnValue = true

        try await service.ensureDeviceActivated(authorizer: { [drm] in drm },
                                                userAccount: account,
                                                isDRMAvailable: true)

        XCTAssertEqual(drm.authorizeCallCount, 0,
                       "an already-activated device must short-circuit before touching RMSDK — this is what keeps us from burning a patron's activation")
        let attempts = await coordinator.activationAttemptCount
        XCTAssertEqual(attempts, 0, "the fast path must not even claim the single-flight slot")
    }

    /// Renamed: this asserts `authorizeCallCount`, i.e. that no activation was
    /// attempted. It does NOT observe whether the authorizer closure was
    /// resolved, which is what constructs the RMSDK — that invariant is pinned
    /// by `AdobeActivationGenerationGateTests`.
    func test_ensureDeviceActivated_whenDRMUnavailable_throwsWithoutAttemptingAuthorize() async {
        do {
            try await service.ensureDeviceActivated(authorizer: { [drm] in drm },
                                                    userAccount: account,
                                                    isDRMAvailable: false)
            XCTFail("expected .noActivation when the Adobe certificate is missing or expired")
        } catch {
            guard case .drm(.noActivation)? = error as? PalaceError else {
                return XCTFail("expected PalaceError.drm(.noActivation), got \(error)")
            }
        }

        XCTAssertEqual(drm.authorizeCallCount, 0)
        let attempts = await coordinator.activationAttemptCount
        XCTAssertEqual(attempts, 0, "the DRM-availability guard must run before the single-flight slot is claimed")
    }

    func test_ensureDeviceActivated_withoutLicensorCredentials_throwsWithoutEnteringAdobe() async {
        let bare = StubActivationAccount(licensor: nil)

        do {
            try await service.ensureDeviceActivated(authorizer: { [drm] in drm },
                                                    userAccount: bare,
                                                    isDRMAvailable: true)
            XCTFail("expected .noActivation with no stored licensor")
        } catch {
            guard case .drm(.noActivation)? = error as? PalaceError else {
                return XCTFail("expected PalaceError.drm(.noActivation), got \(error)")
            }
        }

        XCTAssertEqual(drm.authorizeCallCount, 0)
    }

    // MARK: - Sequential borrows still work

    func test_ensureDeviceActivated_afterAFailedAttempt_aLaterBorrowCanActivate() async throws {
        drm.authorizeShouldSucceed = false
        do {
            try await service.ensureDeviceActivated(authorizer: { [drm] in drm },
                                                    userAccount: account,
                                                    isDRMAvailable: true)
            XCTFail("expected the first activation to fail")
        } catch {
            // expected
        }

        // The patron taps Borrow again. The gate must not have latched.
        drm.authorizeShouldSucceed = true
        try await service.ensureDeviceActivated(authorizer: { [drm] in drm },
                                                userAccount: account,
                                                isDRMAvailable: true)

        XCTAssertEqual(drm.authorizeCallCount, 2,
                       "a retry after a failed activation must reach RMSDK — the gate coalesces concurrent callers, it must not block sequential ones")
    }
}
