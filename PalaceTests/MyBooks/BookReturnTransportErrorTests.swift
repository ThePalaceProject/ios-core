//
//  BookReturnTransportErrorTests.swift
//  PalaceTests
//
//  A return whose revoke request fails, driven through the real feed service and
//  network executor. A stubbed feed service can throw errors the real one never
//  does, so only this path shows which errors reach `BookReturnService`.
//

import XCTest
import PalaceBookModel
import PalaceCatalog
import PalaceDownloads
@testable import Palace
@testable import PalaceBookRegistry

@MainActor
final class BookReturnTransportErrorTests: XCTestCase {

    private static let connectivityCodes: [URLError.Code] = [
        .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .timedOut,
        .dataNotAllowed, .internationalRoamingOff, .cannotFindHost
    ]

    private var registry: TPPBookRegistryMock!
    private var library: TPPLibraryAccountMock!
    private var feedService: OPDSFeedService!

    override func setUp() {
        super.setUp()
        HTTPStubURLProtocol.reset()
        registry = TPPBookRegistryMock()
        library = TPPLibraryAccountMock()
        let account = TPPUserAccountMock()
        library.userAccountResolver = { _ in account }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HTTPStubURLProtocol.self]
        let executor = TPPNetworkExecutor(cachingStrategy: .ephemeral,
                                          sessionConfiguration: config,
                                          accountsManager: library,
                                          delegateQueue: nil)
        feedService = OPDSFeedService(executorProvider: { executor })
    }

    override func tearDown() {
        HTTPStubURLProtocol.reset()
        feedService = nil
        library = nil
        registry = nil
        super.tearDown()
    }

    // MARK: - Return made by the patron

    func testReturn_WhenServerIsUnreachable_QueuesTheReturnAndKeepsTheBook() async {
        for code in Self.connectivityCodes {
            let result = await returnBook(transportError: code)

            XCTAssertEqual(result.bookState, .downloadSuccessful, "\(code)")
            XCTAssertEqual(result.queued.map(\.bookID), [result.bookID], "\(code)")
            XCTAssertEqual(result.queued.map(\.type), [.return], "\(code)")
            XCTAssertEqual(result.alertTitles, ["Return Queued"], "\(code)")
        }
    }

    func testReturn_WhenConnectionFailsForAnotherReason_ShowsFailureAndKeepsTheBook() async {
        for code in [URLError.Code.secureConnectionFailed, .serverCertificateUntrusted, .badServerResponse] {
            let result = await returnBook(transportError: code)

            XCTAssertEqual(result.bookState, .downloadSuccessful, "\(code)")
            XCTAssertTrue(result.queued.isEmpty, "\(code)")
            XCTAssertEqual(result.alertTitles, [Strings.MyDownloadCenter.returnFailed], "\(code)")
        }
    }

    /// The app cancels its own requests on a library switch. An alert then would
    /// offer Remove from Device against the new library's shelf.
    func testReturn_WhenTheAppCancelsTheRequest_EndsWithoutAlertAndKeepsTheBook() async {
        let result = await returnBook(transportError: .cancelled)

        XCTAssertEqual(result.bookState, .downloadSuccessful)
        XCTAssertTrue(result.queued.isEmpty)
        XCTAssertTrue(result.alertTitles.isEmpty)
    }

    /// Some servers answer a successful revoke with a body that is not a feed.
    func testReturn_WhenServerAcceptsWithABodyThatIsNotAFeed_FinishesTheReturn() async {
        let result = await returnBook(status: 200, body: Data("<html>ok</html>".utf8))

        XCTAssertNil(result.bookState)
        XCTAssertTrue(result.queued.isEmpty)
        XCTAssertTrue(result.alertTitles.isEmpty)
    }

    func testReturn_WhenServerFailsWithoutAProblemDocument_StillFinishesTheReturn() async {
        for body in [Data("<html>Server error</html>".utf8), nil] {
            let result = await returnBook(status: 500, body: body)

            // Known: PP-5873 a server error with no problem document is treated as a finished return, so the loan can come back.
            XCTAssertNil(result.bookState, "body: \(body?.count ?? 0) bytes")
            XCTAssertTrue(result.queued.isEmpty)
            XCTAssertTrue(result.alertTitles.isEmpty)
        }
    }

    // MARK: - Return run by the offline queue

    /// The queued action stays queued: no second copy and no second alert.
    func testQueuedReturn_WhenServerIsUnreachableOrRequestIsCancelled_StaysQueued() async {
        for code in Self.connectivityCodes + [.cancelled] {
            let result = await returnBook(transportError: code, fromQueue: true)

            XCTAssertEqual(result.unreachableCalls, 1, "\(code)")
            XCTAssertEqual(result.bookState, .downloadSuccessful, "\(code)")
            XCTAssertTrue(result.queued.isEmpty, "\(code)")
            XCTAssertTrue(result.alertTitles.isEmpty, "\(code)")
        }
    }

    // MARK: - The thrown error

    /// Loans sync passes `userInfo` to logs as an error document, so the request
    /// URL must not be in it.
    func testFetchFeed_WhenOffline_ThrowsTheConnectionErrorWithoutTheURL() async {
        let url = URL(string: "https://cm.example.com/\(UUID().uuidString)/loans")!
        stub(url, .init(statusCode: 0, headers: nil, body: nil, transportError: URLError(
            .notConnectedToInternet, userInfo: [NSURLErrorFailingURLStringErrorKey: url.absoluteString])))

        do {
            _ = try await feedService.fetchFeed(from: url)
            XCTFail("expected the fetch to fail")
        } catch {
            let error = error as NSError
            XCTAssertEqual(error.domain, NSURLErrorDomain)
            XCTAssertEqual(error.code, NSURLErrorNotConnectedToInternet)
            XCTAssertEqual(Array(error.userInfo.keys), [NSLocalizedDescriptionKey])
            XCTAssertFalse("\(error.userInfo)".contains("cm.example.com"))
        }
    }

    // MARK: - Helpers

    private struct ReturnResult {
        let bookID: String
        /// nil when the book left the registry.
        let bookState: TPPBookState?
        let queued: [OfflineAction]
        let alertTitles: [String?]
        let unreachableCalls: Int
    }

    private func stub(_ url: URL, _ response: HTTPStubURLProtocol.StubbedResponse) {
        HTTPStubURLProtocol.register { $0.url == url ? response : nil }
    }

    private func returnBook(transportError: URLError.Code, fromQueue: Bool = false) async -> ReturnResult {
        await returnBook(.init(statusCode: 0, headers: nil, body: nil, transportError: URLError(transportError)),
                         fromQueue: fromQueue)
    }

    private func returnBook(status: Int, body: Data?) async -> ReturnResult {
        await returnBook(.init(statusCode: status, headers: ["Content-Type": "text/html"], body: body),
                         fromQueue: false)
    }

    /// Returns a downloaded book whose revoke request gets `response`.
    private func returnBook(_ response: HTTPStubURLProtocol.StubbedResponse, fromQueue: Bool) async -> ReturnResult {
        let book = makeLoan()
        registry.addBook(book, state: .downloadSuccessful)
        stub(book.revokeURL!, response)
        let queued = LockIsolated<[OfflineAction]>([])
        let unreachableCalls = LockIsolated(0)
        let alertTitles = LockIsolated<[String?]>([])
        let service = BookReturnService(
            bookRegistry: registry,
            localContentService: LocalBookContentService(
                bookRegistry: registry,
                accountsManager: makeTestAppContainer().accountsManager,
                bookFileManager: BookFileManager(bookRegistry: registry)),
            opdsFeedService: feedService,
            downloadAnnouncementService: DownloadAnnouncementService(),
            bookmarkDeletionLog: .shared,
            reauthenticator: TPPReauthenticatorMock(),
            userRetryTracker: UserRetryTracker(),
            userAccountProvider: { TPPUserAccountMock() },
            offlineReturnEnqueuer: { action in queued.withValue { $0.append(action) }; return true },
            offlineQueueDrainer: {},
            alertPresenter: { alert in alertTitles.withValue { $0.append(alert.title) } }
        )

        let finished = expectation(description: "the return completed")
        service.returnBook(
            withIdentifier: book.identifier,
            origin: fromQueue ? .offlineQueue(unreachable: { unreachableCalls.withValue { $0 += 1 } }) : .patron
        ) { finished.fulfill() }
        await fulfillment(of: [finished], timeout: 15)  // STARVE-001-OK: signalled by the completion, not polled // FLAKE-003-OK: the limit only bounds a completion that never comes

        return ReturnResult(
            bookID: book.identifier,
            bookState: registry.book(forIdentifier: book.identifier).map { registry.state(for: $0.identifier) },
            queued: queued.value,
            alertTitles: alertTitles.value,
            unreachableCalls: unreachableCalls.value)
    }

    private func makeLoan() -> TPPBook {
        let identifier = "loan-\(UUID().uuidString)"
        let acquisition = TPPOPDSAcquisition(
            relation: .generic,
            type: "application/epub+zip",
            hrefURL: URL(string: "https://cm.example.com/\(identifier)")!,
            indirectAcquisitions: [],
            availability: TPPOPDSAcquisitionAvailabilityUnlimited()
        )
        return TPPBook(
            acquisitions: [acquisition],
            authors: [TPPBookAuthor(authorName: "a", relatedBooksURL: nil)],
            categoryStrings: nil,
            distributor: nil,
            identifier: identifier,
            imageURL: nil,
            imageThumbnailURL: nil,
            published: nil,
            publisher: nil,
            subtitle: nil,
            summary: nil,
            title: "Test",
            updated: Date(),
            annotationsURL: nil,
            analyticsURL: nil,
            alternateURL: nil,
            relatedWorksURL: nil,
            previewLink: nil,
            seriesURL: nil,
            revokeURL: URL(string: "https://cm.example.com/\(identifier)/revoke")!,
            reportURL: nil,
            timeTrackingURL: nil,
            contributors: nil,
            bookDuration: nil,
            imageCache: MockImageCache()
        )
    }
}
