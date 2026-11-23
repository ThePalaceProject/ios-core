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

/// Holds several accounts; `current` decides which one `updateToken()` registers.
private final class OutcomeAccountsProvider: NSObject, TPPLibraryAccountsProvider, @unchecked Sendable {
    func reportSignInProgress(_ progress: SignInProgress) {}
    private let lock = NSLock()
    private let accounts: [Account]
    private var _current: Account
    init(accounts: [Account]) { self.accounts = accounts; self._current = accounts[0]; super.init() }

    var current: Account {
        get { lock.withLock { _current } }
        set { lock.withLock { _current = newValue } }
    }
    var currentAccount: Account? { current }
    var currentAccountId: String? { current.uuid }
    var tppAccountUUID: String { current.uuid }
    func account(_ uuid: String) -> Account? { accounts.first { $0.uuid == uuid } }
    func userAccount(for uuid: String) -> TPPUserAccount { TPPUserAccountMock.sharedAccount(libraryUUID: uuid) }
    var currentUserAccount: TPPUserAccount { userAccount(for: current.uuid) }
}

/// Serves a fixed profile-fetch result to the service.
private final class ProfileFetchStub: @unchecked Sendable {
    private let lock = NSLock()
    private var _result: ProfileDocumentFetch = .failedAndReported
    private var _calls = 0
    var result: ProfileDocumentFetch {
        get { lock.withLock { _result } }
        set { lock.withLock { _result = newValue } }
    }
    var calls: Int { lock.withLock { _calls } }
    func fetch(_ account: Account) -> ProfileDocumentFetch {
        lock.withLock { _calls += 1; return _result }
    }
}

final class NotificationServiceRegistrationOutcomeTests: XCTestCase {

    private var errorLogger: ErrorLoggerSpy!
    private var outcomes: OutcomeEventRecorderSpy!
    private var profileFetch: ProfileFetchStub!
    private var existsReply: Bool??
    private var saveReply: Bool?

    private let endpoint = URL(string: "https://library.test/patrons/me/devices")!

    override func setUp() {
        super.setUp()
        TPPUserAccountMock.resetShared()
        errorLogger = ErrorLoggerSpy()
        outcomes = OutcomeEventRecorderSpy()
        profileFetch = ProfileFetchStub()
        existsReply = nil
        saveReply = nil
    }

    override func tearDown() {
        errorLogger = nil
        outcomes = nil
        profileFetch = nil
        TPPUserAccountMock.resetShared()
        #if DEBUG
        AccountStateStore.shared._resetAllForTesting()
        #endif
        super.tearDown()
    }

    // MARK: - Fixtures

    private func makeAccount() -> Account {
        let uuid = "outcome-\(UUID().uuidString)"
        let metadata = OPDS2Publication.Metadata(updated: Date(), description: nil, id: uuid, title: "FCM outcome fixture")
        return Account(publication: OPDS2Publication(links: [], metadata: metadata, images: nil),
                       imageCache: MockImageCache())
    }

    private func makeFailedAccount(_ error: AccountLoadError) -> Account {
        let account = makeAccount()
        account._setState(.detailsFailed(error))
        return account
    }

