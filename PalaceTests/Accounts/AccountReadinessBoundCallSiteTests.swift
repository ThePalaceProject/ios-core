//
//  AccountReadinessBoundCallSiteTests.swift
//  PalaceTests
//
//  Each call site that waits for account readiness must end that wait within
//  its bound when the account stays at `.detailsLoading`, and then take its
//  ordinary failure path. Every test injects a zero bound, so a site that
//  ignores its bound waits the 30 s default and fails at the safety net.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
import ReadiumShared
import PalaceCatalog
import PalaceBookModel
import PalacePreferences
@testable import Palace

/// Returns the task's value, or nil if it is still running after `seconds`.
/// The net matters only when a wait is not bounded: the test then fails here
/// instead of hanging until the runner kills it. It returns at the net even
/// when the task ignores cancellation (a completion-handler bridge does).
private func valueWithinSafetyNet<T: Sendable>(_ task: Task<T, Never>, seconds: UInt64 = 10) async -> T? {
    let once = ResumeOnce<T?>()
    let result = await withCheckedContinuation { continuation in
        once.arm(continuation)
        Task { once.resume(with: await task.value) }
        Task {
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            once.resume(with: nil)
        }
    }
    if result == nil { task.cancel() }
    return result
}

/// Resumes a continuation exactly once, from whichever caller comes first.
/// `arm` runs inside `withCheckedContinuation` before either racer starts.
private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?

    func arm(_ continuation: CheckedContinuation<T, Never>) {
        lock.withLock { self.continuation = continuation }
    }

    func resume(with value: T) {
        let pending = lock.withLock { () -> CheckedContinuation<T, Never>? in
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(returning: value)
    }
}

private func makeAccount(_ name: String) -> Account {
    let metadata = OPDS2Publication.Metadata(updated: Date(), description: nil,
                                             id: "\(name)-\(UUID().uuidString)", title: name)
    let pub = OPDS2Publication(links: [], metadata: metadata, images: nil)
    return Account(publication: pub, imageCache: MockImageCache())
}

// MARK: - Sites that read `AccountsManager.currentAccount`

@MainActor
final class AccountReadinessBoundCallSiteTests: PalaceWiringTestCase {

    private var manager: AccountsManager!
    private var account: Account!
    private var restoreSeed: (() -> Void)?

    override func setUp() {
        super.setUp()
        manager = makeFreshAccountsManager(defaults: Self.testUserDefaults())
        account = makeAccount("never-ready")
        restoreSeed = manager._seedAccountForTesting(account)
        account._setState(.detailsLoading)
    }

    override func tearDown() {
        restoreSeed?()
        restoreSeed = nil
        #if DEBUG
        AccountStateStore.shared._resetAllForTesting()
        #endif
        account = nil
        manager = nil
        super.tearDown()
    }

    private func assertStillLoading(file: StaticString = #filePath, line: UInt = #line) {
        guard case .detailsLoading = account.loadState else {
            return XCTFail("The timeout must leave the account loading so a later drive can resolve it; got \(account.loadState)", file: file, line: line)
        }
    }

    /// CarPlay shows its "auth required" alert instead of doing nothing when the account never loads.
    func testCarPlayIsAuthenticated_whenAccountNeverReady_returnsFalseWithinBound() async {
        XCTAssertNotNil(manager.currentAccount, "precondition: the seed must make currentAccount resolve")
        let manager = self.manager!
        let check = Task { @MainActor in
            await CarPlayAuthHelper.isAuthenticated(accountsManager: manager, readinessTimeout: 0)
        }

        let authenticated = await valueWithinSafetyNet(check)

        XCTAssertEqual(authenticated, false, "nil means CarPlay was still waiting on the account")
        assertStillLoading()
    }

    /// A hold-notification tap finishes (and calls the system completion handler) when the account never loads.
    func testDecideHoldNavigation_whenAccountNeverReady_skipsWithinBound() async {
        let account = self.account!
        let decision = Task { @MainActor in
            await NotificationService.decideHoldNavigation(currentAccount: account, readinessTimeout: 0)
        }

        let outcome = await valueWithinSafetyNet(decision)

        XCTAssertEqual(outcome, .skipDetailsFailed, "nil means the tap was still waiting on the account")
    }

