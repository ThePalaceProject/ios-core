//
//  ReaderBookmarkSyncGateTests.swift
//  PalaceTests
//
//  Bookmark sync when sync is off: the sync must finish with the local list,
//  without a request or a re-authentication attempt, and with sync on the
//  upload-then-merge flow and the stale-credential retry are unchanged.
//

import XCTest
@preconcurrency import ReadiumShared
import PalaceBookModel
import PalaceCatalog
@testable import Palace

@MainActor
final class ReaderBookmarkSyncGateTests: XCTestCase {

    private let annotationsURL = URL(string: "https://test.library.org/annotations/")!
    private let bookID = "urn:uuid:sync-gate-book"

    private var registry: TPPBookRegistryMock!
    private var accounts: TPPLibraryAccountMock!
    private var patron: TPPUserAccountMock!
    private var reauthenticator: TPPReauthenticatorMock!
    private var logic: TPPReaderBookmarksBusinessLogic!
    private var syncPermissionRestore: (() -> Void)?
    private var trackedWindow: UIWindow?

    override func setUp() {
        super.setUp()
        MockAnnotationsURLProtocol.reset()
        registry = TPPBookRegistryMock()
        accounts = TPPLibraryAccountMock()
        patron = TPPUserAccountMock()
        let patron = self.patron!
        accounts.userAccountResolver = { _ in patron }
        reauthenticator = TPPReauthenticatorMock()

        let book = Self.makeBook(identifier: bookID, annotationsURL: annotationsURL)
        registry.addBook(book, location: nil, state: .downloadSuccessful, fulfillmentId: nil,
                         readiumBookmarks: nil, genericBookmarks: nil)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockAnnotationsURLProtocol.self]
        TPPAnnotations.executorOverride = TPPNetworkExecutor(credentialsProvider: nil,
                                                             cachingStrategy: .ephemeral,
                                                             sessionConfiguration: config,
                                                             accountsManager: accounts)
        TPPAnnotations.accountsManagerOverride = accounts
        TPPAnnotations.annotationsURLOverride = annotationsURL

