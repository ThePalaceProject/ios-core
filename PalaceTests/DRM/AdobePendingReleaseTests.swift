//  AdobePendingReleaseTests.swift
//
//  The record of Adobe activations that could not be released: every
//  (state, event) cell of the reducer, persistence across a relaunch, and the
//  retry run (released, failed, timed out, in use, other library, coalesced).

import XCTest
@testable import Palace

final class AdobePendingReleaseTests: XCTestCase {

    private let library = "library-a"
    private let otherLibrary = "library-b"
    private let userID = "urn:uuid:user-1"
    private let deviceID = "urn:uuid:device-1"

    private var suiteName: String!
    private var defaults: UserDefaults!
    private var ledger: AdobePendingReleaseLedger!
    private var adept: TPPDRMAuthorizingMock!

    override func setUp() {
        super.setUp()
        suiteName = "AdobePendingReleaseTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        ledger = AdobePendingReleaseLedger(defaults: defaults)
        adept = TPPDRMAuthorizingMock()
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        adept.reset()
        adept = nil
        ledger = nil
        defaults = nil
        super.tearDown()
    }

    // MARK: - Reducer: states x events

    private enum State: CaseIterable { case none, pending0, pending1, pending2 }

    private enum Event: CaseIterable { case signOutNotReleased, released, retryFailed, activationIsCurrent }

    private func records(_ state: State) -> [AdobePendingRelease] {
        let retries: Int
        switch state {
        case .none: return []
        case .pending0: retries = 0
        case .pending1: retries = 1
        case .pending2: retries = 2
        }
        return [AdobePendingRelease(libraryUUID: library, userID: userID, deviceID: deviceID, failedRetries: retries)]
    }

    private func event(_ event: Event) -> AdobePendingReleaseEvent {
        switch event {
        case .signOutNotReleased: return .signOutNotReleased(libraryUUID: library, userID: userID, deviceID: deviceID)
        case .released: return .released(userID: userID, deviceID: deviceID)
        case .retryFailed: return .retryFailed(userID: userID, deviceID: deviceID)
        case .activationIsCurrent: return .activationIsCurrent(userID: userID, deviceID: deviceID)
        }
    }

    /// The expected next state for every cell. A sign-out failure records once
    /// and keeps the count; a release or an in-use activation clears; the third
    /// failed retry drops the record.
    private func expected(_ state: State, _ event: Event) -> State {
        switch (state, event) {
        case (.none, .signOutNotReleased): return .pending0
        case (.none, _): return .none
        case (_, .signOutNotReleased): return state
        case (_, .released), (_, .activationIsCurrent): return .none
        case (.pending0, .retryFailed): return .pending1
        case (.pending1, .retryFailed): return .pending2
        case (.pending2, .retryFailed): return .none
        }
    }

    func testReduce_EveryStateAndEvent_MatchesTheTable() {
        for state in State.allCases {
            for event in Event.allCases {
                let next = AdobePendingReleases.reduce(records(state), self.event(event))
                XCTAssertEqual(next, records(expected(state, event)), "state \(state), event \(event)")
            }
        }
    }

    func testReduce_EventForAnotherActivation_LeavesTheRecordUnchanged() {
        let other = AdobePendingRelease(libraryUUID: otherLibrary, userID: "urn:uuid:user-2",
                                        deviceID: deviceID, failedRetries: 1)
        for event in Event.allCases where event != .signOutNotReleased {
            let next = AdobePendingReleases.reduce(records(.pending1) + [other], self.event(event))
            XCTAssertTrue(next.contains(other), "event \(event) changed another activation's record")
        }
    }

    func testReduce_SignOutNotReleasedForASecondActivation_KeepsBoth() {
        let next = AdobePendingReleases.reduce(
            records(.pending1),
            .signOutNotReleased(libraryUUID: library, userID: userID, deviceID: "urn:uuid:device-2"))

        XCTAssertEqual(next.count, 2)
        XCTAssertEqual(next.last?.failedRetries, 0)
    }

    // MARK: - Sole activation

    func testIsSole_ConnectorReportsNoSoleActivation_IsFalse() {
        XCTAssertFalse(AdobePendingReleases.isSole(soleUserID: nil, soleDeviceID: nil,
                                                   userID: userID, deviceID: deviceID))
    }

    func testIsSole_BothIdentifiersMatch_IsTrue() {
        XCTAssertTrue(AdobePendingReleases.isSole(soleUserID: userID, soleDeviceID: deviceID,
                                                  userID: userID, deviceID: deviceID))
    }

    func testIsSole_SamePatronOnANewDevice_IsFalse() {
        XCTAssertFalse(AdobePendingReleases.isSole(soleUserID: userID, soleDeviceID: "urn:uuid:device-2",
                                                   userID: userID, deviceID: deviceID))
    }