    /// The audiobook open reaches its stored-credentials fallback instead of waiting forever.
    func testAudiobookIsUserAuthenticated_whenAccountNeverReady_fallsBackWithinBound() async {
        XCTAssertNotNil(manager.currentAccount, "precondition: the seed must make currentAccount resolve")
        XCTAssertFalse(manager.userAccount(for: account.uuid).hasCredentials(),
                       "precondition: no stored credentials, so the fallback answers false")
        let sut = AudiobookSessionManager(
            appContainer: makeTestAppContainer(accountsManager: manager, bookRegistry: TPPBookRegistryMock()),
            accountReadinessTimeout: 0)
        let check = Task { @MainActor in await sut.isUserAuthenticated() }

        let authenticated = await valueWithinSafetyNet(check)

        XCTAssertEqual(authenticated, false, "nil means the open was still waiting on the account")
        assertStillLoading()
    }

    /// Loads the bundled NYPL auth document into the seeded account, with its
    /// `authentication` list replaced when `authentication` is given.
    private func loadDetails(authentication: [[String: Any]]? = nil) throws {
        let url = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: "nypl_authentication_document", withExtension: "json"))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        if let authentication { json["authentication"] = authentication }
        account.authenticationDocument = try OPDS2AuthenticationDocument.fromData(JSONSerialization.data(withJSONObject: json))
        account._setState(.detailsLoaded(try XCTUnwrap(account.details)))
    }

    private func audiobookAuthCheck() async -> Bool {
        let sut = AudiobookSessionManager(
            appContainer: makeTestAppContainer(accountsManager: manager, bookRegistry: TPPBookRegistryMock()),
            accountReadinessTimeout: 0)
        return await sut.isUserAuthenticated()
    }

    /// A loaded library that lists no sign-in method lets the audiobook open.
    func testAudiobookIsUserAuthenticated_whenLoadedWithNoAuthMethod_isTrue() async throws {
        try loadDetails(authentication: [])
        let authenticated = await audiobookAuthCheck()
        XCTAssertTrue(authenticated)
    }

    /// A loaded library whose only method is anonymous lets the audiobook open without credentials.
    func testAudiobookIsUserAuthenticated_whenLoadedAnonymousOnly_isTrue() async throws {
        try loadDetails(authentication: [["type": "http://librarysimplified.org/rel/auth/anonymous"]])
        XCTAssertFalse(manager.userAccount(for: account.uuid).hasCredentials(), "precondition: no stored credentials")
        let authenticated = await audiobookAuthCheck()
        XCTAssertTrue(authenticated)
    }

    /// A loaded library that requires sign-in refuses the audiobook open when no credentials are stored.
    func testAudiobookIsUserAuthenticated_whenLoadedNeedsSignInWithoutCredentials_isFalse() async throws {
        try loadDetails()
        XCTAssertEqual(account.details?.defaultAuth?.needsAuth, true, "precondition: the NYPL document requires sign-in")
        let authenticated = await audiobookAuthCheck()
        XCTAssertFalse(authenticated)
    }

    #if LCP
    /// An LCP open gets no loans URL (and so fails with the reader's retryable error) instead of spinning forever.
    func testLCPLoansURLForPassphrase_whenAccountNeverReady_returnsNilWithinBound() async {
        let service = LCPPassphraseAuthenticationService(
            bookRegistry: TPPBookRegistryMock(),
            accountsManager: manager,
            networkExecutor: TPPNetworkExecutor(cachingStrategy: .ephemeral, sessionConfiguration: .ephemeral),
            settings: TPPSettings(defaults: Self.testUserDefaults()),
            readinessTimeout: 0)
        let lookup = Task { @MainActor () -> Bool in await service.loansURLForPassphrase() == nil }

        let returnedNil = await valueWithinSafetyNet(lookup)

        XCTAssertEqual(returnedNil, true, "nil means the open was still waiting on the account")
        assertStillLoading()
    }
    #endif
}

// MARK: - Sites that read `TPPCurrentLibraryAccountProvider`

@MainActor
final class AccountReadinessBoundProviderSiteTests: XCTestCase {