        logic = TPPReaderBookmarksBusinessLogic(book: book,
                                                r2Publication: Publication(manifest: Manifest(metadata: Metadata(title: "Sync gate"))),
                                                drmDeviceID: "this-device",
                                                bookRegistryProvider: registry,
                                                currentLibraryAccountProvider: accounts,
                                                reauthenticator: reauthenticator)
    }

    override func tearDown() {
        if let window = trackedWindow {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            window.rootViewController?.dismiss(animated: false, completion: nil)
            window.isHidden = true
            window.rootViewController = nil
            window.resignKey()
            trackedWindow = nil
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        TPPAnnotations.executorOverride = nil
        TPPAnnotations.accountsManagerOverride = nil
        TPPAnnotations.annotationsURLOverride = nil
        MockAnnotationsURLProtocol.reset()
        syncPermissionRestore?()
        syncPermissionRestore = nil
        logic = nil
        reauthenticator = nil
        patron = nil
        accounts = nil
        registry = nil
        super.tearDown()
    }

    // MARK: - Helpers

    /// `syncPermissionGranted` writes through to UserDefaults, so the
    /// pre-test value is restored in tearDown.
    private func configurePatron(signedIn: Bool, syncPermitted: Bool, staleCredentials: Bool = false) {
        if signedIn {
            patron._credentials = .token(authToken: "tok", barcode: "12345", pin: "1234",
                                         expirationDate: Date().addingTimeInterval(3600))
        }
        if staleCredentials { patron.markCredentialsStale() }
        if syncPermissionRestore == nil, let details = accounts.currentAccount?.details {
            let previous = details.syncPermissionGranted
            syncPermissionRestore = { details.syncPermissionGranted = previous }
        }
        accounts.currentAccount?.details?.syncPermissionGranted = syncPermitted
    }

    private func addLocalBookmark(annotationId: String?, href: String) -> TPPReadiumBookmark {
        let bookmark = TPPReadiumBookmark(annotationId: annotationId, href: href, chapter: "Chapter",
                                          page: nil, location: nil,
                                          progressWithinChapter: 0.5, progressWithinBook: 0.25,
                                          readingOrderItem: nil, readingOrderItemOffsetMilliseconds: 0,
                                          time: "2026-01-01T00:00:00Z", device: "this-device")!
        registry.add(bookmark, forIdentifier: bookID)
        return bookmark
    }

    /// Rebuilds `logic` on a registry whose Readium bookmarks go through the
    /// production bookmark manager.
    private func useProductionBookmarkStore() -> BookmarkManagerBackedRegistry {
        let backed = BookmarkManagerBackedRegistry()
        let book = Self.makeBook(identifier: bookID, annotationsURL: annotationsURL)
        backed.addBook(book, location: nil, state: .downloadSuccessful, fulfillmentId: nil,
                       readiumBookmarks: nil, genericBookmarks: nil)
        logic = TPPReaderBookmarksBusinessLogic(book: book,
                                                r2Publication: Publication(manifest: Manifest(metadata: Metadata(title: "Sync gate"))),
                                                drmDeviceID: "this-device",
                                                bookRegistryProvider: backed,
                                                currentLibraryAccountProvider: accounts,
                                                reauthenticator: reauthenticator)
        return backed
    }

    private struct SyncResult {
        let calls: Int
        let success: Bool?
        let bookmarks: [TPPReadiumBookmark]
    }

    /// Runs one sync and awaits its callback rather than a wall-clock deadline,
    /// then drains the main queue once so a second callback would be counted.
    private func syncAndWait() async -> SyncResult {
        let box = SyncCallbackBox()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            logic.syncBookmarks { ok, list in
                if box.record(ok, list) == 1 { continuation.resume() }
            }
        }
        await drainMainQueueAsync()
        return SyncResult(calls: box.calls, success: box.success, bookmarks: box.bookmarks)
    }

    // MARK: - Sync off

    /// A signed-out patron's sync finishes once with the local list and sends nothing.
    func testSyncBookmarks_WhenSignedOut_CompletesOnceWithLocalBookmarksAndNoRequest() async {
        configurePatron(signedIn: false, syncPermitted: true)
        let local = addLocalBookmark(annotationId: nil, href: "/one.html")

        let result = await syncAndWait()

        XCTAssertEqual(result.calls, 1)
        XCTAssertEqual(result.success, false)
        XCTAssertEqual(result.bookmarks.map(\.href), [local.href])
        XCTAssertEqual(logic.bookmarks.map(\.href), [local.href])
        XCTAssertTrue(MockAnnotationsURLProtocol.capturedRequests.isEmpty)
    }

    /// A patron who turned sync off must not be sent through re-authentication
    /// on book open just because their session expired.
    func testSyncBookmarks_WhenSyncTurnedOffWithStaleCredentials_DoesNotReauthenticate() async {
        configurePatron(signedIn: true, syncPermitted: false, staleCredentials: true)
        XCTAssertEqual(patron.authState, .credentialsStale)
        let local = addLocalBookmark(annotationId: nil, href: "/one.html")

        let result = await syncAndWait()

        XCTAssertEqual(reauthenticator.authenticateCallCount, 0)
        XCTAssertEqual(result.calls, 1)
        XCTAssertEqual(result.success, false)
        XCTAssertEqual(result.bookmarks.map(\.href), [local.href])
        XCTAssertTrue(MockAnnotationsURLProtocol.capturedRequests.isEmpty)
    }

    // MARK: - Sync on (unchanged behaviour)

    /// Book open with sync on: unsynced bookmarks are posted first, then the
    /// server list is merged, and the sync reports success.
    func testSyncBookmarks_WhenSyncOn_UploadsThenMergesServerBookmarks() async throws {
        configurePatron(signedIn: true, syncPermitted: true)
        _ = addLocalBookmark(annotationId: nil, href: "/one.html")
        let uploadedID = "https://test.library.org/annotations/uploaded"
        let otherDeviceID = "https://test.library.org/annotations/other-device"
        let getBody = AnnotationsTestFixtures.serverBookmarksResponse(bookmarks: [
            AnnotationsTestFixtures.createServerBookmark(annotationId: uploadedID, bookId: bookID,
                                                         href: "/one.html", device: "this-device"),
            AnnotationsTestFixtures.createServerBookmark(annotationId: otherDeviceID, bookId: bookID,
                                                         href: "/two.html", device: "another-device")
        ])
        let postBody = try JSONSerialization.data(withJSONObject: [
            TPPBookmarkSpec.Id.key: uploadedID,
            TPPBookmarkSpec.Body.key: [TPPBookmarkSpec.Body.Time.key: "2026-01-01T00:00:01Z"]
        ])
        MockAnnotationsURLProtocol.requestHandler = { request in
            let body = request.httpMethod == "POST" ? postBody : getBody
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }

        let result = await syncAndWait()

        XCTAssertEqual(result.calls, 1)
        XCTAssertEqual(result.success, true)
        XCTAssertEqual(Set(result.bookmarks.compactMap(\.annotationId)), [uploadedID, otherDeviceID])
        XCTAssertEqual(MockAnnotationsURLProtocol.capturedRequests.map(\.httpMethod), ["POST", "GET"])
        XCTAssertEqual(reauthenticator.authenticateCallCount, 0)
    }

    /// Through the production bookmark store: uploading a new bookmark next to
    /// an already-synced one at the same place keeps both, saves the new server
    /// ID, and sends no delete request.
    func testSyncBookmarks_WhenUploadedBookmarkSharesLocationWithSyncedOne_KeepsBoth() async throws {
        configurePatron(signedIn: true, syncPermitted: true)
        let backed = useProductionBookmarkStore()
        let syncedID = "https://test.library.org/annotations/synced"
        let uploadedID = "https://test.library.org/annotations/uploaded"
        for annotationId in [syncedID, nil] {
            backed.add(Self.makeBookmark(annotationId: annotationId, href: "/one.html"), forIdentifier: bookID)
        }
        let getBody = AnnotationsTestFixtures.serverBookmarksResponse(bookmarks: [
            AnnotationsTestFixtures.createServerBookmark(annotationId: syncedID, bookId: bookID,
                                                         href: "/one.html", device: "this-device"),
            AnnotationsTestFixtures.createServerBookmark(annotationId: uploadedID, bookId: bookID,
                                                         href: "/one.html", device: "this-device")
        ])
        let postBody = try JSONSerialization.data(withJSONObject: [
            TPPBookmarkSpec.Id.key: uploadedID,
            TPPBookmarkSpec.Body.key: [TPPBookmarkSpec.Body.Time.key: "2026-01-01T00:00:01Z"]
        ])
        MockAnnotationsURLProtocol.requestHandler = { request in
            let body = request.httpMethod == "POST" ? postBody : getBody
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }

        _ = backed.readiumBookmarks(forIdentifier: bookID)
        let savesBeforeSync = backed.readiumSaveCount

        let result = await syncAndWait()

        XCTAssertEqual(result.success, true)
        XCTAssertEqual(result.bookmarks.compactMap(\.annotationId).sorted(), [syncedID, uploadedID])
        XCTAssertEqual(backed.readiumBookmarks(forIdentifier: bookID).compactMap(\.annotationId).sorted(),
                       [syncedID, uploadedID])
        // The new server ID reaches disk through the replace's save.
        XCTAssertEqual(backed.readiumSaveCount, savesBeforeSync + 1)
        XCTAssertEqual(MockAnnotationsURLProtocol.capturedRequests.map(\.httpMethod), ["POST", "GET"])
    }

    /// The server answers an upload at an already-bookmarked place with the
    /// existing annotation's ID: the patron keeps one bookmark there, not two.
    func testSyncBookmarks_WhenUploadReturnsExistingServerID_KeepsOneBookmark() async throws {
        configurePatron(signedIn: true, syncPermitted: true)
        let backed = useProductionBookmarkStore()
        let syncedID = "https://test.library.org/annotations/synced"
        for annotationId in [syncedID, nil] {
            backed.add(Self.makeBookmark(annotationId: annotationId, href: "/one.html"), forIdentifier: bookID)
        }
        let getBody = AnnotationsTestFixtures.serverBookmarksResponse(bookmarks: [
            AnnotationsTestFixtures.createServerBookmark(annotationId: syncedID, bookId: bookID,
                                                         href: "/one.html", device: "this-device")
        ])
        let postBody = try JSONSerialization.data(withJSONObject: [
            TPPBookmarkSpec.Id.key: syncedID,
            TPPBookmarkSpec.Body.key: [TPPBookmarkSpec.Body.Time.key: "2026-01-01T00:00:01Z"]
        ])
        MockAnnotationsURLProtocol.requestHandler = { request in
            let body = request.httpMethod == "POST" ? postBody : getBody
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }

        let result = await syncAndWait()

        XCTAssertEqual(result.success, true)
        XCTAssertEqual(backed.readiumBookmarks(forIdentifier: bookID).compactMap(\.annotationId), [syncedID])
        XCTAssertEqual(MockAnnotationsURLProtocol.capturedRequests.map(\.httpMethod), ["POST", "GET"])
    }

    /// When the network fails, sync replaces nothing: both bookmarks at the
    /// same place stay as they were.
    func testSyncBookmarks_WhenUploadFails_KeepsBothBookmarksAtSameLocation() async {
        configurePatron(signedIn: true, syncPermitted: true)
        let backed = useProductionBookmarkStore()
        let syncedID = "https://test.library.org/annotations/synced"
        backed.add(Self.makeBookmark(annotationId: syncedID, href: "/one.html"), forIdentifier: bookID)
        backed.add(Self.makeBookmark(annotationId: nil, href: "/one.html"), forIdentifier: bookID)
        MockAnnotationsURLProtocol.requestHandler = { request in
            throw URLError(.notConnectedToInternet)
        }

        let result = await syncAndWait()

        XCTAssertEqual(result.success, false)
        let stored = backed.readiumBookmarks(forIdentifier: bookID)
        XCTAssertEqual(stored.count, 2)
        XCTAssertEqual(stored.compactMap(\.annotationId), [syncedID])
    }

    /// With sync on, a failed fetch for a patron whose session expired still
    /// tries re-authentication once, using the account the sync gate checked.
    func testSyncBookmarks_WhenSyncOnAndFetchFailsWithStaleCredentials_Reauthenticates() async {
        configurePatron(signedIn: true, syncPermitted: true, staleCredentials: true)
        MockAnnotationsURLProtocol.requestHandler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, nil)
        }

        let result = await syncAndWait()

        XCTAssertEqual(reauthenticator.authenticateCallCount, 1)
        XCTAssertEqual(result.calls, 1)
        XCTAssertEqual(result.success, false)
        // The re-auth left the session stale, so the fetch is not retried.
        XCTAssertEqual(MockAnnotationsURLProtocol.capturedRequests.map(\.httpMethod), ["GET"])
    }

    /// A failed fetch with a valid session is a plain failure: no re-auth prompt.
    func testSyncBookmarks_WhenSyncOnAndFetchFailsWithValidCredentials_DoesNotReauthenticate() async {
        configurePatron(signedIn: true, syncPermitted: true)
        MockAnnotationsURLProtocol.requestHandler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, nil)
        }

        let result = await syncAndWait()

        XCTAssertEqual(reauthenticator.authenticateCallCount, 0)
        XCTAssertEqual(result.calls, 1)
        XCTAssertEqual(result.success, false)
        XCTAssertEqual(MockAnnotationsURLProtocol.capturedRequests.map(\.httpMethod), ["GET"])
    }

    // MARK: - Main-thread confinement

    /// Rebuilds `logic` as a subclass that records the thread of every
    /// `bookmarks` write, so a test can drive the network completions.
    private func useThreadRecordingLogic() -> MainThreadRecordingBookmarksLogic {
        let book = Self.makeBook(identifier: bookID, annotationsURL: annotationsURL)
        let recording = MainThreadRecordingBookmarksLogic(book: book,
                                                          r2Publication: Publication(manifest: Manifest(metadata: Metadata(title: "Sync gate"))),
                                                          drmDeviceID: "this-device",
                                                          bookRegistryProvider: registry,
                                                          currentLibraryAccountProvider: accounts,
                                                          reauthenticator: reauthenticator)
        recording.writes.reset()
        logic = recording
        return recording
    }

    /// The page-turn path reads `bookmarks` on main, so a failed fetch, which
    /// completes on the network session's queue, must write it on main.
    func testSyncBookmarks_WhenFetchFails_WritesBookmarksAndCompletesOnMain() async {
        configurePatron(signedIn: true, syncPermitted: true)
        MockAnnotationsURLProtocol.requestHandler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, nil)
        }
        let recording = useThreadRecordingLogic()
        let completedOnMain = MainThreadFlag()

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            recording.syncBookmarks { _, _ in
                completedOnMain.record()
                continuation.resume()
            }
        }

        XCTAssertFalse(recording.writes.values.isEmpty)
        XCTAssertEqual(recording.writes.values.filter { !$0 }.count, 0, "bookmarks written off the main thread")
        XCTAssertEqual(completedOnMain.values, [true])
    }

    /// The merge after a successful fetch writes `bookmarks` on main too.
    func testSyncBookmarks_WhenFetchSucceeds_WritesBookmarksAndCompletesOnMain() async {
        configurePatron(signedIn: true, syncPermitted: true)
        let getBody = AnnotationsTestFixtures.serverBookmarksResponse(bookmarks: [
            AnnotationsTestFixtures.createServerBookmark(annotationId: "https://test.library.org/annotations/a",
                                                         bookId: bookID, href: "/two.html", device: "another-device")
        ])
        MockAnnotationsURLProtocol.requestHandler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, getBody)
        }
        let recording = useThreadRecordingLogic()
        let completedOnMain = MainThreadFlag()

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            recording.syncBookmarks { _, _ in
                completedOnMain.record()
                continuation.resume()
            }
        }

        XCTAssertEqual(recording.bookmarks.count, 1)
        XCTAssertFalse(recording.writes.values.isEmpty)
        XCTAssertEqual(recording.writes.values.filter { !$0 }.count, 0, "bookmarks written off the main thread")
        XCTAssertEqual(completedOnMain.values, [true])
    }

    // MARK: - Pull to refresh

    /// If sync stops being possible after the refresh control was installed,
    /// pulling to refresh must still stop the spinner.
    func testPullToRefresh_WhenSyncBecameImpossible_EndsRefreshing() async throws {
        configurePatron(signedIn: true, syncPermitted: true)
        let delegate = SyncForwardingDelegate(logic: logic)
        let vc = TPPReaderPositionsVC.newInstance()
        vc.bookmarksBusinessLogic = logic
        vc.delegate = delegate
        // A refresh control only starts refreshing on screen.
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 667))
        window.rootViewController = vc
        window.makeKeyAndVisible()
        trackedWindow = window
        vc.loadViewIfNeeded()
        vc.segmentedControl.selectedSegmentIndex = 1
        vc.didSelectSegment(vc.segmentedControl)
        let refresh = try XCTUnwrap(vc.tableView.subviews.compactMap { $0 as? UIRefreshControl }.first,
                                    "the bookmarks tab installs a refresh control while sync is possible")

        patron._credentials = nil
        refresh.beginRefreshing()
        XCTAssertTrue(refresh.isRefreshing)
        refresh.sendActions(for: .valueChanged)

        await awaitConditionAsync { !refresh.isRefreshing }
        XCTAssertFalse(refresh.isRefreshing)
        XCTAssertEqual(delegate.syncRequests, 1)
        XCTAssertTrue(MockAnnotationsURLProtocol.capturedRequests.isEmpty)
    }

    // MARK: - Fixtures

    private static func makeBookmark(annotationId: String?, href: String) -> TPPReadiumBookmark {
        TPPReadiumBookmark(annotationId: annotationId, href: href, chapter: "Chapter",
                           page: nil, location: nil,
                           progressWithinChapter: 0.5, progressWithinBook: 0.25,
                           readingOrderItem: nil, readingOrderItemOffsetMilliseconds: 0,
                           time: "2026-01-01T00:00:00Z", device: "this-device")!
    }

    private static func makeBook(identifier: String, annotationsURL: URL) -> TPPBook {
        let acquisition = TPPOPDSAcquisition(relation: .generic, type: "application/epub+zip",
                                             hrefURL: URL(string: "https://test.example.com/book")!,
                                             indirectAcquisitions: [],
                                             availability: TPPOPDSAcquisitionAvailabilityUnlimited())
        return TPPBook(acquisitions: [acquisition], authors: [], categoryStrings: [], distributor: "",
                       identifier: identifier, imageURL: nil, imageThumbnailURL: nil, published: Date(),
                       publisher: "", subtitle: "", summary: "", title: "Sync gate", updated: Date(),
                       annotationsURL: annotationsURL, analyticsURL: nil, alternateURL: nil,
                       relatedWorksURL: nil, previewLink: nil, seriesURL: nil, revokeURL: nil,
                       reportURL: nil, timeTrackingURL: nil, contributors: [:], bookDuration: nil,
                       imageCache: MockImageCache())
    }
}

