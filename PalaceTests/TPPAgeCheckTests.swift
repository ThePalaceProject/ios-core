//
//  TPPAgeCheckTests.swift
//  The Palace Project
//
//  Created by Ernest Fan on 2021-03-09.
//  Copyright © 2021 NYPL Labs. All rights reserved.
//

import XCTest
@testable import Palace

@MainActor
class TPPAgeCheckTests: XCTestCase {

    // Classes/mocks needed for testing
    var ageCheckChoiceStorageMock: TPPAgeCheckChoiceStorageMock!
    var userAccountProviderMock: TPPUserAccountProviderMock!
    var simplyeLibraryAccountProviderMock: TPPCurrentLibraryAccountProviderMock!
    var ageCheck: TPPAgeCheck!
    var presenterSpy: AgeVerificationPresenterSpy!

    // TPPAgeCheck checks the property userAboveAgeLimit in AccountDetails before performing age check
    // This property is store in UserDefault which can be different value when testing on different machine
    // And AccountDetails class is final and not protocol so we cannot override/mock it
    // The workaround here is to store the value of userAboveAgeLimit and restore it after each test
    // This way we can set whatever value we need in each tests, and no need to worry about the default value on different machine
    var defaultUserAboveAgeLimit: Bool!

    // Use expectation to test result within closure
    var expectation: XCTestExpectation!

    override func setUpWithError() throws {
        try super.setUpWithError()

        ageCheckChoiceStorageMock = TPPAgeCheckChoiceStorageMock()
        simplyeLibraryAccountProviderMock = TPPCurrentLibraryAccountProviderMock()
        userAccountProviderMock = TPPUserAccountProviderMock()

        defaultUserAboveAgeLimit = simplyeLibraryAccountProviderMock.currentAccount?.details?.userAboveAgeLimit ?? false
        simplyeLibraryAccountProviderMock.currentAccount?.details?.userAboveAgeLimit = false

        // `verifyCurrentAccountAgeRequirement` awaits `Account.awaitReady()` instead of reading raw
        // `details?`. Drive the state machine to `.detailsLoaded` so the
        // awaiter resolves immediately and the existing age-logic
        // assertions still apply.
        if let account = simplyeLibraryAccountProviderMock.currentAccount,
           let details = account.details {
            account._setState(.detailsLoaded(details))
        }

        expectation = self.expectation(description: "AgeChecking")

        presenterSpy = AgeVerificationPresenterSpy()
        ageCheck = TPPAgeCheck(ageCheckChoiceStorage: ageCheckChoiceStorageMock,
                               presentAgeVerification: presenterSpy.present)
    }

    override func tearDownWithError() throws {
        simplyeLibraryAccountProviderMock.currentAccount?.details?.userAboveAgeLimit = defaultUserAboveAgeLimit
        #if DEBUG
        AccountStateStore.shared._resetAllForTesting()
        #endif
    }

    func testAge0() throws {
        ageCheck.verifyCurrentAccountAgeRequirement(userAccountProvider: userAccountProviderMock,
                                                    currentLibraryAccountProvider: simplyeLibraryAccountProviderMock) { [weak self] (aboveAgeLimit) in
            XCTAssertFalse(aboveAgeLimit)
            XCTAssertTrue(self?.ageCheckChoiceStorageMock.userPresentedAgeCheck ?? false)
            self?.expectation.fulfill()
        }

        let birthYear = Calendar.current.component(.year, from: Date())
        ageCheck.didCompleteAgeCheck(birthYear)
        waitForExpectations(timeout: 1, handler: nil)
    }

    func testAge12() throws {
        ageCheck.verifyCurrentAccountAgeRequirement(userAccountProvider: userAccountProviderMock,
                                                    currentLibraryAccountProvider: simplyeLibraryAccountProviderMock) { [weak self] (aboveAgeLimit) in
            XCTAssertFalse(aboveAgeLimit)
            XCTAssertTrue(self?.ageCheckChoiceStorageMock.userPresentedAgeCheck ?? false)
            self?.expectation.fulfill()
        }

        let birthYear = Calendar.current.component(.year, from: Date()) - 12
        ageCheck.didCompleteAgeCheck(birthYear)
        waitForExpectations(timeout: 1, handler: nil)
    }