    private var libraryProvider: TPPCurrentLibraryAccountProviderMock!
    private var registry: TPPBookRegistryMock!
    private var deletionLog: TPPBookmarkDeletionLog!
    private let bookIdentifier = "never-ready-book"

    override func setUp() {
        super.setUp()
        libraryProvider = TPPCurrentLibraryAccountProviderMock()
        libraryProvider.currentAccount?._setState(.detailsLoading)
        registry = TPPBookRegistryMock()
        deletionLog = TPPBookmarkDeletionLog(defaults: Self.testUserDefaults())
    }

    override func tearDown() {
        #if DEBUG
        AccountStateStore.shared._resetAllForTesting()
        #endif
        registry?.registry = [:]
        registry = nil
        deletionLog = nil
        libraryProvider = nil
        super.tearDown()
    }

    private func makeBookmarkLogic() -> TPPReaderBookmarksBusinessLogic {
        let book = TPPBookMocker.mockBook(identifier: bookIdentifier, title: "Never Ready")
        registry.addBook(book, location: nil, state: .downloadSuccessful, fulfillmentId: nil,
                         readiumBookmarks: nil, genericBookmarks: nil)
        return TPPReaderBookmarksBusinessLogic(
            book: book,
            r2Publication: Publication(manifest: Manifest(metadata: Metadata(title: "Never Ready"))),
            drmDeviceID: "device",
            bookRegistryProvider: registry,
            currentLibraryAccountProvider: libraryProvider,
            readinessTimeout: 0,
            deletionLog: deletionLog)
    }

    private func makeBookmark() -> TPPReadiumBookmark? {
        TPPReadiumBookmark(annotationId: "annotation-1", href: "/chapter1.xhtml", chapter: "1", page: nil,
                           location: nil, progressWithinChapter: 0.5, progressWithinBook: 0.1,
                           readingOrderItem: nil, readingOrderItemOffsetMilliseconds: 0, time: nil, device: nil)
    }

    /// The bookmark is saved locally when the account never loads; before, the save ran only after the wait.
    func testPostBookmark_whenAccountNeverReady_savesLocallyWithinBound() async throws {
        let logic = makeBookmarkLogic()
        let bookmark = try XCTUnwrap(makeBookmark())

        logic.postBookmark(bookmark)
        let task = try XCTUnwrap(logic.serverSyncTask)
        let finished = await valueWithinSafetyNet(task)

        XCTAssertNotNil(finished, "nil means the save was still waiting on the account")
        XCTAssertEqual(registry.readiumBookmarks(forIdentifier: bookIdentifier).count, 1,
                       "The bookmark must reach the registry, or it is lost when the reader closes")
    }

    /// The server-delete step ends when the account never loads, and the deletion is logged so the next sync removes the server copy.
    func testDeleteBookmark_whenAccountNeverReady_endsWithinBoundAndLogsDeletion() async throws {
        let logic = makeBookmarkLogic()
        let bookmark = try XCTUnwrap(makeBookmark())
        registry.add(bookmark, forIdentifier: bookIdentifier)
        logic.bookmarks = [bookmark]

        logic.deleteBookmark(bookmark)
        let task = try XCTUnwrap(logic.serverSyncTask)
        let finished = await valueWithinSafetyNet(task)

        XCTAssertNotNil(finished, "nil means the delete was still waiting on the account")
        XCTAssertTrue(registry.readiumBookmarks(forIdentifier: bookIdentifier).isEmpty)
        XCTAssertEqual(deletionLog.pendingDeletions(forBook: bookIdentifier), ["annotation-1"],
                       "Without the log entry the next sync brings the server copy back")
    }

    /// A sync that finds a logged deletion on the server deletes it there, does not re-add it, and clears the log entry.
    func testUpdateLocalBookmarks_whenServerHasLoggedDeletion_clearsLogAndDoesNotReAdd() throws {
        let logic = makeBookmarkLogic()
        let serverCopy = try XCTUnwrap(makeBookmark())
        deletionLog.logDeletion(annotationId: "annotation-1", forBook: bookIdentifier)

        logic.updateLocalBookmarks(serverBookmarks: [serverCopy], localBookmarks: [],
                                   bookmarksFailedToUpload: []) {}

        XCTAssertTrue(deletionLog.pendingDeletions(forBook: bookIdentifier).isEmpty,
                      "A log entry left behind makes every later sync delete again")
        XCTAssertTrue(registry.readiumBookmarks(forIdentifier: bookIdentifier).isEmpty)
    }

