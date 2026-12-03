//
//  ReaderBookmarkSyncGateTests.swift
//  PalaceTests
//
//  Bookmark sync when sync is off: the sync must finish with the local list,
//  without a request or a re-authentication attempt, and with sync on the
//  upload-then-merge flow and the stale-credential retry are unchanged.
//  Also: a new bookmark is saved on the device before its server post.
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
    private func useProductionBookmarkStore(poster: HeldBookmarkPost? = nil) -> BookmarkManagerBackedRegistry {
        let backed = BookmarkManagerBackedRegistry()
        let book = Self.makeBook(identifier: bookID, annotationsURL: annotationsURL)
        backed.addBook(book, location: nil, state: .downloadSuccessful, fulfillmentId: nil,
                       readiumBookmarks: nil, genericBookmarks: nil)
        let publication = Publication(manifest: Manifest(metadata: Metadata(title: "Sync gate")))
        if let poster {
            logic = TPPReaderBookmarksBusinessLogic(book: book,
                                                    r2Publication: publication,
                                                    drmDeviceID: "this-device",
                                                    bookRegistryProvider: backed,
                                                    currentLibraryAccountProvider: accounts,
                                                    reauthenticator: reauthenticator,
                                                    readinessTimeout: 5,
                                                    postBookmarkToServer: poster.post)
        } else {
            logic = TPPReaderBookmarksBusinessLogic(book: book,
                                                    r2Publication: publication,
                                                    drmDeviceID: "this-device",
                                                    bookRegistryProvider: backed,
                                                    currentLibraryAccountProvider: accounts,
                                                    reauthenticator: reauthenticator)
        }
        return backed
    }

    /// Adds a bookmark with sync on and waits until its server post has started.
    private func addBookmarkAndWaitForPost(_ poster: HeldBookmarkPost) async -> TPPReadiumBookmark {
        let bookmark = Self.makeBookmark(annotationId: nil, href: "/one.html")
        logic.postBookmark(bookmark)
        await poster.waitUntilPosted()
        return bookmark
    }

    /// Answers the held post and waits for the bookmark logic to handle the answer.
    private func answerPost(_ poster: HeldBookmarkPost, serverId: String?) async {
        poster.answer(serverId: serverId)
        await joinServerSync()
        await drainMainQueueAsync()
    }

    /// Joins the server-sync task directly rather than polling a deadline.
    private func joinServerSync() async {
        await logic.serverSyncTask?.value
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

    // MARK: - Adding a bookmark

    /// A new bookmark is on the device before the server answers, so closing the
    /// app during the post does not lose it.
    func testPostBookmark_WhenSyncOn_SavesBeforeServerAnswers() async {
        configurePatron(signedIn: true, syncPermitted: true)
        let poster = HeldBookmarkPost()
        let backed = useProductionBookmarkStore(poster: poster)

        _ = await addBookmarkAndWaitForPost(poster)

        let stored = backed.readiumBookmarks(forIdentifier: bookID)
        XCTAssertEqual(stored.count, 1, "the bookmark must be saved before the post finishes")
        XCTAssertNil(stored.first?.annotationId)
        await answerPost(poster, serverId: nil)
    }

    /// A successful post records the server ID on the saved bookmark, saves it,
    /// and leaves one row, not a second copy.
    func testPostBookmark_WhenPostSucceeds_StampsServerIDOnTheOneSavedRow() async {
        configurePatron(signedIn: true, syncPermitted: true)
        let poster = HeldBookmarkPost()
        let backed = useProductionBookmarkStore(poster: poster)
        let serverID = "https://test.library.org/annotations/new"

        _ = await addBookmarkAndWaitForPost(poster)
        XCTAssertEqual(backed.readiumBookmarks(forIdentifier: bookID).count, 1)
        let savesBeforeAnswer = backed.readiumSaveCount
        await answerPost(poster, serverId: serverID)

        XCTAssertEqual(backed.readiumBookmarks(forIdentifier: bookID).map(\.annotationId), [serverID])
        // The stored row is the same instance, so only the save puts the ID on disk.
        XCTAssertEqual(backed.readiumSaveCount, savesBeforeAnswer + 1)
    }

    /// A failed post keeps the saved bookmark without a server ID, so the next
    /// sync uploads it.
    func testPostBookmark_WhenPostFails_KeepsOneUnsyncedRow() async {
        configurePatron(signedIn: true, syncPermitted: true)
        let poster = HeldBookmarkPost()
        let backed = useProductionBookmarkStore(poster: poster)

        _ = await addBookmarkAndWaitForPost(poster)
        XCTAssertEqual(backed.readiumBookmarks(forIdentifier: bookID).count, 1)
        await answerPost(poster, serverId: nil)

        let stored = backed.readiumBookmarks(forIdentifier: bookID)
        XCTAssertEqual(stored.count, 1)
        XCTAssertNil(stored.first?.annotationId)
    }

    /// Without an injected poster the bookmark goes to the annotations endpoint,
    /// and the server ID it returns is saved on the bookmark.
    func testPostBookmark_WithDefaultPoster_PostsToAnnotationsAndSavesServerID() async throws {
        configurePatron(signedIn: true, syncPermitted: true)
        let backed = useProductionBookmarkStore()
        let serverID = "https://test.library.org/annotations/new"
        let postBody = try JSONSerialization.data(withJSONObject: [
            TPPBookmarkSpec.Id.key: serverID,
            TPPBookmarkSpec.Body.key: [TPPBookmarkSpec.Body.Time.key: "2026-01-01T00:00:01Z"]
        ])
        MockAnnotationsURLProtocol.requestHandler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, postBody)
        }

        logic.postBookmark(Self.makeBookmark(annotationId: nil, href: "/one.html"))
        await joinServerSync()

        XCTAssertEqual(MockAnnotationsURLProtocol.capturedRequests.map(\.httpMethod), ["POST"])
        XCTAssertEqual(backed.readiumBookmarks(forIdentifier: bookID).map(\.annotationId), [serverID])
    }

    /// A sync during the post must see the new bookmark as local: a same-device
    /// server copy missing locally reads as deleted here and is deleted on the server.
    func testPostBookmark_WhenSyncRunsDuringPost_UploadsItAndKeepsOneBookmark() async throws {
        configurePatron(signedIn: true, syncPermitted: true)
        let poster = HeldBookmarkPost()
        let backed = useProductionBookmarkStore(poster: poster)
        let serverID = "https://test.library.org/annotations/new"
        let getBody = AnnotationsTestFixtures.serverBookmarksResponse(bookmarks: [
            AnnotationsTestFixtures.createServerBookmark(annotationId: serverID, bookId: bookID,
                                                         href: "/one.html", device: "this-device")
        ])
        let postBody = try JSONSerialization.data(withJSONObject: [
            TPPBookmarkSpec.Id.key: serverID,
            TPPBookmarkSpec.Body.key: [TPPBookmarkSpec.Body.Time.key: "2026-01-01T00:00:01Z"]
        ])
        MockAnnotationsURLProtocol.requestHandler = { request in
            let body = request.httpMethod == "POST" ? postBody : getBody
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }

        _ = await addBookmarkAndWaitForPost(poster)
        let sync = await syncAndWait()
        await answerPost(poster, serverId: serverID)

        XCTAssertEqual(sync.success, true)
        let methods = MockAnnotationsURLProtocol.capturedRequests.map(\.httpMethod)
        XCTAssertEqual(Array(methods.prefix(2)), ["POST", "GET"], "the sync must upload the new bookmark first")
        XCTAssertFalse(methods.contains("DELETE"), "the new bookmark's server copy must not be deleted")
        XCTAssertEqual(backed.readiumBookmarks(forIdentifier: bookID).map(\.annotationId), [serverID])
    }

    /// A sync during the post whose upload fails must not add the saved
    /// bookmark a second time.
    func testPostBookmark_WhenSyncUploadFailsDuringPost_KeepsOneRow() async {
        configurePatron(signedIn: true, syncPermitted: true)
        let poster = HeldBookmarkPost()
        let backed = useProductionBookmarkStore(poster: poster)
        let emptyList = AnnotationsTestFixtures.serverBookmarksResponse(bookmarks: [])
        MockAnnotationsURLProtocol.requestHandler = { request in
            let status = request.httpMethod == "POST" ? 500 : 200
            return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!,
                    request.httpMethod == "POST" ? nil : emptyList)
        }

        _ = await addBookmarkAndWaitForPost(poster)
        let sync = await syncAndWait()
        await answerPost(poster, serverId: nil)

        XCTAssertEqual(sync.success, true)
        XCTAssertEqual(MockAnnotationsURLProtocol.capturedRequests.map(\.httpMethod), ["POST", "GET"])
        let stored = backed.readiumBookmarks(forIdentifier: bookID)
        XCTAssertEqual(stored.count, 1, "the failed upload must not add the saved bookmark again")
        XCTAssertNil(stored.first?.annotationId)
    }

    /// With sync turned off the bookmark is saved and nothing is posted.
    func testPostBookmark_WhenSyncOff_SavesOneUnsyncedRowAndDoesNotPost() async {
        configurePatron(signedIn: true, syncPermitted: false)
        let poster = HeldBookmarkPost()
        let backed = useProductionBookmarkStore(poster: poster)

        // A post that should not start is answered at once, so a regression
        // fails on the count below instead of waiting on an unanswered post.
        poster.answersAtOnce = true
        logic.postBookmark(Self.makeBookmark(annotationId: nil, href: "/one.html"))
        await joinServerSync()

        XCTAssertEqual(poster.postCount, 0, "a patron who turned sync off must not have the bookmark posted")
        let stored = backed.readiumBookmarks(forIdentifier: bookID)
        XCTAssertEqual(stored.count, 1)
        XCTAssertNil(stored.first?.annotationId)
        XCTAssertTrue(MockAnnotationsURLProtocol.capturedRequests.isEmpty)
    }

    /// A bookmark deleted while its post is in flight stays deleted when the
    /// post answers: `replace` finds no stored row and writes nothing back.
    func testPostBookmark_WhenDeletedDuringPost_StaysDeleted() async {
        configurePatron(signedIn: true, syncPermitted: true)
        let poster = HeldBookmarkPost()
        let backed = useProductionBookmarkStore(poster: poster)

        let bookmark = await addBookmarkAndWaitForPost(poster)
        logic.bookmarks = [bookmark]
        logic.deleteBookmark(bookmark)
        XCTAssertTrue(backed.readiumBookmarks(forIdentifier: bookID).isEmpty)
        await answerPost(poster, serverId: "https://test.library.org/annotations/new")

        XCTAssertTrue(backed.readiumBookmarks(forIdentifier: bookID).isEmpty,
                      "the server answer must not bring a deleted bookmark back")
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

/// Stands in for the server post of a new bookmark and holds its answer until
/// the test calls `answer`, so a test can look at the device state in between.
private final class HeldBookmarkPost: @unchecked Sendable {
    private let lock = NSLock()
    private var completions: [(AnnotationResponse?) -> Void] = []
    private var postWaiters: [CheckedContinuation<Void, Never>] = []

    private var _postCount = 0
    var postCount: Int { lock.withLock { _postCount } }
    private var _answersAtOnce = false
    /// When set, a post is answered with a failure as soon as it starts.
    var answersAtOnce: Bool {
        get { lock.withLock { _answersAtOnce } }
        set { lock.withLock { _answersAtOnce = newValue } }
    }

    func post(_ bookmark: TPPReadiumBookmark, _ bookID: String,
              _ completion: @escaping (AnnotationResponse?) -> Void) {
        let (waiters, answerNow) = lock.withLock { () -> ([CheckedContinuation<Void, Never>], Bool) in
            _postCount += 1
            if !_answersAtOnce { completions.append(completion) }
            defer { postWaiters = [] }
            return (postWaiters, _answersAtOnce)
        }
        waiters.forEach { $0.resume() }
        if answerNow { completion(AnnotationResponse(serverId: nil, timeStamp: nil)) }
    }

    /// Returns once a post has started, without a wall-clock deadline.
    func waitUntilPosted() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyPosted = lock.withLock { () -> Bool in
                if _postCount > 0 { return true }
                postWaiters.append(continuation)
                return false
            }
            if alreadyPosted { continuation.resume() }
        }
    }

    func answer(serverId: String?) {
        let pending = lock.withLock { () -> [(AnnotationResponse?) -> Void] in
            defer { completions = [] }
            return completions
        }
        pending.forEach { $0(AnnotationResponse(serverId: serverId, timeStamp: nil)) }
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
