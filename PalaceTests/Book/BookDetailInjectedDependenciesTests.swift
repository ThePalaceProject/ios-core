//
//  BookDetailInjectedDependenciesTests.swift
//  PalaceTests
//
//  The book detail screen's sign-in sheet, end-of-book prompt and rating
//  prompt go through the `BookDetailDependencies` it was built with.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import Combine
import XCTest
import PalaceCatalog
import PalacePreferences
@testable import Palace
import PalaceBookModel
import PalaceBookRegistry

@MainActor
final class BookDetailInjectedDependenciesTests: XCTestCase {

    private var appContainer: AppContainer!

    override func setUp() {
        super.setUp()
        appContainer = makeTestAppContainer()
    }

    override func tearDown() {
        appContainer = nil
        super.tearDown()
    }

    // MARK: - Sign-in sheet

    /// A gated download with no credentials opens the injected sign-in sheet
    /// and does not start the download.
    func testDidSelectDownload_whenSignInIsNeeded_presentsTheInjectedSignInSheet() async throws {
        // The gate reads the patron through the production accounts manager:
        // `TPPUserAccount.authDefinition` resolves the library there.
        let accountsManager = AppContainer.production().accountsManager  // MIGRATED-DEFERRED: TPPUserAccount.authDefinition resolves its library through the production accounts manager, so the gate only sees a library seeded there.
        let fixture = try makeBasicAuthLibrary()
        let cleanup = accountsManager._seedAccountForTesting(fixture)
        defer { cleanup() }
        XCTAssertFalse(accountsManager.currentUserAccount.hasCredentials(),
                       "precondition: the seeded library has no stored credentials")

        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        let registry = TPPBookRegistryMock()
        registry.addBook(book, location: nil, state: .downloadNeeded,
                         fulfillmentId: nil, readiumBookmarks: nil, genericBookmarks: nil)
        let signInSheet = SignInModalSheetPresenterSpy()
        let vm = BookDetailViewModel(
            book: book,
            registry: registry,
            downloadCenter: appContainer.downloadCenter,
            accountsManager: accountsManager,
            settings: TPPSettings(),
            opdsFeedService: appContainer.opdsFeedService,
            samplePreviewManager: appContainer.samplePreviewManager,
            readerService: appContainer.readerService,
            metadataHydrator: { _ in nil },
            relatedBooksFetcher: { _ in throw URLError(.notConnectedToInternet) },
            dependencies: .testDouble(signInPresenter: signInSheet)
        )
        var started = 0
        vm.downloadStarter = { _ in started += 1 }

        vm.didSelectDownload(for: book)
        await drainMainQueueAsync()

        XCTAssertEqual(signInSheet.presentForCurrentAccountCount, 1)
        XCTAssertEqual(started, 0, "the download waits for sign-in")
    }

    /// A sign-in asked for from the half-sheet waits until the half-sheet has
    /// gone. Presented while it is still closing, the sign-in sheet sits on
    /// top of it and closes with it, so the patron cannot sign in.
    func testDidSelectDownload_fromHalfSheet_presentsSignInSheetOnlyAfterHalfSheetDisappears() async throws {
        let (vm, signInSheet, cleanup) = try makeGatedViewModel()
        defer { cleanup() }
        vm.showHalfSheet = true
        vm.halfSheetDidAppear()

        vm.didSelectDownload(for: vm.book)
        await drainMainQueueAsync()

        XCTAssertFalse(vm.showHalfSheet, "the half-sheet is asked to close")
        XCTAssertEqual(signInSheet.presentForCurrentAccountCount, 0,
                       "the sign-in sheet was presented while the half-sheet was still on screen")

        vm.halfSheetDidDisappear()

        XCTAssertEqual(signInSheet.presentForCurrentAccountCount, 1)
    }

    /// The waiting sign-in is presented once, however often the half-sheet
    /// reports that it went away.
    func testHalfSheetDidDisappear_afterWaitingSignInRan_doesNotPresentAgain() async throws {
        let (vm, signInSheet, cleanup) = try makeGatedViewModel()
        defer { cleanup() }
        vm.showHalfSheet = true
        vm.halfSheetDidAppear()
        vm.didSelectDownload(for: vm.book)
        await drainMainQueueAsync()

        vm.halfSheetDidDisappear()
        vm.halfSheetDidAppear()
        vm.halfSheetDidDisappear()

        XCTAssertEqual(signInSheet.presentForCurrentAccountCount, 1)
    }

