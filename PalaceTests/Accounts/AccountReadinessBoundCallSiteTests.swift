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
/// instead of hanging until the runner kills it.
private func valueWithinSafetyNet<T: Sendable>(_ task: Task<T, Never>, seconds: UInt64 = 10) async -> T? {
    await withTaskGroup(of: T?.self) { group in
        group.addTask { await task.value }
        group.addTask {
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            return nil
        }
        let first = await group.next() ?? nil
        if first == nil { task.cancel() }
        group.cancelAll()
        return first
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
    private let bookIdentifier = "never-ready-book"

    override func setUp() {
        super.setUp()
        libraryProvider = TPPCurrentLibraryAccountProviderMock()
        libraryProvider.currentAccount?._setState(.detailsLoading)
        registry = TPPBookRegistryMock()
    }

    override func tearDown() {
        #if DEBUG
        AccountStateStore.shared._resetAllForTesting()
        #endif
        registry?.registry = [:]
        registry = nil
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
            readinessTimeout: 0)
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

    /// The server-delete step ends when the account never loads; the local delete has already run.
    func testDeleteBookmark_whenAccountNeverReady_endsWithinBound() async throws {
        let logic = makeBookmarkLogic()
        let bookmark = try XCTUnwrap(makeBookmark())
        registry.add(bookmark, forIdentifier: bookIdentifier)
        logic.bookmarks = [bookmark]

        logic.deleteBookmark(bookmark)
        let task = try XCTUnwrap(logic.serverSyncTask)
        let finished = await valueWithinSafetyNet(task)

        XCTAssertNotNil(finished, "nil means the delete was still waiting on the account")
        XCTAssertTrue(registry.readiumBookmarks(forIdentifier: bookIdentifier).isEmpty)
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