    func testAge13() throws {
        ageCheck.verifyCurrentAccountAgeRequirement(userAccountProvider: userAccountProviderMock,
                                                    currentLibraryAccountProvider: simplyeLibraryAccountProviderMock) { [weak self] (aboveAgeLimit) in
            XCTAssertFalse(aboveAgeLimit)
            XCTAssertTrue(self?.ageCheckChoiceStorageMock.userPresentedAgeCheck ?? false)
            self?.expectation.fulfill()
        }

        let birthYear = Calendar.current.component(.year, from: Date()) - 13
        ageCheck.didCompleteAgeCheck(birthYear)
        waitForExpectations(timeout: 1, handler: nil)
    }

    func testAge14() throws {
        ageCheck.verifyCurrentAccountAgeRequirement(userAccountProvider: userAccountProviderMock,
                                                    currentLibraryAccountProvider: simplyeLibraryAccountProviderMock) { [weak self] (aboveAgeLimit) in
            XCTAssertTrue(aboveAgeLimit)
            XCTAssertTrue(self?.ageCheckChoiceStorageMock.userPresentedAgeCheck ?? false)
            self?.expectation.fulfill()
        }

        let birthYear = Calendar.current.component(.year, from: Date()) - 20
        ageCheck.didCompleteAgeCheck(birthYear)
        waitForExpectations(timeout: 1, handler: nil)
    }

    func testAge100() throws {
        ageCheck.verifyCurrentAccountAgeRequirement(userAccountProvider: userAccountProviderMock,
                                                    currentLibraryAccountProvider: simplyeLibraryAccountProviderMock) { [weak self] (aboveAgeLimit) in
            XCTAssertTrue(aboveAgeLimit)
            XCTAssertTrue(self?.ageCheckChoiceStorageMock.userPresentedAgeCheck ?? false)
            self?.expectation.fulfill()
        }

        let birthYear = Calendar.current.component(.year, from: Date()) - 100
        ageCheck.didCompleteAgeCheck(birthYear)
        waitForExpectations(timeout: 1, handler: nil)
    }

    /// Closing the sheet without an answer completes the waiting request with
    /// `false`; a caller that waits on it (the registry load) is never left hanging.
    func testAgeCheckDismissed_CompletesWaitingRequestWithFalse() throws {
        var result: Bool?
        ageCheck.verifyCurrentAccountAgeRequirement(userAccountProvider: userAccountProviderMock,
                                                    currentLibraryAccountProvider: simplyeLibraryAccountProviderMock) { [weak self] aboveAgeLimit in
            result = aboveAgeLimit
            self?.expectation.fulfill()
        }

        ageCheck.didFailAgeCheck()
        waitForExpectations(timeout: 1, handler: nil)

        XCTAssertEqual(result, false)
        // A dismissal is not an answer: the check stays unanswered
        XCTAssertFalse(ageCheckChoiceStorageMock.userPresentedAgeCheck,
                       "userPresentedAgeCheck should remain false after a failed age check")
        // The age-limit flag on the account should not be set to true when age check fails
        let userAboveAgeLimit = simplyeLibraryAccountProviderMock.currentAccount?.details?.userAboveAgeLimit ?? false
        XCTAssertFalse(userAboveAgeLimit,
                       "userAboveAgeLimit should not be set to true when age check fails")
    }
}

/// Presentation tests count completions after draining the age check's serial
/// queue, so they live apart from `TPPAgeCheckTests`, whose `setUp` creates an
/// expectation every test must wait on.
@MainActor
final class TPPAgeCheckPresentationTests: XCTestCase {
    private var userAccountProviderMock: TPPUserAccountProviderMock!
    private var simplyeLibraryAccountProviderMock: TPPCurrentLibraryAccountProviderMock!
    private var ageCheck: TPPAgeCheck!
    private var presenterSpy: AgeVerificationPresenterSpy!
    private var defaultUserAboveAgeLimit = false

    override func setUpWithError() throws {
        try super.setUpWithError()
        simplyeLibraryAccountProviderMock = TPPCurrentLibraryAccountProviderMock()
        userAccountProviderMock = TPPUserAccountProviderMock()
        defaultUserAboveAgeLimit = simplyeLibraryAccountProviderMock.currentAccount?.details?.userAboveAgeLimit ?? false
        simplyeLibraryAccountProviderMock.currentAccount?.details?.userAboveAgeLimit = false
        if let account = simplyeLibraryAccountProviderMock.currentAccount,
           let details = account.details {
            account._setState(.detailsLoaded(details))
        }
        presenterSpy = AgeVerificationPresenterSpy()
        ageCheck = TPPAgeCheck(ageCheckChoiceStorage: TPPAgeCheckChoiceStorageMock(),
                               presentAgeVerification: presenterSpy.present)
    }