    /// With sync open, a logged deletion found on the server sends the server delete for it.
    func testUpdateLocalBookmarks_whenSyncIsOpen_sendsTheServerDelete() throws {
        let annotations = TPPLibraryAccountMock()
        let patron = TPPUserAccountMock()
        patron._credentials = .token(authToken: "tok", barcode: "12345", pin: "1234",
                                     expirationDate: Date().addingTimeInterval(3600))
        annotations.userAccountResolver = { _ in patron }
        let details = try XCTUnwrap(annotations.currentAccount?.details)
        let previousPermission = details.syncPermissionGranted
        details.syncPermissionGranted = true
        annotations.currentAccount?._setState(.detailsLoaded(details))
        let executor = DeleteRecordingExecutor()
        TPPAnnotations.executorOverride = executor
        TPPAnnotations.accountsManagerOverride = annotations
        defer {
            TPPAnnotations.executorOverride = nil
            TPPAnnotations.accountsManagerOverride = nil
            details.syncPermissionGranted = previousPermission
        }
        XCTAssertTrue(TPPAnnotations.syncIsPossibleAndPermitted(), "precondition: sync must be open for the delete to be sent")
        let logic = makeBookmarkLogic()
        let serverCopy = try XCTUnwrap(makeBookmark())
        deletionLog.logDeletion(annotationId: "annotation-1", forBook: bookIdentifier)

        logic.updateLocalBookmarks(serverBookmarks: [serverCopy], localBookmarks: [],
                                   bookmarksFailedToUpload: []) {}

        XCTAssertEqual(executor.deletedURLs.map(\.relativeString), ["annotation-1"])
    }

    /// The age check completes with false (as for a failed load) when the account never loads.
    func testAgeCheck_whenAccountNeverReady_completesFalseWithinBound() async {
        let ageCheck = TPPAgeCheck(ageCheckChoiceStorage: TPPAgeCheckChoiceStorageMock(),
                                   presentAgeVerification: { _ in },
                                   readinessTimeout: 0)
        let userAccountProvider = TPPUserAccountProviderMock()
        let libraryProvider = self.libraryProvider!
        let check = Task { @MainActor () -> Bool in
            await withCheckedContinuation { continuation in
                ageCheck.verifyCurrentAccountAgeRequirement(
                    userAccountProvider: userAccountProvider,
                    currentLibraryAccountProvider: libraryProvider
                ) { continuation.resume(returning: $0) }
            }
        }

        let verdict = await valueWithinSafetyNet(check)

        XCTAssertEqual(verdict, false, "nil means the age check was still waiting on the account")
    }
}

// MARK: - Sign-in and card creation

@MainActor
final class SignInReadinessBoundTests: SignInFlowFixture {

    /// A sign-in tap while the account never loads shows the sign-in error, so the patron can tap again.
    func testLogIn_whenAccountNeverReady_showsSignInErrorWithinBound() async throws {
        setLoading()
        businessLogic.accountReadinessTimeout = 0

        await businessLogic.logIn()
        let task = try XCTUnwrap(businessLogic.readinessRetryTask, "the tap must defer on readiness")
        let finished = await valueWithinSafetyNet(task)

        XCTAssertNotNil(finished, "nil means the tap was still waiting on the account")
        XCTAssertEqual(uiDelegate.validationErrorCount, 1)
        XCTAssertEqual(uiDelegate.lastTitle, Strings.Error.loginErrorTitle)
        XCTAssertEqual(uiDelegate.lastMessage, Strings.MyDownloadCenter.libraryLoadError)
        guard case .readinessTimedOut? = uiDelegate.lastError as? AccountLoadError else {
            return XCTFail("Expected .readinessTimedOut, got \(String(describing: uiDelegate.lastError))")
        }
        XCTAssertTrue(libraryMock.reportedSignInProgress.contains(.finished))
        XCTAssertTrue(networkExecutor.executedRequestURLs.isEmpty)
    }