    /// A half-sheet that the binding marks shown but that never appeared on
    /// screen does not hold the sign-in back: nothing would report it gone.
    func testDidSelectDownload_whenHalfSheetNeverAppeared_presentsSignInSheetAtOnce() async throws {
        let (vm, signInSheet, cleanup) = try makeGatedViewModel()
        defer { cleanup() }
        vm.showHalfSheet = true

        vm.didSelectDownload(for: vm.book)
        await drainMainQueueAsync()

        XCTAssertEqual(signInSheet.presentForCurrentAccountCount, 1)
    }

    /// The patron closed the half-sheet before the sign-in was asked for, so
    /// the sign-in sheet is presented at once.
    func testDidSelectDownload_afterHalfSheetDisappeared_presentsSignInSheetAtOnce() async throws {
        let (vm, signInSheet, cleanup) = try makeGatedViewModel()
        defer { cleanup() }
        vm.halfSheetDidAppear()
        vm.halfSheetDidDisappear()

        vm.didSelectDownload(for: vm.book)
        await drainMainQueueAsync()

        XCTAssertEqual(signInSheet.presentForCurrentAccountCount, 1)
    }

    /// Closing the sign-in sheet without signing in brings the half-sheet
    /// back, clears the busy buttons and does not start the download.
    func testSignInFromHalfSheet_whenClosedWithoutSigningIn_restoresHalfSheetAndSkipsAction() async throws {
        let (vm, signInSheet, cleanup) = try makeGatedViewModel()
        defer { cleanup() }
        var started = 0
        vm.downloadStarter = { _ in started += 1 }
        vm.showHalfSheet = true
        vm.halfSheetDidAppear()
        vm.didSelectDownload(for: vm.book)
        await drainMainQueueAsync()
        vm.halfSheetDidDisappear()
        // The tapped button stays busy while the sheet is up.
        vm.processingButtons.insert(.download)

        try XCTUnwrap(signInSheet.lastCompletion)()

        XCTAssertTrue(vm.showHalfSheet, "the half-sheet the patron came from is shown again")
        XCTAssertTrue(vm.processingButtons.isEmpty)
        XCTAssertEqual(started, 0, "the download needs a sign-in")
    }

    /// Stored barcode and PIN that the server refused (a token library marks
    /// them stale): the sign-in asked for from the half-sheet also waits for
    /// the half-sheet to go.
    func testDidSelectDownload_fromHalfSheet_withRefusedStoredCredentials_waitsForHalfSheet() async throws {
        let (vm, signInSheet, cleanup) = try makeGatedViewModel(account: try makeRefusedTokenAccount())
        defer { cleanup() }
        vm.showHalfSheet = true
        vm.halfSheetDidAppear()

        vm.didSelectDownload(for: vm.book)
        await drainMainQueueAsync()

        XCTAssertEqual(signInSheet.presentForCurrentAccountCount, 0,
                       "the sign-in sheet was presented while the half-sheet was still on screen")
        vm.halfSheetDidDisappear()
        XCTAssertEqual(signInSheet.presentForCurrentAccountCount, 1)
    }

    /// Signing in from the sheet brings the half-sheet back and runs the
    /// action that asked for the sign-in.
    func testSignInFromHalfSheet_whenSignedIn_restoresHalfSheetAndRunsAction() async throws {
        let account = try makeRefusedTokenAccount()
        let (vm, signInSheet, cleanup) = try makeGatedViewModel(account: account)
        defer { cleanup() }
        var started = 0
        vm.downloadStarter = { _ in started += 1 }
        vm.showHalfSheet = true
        vm.halfSheetDidAppear()
        vm.didSelectDownload(for: vm.book)
        await drainMainQueueAsync()
        vm.halfSheetDidDisappear()

        account.setAuthState(.loggedIn)
        try XCTUnwrap(signInSheet.lastCompletion)()

        XCTAssertTrue(vm.showHalfSheet)
        XCTAssertEqual(started, 1, "the download runs after the sign-in")
    }

    /// Two actions that ask for sign-in while the half-sheet closes both reach
    /// the presenter, which joins them into one sheet.
    func testHalfSheetDidDisappear_withTwoWaitingSignIns_presentsForBoth() async throws {
        let (vm, signInSheet, cleanup) = try makeGatedViewModel()
        defer { cleanup() }
        vm.showHalfSheet = true
        vm.halfSheetDidAppear()
        vm.didSelectDownload(for: vm.book)
        vm.didSelectReserve(for: vm.book)
        await drainMainQueueAsync()

        vm.halfSheetDidDisappear()

        XCTAssertEqual(signInSheet.presentForCurrentAccountCount, 2)
    }