    func testIsSole_OnlyTheDeviceMatches_IsFalse() {
        XCTAssertFalse(AdobePendingReleases.isSole(soleUserID: "urn:uuid:user-2", soleDeviceID: deviceID,
                                                   userID: userID, deviceID: deviceID))
    }

    // MARK: - Ledger: recording and persistence

    func testRecordSignOutNotReleased_PersistsAcrossARelaunch() {
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: userID, deviceID: deviceID)

        let relaunched = AdobePendingReleaseLedger(defaults: defaults)

        XCTAssertEqual(relaunched.records(forLibrary: library), records(.pending0))
    }

    func testRecordSignOutNotReleased_WithoutIdentifiers_RecordsNothing() {
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: nil, deviceID: deviceID)
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: userID, deviceID: nil)

        XCTAssertEqual(ledger.records, [])
        XCTAssertNil(defaults.data(forKey: AdobePendingReleaseLedger.defaultsKey))
    }

    func testApply_LastRecordCleared_RemovesTheStoredKey() {
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: userID, deviceID: deviceID)

        ledger.apply(.released(userID: userID, deviceID: deviceID))

        XCTAssertNil(defaults.data(forKey: AdobePendingReleaseLedger.defaultsKey))
    }

    func testRecords_CorruptStoredValue_ReadsAsEmpty() {
        defaults.set(Data("not json".utf8), forKey: AdobePendingReleaseLedger.defaultsKey)

        XCTAssertEqual(ledger.records, [])
    }

    // MARK: - First release

    /// Runs a block during the next read, while the ledger holds its lock.
    private final class InterruptedDefaults: UserDefaults, @unchecked Sendable {
        var onNextRead: (() -> Void)?

        override func data(forKey defaultName: String) -> Data? {
            let work = onNextRead
            onNextRead = nil
            work?()
            return super.data(forKey: defaultName)
        }
    }

    private var expectedRecord: [AdobePendingRelease] {
        [AdobePendingRelease(libraryUUID: library, userID: userID, deviceID: deviceID, failedRetries: 0)]
    }

    /// Sends a release whose answer waits for `completeDeferredDeauthorize`.
    /// - Returns: the timeout it armed.
    private func startRelease(
        _ ledger: AdobePendingReleaseLedger,
        onAnswer: @escaping @Sendable (AdobeDeauthorization.Outcome) -> Void = { _ in }
    ) -> @Sendable () -> Void {
        adept.shouldDeferDeauthorize = true
        var timeout: (@Sendable () -> Void)?
        ledger.release(AdobeDeauthorization.Attempt(username: "user", password: "password", userID: userID,
                                                    deviceID: deviceID, canReleaseServerSlot: true),
                       libraryUUID: library, authorizer: adept, timeout: 1,
                       schedule: { _, work in timeout = work }, onAnswer: onAnswer)
        return timeout!
    }

    /// Starts `work` on another thread during the ledger's next read, and gives
    /// it time to reach the lock. Too little time makes the test pass, not fail.
    private func interruptNextRead(of defaults: InterruptedDefaults,
                                   with work: @escaping @Sendable () -> Void) -> Task<Void, Never> {
        let (interrupts, interrupt) = AsyncStream.makeStream(of: Void.self)
        defaults.onNextRead = {
            interrupt.finish()
            Thread.sleep(forTimeInterval: 0.2) // FLAKE-001-OK: nothing signals that a thread waits for a lock
        }
        return Task.detached {
            for await _ in interrupts {}
            work()
        }
    }

    func testRelease_TimeoutFiresWhileTheAnswerIsApplied_RecordsNothing() async {
        let interrupted = InterruptedDefaults(suiteName: suiteName)!
        let ledger = AdobePendingReleaseLedger(defaults: interrupted)
        let timeout = startRelease(ledger)
        let otherThread = interruptNextRead(of: interrupted, with: timeout)

        adept.completeDeferredDeauthorize(success: true)
        await otherThread.value

        XCTAssertEqual(ledger.records, [])
    }

    func testRelease_AnswerArrivesWhileTheTimeoutIsApplied_ClearsTheRecord() async {
        let interrupted = InterruptedDefaults(suiteName: suiteName)!
        let ledger = AdobePendingReleaseLedger(defaults: interrupted)
        let timeout = startRelease(ledger)
        let otherThread = interruptNextRead(of: interrupted, with: { [adept] in
            adept!.completeDeferredDeauthorize(success: true)
        })

        timeout()
        await otherThread.value

        XCTAssertEqual(ledger.records, [])
    }

    /// The connector's answer when the activation is not on the device, so
    /// nothing can release it later either.
    private var notOnDevice: NSError {
        NSError(domain: "org.nypl.labs.ADEPTErrorDomain", code: 3)
    }

    func testRelease_ActivationIsNotOnTheDevice_RecordsNothing() {
        _ = startRelease(ledger)

        adept.completeDeferredDeauthorize(success: false, error: notOnDevice)

        XCTAssertEqual(ledger.records, [])
    }

    func testRelease_ActivationIsNotOnTheDeviceAfterTheTimeout_ClearsTheRecord() {
        let timeout = startRelease(ledger)
        timeout()
        XCTAssertEqual(ledger.records, expectedRecord, "the timeout must record the activation first")

        adept.completeDeferredDeauthorize(success: false, error: notOnDevice)

        XCTAssertEqual(ledger.records, [])
    }

    func testRelease_AnyOtherFailure_RecordsTheActivation() {
        let failures: [NSError?] = [
            nil,
            NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet),
            NSError(domain: NSURLErrorDomain, code: 3),
            NSError(domain: "org.nypl.labs.ADEPTErrorDomain", code: 0)
        ]
        for failure in failures {
            ledger.apply(.released(userID: userID, deviceID: deviceID))
            _ = startRelease(ledger)

            adept.completeDeferredDeauthorize(success: false, error: failure)

            XCTAssertEqual(ledger.records, expectedRecord, "\(String(describing: failure))")
        }
    }

    func testRelease_AdobeAnswers_ReportsTheOutcomeToTheCaller() async {
        let (answers, answer) = AsyncStream.makeStream(of: AdobeDeauthorization.Outcome.self)
        _ = startRelease(ledger, onAnswer: { answer.yield($0) })

        adept.completeDeferredDeauthorize(success: true)
        answer.finish()

        var reported: [AdobeDeauthorization.Outcome] = []
        for await outcome in answers { reported.append(outcome) }
        XCTAssertEqual(reported, [.freed])
    }

    /// An error that carries Adobe's own code came from Adobe, not from the
    /// connector's check of the device.
    func testRelease_AdobeRefusesWithTheSameErrorCode_RecordsTheActivation() {
        _ = startRelease(ledger)

        adept.completeDeferredDeauthorize(
            success: false,
            error: NSError(domain: "org.nypl.labs.ADEPTErrorDomain", code: 3,
                           userInfo: ["originalCode": "E_ACT_NOT_READY"]))

        XCTAssertEqual(ledger.records, expectedRecord)
    }

    // MARK: - Ledger: retry

    private func retry(library: String? = nil,
                       currentUserID: String? = nil,
                       currentDeviceID: String? = nil,
                       authorizer: TPPDRMAuthorizingMock?? = nil,
                       timeout: TimeInterval = 5) async {
        let adept: TPPDRMAuthorizingMock? = authorizer ?? self.adept
        await ledger.retryPendingReleases(libraryUUID: library ?? self.library,
                                          username: "fresh-user",
                                          password: "fresh-pass",
                                          currentUserID: currentUserID,
                                          currentDeviceID: currentDeviceID,
                                          authorizer: { [adept] in adept },
                                          timeout: timeout)
    }

    func testRetry_ReleaseSucceeds_ReleasesTheRecordedActivationAndClearsIt() async {
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: userID, deviceID: deviceID)

        await retry()

        XCTAssertEqual(adept.deauthorizeArgs, [.init(username: "fresh-user", password: "fresh-pass",
                                                     userID: userID, deviceID: deviceID)])
        XCTAssertEqual(ledger.records, [])
    }

    func testRetry_ReleaseFails_KeepsTheRecordAndCountsTheFailure() async {
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: userID, deviceID: deviceID)
        adept.deauthorizeResult = (false, NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))

        await retry()

        XCTAssertEqual(ledger.records, records(.pending1))
    }

    func testRetry_ThirdFailure_DropsTheRecord() async {
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: userID, deviceID: deviceID)
        adept.deauthorizeResult = (false, nil)

        await retry()
        await retry()
        XCTAssertEqual(ledger.records, records(.pending2))
        await retry()

        XCTAssertEqual(ledger.records, [])
        XCTAssertEqual(adept.deauthorizeCallCount, 3)
    }

    func testRetry_NoAnswerBeforeTheTimeout_CountsAFailure() async {
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: userID, deviceID: deviceID)
        adept.shouldDeferDeauthorize = true

        await retry(timeout: 0.05)

        XCTAssertEqual(ledger.records, records(.pending1))
    }

    func testRetry_AnswerStillPendingBeforeTheTimeout_CountsNoFailure() async {
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: userID, deviceID: deviceID)
        adept.shouldDeferDeauthorize = true
        let ledger = self.ledger!
        let adept = self.adept!
        let library = self.library
        let run = Task {
            await ledger.retryPendingReleases(libraryUUID: library, username: "fresh-user",
                                              password: "fresh-pass", currentUserID: nil,
                                              currentDeviceID: nil, authorizer: { [adept] in adept },
                                              timeout: 5)
        }
        await adept._awaitDeauthorizeCalledForTesting()
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(ledger.records, records(.pending0), "Adobe is still answering; nothing failed yet")

        adept.completeDeferredDeauthorize(success: false)
        await run.value
        XCTAssertEqual(ledger.records, records(.pending1))
    }

    func testRetry_SuccessArrivesAfterTheTimeout_ClearsTheRecord() async {
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: userID, deviceID: deviceID)
        adept.shouldDeferDeauthorize = true
        await retry(timeout: 0.05)

        adept.completeDeferredDeauthorize(success: true)

        XCTAssertEqual(ledger.records, [])
    }

    func testRetry_FailureArrivesAfterTheTimeout_CountsOnlyOnce() async {
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: userID, deviceID: deviceID)
        adept.shouldDeferDeauthorize = true
        await retry(timeout: 0.05)

        adept.completeDeferredDeauthorize(success: false)

        XCTAssertEqual(ledger.records, records(.pending1))
    }

    func testRetry_RecordIsTheCurrentActivation_DropsItWithoutReleasing() async {
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: userID, deviceID: deviceID)

        await retry(currentUserID: userID, currentDeviceID: deviceID)

        XCTAssertEqual(adept.deauthorizeCallCount, 0)
        XCTAssertEqual(ledger.records, [])
    }

    func testRetry_FirstRecordIsCurrent_StillReleasesTheNextRecord() async {
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: userID, deviceID: deviceID)
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: userID, deviceID: "urn:uuid:device-2")

        await retry(currentUserID: userID, currentDeviceID: deviceID)

        XCTAssertEqual(adept.deauthorizeArgs.map(\.deviceID), ["urn:uuid:device-2"])
        XCTAssertEqual(ledger.records, [])
    }

    func testRetry_CurrentActivationIsADifferentDevice_StillReleases() async {
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: userID, deviceID: deviceID)

        await retry(currentUserID: userID, currentDeviceID: "urn:uuid:device-2")

        XCTAssertEqual(adept.deauthorizeCallCount, 1)
        XCTAssertEqual(ledger.records, [])
    }

    func testRetry_DeviceHoldsAnotherActivation_CountsAFailureWithoutReleasing() async {
        // Known: PP-5742 the retry still waits until the recorded activation is the only one;
        // the connector now releases only the named activation, so this guard may be dropped.
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: userID, deviceID: deviceID)
        adept.soleActivation = (userID: "urn:uuid:user-2", deviceID: "urn:uuid:device-2")

        await retry(currentUserID: "urn:uuid:user-2", currentDeviceID: "urn:uuid:device-2")

        XCTAssertEqual(adept.deauthorizeCallCount, 0)
        XCTAssertEqual(ledger.records, records(.pending1))
    }

    func testRetry_RecordIsTheSoleActivation_Releases() async {
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: userID, deviceID: deviceID)
        adept.soleActivation = (userID: userID, deviceID: deviceID)

        await retry()

        XCTAssertEqual(adept.deauthorizeCallCount, 1)
        XCTAssertEqual(ledger.records, [])
    }

    func testRetry_RecordBelongsToAnotherLibrary_IsNotTouched() async {
        ledger.recordSignOutNotReleased(libraryUUID: otherLibrary, userID: userID, deviceID: deviceID)

        await retry()

        XCTAssertEqual(adept.deauthorizeCallCount, 0)
        XCTAssertEqual(ledger.records(forLibrary: otherLibrary).count, 1)
    }

    func testRetry_NothingPending_DoesNotCallAdobe() async {
        await retry()

        XCTAssertEqual(adept.deauthorizeCallCount, 0)
    }

    func testRetry_NoAuthorizer_KeepsTheRecordUnchanged() async {
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: userID, deviceID: deviceID)

        await retry(authorizer: .some(nil))

        XCTAssertEqual(ledger.records, records(.pending0))
    }

    func testRetry_ConcurrentCallers_ReleaseOnce() async {
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: userID, deviceID: deviceID)
        adept.shouldDeferDeauthorize = true

        let ledger = self.ledger!
        let adept = self.adept!
        let library = self.library
        let callers = (0..<2).map { _ in
            Task {
                await ledger.retryPendingReleases(libraryUUID: library, username: "fresh-user",
                                                  password: "fresh-pass", currentUserID: nil,
                                                  currentDeviceID: nil, authorizer: { [adept] in adept },
                                                  timeout: 5)
            }
        }
        await adept._awaitDeauthorizeCalledForTesting()
        // Give the second caller time to arrive while the first is in flight.
        try? await Task.sleep(nanoseconds: 100_000_000)
        adept.completeDeferredDeauthorize(success: true)
        for caller in callers { await caller.value }

        XCTAssertEqual(adept.deauthorizeCallCount, 1)
        XCTAssertEqual(ledger.records, [])
    }
}
