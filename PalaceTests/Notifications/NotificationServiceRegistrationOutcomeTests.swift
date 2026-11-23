//
//  NotificationServiceRegistrationOutcomeTests.swift
//  PalaceTests
//
//  A deferred FCM token registration retries on the next trigger, so a single
//  deferral is an outcome event, not an error. Registration that keeps being
//  deferred within one session is still filed as an error.
//

import XCTest
import Combine
import PalaceCatalog
@testable import Palace

private final class OutcomeAccountsProvider: NSObject, TPPLibraryAccountsProvider, @unchecked Sendable {
    func reportSignInProgress(_ progress: SignInProgress) {}
    private let account: Account
    init(account: Account) { self.account = account; super.init() }

    var currentAccount: Account? { account }
    var currentAccountId: String? { account.uuid }
    var tppAccountUUID: String { account.uuid }
    func account(_ uuid: String) -> Account? { uuid == account.uuid ? account : nil }
    func userAccount(for uuid: String) -> TPPUserAccount { TPPUserAccountMock.sharedAccount(libraryUUID: uuid) }
    var currentUserAccount: TPPUserAccount { userAccount(for: account.uuid) }
}

final class NotificationServiceRegistrationOutcomeTests: XCTestCase {

    private var errorLogger: ErrorLoggerSpy!
    private var outcomes: OutcomeEventRecorderSpy!

    override func setUp() {
        super.setUp()
        errorLogger = ErrorLoggerSpy()
        outcomes = OutcomeEventRecorderSpy()
    }

    override func tearDown() {
        errorLogger = nil
        outcomes = nil
        #if DEBUG
        AccountStateStore.shared._resetAllForTesting()
        #endif
        super.tearDown()
    }

    private func makeFailedAccount(_ error: AccountLoadError) -> Account {
        let uuid = "outcome-\(UUID().uuidString)"
        let metadata = OPDS2Publication.Metadata(updated: Date(), description: nil, id: uuid, title: "FCM outcome fixture")
        let account = Account(publication: OPDS2Publication(links: [], metadata: metadata, images: nil),
                              imageCache: MockImageCache())
        account._setState(.detailsFailed(error))
        return account
    }

    private func makeService(account: Account) -> NotificationService {
        NotificationService(
            authStatePublisher: PassthroughSubject<TPPAccountAuthState, Never>().eraseToAnyPublisher(),
            onAuthStateRetryRequested: {},
            accountsManager: OutcomeAccountsProvider(account: account),
            currentLibraryChanges: PassthroughSubject<CurrentLibraryChange, Never>().eraseToAnyPublisher(),
            signInProgress: PassthroughSubject<SignInProgress, Never>().eraseToAnyPublisher(),
            errorLogger: errorLogger,
            outcomeRecorder: outcomes
        )
    }

    private func wait(upTo seconds: TimeInterval, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    /// Runs one registration attempt to completion: the claim is released only
    /// when the attempt's Task returns.
    private func runAttempt(_ service: NotificationService, account: Account) {
        service.updateToken()
        XCTAssertTrue(wait(upTo: 5.0) { !service.isRegistrationClaimed(account.uuid) },
                      "the attempt must finish so its reports can be read")
    }

    private var deferrals: [OutcomeEvent] {
        outcomes.events(named: "fcm_registration").filter { $0.parameters["outcome"] == "deferred" }
    }

    // MARK: - Auth document fetch failed

    func testUpdateToken_WhenAuthDocumentFetchFailed_RecordsDeferralNotError() {
        let account = makeFailedAccount(.authDocumentFetchFailed(underlyingDescription: "timeout"))
        let service = makeService(account: account)

        runAttempt(service, account: account)

        XCTAssertTrue(errorLogger.loggedSummaries.isEmpty,
                      "a fetch failure is already filed as 700 and registration retries on the next trigger")
        XCTAssertEqual(deferrals.count, 1)
        XCTAssertEqual(deferrals.first?.parameters["reason"], "account_load_failed")
    }

    func testUpdateToken_WhenDeferredRepeatedly_LogsOneFinalFailure() {
        let account = makeFailedAccount(.authDocumentFetchFailed(underlyingDescription: "timeout"))
        let service = makeService(account: account)

        for _ in 0..<NotificationService.deferralsBeforeFailure {
            runAttempt(service, account: account)
        }
        runAttempt(service, account: account)

        XCTAssertEqual(errorLogger.loggedSummaries,
                       ["[FCM_REG] token registration failed: deferred repeatedly without success"],
                       "registration that never succeeds in the session must still reach the error channel, once")
        XCTAssertEqual(deferrals.count, NotificationService.deferralsBeforeFailure + 1)
    }

    func testUpdateToken_WhenDeferredOnceLessThanTheLimit_LogsNoError() {
        let account = makeFailedAccount(.authDocumentFetchFailed(underlyingDescription: "timeout"))
        let service = makeService(account: account)

        for _ in 0..<(NotificationService.deferralsBeforeFailure - 1) {
            runAttempt(service, account: account)
        }

        XCTAssertTrue(errorLogger.loggedSummaries.isEmpty)
    }

    func testRegistrationSuccess_RecordsSuccessAndRestartsTheDeferralCount() {
        let account = makeFailedAccount(.authDocumentFetchFailed(underlyingDescription: "timeout"))
        let service = makeService(account: account)

        for _ in 0..<(NotificationService.deferralsBeforeFailure - 1) {
            runAttempt(service, account: account)
        }
        service.recordRegistrationSuccess(accountUUID: account.uuid, reason: "token_saved")
        for _ in 0..<(NotificationService.deferralsBeforeFailure - 1) {
            runAttempt(service, account: account)
        }

        XCTAssertTrue(errorLogger.loggedSummaries.isEmpty,
                      "a confirmed registration ends the run of deferrals")
        let successes = outcomes.events(named: "fcm_registration").filter { $0.parameters["outcome"] == "success" }
        XCTAssertEqual(successes.count, 1)
        XCTAssertEqual(successes.first?.parameters["reason"], "token_saved")
    }

    // MARK: - Failures that stay errors

    func testUpdateToken_WhenAuthDocumentMalformed_StillLogsError() {
        let account = makeFailedAccount(.malformedAuthDocument(reason: "no links"))
        let service = makeService(account: account)

        runAttempt(service, account: account)

        XCTAssertEqual(errorLogger.loggedSummaries, ["[FCM_REG] token registration deferred: account load failed"])
        XCTAssertTrue(deferrals.isEmpty)
    }

    func testUpdateToken_WhenAccountNotFound_StillLogsError() {
        let account = makeFailedAccount(.accountNotFound(uuid: "gone"))
        let service = makeService(account: account)

        runAttempt(service, account: account)

        XCTAssertEqual(errorLogger.loggedSummaries, ["[FCM_REG] token registration deferred: account load failed"])
    }

    // MARK: - Profile fetch returned nil

    func testProfileFetchNil_RecordsDeferralNotError() {
        let account = makeFailedAccount(.authDocumentFetchFailed(underlyingDescription: "unused"))
        let service = makeService(account: account)

        service.recordProfileFetchDeferral(for: account, authState: .credentialsStale)

        XCTAssertTrue(errorLogger.loggedSummaries.isEmpty,
                      "the /patrons/me/ failure behind this is filed by the profile fetch itself")
        XCTAssertEqual(deferrals.first?.parameters["reason"], "profile_fetch_nil")
        XCTAssertEqual(deferrals.first?.parameters["auth_state"], "credentialsStale")
    }
}