    /// A sign-in sheet another flow opens over the half-sheet (a refused
    /// barcode/PIN borrow) keeps the half-sheet up until it closes: closing the
    /// half-sheet under it would close the sign-in sheet too.
    func testHalfSheet_whenAnotherSignInSheetOpensOnIt_staysUntilThatSheetCloses() async throws {
        let (vm, signInSheet, cleanup) = try makeGatedViewModel()
        defer { cleanup() }
        vm.showHalfSheet = true
        vm.halfSheetDidAppear()
        signInSheet.simulateOtherSheet(isUp: true)

        vm.showHalfSheet = false

        XCTAssertTrue(vm.halfSheetIsPresented, "the half-sheet closed with a sign-in sheet on it")
        signInSheet.simulateOtherSheet(isUp: false)
        XCTAssertFalse(vm.halfSheetIsPresented, "the half-sheet stays after the sign-in sheet closed")
    }

    /// The hold starting and ending each tell SwiftUI to read the binding
    /// again; without the second, the half-sheet would stay after the
    /// sign-in sheet closed.
    func testHalfSheetHold_startAndEnd_eachRedrawTheView() async throws {
        let (vm, signInSheet, cleanup) = try makeGatedViewModel()
        defer { cleanup() }
        vm.showHalfSheet = true
        vm.halfSheetDidAppear()
        var redraws = 0
        let watch = vm.objectWillChange.sink { redraws += 1 }
        defer { watch.cancel() }

        signInSheet.simulateOtherSheet(isUp: true)
        XCTAssertEqual(redraws, 1, "the hold started without a redraw")
        signInSheet.simulateOtherSheet(isUp: false)
        XCTAssertEqual(redraws, 2, "the hold ended without a redraw")
    }

    /// A sign-in sheet that opens while no half-sheet is on screen holds nothing.
    func testHalfSheet_whenSignInSheetOpensWhileHalfSheetIsGone_isNotHeld() async throws {
        let (vm, signInSheet, cleanup) = try makeGatedViewModel()
        defer { cleanup() }
        vm.halfSheetDidAppear()
        vm.halfSheetDidDisappear()

        signInSheet.simulateOtherSheet(isUp: true)
        vm.showHalfSheet = false

        XCTAssertFalse(vm.halfSheetIsPresented)
    }

    /// An account in a barcode/PIN token library whose stored credentials the
    /// server refused. It keeps them in memory, not the keychain.
    private func makeRefusedTokenAccount() throws -> TPPUserAccountMock {
        let json = """
        {"id": "urn:uuid:sheetstay-token", "title": "Token Library", "links": [],
         "authentication": [{"type": "http://thepalaceproject.org/authtype/basic-token",
           "description": "Library Barcode", "labels": {"login": "Barcode", "password": "PIN"},
           "links": [{"rel": "authenticate", "href": "https://example.com/patrons/me/token/"}]}]}
        """
        let document = try OPDS2AuthenticationDocument.fromData(try XCTUnwrap(json.data(using: .utf8)))
        let library = Account(publication: OPDS2Publication(links: [],
                                                             metadata: .init(id: "urn:uuid:sheetstay-token", title: "Token Library"),
                                                             images: nil),
                              imageCache: MockImageCache())
        library.authenticationDocument = document
        let account = TPPUserAccountMock()
        account.authDefinition = try XCTUnwrap(library.details?.auths.first)
        account._credentials = .barcodeAndPin(barcode: "01230000000237", pin: "refused")
        account.setAuthState(.credentialsStale)
        XCTAssertEqual(account.authState, .credentialsStale, "precondition: the stored credentials are refused")
        XCTAssertTrue(account.hasCredentials())
        return account
    }