    override func tearDownWithError() throws {
        simplyeLibraryAccountProviderMock.currentAccount?.details?.userAboveAgeLimit = defaultUserAboveAgeLimit
        #if DEBUG
        AccountStateStore.shared._resetAllForTesting()
        #endif
    }

    /// The age-check screen goes through the injected presenter, wrapped in a
    /// navigation controller, so tests never put it on the host window.
    func testVerify_WhenAgeNotYetChecked_PresentsAgeCheckScreenThroughPresenter() throws {
        var completions = 0
        ageCheck.verifyCurrentAccountAgeRequirement(userAccountProvider: userAccountProviderMock,
                                                    currentLibraryAccountProvider: simplyeLibraryAccountProviderMock) { _ in
            completions += 1
        }
        ageCheck.flushPendingForTests()
        drainMainQueue()

        XCTAssertEqual(presenterSpy.presented.count, 1)
        let nav = try XCTUnwrap(presenterSpy.presented.first as? UINavigationController)
        XCTAssertTrue(nav.viewControllers.first is TPPAgeCheckViewController)

        ageCheck.didCompleteAgeCheck(Calendar.current.component(.year, from: Date()) - 30)
        ageCheck.flushPendingForTests()
        XCTAssertEqual(completions, 1)
    }

    /// A second request while the screen is up queues its completion rather
    /// than presenting a second screen; both completions fire once answered.
    func testVerify_WhileAlreadyPresenting_DoesNotPresentAgain() throws {
        var completions = 0
        for _ in 0..<2 {
            ageCheck.verifyCurrentAccountAgeRequirement(userAccountProvider: userAccountProviderMock,
                                                        currentLibraryAccountProvider: simplyeLibraryAccountProviderMock) { _ in
                completions += 1
            }
        }
        ageCheck.flushPendingForTests()
        drainMainQueue()

        XCTAssertEqual(presenterSpy.presented.count, 1)

        ageCheck.didCompleteAgeCheck(Calendar.current.component(.year, from: Date()) - 30)
        ageCheck.flushPendingForTests()
        XCTAssertEqual(completions, 2)
    }

    /// Every request waiting on the sheet completes once, with `false`, when the
    /// sheet is closed without an answer.
    func testDismiss_CompletesEveryWaitingRequestOnceWithFalse() throws {
        var results: [Bool] = []
        for _ in 0..<2 {
            ageCheck.verifyCurrentAccountAgeRequirement(userAccountProvider: userAccountProviderMock,
                                                        currentLibraryAccountProvider: simplyeLibraryAccountProviderMock) {
                results.append($0)
            }
        }
        ageCheck.flushPendingForTests()
        drainMainQueue()

        ageCheck.didFailAgeCheck()
        ageCheck.flushPendingForTests()

        XCTAssertEqual(results, [false, false])
    }

    /// A dismissal leaves the check unanswered, so the next request shows the
    /// sheet again instead of reusing a result.
    func testDismiss_ThenVerifyAgain_PresentsTheSheetAgain() throws {
        ageCheck.verifyCurrentAccountAgeRequirement(userAccountProvider: userAccountProviderMock,
                                                    currentLibraryAccountProvider: simplyeLibraryAccountProviderMock) { _ in }
        ageCheck.flushPendingForTests()
        drainMainQueue()
        ageCheck.didFailAgeCheck()
        ageCheck.flushPendingForTests()

        var secondResult: Bool?
        ageCheck.verifyCurrentAccountAgeRequirement(userAccountProvider: userAccountProviderMock,
                                                    currentLibraryAccountProvider: simplyeLibraryAccountProviderMock) {
            secondResult = $0
        }
        ageCheck.flushPendingForTests()
        drainMainQueue()

        XCTAssertEqual(presenterSpy.presented.count, 2)
        XCTAssertNil(secondResult, "the second request waits for the new sheet")
    }