    /// A ready account with real details, so registration reaches the profile fetch.
    private func makeLoadedAccount(authState: TPPAccountAuthState) throws -> Account {
        let account = makeAccount()
        let url = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: "nypl_authentication_document", withExtension: "json"))
        account.authenticationDocument = try OPDS2AuthenticationDocument.fromData(Data(contentsOf: url))
        account._setState(.detailsLoaded(try XCTUnwrap(account.details)))
        TPPUserAccountMock.sharedAccount(libraryUUID: account.uuid).setAuthState(authState)
        return account
    }

    private func makeService(accounts: [Account]) -> (NotificationService, OutcomeAccountsProvider) {
        let provider = OutcomeAccountsProvider(accounts: accounts)
        let fetch = profileFetch!
        let service = NotificationService(
            authStatePublisher: PassthroughSubject<TPPAccountAuthState, Never>().eraseToAnyPublisher(),
            onAuthStateRetryRequested: {},
            accountsManager: provider,
            currentLibraryChanges: PassthroughSubject<CurrentLibraryChange, Never>().eraseToAnyPublisher(),
            signInProgress: PassthroughSubject<SignInProgress, Never>().eraseToAnyPublisher(),
            errorLogger: errorLogger,
            outcomeRecorder: outcomes,
            profileFetcher: { fetch.fetch($0) },
            tokenExistsCheck: { [unowned self] _, _, completion in completion(self.existsReply ?? nil) },
            tokenSaver: { [unowned self] _, _, completion in completion(self.saveReply ?? false) }
        )
        return (service, provider)
    }

    private func makeService(account: Account) -> NotificationService {
        makeService(accounts: [account]).0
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

    private func outcomeEvents(_ outcome: String) -> [OutcomeEvent] {
        outcomes.events(named: "fcm_registration").filter { $0.parameters["outcome"] == outcome }
    }

    private var deferrals: [OutcomeEvent] { outcomeEvents("deferred") }

    private static let finalFailure = "[FCM_REG] token registration failed: deferred repeatedly without success"

    // MARK: - Deferral limit

    func testUpdateToken_WhenAuthDocumentFetchFailed_RecordsDeferralNotError() {
        let account = makeFailedAccount(.authDocumentFetchFailed(underlyingDescription: "timeout"))
        let service = makeService(account: account)

        runAttempt(service, account: account)

        XCTAssertTrue(errorLogger.loggedSummaries.isEmpty,
                      "a fetch failure is already filed as 700 and registration retries on the next trigger")
        XCTAssertEqual(deferrals.count, 1)
        XCTAssertEqual(deferrals.first?.parameters["reason"], "account_load_failed")
    }

    func testUpdateToken_WhenDeferredExactlyAtTheLimit_LogsOneError() {
        let account = makeFailedAccount(.authDocumentFetchFailed(underlyingDescription: "timeout"))
        let service = makeService(account: account)

        for _ in 0..<NotificationService.deferralsBeforeFailure {
            runAttempt(service, account: account)
        }

        XCTAssertEqual(errorLogger.loggedSummaries, [Self.finalFailure])
    }

    /// Filed once per account per session: deferrals after the limit are
    /// counted as outcomes but not filed again.
    func testUpdateToken_WhenDeferredPastTheLimit_LogsOnlyOneError() {
        let account = makeFailedAccount(.authDocumentFetchFailed(underlyingDescription: "timeout"))
        let service = makeService(account: account)

        for _ in 0..<(NotificationService.deferralsBeforeFailure + 2) {
            runAttempt(service, account: account)
        }

        XCTAssertEqual(errorLogger.loggedSummaries, [Self.finalFailure])
        XCTAssertEqual(deferrals.count, NotificationService.deferralsBeforeFailure + 2)
    }

    func testUpdateToken_WhenDeferredBelowTheLimit_LogsNoError() {
        let account = makeFailedAccount(.authDocumentFetchFailed(underlyingDescription: "timeout"))
        let service = makeService(account: account)

        for _ in 0..<(NotificationService.deferralsBeforeFailure - 1) {
            runAttempt(service, account: account)
        }

        XCTAssertTrue(errorLogger.loggedSummaries.isEmpty)
    }

    /// The limit is per account: deferrals on two libraries do not add up.
    func testUpdateToken_DeferralsSplitAcrossTwoAccounts_LogNoError() {
        let first = makeFailedAccount(.authDocumentFetchFailed(underlyingDescription: "timeout"))
        let second = makeFailedAccount(.authDocumentFetchFailed(underlyingDescription: "timeout"))
        let (service, provider) = makeService(accounts: [first, second])
        let perAccount = NotificationService.deferralsBeforeFailure - 1

        for _ in 0..<perAccount { runAttempt(service, account: first) }
        provider.current = second
        for _ in 0..<perAccount { runAttempt(service, account: second) }

        XCTAssertEqual(deferrals.count, perAccount * 2)
        XCTAssertTrue(errorLogger.loggedSummaries.isEmpty)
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

    // MARK: - Profile fetch

    func testUpdateToken_WhenProfileFetchFailedAndReported_RecordsDeferralNotError() throws {
        let account = try makeLoadedAccount(authState: .credentialsStale)
        let service = makeService(account: account)
        profileFetch.result = .failedAndReported

        runAttempt(service, account: account)

        XCTAssertEqual(profileFetch.calls, 1, "precondition: registration must reach the profile fetch")
        XCTAssertTrue(errorLogger.loggedSummaries.isEmpty,
                      "the /patrons/me/ failure behind this is filed by the profile fetch itself")
        XCTAssertEqual(deferrals.first?.parameters["reason"], "profile_fetch_nil")
        XCTAssertEqual(deferrals.first?.parameters["auth_state"], "credentialsStale")
    }

    /// A fetch that was never sent reports nothing on its own, so the first
    /// one in a launch is filed as an error.
    func testUpdateToken_WhenProfileFetchNotAttempted_LogsOneErrorPerLaunch() throws {
        let account = try makeLoadedAccount(authState: .loggedIn)
        let service = makeService(account: account)
        profileFetch.result = .skippedCredentialsCannotAuthenticate

        let unsent = "[FCM_REG] token registration deferred: profile fetch not attempted, credentials cannot authenticate"

        runAttempt(service, account: account)
        XCTAssertEqual(errorLogger.loggedSummaries, [unsent], "the first unsent fetch in a launch is filed")

        runAttempt(service, account: account)
        XCTAssertEqual(errorLogger.loggedSummaries, [unsent], "later ones in the same launch are not")
        XCTAssertEqual(deferrals.count, 2)
        XCTAssertEqual(deferrals.first?.parameters["reason"], "profile_fetch_not_attempted")
    }

    func testUpdateToken_WhenPatronSignedOut_RecordsNothing() throws {
        let account = try makeLoadedAccount(authState: .loggedOut)
        let service = makeService(account: account)
        profileFetch.result = .skippedCredentialsCannotAuthenticate

        runAttempt(service, account: account)

        XCTAssertTrue(errorLogger.loggedSummaries.isEmpty)
        XCTAssertTrue(deferrals.isEmpty)
    }

    func testUpdateToken_WhenLibraryHasNoProfileURL_RecordsUnsupported() throws {
        let account = try makeLoadedAccount(authState: .loggedIn)
        let service = makeService(account: account)
        profileFetch.result = .skippedNoProfileURL

        runAttempt(service, account: account)

        XCTAssertTrue(errorLogger.loggedSummaries.isEmpty)
        XCTAssertTrue(deferrals.isEmpty)
        XCTAssertEqual(outcomeEvents("unsupported").first?.parameters["reason"], "no_profile_url")
    }

    // MARK: - After the FCM token arrives

    func testContinueRegistration_WhenTokenUnavailable_RecordsDeferral() {
        let account = makeAccount()
        let service = makeService(account: account)

        service.continueRegistration(for: account, token: nil, endpointUrl: endpoint)

        XCTAssertEqual(deferrals.map { $0.parameters["reason"] }, ["fcm_token_unavailable"])
        XCTAssertFalse(account.hasUpdatedToken)
    }

    func testContinueRegistration_WhenExistsCheckInconclusive_RecordsDeferral() {
        let account = makeAccount()
        let service = makeService(account: account)
        existsReply = .some(nil)

        service.continueRegistration(for: account, token: "fcm", endpointUrl: endpoint)

        XCTAssertEqual(deferrals.map { $0.parameters["reason"] }, ["exists_check_inconclusive"])
        XCTAssertFalse(account.hasUpdatedToken)
    }

    func testContinueRegistration_WhenTokenAlreadyRegistered_RecordsSuccess() {
        let account = makeAccount()
        let service = makeService(account: account)
        existsReply = .some(true)

        service.continueRegistration(for: account, token: "fcm", endpointUrl: endpoint)

        XCTAssertEqual(outcomeEvents("success").map { $0.parameters["reason"] }, ["token_already_registered"])
        XCTAssertTrue(account.hasUpdatedToken)
        XCTAssertTrue(deferrals.isEmpty)
    }

    func testContinueRegistration_WhenSaveSucceeds_RecordsSuccess() {
        let account = makeAccount()
        let service = makeService(account: account)
        existsReply = .some(false)
        saveReply = true

        service.continueRegistration(for: account, token: "fcm", endpointUrl: endpoint)

        XCTAssertEqual(outcomeEvents("success").map { $0.parameters["reason"] }, ["token_saved"])
        XCTAssertTrue(account.hasUpdatedToken)
    }

    func testContinueRegistration_WhenSaveFails_RecordsDeferral() {
        let account = makeAccount()
        let service = makeService(account: account)
        existsReply = .some(false)
        saveReply = false

        service.continueRegistration(for: account, token: "fcm", endpointUrl: endpoint)

        XCTAssertEqual(deferrals.map { $0.parameters["reason"] }, ["save_failed"])
        XCTAssertFalse(account.hasUpdatedToken)
    }

    /// A confirmed registration ends the run of deferrals, whichever arm confirmed it.
    func testContinueRegistration_SuccessRestartsTheDeferralCount() {
        let account = makeAccount()
        let service = makeService(account: account)
        let belowLimit = NotificationService.deferralsBeforeFailure - 1

        for _ in 0..<belowLimit {
            service.continueRegistration(for: account, token: nil, endpointUrl: endpoint)
        }
        existsReply = .some(false)
        saveReply = true
        service.continueRegistration(for: account, token: "fcm", endpointUrl: endpoint)
        for _ in 0..<belowLimit {
            service.continueRegistration(for: account, token: nil, endpointUrl: endpoint)
        }

        XCTAssertTrue(errorLogger.loggedSummaries.isEmpty)
        XCTAssertEqual(deferrals.count, belowLimit * 2)
    }

    func testContinueRegistration_AlreadyRegisteredAlsoRestartsTheDeferralCount() {
        let account = makeAccount()
        let service = makeService(account: account)
        let belowLimit = NotificationService.deferralsBeforeFailure - 1

        for _ in 0..<belowLimit {
            service.continueRegistration(for: account, token: nil, endpointUrl: endpoint)
        }
        existsReply = .some(true)
        service.continueRegistration(for: account, token: "fcm", endpointUrl: endpoint)
        for _ in 0..<belowLimit {
            service.continueRegistration(for: account, token: nil, endpointUrl: endpoint)
        }

        XCTAssertTrue(errorLogger.loggedSummaries.isEmpty)
    }
}