/// Counts sync callbacks. The callback can arrive off the main thread when sync
/// is on, so the counters are lock-guarded.
private final class SyncCallbackBox: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var calls = 0
    private(set) var success: Bool?
    private(set) var bookmarks: [TPPReadiumBookmark] = []

    func record(_ ok: Bool, _ list: [TPPReadiumBookmark]) -> Int {
        lock.withLock {
            calls += 1
            success = ok
            bookmarks = list
            return calls
        }
    }
}

/// Forwards the positions screen's sync request to the business logic, the
/// way `TPPBaseReaderViewController` does.
private final class SyncForwardingDelegate: TPPReaderPositionsDelegate {
    private let logic: TPPReaderBookmarksBusinessLogic
    private(set) var syncRequests = 0
    init(logic: TPPReaderBookmarksBusinessLogic) { self.logic = logic }

    func positionsVC(_ positionsVC: TPPReaderPositionsVC, didSelectTOCLocation loc: Any) {}
    func positionsVC(_ positionsVC: TPPReaderPositionsVC, didSelectBookmark bookmark: TPPReadiumBookmark) {}
    func positionsVC(_ positionsVC: TPPReaderPositionsVC, didDeleteBookmark bookmark: TPPReadiumBookmark) {}
    func positionsVC(_ positionsVC: TPPReaderPositionsVC,
                     didRequestSyncBookmarksWithCompletion completion: @escaping (Bool, [TPPReadiumBookmark]) -> Void) {
        syncRequests += 1
        logic.syncBookmarks(completion: completion)
    }
    func positionsVC(_ positionsVC: TPPReaderPositionsVC, didSelectPageLocation location: Any, pageLabel: String) {}
}

/// Records whether each call ran on the main thread. Every access holds `lock`.
private final class MainThreadFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Bool] = []
    var values: [Bool] { lock.withLock { recorded } }
    func record() { lock.withLock { recorded.append(Thread.isMainThread) } }
    func reset() { lock.withLock { recorded.removeAll() } }
}

/// Business logic whose `bookmarks` writes are recorded with their thread.
private final class MainThreadRecordingBookmarksLogic: TPPReaderBookmarksBusinessLogic {
    let writes = MainThreadFlag()
    override var bookmarks: [TPPReadiumBookmark] {
        didSet { writes.record() }
    }
}