    /// A request completed by a dismissal is not completed again when a later
    /// sheet is answered.
    func testDismiss_ThenAnswerALaterSheet_CompletesEachRequestOnce() throws {
        var firstResults: [Bool] = []
        ageCheck.verifyCurrentAccountAgeRequirement(userAccountProvider: userAccountProviderMock,
                                                    currentLibraryAccountProvider: simplyeLibraryAccountProviderMock) {
            firstResults.append($0)
        }
        ageCheck.flushPendingForTests()
        drainMainQueue()
        ageCheck.didFailAgeCheck()
        ageCheck.flushPendingForTests()

        var secondResults: [Bool] = []
        ageCheck.verifyCurrentAccountAgeRequirement(userAccountProvider: userAccountProviderMock,
                                                    currentLibraryAccountProvider: simplyeLibraryAccountProviderMock) {
            secondResults.append($0)
        }
        ageCheck.flushPendingForTests()
        drainMainQueue()
        ageCheck.didCompleteAgeCheck(Calendar.current.component(.year, from: Date()) - 30)
        ageCheck.flushPendingForTests()

        XCTAssertEqual(firstResults, [false])
        XCTAssertEqual(secondResults, [true])
    }

    /// An answer through the sheet is recorded on the library's details, which
    /// the catalog reads to choose the feed.
    func testAnswerOfAge_MarksTheLibraryAboveTheAgeLimit() throws {
        ageCheck.verifyCurrentAccountAgeRequirement(userAccountProvider: userAccountProviderMock,
                                                    currentLibraryAccountProvider: simplyeLibraryAccountProviderMock) { _ in }
        ageCheck.flushPendingForTests()
        drainMainQueue()

        ageCheck.didCompleteAgeCheck(Calendar.current.component(.year, from: Date()) - 30)
        ageCheck.flushPendingForTests()

        XCTAssertEqual(simplyeLibraryAccountProviderMock.currentAccount?.details?.userAboveAgeLimit, true)
    }
}

/// The outcome the Settings row acts on, from the real age check. A request that
/// ends without an answer must say so, because an under-age answer removes the
/// library's downloads and shelf.
@MainActor
final class TPPAgeCheckOutcomeTests: XCTestCase {
    private var userAccountProvider: TPPUserAccountProviderMock!
    private var libraryProvider: TPPCurrentLibraryAccountProviderMock!
    private var presenter: AgeVerificationPresenterSpy!
    private var savedUserAboveAgeLimit = false

    override func setUpWithError() throws {
        try super.setUpWithError()
        libraryProvider = TPPCurrentLibraryAccountProviderMock()
        userAccountProvider = TPPUserAccountProviderMock()
        savedUserAboveAgeLimit = libraryProvider.currentAccount?.details?.userAboveAgeLimit ?? false
        libraryProvider.currentAccount?.details?.userAboveAgeLimit = false
        presenter = AgeVerificationPresenterSpy()
    }

    override func tearDownWithError() throws {
        libraryProvider.currentAccount?.details?.userAboveAgeLimit = savedUserAboveAgeLimit
        #if DEBUG
        AccountStateStore.shared._resetAllForTesting()
        #endif
        try super.tearDownWithError()
    }

    func testDismissedSheet_ReportsUnanswered() throws {
        let ageCheck = makeAgeCheck()
        var outcomes: [TPPAgeCheckOutcome] = []
        ageCheck.checkCurrentAccountAge(userAccountProvider: userAccountProvider,
                                        currentLibraryAccountProvider: libraryProvider) { outcomes.append($0) }
        ageCheck.flushPendingForTests()
        drainMainQueue()

        ageCheck.didFailAgeCheck()
        ageCheck.flushPendingForTests()
        drainMainQueue()

        XCTAssertEqual(outcomes, [.unanswered])
    }

    /// A main-actor caller's closure must not run off the main thread: the
    /// outcome is delivered on main even when the request starts elsewhere.
    func testOutcome_RequestedFromABackgroundQueue_IsDeliveredOnMain() throws {
        libraryProvider.currentAccount = nil
        let ageCheck = makeAgeCheck()
        let delivered = expectation(description: "outcome delivered")
        let request = BackgroundAgeRequest(ageCheck: ageCheck,
                                           userAccountProvider: userAccountProvider,
                                           libraryProvider: libraryProvider)
        DispatchQueue.global(qos: .utility).async {
            request.start { delivered.fulfill() }
        }
        wait(for: [delivered], timeout: 5) // STARVE-001-OK: no-library path ends on the serial queue, then one main-queue hop
        XCTAssertEqual(request.deliveredOnMain, true)
    }