    /// A view model whose download gate asks for sign-in: a basic-auth library
    /// with no stored credentials.
    private func makeGatedViewModel(account: TPPUserAccount? = nil) throws -> (BookDetailViewModel, SignInModalSheetPresenterSpy, () -> Void) {
        let accountsManager = AppContainer.production().accountsManager  // MIGRATED-DEFERRED: TPPUserAccount.authDefinition resolves its library through the production accounts manager, so the gate only sees a library seeded there.
        let cleanup = accountsManager._seedAccountForTesting(try makeBasicAuthLibrary())
        if account == nil {
            XCTAssertFalse(accountsManager.currentUserAccount.hasCredentials(),
                           "precondition: the seeded library has no stored credentials")
        }
        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        let registry = TPPBookRegistryMock()
        registry.addBook(book, location: nil, state: .downloadNeeded,
                         fulfillmentId: nil, readiumBookmarks: nil, genericBookmarks: nil)
        let signInSheet = SignInModalSheetPresenterSpy()
        let vm = BookDetailViewModel(
            book: book,
            registry: registry,
            downloadCenter: appContainer.downloadCenter,
            accountsManager: accountsManager,
            settings: TPPSettings(),
            opdsFeedService: appContainer.opdsFeedService,
            samplePreviewManager: appContainer.samplePreviewManager,
            readerService: appContainer.readerService,
            metadataHydrator: { _ in nil },
            relatedBooksFetcher: { _ in throw URLError(.notConnectedToInternet) },
            dependencies: .testDouble(signInPresenter: signInSheet,
                                      currentUserAccount: account.map { account in { account } })
        )
        vm.downloadStarter = { _ in }
        return (vm, signInSheet, cleanup)
    }

    // MARK: - Open-book analytics

    /// Opening a book reports open_book once through the injected sender, for
    /// the library selected when the patron opened it.
    func testOpenBook_postsOpenBookForTheSelectedLibrary() throws {
        let library = try makeBasicAuthLibrary()
        let cleanup = appContainer.accountsManager._seedAccountForTesting(library)
        defer { cleanup() }
        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        let analytics = CirculationAnalyticsSpy()
        let vm = makeAnalyticsViewModel(book: book, analytics: analytics)

        vm.openBook(book, completion: nil)

        XCTAssertEqual(analytics.events, [.init(event: "open_book", bookID: book.identifier,
                                                libraryAccountID: library.uuid)])
    }

    /// The streaming reader path reports open_book the same way.
    func testDidSelectReadStreaming_postsOpenBookForTheSelectedLibrary() throws {
        let library = try makeBasicAuthLibrary()
        let cleanup = appContainer.accountsManager._seedAccountForTesting(library)
        defer { cleanup() }
        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        let analytics = CirculationAnalyticsSpy()
        let vm = makeAnalyticsViewModel(book: book, analytics: analytics)

        vm.didSelectReadStreaming(for: book)

        XCTAssertEqual(analytics.events, [.init(event: "open_book", bookID: book.identifier,
                                                libraryAccountID: library.uuid)])
    }

    private func makeAnalyticsViewModel(book: TPPBook, analytics: CirculationAnalyticsSpy) -> BookDetailViewModel {
        let registry = TPPBookRegistryMock()
        registry.addBook(book, location: nil, state: .downloadSuccessful,
                         fulfillmentId: nil, readiumBookmarks: nil, genericBookmarks: nil)
        return BookDetailViewModel(
            book: book,
            registry: registry,
            downloadCenter: appContainer.downloadCenter,
            accountsManager: appContainer.accountsManager,
            settings: TPPSettings(),
            opdsFeedService: appContainer.opdsFeedService,
            samplePreviewManager: appContainer.samplePreviewManager,
            readerService: appContainer.readerService,
            metadataHydrator: { _ in nil },
            relatedBooksFetcher: { _ in throw URLError(.notConnectedToInternet) },
            dependencies: .testDouble(circulationAnalytics: analytics)
        )
    }

    // MARK: - End of book

    /// Choosing Return pops the injected navigation stack and notes the
    /// finished book on the injected rating prompt.
    func testEndOfBookChoice_return_popsInjectedStackAndNotesCompletion() async {
        let coordinator = NavigationCoordinator()
        let hub = NavigationCoordinatorHub(tabRouterHub: nil)
        hub.register(coordinator, for: .myBooks)
        let book = TPPBookMocker.mockBook(distributorType: .OpenAccessAudiobook)
        coordinator.push(.bookDetail(BookRoute(id: book.identifier)))
        let completion = BookCompletionSpy()

        let handle = BookDetailViewModel.endOfBookChoiceHandler(for: book,
                                                                downloadCenter: appContainer.downloadCenter,
                                                                navigationHub: hub,
                                                                bookCompletion: completion)
        handle(true)
        await drainMainQueueAsync()

        XCTAssertEqual(coordinator.path.count, 0, "Return leaves the finished book's screen")
        XCTAssertEqual(completion.completedCount, 1)
    }