    /// A deferred tap that loads but finds no auth method releases the once-per-tap guard, so a later tap defers again.
    func testLogIn_afterLoadWithNoAuthMethod_aLaterTapDefersAgain() async throws {
        setLoading()
        await businessLogic.logIn()
        let first = try XCTUnwrap(businessLogic.readinessRetryTask)
        setLoaded()
        let firstFinished = await valueWithinSafetyNet(first)
        XCTAssertNotNil(firstFinished)

        setLoading()
        businessLogic.accountReadinessTimeout = 0
        await businessLogic.logIn()
        let second = try XCTUnwrap(businessLogic.readinessRetryTask)

        XCTAssertNotEqual(second, first, "A stuck guard drops the second tap without waiting for the account")
        // Join the second wait so it does not outlive the test.
        let secondFinished = await valueWithinSafetyNet(second)
        XCTAssertNotNil(secondFinished)
    }

    /// A sign-in tap when the auth document fails to load shows the same sign-in error.
    func testLogIn_whenAccountLoadFails_showsSignInError() async throws {
        setLoading()

        await businessLogic.logIn()
        let task = try XCTUnwrap(businessLogic.readinessRetryTask, "the tap must defer on readiness")
        setFailed()
        let finished = await valueWithinSafetyNet(task)

        XCTAssertNotNil(finished)
        XCTAssertEqual(uiDelegate.validationErrorCount, 1)
        XCTAssertEqual(uiDelegate.lastMessage, Strings.MyDownloadCenter.libraryLoadError)
        guard case .authDocumentFetchFailed? = uiDelegate.lastError as? AccountLoadError else {
            return XCTFail("Expected .authDocumentFetchFailed, got \(String(describing: uiDelegate.lastError))")
        }
    }

    /// Sign Up when the auth document fails to load reports the library-load error.
    func testStartRegularCardCreation_whenAccountLoadFails_reportsLibraryLoadError() async {
        setFailed()
        let logic = businessLogic!
        let creation = Task { @MainActor () -> String in
            await withCheckedContinuation { continuation in
                logic.startRegularCardCreation { _, error in
                    let nsError = error as NSError?
                    continuation.resume(returning: "\(nsError?.code ?? 0)|\(nsError?.localizedDescription ?? "")")
                }
            }
        }

        let outcome = await valueWithinSafetyNet(creation)

        XCTAssertEqual(outcome, "\(TPPErrorCode.authDocLoadFail.rawValue)|\(Strings.MyDownloadCenter.libraryLoadError)")
    }

    /// Sign Up while the account never loads reports "can't get your library", not "sign-up not supported".
    func testStartRegularCardCreation_whenAccountNeverReady_reportsLibraryLoadErrorWithinBound() async {
        setLoading()
        businessLogic.accountReadinessTimeout = 0
        let logic = businessLogic!
        let creation = Task { @MainActor () -> String in
            await withCheckedContinuation { continuation in
                logic.startRegularCardCreation { navigationController, error in
                    let nsError = error as NSError?
                    continuation.resume(returning: "\(navigationController == nil)|\(nsError?.code ?? 0)|\(nsError?.localizedDescription ?? "")")
                }
            }
        }

        let outcome = await valueWithinSafetyNet(creation)

        XCTAssertEqual(outcome, "true|\(TPPErrorCode.authDocLoadFail.rawValue)|\(Strings.MyDownloadCenter.libraryLoadError)",
                       "nil means Sign Up was still waiting on the account")
    }
}

/// Records DELETE requests and answers each with 200.
private final class DeleteRecordingExecutor: TPPNetworkExecutor, @unchecked Sendable {
    private(set) var deletedURLs: [URL] = []

    init() { super.init(credentialsProvider: nil, cachingStrategy: .ephemeral) }

    override func request(for url: URL, useTokenIfAvailable: Bool = true) -> URLRequest {
        URLRequest(url: url)
    }

    override func DELETE(_ request: URLRequest,
                         useTokenIfAvailable: Bool,
                         completion: ((Data?, URLResponse?, Error?) -> Void)?) -> URLSessionDataTask? {
        if let url = request.url { deletedURLs.append(url) }
        let response = request.url.flatMap { HTTPURLResponse(url: $0, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil) }
        completion?(nil, response, nil)
        return nil
    }
}