    func testAnswerOfAge_ReportsAboveAgeLimit() throws {
        XCTAssertEqual(try outcome(afterAnsweringBirthYear: Calendar.current.component(.year, from: Date()) - 30),
                       [.aboveAgeLimit])
    }

    func testAnswerUnderAge_ReportsBelowAgeLimit() throws {
        XCTAssertEqual(try outcome(afterAnsweringBirthYear: Calendar.current.component(.year, from: Date()) - 5),
                       [.belowAgeLimit])
    }

    func testNoCurrentLibrary_ReportsUnanswered() async throws {
        libraryProvider.currentAccount = nil
        let outcomes = await outcomeWithoutSheet()
        XCTAssertEqual(outcomes, [.unanswered])
    }

    func testLibraryDetailsFailedToLoad_ReportsUnanswered() async throws {
        libraryProvider.currentAccount?._setState(.detailsFailed(.authDocumentFetchFailed(underlyingDescription: "test")))
        let outcomes = await outcomeWithoutSheet()
        XCTAssertEqual(outcomes, [.unanswered])
    }

    func testLibraryDetailsNotReadyInTime_ReportsUnanswered() async throws {
        libraryProvider.currentAccount?._setState(.detailsLoading)
        let outcomes = await outcomeWithoutSheet(readinessTimeout: 0.05)
        XCTAssertEqual(outcomes, [.unanswered])
    }

    // MARK: - Helpers

    private func makeAgeCheck(readinessTimeout: TimeInterval = 1) -> TPPAgeCheck {
        TPPAgeCheck(ageCheckChoiceStorage: TPPAgeCheckChoiceStorageMock(),
                    presentAgeVerification: presenter.present,
                    readinessTimeout: readinessTimeout)
    }

    private func outcome(afterAnsweringBirthYear year: Int) throws -> [TPPAgeCheckOutcome] {
        let ageCheck = makeAgeCheck()
        var outcomes: [TPPAgeCheckOutcome] = []
        ageCheck.checkCurrentAccountAge(userAccountProvider: userAccountProvider,
                                        currentLibraryAccountProvider: libraryProvider) { outcomes.append($0) }
        ageCheck.flushPendingForTests()
        drainMainQueue()
        ageCheck.didCompleteAgeCheck(year)
        ageCheck.flushPendingForTests()
        drainMainQueue()
        return outcomes
    }

    /// Paths that end before any sheet is shown; waits for the one outcome.
    private func outcomeWithoutSheet(readinessTimeout: TimeInterval = 1) async -> [TPPAgeCheckOutcome] {
        let ageCheck = makeAgeCheck(readinessTimeout: readinessTimeout)
        let done = expectation(description: "outcome")
        var outcomes: [TPPAgeCheckOutcome] = []
        ageCheck.checkCurrentAccountAge(userAccountProvider: userAccountProvider,
                                        currentLibraryAccountProvider: libraryProvider) {
            outcomes.append($0)
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5) // STARVE-001-OK: ends on the serial queue; the slowest path is awaitReady(timeout:) at readinessTimeout (0.05 s here)
        XCTAssertEqual(presenter.presented.count, 0, "premise: no sheet on this path")
        return outcomes
    }
}

/// Starts an age-check request from whatever thread calls `start` and records
/// where the outcome arrived. `@unchecked Sendable`: the providers are only read
/// by the age check, and `deliveredOnMain` is guarded by the lock.
private final class BackgroundAgeRequest: @unchecked Sendable {
    private let ageCheck: TPPAgeCheck
    private let userAccountProvider: TPPUserAccountProvider
    private let libraryProvider: TPPCurrentLibraryAccountProvider
    private let lock = NSLock()
    private var _deliveredOnMain: Bool?

    init(ageCheck: TPPAgeCheck,
         userAccountProvider: TPPUserAccountProvider,
         libraryProvider: TPPCurrentLibraryAccountProvider) {
        self.ageCheck = ageCheck
        self.userAccountProvider = userAccountProvider
        self.libraryProvider = libraryProvider
    }

    var deliveredOnMain: Bool? { lock.withLock { _deliveredOnMain } }

    func start(onOutcome: @escaping () -> Void) {
        ageCheck.checkCurrentAccountAge(userAccountProvider: userAccountProvider,
                                        currentLibraryAccountProvider: libraryProvider) { [self] _ in
            let onMain = Thread.isMainThread
            lock.withLock { _deliveredOnMain = onMain }
            onOutcome()
        }
    }
}