    /// Keeping the book leaves the stack alone but still counts the finish.
    func testEndOfBookChoice_keep_notesCompletionWithoutPopping() async {
        let coordinator = NavigationCoordinator()
        let hub = NavigationCoordinatorHub(tabRouterHub: nil)
        hub.register(coordinator, for: .myBooks)
        let book = TPPBookMocker.mockBook(distributorType: .OpenAccessAudiobook)
        coordinator.push(.bookDetail(BookRoute(id: book.identifier)))
        let completion = BookCompletionSpy()

        let handle = BookDetailViewModel.endOfBookChoiceHandler(for: book,
                                                                downloadCenter: appContainer.downloadCenter,
                                                                navigationHub: hub,
                                                                bookCompletion: completion)
        handle(false)
        await drainMainQueueAsync()

        XCTAssertEqual(coordinator.path.count, 1)
        XCTAssertEqual(completion.completedCount, 1)
    }

    /// A book with nothing to return skips the prompt and notes the finish
    /// on the injected rating prompt.
    func testPresentEndOfBookAlert_nothingToReturn_notesCompletionOnInjectedPrompt() async {
        let book = makeBookWithoutAcquisitions()
        let completion = BookCompletionSpy()

        BookDetailViewModel.presentEndOfBookAlert(for: book,
                                                  downloadCenter: appContainer.downloadCenter,
                                                  navigationHub: NavigationCoordinatorHub(tabRouterHub: nil),
                                                  bookCompletion: completion)
        await drainMainQueueAsync()

        XCTAssertEqual(completion.completedCount, 1)
    }

    // MARK: - Composition

    /// The container hands the screens its own collaborators, not new ones.
    func testContainerBundles_carryTheContainersOwnCollaborators() {
        let detail = appContainer.bookDetailDependencies

        XCTAssertTrue(detail.bookOpen.readers === appContainer.readerService)
        XCTAssertTrue(detail.bookOpen.navigationHub === appContainer.navigationCoordinatorHub)
        XCTAssertTrue(detail.bookOpen.audiobookSession() === appContainer.audiobookSession)
        XCTAssertTrue(detail.signInNetwork === appContainer.networkExecutor)
        XCTAssertTrue(detail.signInPresenter === appContainer.signInModalSheetPresenter)
        XCTAssertTrue(detail.bookCompletion === appContainer.ratingPromptPresenter)
    }

    // MARK: - Fixtures

    private func makeBasicAuthLibrary() throws -> Account {
        let pub = OPDS2Publication(
            links: [OPDS2Link(href: "https://example.com/catalog", rel: "http://opds-spec.org/catalog")],
            metadata: OPDS2Publication.Metadata(id: "pp5544-gate-\(UUID().uuidString)", title: "Gate Fixture"),
            images: nil
        )
        let account = Account(publication: pub, imageCache: MockImageCache())
        let docURL = try XCTUnwrap(Bundle(for: TPPLibraryAccountMock.self)
            .url(forResource: "nypl_authentication_document", withExtension: "json"))
        account.authenticationDocument = try OPDS2AuthenticationDocument.fromData(try Data(contentsOf: docURL))
        let details = try XCTUnwrap(account.details)
        account._setState(.detailsLoaded(details))
        XCTAssertTrue(details.auths.first?.needsAuth == true, "precondition: the fixture library requires sign-in")
        return account
    }

    private func makeBookWithoutAcquisitions() -> TPPBook {
        TPPBook(
            acquisitions: [],
            authors: [],
            categoryStrings: [],
            distributor: nil,
            identifier: "pp5544-no-acquisitions",
            imageURL: nil,
            imageThumbnailURL: nil,
            published: Date(),
            publisher: nil,
            subtitle: nil,
            summary: nil,
            title: "No Acquisitions",
            updated: Date(),
            annotationsURL: nil,
            analyticsURL: nil,
            alternateURL: nil,
            relatedWorksURL: nil,
            previewLink: nil,
            seriesURL: nil,
            revokeURL: nil,
            reportURL: nil,
            timeTrackingURL: nil,
            contributors: [:],
            bookDuration: nil,
            imageCache: MockImageCache()
        )
    }
}
