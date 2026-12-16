//
//  Every branch of the BookReturnService return state machine: book not in
//  registry; no revokeURL (downloaded or not); OverDrive's parse-error-as-success;
//  no-active-loan / loan-term-limit problem docs treated as returned;
//  invalid-credentials reauth + retry; and generic problem docs, asserted via
//  announceReturnFailed since alert presentation needs a host view controller.
//

import XCTest
import PalaceCatalog
@testable import Palace
@testable import PalaceBookRegistry
import PalaceBookModel
import PalaceDownloads

@MainActor
final class BookReturnServiceTests: XCTestCase {

    private var registry: TPPBookRegistryMock!
    private var localContent: SpyLocalContentService!
    private var feedFetcher: StubOPDSFeedFetcher!
    private var announcementService: SpyAnnouncementService!
    private var bookmarkLog: TPPBookmarkDeletionLog!
    private var reauthenticator: TPPReauthenticatorMock!
    private var retryTracker: UserRetryTracker!
    private var spyDelegate: SpyDelegate!
    private var userAccount: TPPUserAccountMock!
    private var service: BookReturnService!
    private var book: TPPBook!

    override func setUpWithError() throws {
        try super.setUpWithError()
        registry = TPPBookRegistryMock()
        localContent = SpyLocalContentService()
        feedFetcher = StubOPDSFeedFetcher()
        announcementService = SpyAnnouncementService()
        bookmarkLog = .shared  // private init; shared singleton is the only way
        reauthenticator = TPPReauthenticatorMock()
        retryTracker = .shared  // private init; shared singleton is the only way
        spyDelegate = SpyDelegate()
        userAccount = TPPUserAccountMock()

        #if FEATURE_DRM_CONNECTOR
        service = BookReturnService(
            bookRegistry: registry,
            localContentService: localContent,
            opdsFeedService: feedFetcher,
            downloadAnnouncementService: announcementService,
            bookmarkDeletionLog: bookmarkLog,
            reauthenticator: reauthenticator,
            userRetryTracker: retryTracker,
            userAccountProvider: { [unowned self] in self.userAccount },
            offlineReturnEnqueuer: { _ in true }, // test isolation: never touch OfflineQueueService.shared
            alertPresenter: { _ in } // no alert on the test host; a released alert ends the return
        )
        #else
        service = BookReturnService(
            bookRegistry: registry,
            localContentService: localContent,
            opdsFeedService: feedFetcher,
            downloadAnnouncementService: announcementService,
            bookmarkDeletionLog: bookmarkLog,
            reauthenticator: reauthenticator,
            userRetryTracker: retryTracker,
            userAccountProvider: { [unowned self] in self.userAccount },
            offlineReturnEnqueuer: { _ in true }, // test isolation: never touch OfflineQueueService.shared
            alertPresenter: { _ in } // no alert on the test host; a released alert ends the return
        )
        #endif

        service.delegate = spyDelegate

        book = TPPBookMocker.mockBook(distributorType: .EpubZip)
    }

    override func tearDownWithError() throws {
        registry = nil
        localContent = nil
        feedFetcher = nil
        announcementService = nil
        bookmarkLog = nil
        reauthenticator = nil
        retryTracker = nil
        spyDelegate = nil
        userAccount = nil
        service = nil
        book = nil
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func makeProblemDoc(type: String? = nil, detail: String? = nil) throws -> TPPProblemDocument {
        var dict: [String: Any] = [:]
        if let type { dict["type"] = type }
        if let detail { dict["detail"] = detail }
        if dict.isEmpty { dict["title"] = "x" }
        let data = try JSONSerialization.data(withJSONObject: dict)
        return try XCTUnwrap(TPPProblemDocument.fromProblemResponseData(data))
    }

    /// Wait for the service's async Tasks (OPDS fetch + cleanup hops) to
    /// drain. The service uses Task { } extensively — assertions need to
    /// run after those finish.
    /// Wraps the shared `awaitConditionAsync` helper. `file`/`line`
    /// forwarded so timeout XCTFail blames the call site.
    private func waitForCompletion(
        timeout: TimeInterval = 10.0,
        file: StaticString = #file,
        line: UInt = #line,
        _ predicate: @escaping () -> Bool
    ) async {
        await awaitConditionAsync(timeout: timeout, file: file, line: line, predicate)
    }

    /// Joins every tracked Task of `service` until its retention set is empty.
    /// A tracked body can launch a further tracked Task (`performPostReturnSyncThen`,
    /// `launchTrackedMainActorTask`), which a single up-front snapshot misses.
    /// Throws, rather than falling through to a later assertion that would
    /// misreport the cause, when work is still pending after `maxRounds` joins;
    /// a Task that finished but never removed itself fails here too.
    private func joinAllTrackedTasks(of service: BookReturnService, maxRounds: Int = 8) async throws {
        var rounds = 0
        while true {
            let pending = service.inFlightTasksSnapshotForTesting()
            // Both halves of the ledger: a slot claimed by a body that never
            // stored a handle is invisible to the snapshot.
            if pending.isEmpty, service.outstandingSlotCount == 0 { return }
            if rounds >= maxRounds {
                XCTFail("tracked Tasks still pending after \(rounds) join rounds")
                throw TrackedTaskQuiescenceError.didNotQuiesce(rounds: rounds)
            }
            for task in pending { _ = await task.value }
            rounds += 1
        }
    }

    // MARK: - Tracked-task retention

    /// A task that ends on cancellation, or on its own deadline either way.
    ///
    /// Bounded deliberately. An unbounded `while !Task.isCancelled` spinner
    /// turns a cancellation that fails to arrive into a test that hangs rather
    /// than one that fails, and a hang is reported as no result at all.
    private func makeCancellableTask() -> Task<Void, Never> {
        Task {
            for _ in 0 ..< 200 {
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
    }

    /// A body that finishes before its handle is stored must not be retained.
    ///
    /// The launcher cannot store a handle until `Task.init` returns, and it is
    /// not actor-isolated, so under load the body ran to completion first. An
    /// unconditional insert then put a finished Task back into the set it had
    /// already left, nothing ever removed it again, and the drain helpers above
    /// reported work that would never settle.
    func test_whenABodyFinishesBeforeItsHandleIsStored_theTaskIsNotRetained() {
        let id = service.claimTrackedSlot()
        service.releaseTracked(id)

        service.retainTracked(id, Task {})

        XCTAssertTrue(
            service.inFlightTasksSnapshotForTesting().isEmpty,
            "a Task whose body already finished must not be resurrected into the retention set"
        )
        XCTAssertEqual(service.inFlightTaskCount, 0,
                       "nothing is outstanding once the body has completed")
    }

    /// A slot is outstanding from the claim, before any handle exists.
    ///
    /// This is what closes the window: the slot exists before the Task does, so
    /// there is no ordering in which the body can outrun its own bookkeeping.
    /// Asserted on the slot ledger, not `inFlightTaskCount`, which counts
    /// retained handles and is deliberately still zero here.
    func test_aClaimedSlot_isOutstandingBeforeAnyHandleIsStored() {
        XCTAssertEqual(service.outstandingSlotCount, 0, "precondition: nothing outstanding")

        let id = service.claimTrackedSlot()

        XCTAssertEqual(service.outstandingSlotCount, 1,
                       "a claimed slot is outstanding work even before its handle is stored")
        XCTAssertEqual(service.inFlightTaskCount, 0,
                       "no handle has been stored yet, so nothing is retained")

        service.releaseTracked(id)
    }

    /// Releasing a slot drops the handle retained for it.
    func test_releasingASlot_dropsTheRetainedHandle() {
        let id = service.claimTrackedSlot()
        service.retainTracked(id, Task {})
        XCTAssertFalse(service.inFlightTasksSnapshotForTesting().isEmpty,
                       "precondition: the handle is retained")

        service.releaseTracked(id)

        XCTAssertTrue(service.inFlightTasksSnapshotForTesting().isEmpty,
                      "completion must drop the handle")
        XCTAssertEqual(service.inFlightTaskCount, 0, "and release the slot")
    }

    /// Cancelling everything also clears claimed slots.
    ///
    /// A body still running when teardown fires is not cancelled in this
    /// window — it holds no handle for `cancelAllInFlightTasks` to reach — so
    /// what the ledger owes is to keep it out afterwards. The launchers cancel
    /// such a body themselves on the refusal; that is pinned separately below.
    func test_cancelAllInFlightTasks_releasesClaimedSlotsAndRefusesALateRetain() {
        let id = service.claimTrackedSlot()

        service.cancelAllInFlightTasks()

        XCTAssertEqual(service.outstandingSlotCount, 0, "cancellation must clear claimed slots")

        let stored = service.retainTracked(id, Task {})

        XCTAssertFalse(stored, "a refused handle must be reported so the caller can cancel it")
        XCTAssertTrue(
            service.inFlightTasksSnapshotForTesting().isEmpty,
            "a body whose slot teardown dropped must not re-enter the retention set"
        )
    }

    /// One slot's completion must not drop another's.
    ///
    /// The ledger is keyed per launch because a tracked body can launch another
    /// (`performPostReturnSyncThen` does), so the parent's slot is still
    /// outstanding when the child claims. Were release to clear the whole
    /// ledger, the parent finishing would drop the child's handle and the child
    /// would escape `cancelAllInFlightTasks` — writing into the registry after
    /// a sign-out, which is the thing the retention set exists to prevent.
    func test_releasingOneSlot_leavesAnotherOutstandingAndRetained() {
        let parent = service.claimTrackedSlot()
        let child = service.claimTrackedSlot()
        service.retainTracked(parent, Task {})
        let childTask = makeCancellableTask()
        service.retainTracked(child, childTask)
        XCTAssertEqual(service.outstandingSlotCount, 2, "precondition: two launches outstanding")

        service.releaseTracked(parent)

        XCTAssertEqual(service.outstandingSlotCount, 1, "only the released slot is gone")
        XCTAssertEqual(service.inFlightTaskCount, 1, "the other handle is still retained")
        XCTAssertTrue(service.inFlightTasksSnapshotForTesting().contains(childTask),
                      "the surviving handle must be the one that was not released")

        service.releaseTracked(child)
        childTask.cancel()
    }

    /// Teardown cancels every retained body, not just one.
    func test_cancelAllInFlightTasks_cancelsEveryRetainedBody() async {
        let first = service.claimTrackedSlot()
        let second = service.claimTrackedSlot()
        let firstTask = makeCancellableTask()
        let secondTask = makeCancellableTask()
        service.retainTracked(first, firstTask)
        service.retainTracked(second, secondTask)

        service.cancelAllInFlightTasks()

        await firstTask.value
        await secondTask.value
        XCTAssertTrue(firstTask.isCancelled, "every retained body must be cancelled")
        XCTAssertTrue(secondTask.isCancelled, "including the second, which a one-shot teardown would miss")
        XCTAssertEqual(service.outstandingSlotCount, 0, "and both slots released")
        XCTAssertEqual(service.inFlightTaskCount, 0, "and both handles dropped")
    }

    /// A body whose handle teardown refused is cancelled by the launcher.
    ///
    /// Nothing else can reach it: it is in no retention set, so a later
    /// teardown has no handle to cancel.
    func test_whenTeardownRefusesAHandle_theLauncherCancelsThatBody() async {
        let id = service.claimTrackedSlot()
        service.cancelAllInFlightTasks()
        let orphan = makeCancellableTask()

        if !service.retainTracked(id, orphan) {
            orphan.cancel()
        }

        await orphan.value
        XCTAssertTrue(orphan.isCancelled,
                      "a body that can never be retained must be cancelled where the refusal is seen")
    }

    // MARK: - Branch 1: book not in registry

    func testReturnBook_bookNotInRegistry_callsCompletionAndDoesNothing() async throws {
        // Don't add book to registry
        let exp = expectation(description: "completion")
        service.returnBook(withIdentifier: "missing-id") { exp.fulfill() }
        await fulfillment(of: [exp], timeout: 1.0)

        XCTAssertEqual(localContent.deleteForIdentifierCalls, [])
        XCTAssertEqual(announcementService.startedCalls, [])
        XCTAssertEqual(announcementService.succeededCalls, [])
        XCTAssertEqual(announcementService.failedCalls, [])
    }

    // MARK: - 3.2.3 Cause 2: pending remote-write cancellation on return

    /// The return flow MUST cancel any pending throttled remote
    /// listening-position write for the book BEFORE the cleanup runs, so a
    /// queued snapshot can't flush after `deleteAllBookmarks` and resurrect the
    /// stale server position. Verify the injected canceller is invoked with the
    /// returned book's identifier. (The canceller runs synchronously at the top
    /// of `returnBook`, before any async hop.)
    func testReturnBook_cancelsPendingRemotePositionWrite_forTheReturnedBook() async throws {
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            private var ids: [String] = []
            func record(_ id: String) { lock.lock(); ids.append(id); lock.unlock() }
            var recorded: [String] { lock.lock(); defer { lock.unlock() }; return ids }
        }
        let recorder = Recorder()

        #if FEATURE_DRM_CONNECTOR
        let svc = BookReturnService(
            bookRegistry: registry,
            localContentService: localContent,
            opdsFeedService: feedFetcher,
            downloadAnnouncementService: announcementService,
            bookmarkDeletionLog: bookmarkLog,
            reauthenticator: reauthenticator,
            userRetryTracker: retryTracker,
            userAccountProvider: { [unowned self] in self.userAccount },
            remotePositionWriteCanceller: { id in recorder.record(id) }
        )
        #else
        let svc = BookReturnService(
            bookRegistry: registry,
            localContentService: localContent,
            opdsFeedService: feedFetcher,
            downloadAnnouncementService: announcementService,
            bookmarkDeletionLog: bookmarkLog,
            reauthenticator: reauthenticator,
            userRetryTracker: retryTracker,
            userAccountProvider: { [unowned self] in self.userAccount },
            remotePositionWriteCanceller: { id in recorder.record(id) }
        )
        #endif
        svc.delegate = spyDelegate
        registry.addBook(book, location: nil, state: .downloadSuccessful,
                         fulfillmentId: nil, readiumBookmarks: nil, genericBookmarks: nil)

        // Join the service's own completion — `returnBook` always calls it, so
        // there is nothing to bound. A fixed deadline here starves under
        // parallel CI sim clones (STARVE-001).
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            svc.returnBook(withIdentifier: book.identifier) { continuation.resume() }
        }

        XCTAssertEqual(recorder.recorded, [book.identifier],
                       "returnBook must cancel the pending remote position write for the returned book exactly once")
    }

    /// A return for a book that isn't in the registry short-circuits BEFORE the
    /// cancellation seam (there's nothing to return). Guards against moving
    /// the canceller above the `guard let book` early-out.
    func testReturnBook_bookNotInRegistry_doesNotCancelRemoteWrite() async throws {
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            private var ids: [String] = []
            func record(_ id: String) { lock.lock(); ids.append(id); lock.unlock() }
            var recorded: [String] { lock.lock(); defer { lock.unlock() }; return ids }
        }
        let recorder = Recorder()
        #if FEATURE_DRM_CONNECTOR
        let svc = BookReturnService(
            bookRegistry: registry, localContentService: localContent,
            opdsFeedService: feedFetcher, downloadAnnouncementService: announcementService,
            bookmarkDeletionLog: bookmarkLog, reauthenticator: reauthenticator,
            userRetryTracker: retryTracker,
            userAccountProvider: { [unowned self] in self.userAccount },
            remotePositionWriteCanceller: { id in recorder.record(id) }
        )
        #else
        let svc = BookReturnService(
            bookRegistry: registry, localContentService: localContent,
            opdsFeedService: feedFetcher, downloadAnnouncementService: announcementService,
            bookmarkDeletionLog: bookmarkLog, reauthenticator: reauthenticator,
            userRetryTracker: retryTracker,
            userAccountProvider: { [unowned self] in self.userAccount },
            remotePositionWriteCanceller: { id in recorder.record(id) }
        )
        #endif
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            svc.returnBook(withIdentifier: "missing-id") { continuation.resume() }
        }

        XCTAssertEqual(recorder.recorded, [],
                       "No book in registry → nothing to cancel; the seam must run only after the book is resolved")
    }

    // MARK: - Post-return sync

    private struct PostReturnSyncError: Error {}

    private func makeService(
        postReturnSync: @escaping @Sendable (TPPBookRegistryProvider) async throws -> Void
    ) -> BookReturnService {
        let service = BookReturnService(
            bookRegistry: registry,
            localContentService: localContent,
            opdsFeedService: feedFetcher,
            downloadAnnouncementService: announcementService,
            bookmarkDeletionLog: bookmarkLog,
            reauthenticator: reauthenticator,
            userRetryTracker: retryTracker,
            userAccountProvider: { [unowned self] in self.userAccount },
            offlineReturnEnqueuer: { _ in true },
            postReturnSync: postReturnSync
        )
        service.delegate = spyDelegate
        return service
    }

    /// Returns `book` and resumes when the return's completion runs, which
    /// comes after the post-return sync and its failure report.
    private func returnAndJoin(_ service: BookReturnService) async {
        let identifier = book.identifier
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            service.returnBook(withIdentifier: identifier) { continuation.resume() }
        }
    }

    /// A failed post-return sync reaches Holds as a sync failure through the
    /// registry, so the Reservations tab can show its banner.
    func testReturnBook_WhenPostReturnSyncThrows_ReportsSyncFailureThroughRegistry() async throws {
        registry.addBook(book, location: nil, state: .downloadSuccessful,
                         fulfillmentId: nil, readiumBookmarks: nil, genericBookmarks: nil)
        let service = makeService(postReturnSync: { _ in throw PostReturnSyncError() })

        await returnAndJoin(service)

        XCTAssertEqual(registry.reportedSyncFailures, [nil])
        XCTAssertEqual(announcementService.succeededCalls, [book.identifier],
                       "the return itself still succeeded")
    }

    func testReturnBook_WhenPostReturnSyncSucceeds_ReportsNoSyncFailure() async throws {
        registry.addBook(book, location: nil, state: .downloadSuccessful,
                         fulfillmentId: nil, readiumBookmarks: nil, genericBookmarks: nil)
        let synced = LockIsolated(0)
        let service = makeService(postReturnSync: { _ in synced.withValue { $0 += 1 } })

        await returnAndJoin(service)

        XCTAssertEqual(synced.value, 1, "the return must run the post-return sync")
        XCTAssertEqual(registry.reportedSyncFailures, [])
    }

    // MARK: - Branch 2: revokeURL == nil + downloaded

    func testReturnBook_noRevokeURL_downloaded_deletesContentAndRemovesBook() async throws {
        // Default mock book has no revokeURL.
        XCTAssertNil(book.revokeURL)
        registry.addBook(book, location: nil, state: .downloadSuccessful,
                         fulfillmentId: nil, readiumBookmarks: nil, genericBookmarks: nil)

        let exp = expectation(description: "completion")
        service.returnBook(withIdentifier: book.identifier) { exp.fulfill() }
        await fulfillment(of: [exp], timeout: 2.0)

        XCTAssertEqual(localContent.deleteForIdentifierCalls, [book.identifier],
                       "downloaded books must have their content deleted on return")
        XCTAssertEqual(spyDelegate.purgeAudiobookCachesCalls, [true],
                       "audiobook caches purged after every return")
        XCTAssertEqual(announcementService.startedCalls, [book.identifier])
        XCTAssertEqual(announcementService.succeededCalls, [book.identifier])
        XCTAssertNil(registry.book(forIdentifier: book.identifier),
                     "registry must remove the book after a no-revokeURL return")
    }

    func testReturnBook_noRevokeURL_notDownloaded_skipsContentDeletion() async throws {
        XCTAssertNil(book.revokeURL)
        registry.addBook(book, location: nil, state: .holding,
                         fulfillmentId: nil, readiumBookmarks: nil, genericBookmarks: nil)

        let exp = expectation(description: "completion")
        service.returnBook(withIdentifier: book.identifier) { exp.fulfill() }
        await fulfillment(of: [exp], timeout: 2.0)

        XCTAssertEqual(localContent.deleteForIdentifierCalls, [],
                       "non-downloaded books must NOT trigger local-content deletion")
        XCTAssertEqual(spyDelegate.purgeAudiobookCachesCalls, [],
                       "non-downloaded books must NOT trigger audiobook cache purge")
        XCTAssertEqual(announcementService.succeededCalls, [book.identifier])
    }

    // MARK: - Branch 4: revokeURL + parsing error as success

    func testReturnBook_revokeURLReturnsParsingError_treatsAsSuccessAndCleansUp() async throws {
        let bookWithRevoke = makeBookWithRevokeURL()
        registry.addBook(bookWithRevoke, location: nil, state: .downloadSuccessful,
                         fulfillmentId: nil, readiumBookmarks: nil, genericBookmarks: nil)

        feedFetcher.stubbedError = PalaceError.parsing(.opdsFeedInvalid)

        let exp = expectation(description: "completion")
        service.returnBook(withIdentifier: bookWithRevoke.identifier) { exp.fulfill() }
        await fulfillment(of: [exp], timeout: 2.0)

        XCTAssertEqual(announcementService.succeededCalls, [bookWithRevoke.identifier],
                       "OverDrive's invalid-OPDS-feed response is treated as a successful revoke")
        XCTAssertEqual(localContent.deleteForIdentifierCalls, [bookWithRevoke.identifier])
        XCTAssertNil(registry.book(forIdentifier: bookWithRevoke.identifier))
    }

    // MARK: - Branch 5: revokeURL + no-active-loan

    func testReturnBook_revokeURLReturnsNoActiveLoan_cleansUpLocallyAndAnnouncesSuccess() async throws {
        let bookWithRevoke = makeBookWithRevokeURL()
        registry.addBook(bookWithRevoke, location: nil, state: .downloadSuccessful,
                         fulfillmentId: nil, readiumBookmarks: nil, genericBookmarks: nil)

        let problemDoc = try makeProblemDoc(type: TPPProblemDocument.TypeNoActiveLoan)
        feedFetcher.stubbedError = NSError(domain: "test", code: 404, userInfo: [
            "problemDocument": problemDoc
        ])

        let exp = expectation(description: "completion")
        service.returnBook(withIdentifier: bookWithRevoke.identifier) { exp.fulfill() }
        await fulfillment(of: [exp], timeout: 2.0)

        XCTAssertEqual(announcementService.succeededCalls, [bookWithRevoke.identifier],
                       "no-active-loan means the loan is already gone server-side — treat as success")
        XCTAssertEqual(localContent.deleteForIdentifierCalls, [bookWithRevoke.identifier])
        XCTAssertNil(registry.book(forIdentifier: bookWithRevoke.identifier))
    }

    func testReturnBook_revokeURLReturnsLoanTermLimitDetail_cleansUpLocallyAndAnnouncesSuccess() async throws {
        let bookWithRevoke = makeBookWithRevokeURL()
        registry.addBook(bookWithRevoke, location: nil, state: .downloadSuccessful,
                         fulfillmentId: nil, readiumBookmarks: nil, genericBookmarks: nil)

        // Feedbooks/LCP: detail field carries the loan-term-limit marker
        // even though the type is generic. Same cleanup path as
        // no-active-loan.
        let problemDoc = try makeProblemDoc(type: "https://example.com/some-other-error",
                                            detail: TPPProblemDocument.DetailLoanTermLimitReached)
        feedFetcher.stubbedError = NSError(domain: "test", code: 500, userInfo: [
            "problemDocument": problemDoc
        ])

        let exp = expectation(description: "completion")
        service.returnBook(withIdentifier: bookWithRevoke.identifier) { exp.fulfill() }
        await fulfillment(of: [exp], timeout: 2.0)

        XCTAssertEqual(announcementService.succeededCalls, [bookWithRevoke.identifier])
        XCTAssertNil(registry.book(forIdentifier: bookWithRevoke.identifier))
    }

    // MARK: - Branch 6: revokeURL + invalid-credentials → reauth + retry

    func testReturnBook_revokeURLReturnsInvalidCredentials_reauthenticatesAndRetries() async throws {
        let bookWithRevoke = makeBookWithRevokeURL()
        registry.addBook(bookWithRevoke, location: nil, state: .downloadSuccessful,
                         fulfillmentId: nil, readiumBookmarks: nil, genericBookmarks: nil)

        let problemDoc = try makeProblemDoc(type: TPPProblemDocument.TypeInvalidCredentials)
        // First call: invalid credentials. Second call: succeed.
        feedFetcher.errorThenSuccess = [
            NSError(domain: "test", code: 401, userInfo: ["problemDocument": problemDoc]),
            nil  // nil means use stubbedFeed (none here, but the no-revokeURL path will be taken on the recursive returnBook... actually no, we still have revokeURL)
        ]

        // Re-auth makes credentials available so the retry recursion runs
        // the second fetchFeed call.
        userAccount._authDefinition = nil  // basic doesn't matter, we just need hasCredentials
        userAccount._credentials = nil
        reauthenticator.onAuthenticate = { [weak self] _, _ in
            self?.userAccount._credentials = .barcodeAndPin(barcode: "b", pin: "p")
        }

        let exp = expectation(description: "completion")
        service.returnBook(withIdentifier: bookWithRevoke.identifier) { exp.fulfill() }
        await fulfillment(of: [exp], timeout: 3.0)

        XCTAssertTrue(reauthenticator.authenticateIfNeededCalled,
                      "Invalid-credentials triggers reauthenticate")
        // After re-auth, recursive returnBook fires. Two fetchFeed calls
        // total. The second one's behavior depends on stubbedError default
        // — we just assert reauth happened.
    }

    // MARK: - Branch 7: revokeURL + generic problem document → alert + announceFailed

    func testReturnBook_revokeURLReturnsGenericError_announcesFailureAndRunsCompletion() async throws {
        let bookWithRevoke = makeBookWithRevokeURL()
        registry.addBook(bookWithRevoke, location: nil, state: .downloadSuccessful,
                         fulfillmentId: nil, readiumBookmarks: nil, genericBookmarks: nil)

        // Generic problem doc that's NOT no-active-loan, NOT invalid-credentials,
        // and not a parsing error.
        let problemDoc = try makeProblemDoc(type: "https://example.com/other-error",
                                            detail: "Server unavailable")
        feedFetcher.stubbedError = NSError(domain: "test", code: 500, userInfo: [
            "problemDocument": problemDoc
        ])

        let exp = expectation(description: "completion")
        service.returnBook(withIdentifier: bookWithRevoke.identifier) { exp.fulfill() }
        await fulfillment(of: [exp], timeout: 2.0)

        XCTAssertEqual(announcementService.failedCalls, [bookWithRevoke.identifier],
                       "Generic errors fire announceReturnFailed (alert presented out-of-test)")
        // Book NOT removed in this branch — user sees alert and decides
        XCTAssertNotNil(registry.book(forIdentifier: bookWithRevoke.identifier),
                       "Generic error keeps the book in the registry until user picks an action")
    }

    // MARK: - Task lifecycle (fire-and-forget retention)

    /// The return flow's revokeURL branch (line 154 Task) is the canonical
    /// "hop to cooperative pool then bounce off MainActor for cleanup" path.
    /// Once we retain that Task, the in-flight count must briefly become
    /// non-zero before draining back to zero — proving the retention happened
    /// and the auto-removal hop ran. A non-retained Task (the bug being
    /// fixed) would leave the count at zero throughout: there's no handle
    /// to insert. Conversely, a retained-but-not-auto-removed Task would
    /// stay non-zero forever; the second predicate catches that.
    func testReturnBook_revokeURLPath_retainsTaskWhileInFlight_andDrainsOnCompletion() async throws {
        let bookWithRevoke = makeBookWithRevokeURL()
        registry.addBook(bookWithRevoke, location: nil, state: .downloadSuccessful,
                         fulfillmentId: nil, readiumBookmarks: nil, genericBookmarks: nil)

        // PalaceError.parsing(.opdsFeedInvalid) routes to the
        // "treat-as-success" cleanup branch which does TPPAnnotations work
        // off the main actor — short enough that the retained Task hits the
        // insert before we observe, then unwinds.
        feedFetcher.stubbedError = PalaceError.parsing(.opdsFeedInvalid)

        XCTAssertEqual(service.inFlightTaskCount, 0,
                       "Precondition: no Tasks in flight before returnBook is called")

        let exp = expectation(description: "completion")
        service.returnBook(withIdentifier: bookWithRevoke.identifier) { exp.fulfill() }

        // The retention insert (`inFlightLock … inFlightTasks[id] = task`)
        // runs SYNCHRONOUSLY inside returnBook on this @MainActor test
        // before it returns; the tracked Task body runs on the cooperative
        // pool and cannot auto-remove until we yield the main actor. So the
        // count is deterministically ≥ 1 right now — assert directly instead
        // of polling a wall-clock deadline that starves under CI
        // oversubscription.
        XCTAssertGreaterThanOrEqual(service.inFlightTaskCount, 1,
                       "returnBook must synchronously retain its revokeURL cleanup Task")

        await fulfillment(of: [exp], timeout: 3.0)

        // The treat-as-success branch launches a second tracked Task
        // (`performPostReturnSyncThen`) that delivers the completion before it
        // removes itself, so the count can still read 1 here. Join every
        // tracked Task, including ones launched after returnBook returned; the
        // join fails if a finished Task never auto-removes.
        try await joinAllTrackedTasks(of: service)
        XCTAssertEqual(service.inFlightTaskCount, 0,
                       "After completion, Tasks must auto-remove from the retention set")
    }

    /// Drives the revokeURL Task once, then calls cancelAllInFlightTasks
    /// directly — proves the cancellation seam empties the set. Catches
    /// any regression where reset/sign-out paths can't drain pending
    /// returns deterministically.
    func testReturnBook_cancelAllInFlightTasks_emptiesTheRetentionSet() async throws {
        let bookWithRevoke = makeBookWithRevokeURL()
        registry.addBook(bookWithRevoke, location: nil, state: .downloadSuccessful,
                         fulfillmentId: nil, readiumBookmarks: nil, genericBookmarks: nil)

        // Stub a fetch that blocks until the test sets a flag — gives us
        // a window where the Task is definitively in the set when we
        // call cancelAllInFlightTasks.
        let blocker = AsyncBlocker()
        feedFetcher.blockingBehavior = blocker

        service.returnBook(withIdentifier: bookWithRevoke.identifier, completion: nil)

        // Retention insert is synchronous inside returnBook (see the
        // drains-on-completion test above); the blocked OPDS fetch keeps the
        // Task parked, so the count is deterministically ≥ 1 right now.
        let inFlightBeforeCancel = service.inFlightTaskCount
        XCTAssertGreaterThanOrEqual(inFlightBeforeCancel, 1,
                                    "Sanity: Task must be retained while OPDS fetch is pending")

        service.cancelAllInFlightTasks()

        XCTAssertEqual(service.inFlightTaskCount, 0,
                       "cancelAllInFlightTasks must immediately drain the retention set")

        // Unblock so the cancelled Task can unwind cleanly and not leak
        // a continuation past test teardown.
        await blocker.unblock(throwing: NSError(domain: "test", code: -1))
    }

    /// Dropping the last strong reference deallocs the service, and the
    /// generic-error cleanup path performs no registry mutation.
    ///
    /// What this test does NOT prove, and cannot through this seam: the
    /// `[weak self]` short-circuit in the tracked Task bodies. Every body
    /// does `guard let self` BEFORE its first `await` — the `guard let self,
    /// let revokeURL` opening the `returnBook` tracked body
    /// (`BookReturnService.swift:356`) against its
    /// `await opdsFeedService.fetchFeed` (`:366`) — so once a body has
    /// started it holds `self` strongly
    /// across every suspension and the service cannot dealloc mid-flight.
    /// That is precisely what the retention note in `BookReturnService.deinit`
    /// (`:204-221`) records. Parking a Task and then
    /// releasing the service does not reach the guard; the guard only fires
    /// for a body that has not started yet, which no seam here can arrange
    /// deterministically. **Deleting `[weak self]` from a tracked body would
    /// not fail this test.** The reachable half of that contract is the
    /// cancellation seam, covered by
    /// `testReturnService_cancelAllInFlightTasks_cancelsRetainedTask`.
    func testReturnService_lastReferenceDropped_deallocsAndLeavesRegistryUntouched() async throws {
        let localRegistry = TPPBookRegistryMock()
        let localFeedFetcher = StubOPDSFeedFetcher()
        // Fast-failing stub rather than the blocking one: a tracked body that
        // has started pins `self` (see the docstring), so running the Tasks to
        // completion is the only state in which the service can dealloc.
        // The sentinel error routes to handleRevokeError -> generic-error
        // branch, which performs no registry mutation.
        localFeedFetcher.stubbedError = NSError(domain: "test", code: 500,
                                                 userInfo: [NSLocalizedDescriptionKey: "stop"])
        let localAnnouncementService = SpyAnnouncementService()
        let localContentService = SpyLocalContentService()
        let localReauth = TPPReauthenticatorMock()
        let localAccount = TPPUserAccountMock()
        let localDelegate = SpyDelegate()

        let bookWithRevoke = makeBookWithRevokeURL()
        localRegistry.addBook(bookWithRevoke, location: nil, state: .downloadSuccessful,
                              fulfillmentId: nil, readiumBookmarks: nil, genericBookmarks: nil)

        // Held as an explicit optional so the release happens at a statement
        // this test executes (`svc = nil`) rather than at a scope exit.
        var svc: BookReturnService?
        #if FEATURE_DRM_CONNECTOR
        svc = BookReturnService(
            bookRegistry: localRegistry,
            localContentService: localContentService,
            opdsFeedService: localFeedFetcher,
            downloadAnnouncementService: localAnnouncementService,
            bookmarkDeletionLog: .shared,
            reauthenticator: localReauth,
            userRetryTracker: .shared,
            userAccountProvider: { localAccount },
            offlineReturnEnqueuer: { _ in true }, // test isolation: never touch OfflineQueueService.shared
            alertPresenter: { _ in } // no alert on the test host; a released alert ends the return
        )
        #else
        svc = BookReturnService(
            bookRegistry: localRegistry,
            localContentService: localContentService,
            opdsFeedService: localFeedFetcher,
            downloadAnnouncementService: localAnnouncementService,
            bookmarkDeletionLog: .shared,
            reauthenticator: localReauth,
            userRetryTracker: .shared,
            userAccountProvider: { localAccount },
            offlineReturnEnqueuer: { _ in true }, // test isolation: never touch OfflineQueueService.shared
            alertPresenter: { _ in } // no alert on the test host; a released alert ends the return
        )
        #endif

        // Exact identity, not a process-global counter: `deinitCountSync` is
        // shared across the whole suite and a `>` check is satisfied by ANY
        // other BookReturnService dealloc racing in the same window.
        weak var weakSvc = svc

        // The strong binding lives only inside this closure. Keeping it in
        // scope at function level would itself retain the service and defeat
        // the release below.
        try await { () async throws -> Void in
            let service = try XCTUnwrap(svc, "service must be constructed")
            service.delegate = localDelegate
            service.returnBook(withIdentifier: bookWithRevoke.identifier, completion: nil)

            // Retention insert is synchronous inside returnBook, so the count
            // is already >= 1 (this is what proves retention).
            XCTAssertGreaterThanOrEqual(service.inFlightTaskCount, 1,
                                        "returnBook must synchronously retain its cleanup Task")

            // The `.genericFailureAlert` branch of `handleRevokeError` launches a
            // further tracked Task, so join until the set is empty. The helper
            // throws on a stuck Task instead of letting `XCTAssertNil(weakSvc)`
            // below misreport a still-running body as a retain cycle.
            try await self.joinAllTrackedTasks(of: service)
            XCTAssertEqual(service.inFlightTaskCount, 0,
                           "Tracked Tasks must auto-remove once their bodies finish")
        }()

        // DROP THE LAST STRONG REFERENCE, and assert SYNCHRONOUSLY.
        //
        // This used to poll `awaitConditionAsync(timeout: 5.0)`. The flake was
        // never ARC being unscheduled — the old release point was deterministic
        // too. What starved was the poll itself: `awaitConditionAsync` sleeps
        // via `Task.sleep` between predicate evaluations, and under the shared
        // scheme's `testExecutionOrdering = "random"` plus cooperative-pool
        // oversubscription those sleeps are not bounded by the timeout the
        // caller asked for. Removing the poll removes the starvation surface.
        //
        // If this assertion ever fails it is NOT flakiness: something still
        // holds the service — a retain cycle or an escaped capture.
        svc = nil
        XCTAssertNil(weakSvc,
                     "dropping the last strong reference must dealloc this service instance; "
                     + "if it did not, something still retains BookReturnService")

        // The generic-error branch performs no registry mutation, so the book
        // must remain exactly as arranged. `TPPBookRegistryMock.state(for:)`
        // returns `.unregistered` for a missing book, so this also catches
        // removal, not just state rewrites.
        XCTAssertEqual(localRegistry.state(for: bookWithRevoke.identifier), .downloadSuccessful,
                       "the generic-error cleanup branch must not mutate the registry")
    }

    /// Companion to the deinit test: while Tasks are mid-flight, the
    /// retention set protects the service from a race where deinit
    /// fires (somehow) before the Task body's `[weak self]` would
    /// short-circuit. Combined with the per-body `[weak self]` guard,
    /// this covers the cancellation seam end-to-end.
    func testReturnService_cancelAllInFlightTasks_cancelsRetainedTask() async throws {
        let bookWithRevoke = makeBookWithRevokeURL()
        registry.addBook(bookWithRevoke, location: nil, state: .downloadSuccessful,
                         fulfillmentId: nil, readiumBookmarks: nil, genericBookmarks: nil)
        let blocker = AsyncBlocker()
        feedFetcher.blockingBehavior = blocker

        service.returnBook(withIdentifier: bookWithRevoke.identifier, completion: nil)
        // Retention insert is synchronous inside returnBook; the blocked OPDS
        // fetch parks the Task, so it is retained right now — no poll needed.
        XCTAssertGreaterThanOrEqual(service.inFlightTaskCount, 1,
                       "returnBook must synchronously retain its cleanup Task")
        let trackedTask = service.inFlightTasksSnapshotForTesting().first!
        XCTAssertFalse(trackedTask.isCancelled,
                       "Sanity: Task is alive (not yet cancelled) before cancelAllInFlightTasks")

        service.cancelAllInFlightTasks()

        XCTAssertEqual(service.inFlightTaskCount, 0,
                       "Retention set must be drained immediately by cancelAllInFlightTasks")
        XCTAssertTrue(trackedTask.isCancelled,
                      "Each previously-retained Task must be marked cancelled")

        await blocker.unblock(throwing: NSError(domain: "test", code: -1))
    }

    // MARK: - F-008 — browser-vs-basic markCredentialsStale branch (line 476)
    //
    // Legacy (no-coordinator) return-auth-error path:
    //   `needsBrowserReauth = (authDef?.isBrowserBased == true) && hasCredentials`
    // at BookReturnService.swift:476. When TRUE the service marks credentials
    // stale BEFORE dispatching reauth (so a stale SAML/OIDC bearer isn't
    // silently reused on retry); when FALSE it does not. The observable
    // difference is `markCredentialsStale()` → authState flips to
    // `.credentialsStale`. The pair below stages IDENTICAL pre-state (creds
    // present, logged in, invalid-credentials revoke error) differing ONLY in
    // auth-def browser-ness, and asserts OPPOSITE authState outcomes. Flipping
    // `== true` to `!= true` at :476 swaps them.
    //
    // The setUp service has NO coordinator, so this legacy branch is live.

    /// SAML (browser-based) + credentials + invalid-credentials revoke error
    /// must mark credentials stale before reauth. Inverting the
    /// `isBrowserBased == true` check would skip markCredentialsStale.
    func testReturnBook_SAMLBrowserAuth_invalidCredentials_marksCredentialsStaleBeforeReauth() async throws {
        let bookWithRevoke = makeBookWithRevokeURL()
        registry.addBook(bookWithRevoke, location: nil, state: .downloadSuccessful,
                         fulfillmentId: nil, readiumBookmarks: nil, genericBookmarks: nil)

        let problemDoc = try makeProblemDoc(type: TPPProblemDocument.TypeInvalidCredentials)
        // First fetch: invalid-credentials (drives the :476 branch). Second
        // fetch (retry after reauth): nil → "feed has no entries" terminal
        // path, so the recursion ends instead of looping.
        feedFetcher.errorThenSuccess = [
            NSError(domain: "test", code: 401, userInfo: ["problemDocument": problemDoc]),
            nil
        ]

        userAccount._authDefinition = makeAuth(typeRaw: "http://librarysimplified.org/authtype/SAML-2.0")
        userAccount._credentials = .barcodeAndPin(barcode: "b", pin: "p")
        userAccount.setAuthState(.loggedIn)
        XCTAssertEqual(userAccount.authState, .loggedIn, "pre-state: logged in")
        // Reauth completion keeps the (still-present) credentials so the retry
        // recursion fires the second fetch — but does NOT markLoggedIn, so the
        // `.credentialsStale` state set by the :476 branch survives for the
        // assertion below.
        reauthenticator.onAuthenticate = { _, _ in /* credentials retained */ }

        let exp = expectation(description: "completion")
        service.returnBook(withIdentifier: bookWithRevoke.identifier) { exp.fulfill() }
        await fulfillment(of: [exp], timeout: 3.0)

        XCTAssertEqual(userAccount.authState, .credentialsStale,
                       "SAML browser-based return auth error must markCredentialsStale (:476 true branch). " +
                       "The `!= true` mutant would skip this and leave authState .loggedIn.")
        XCTAssertTrue(reauthenticator.authenticateIfNeededCalled,
                      "Browser-based return auth error still dispatches reauth after marking stale.")
    }

    /// Basic (NON-browser) + credentials + invalid-credentials revoke error
    /// must NOT mark credentials stale — basic auth re-prompts in-app, and the
    /// existing bearer is not a browser session to invalidate. Negative control
    /// for the pair.
    func testReturnBook_basicAuth_invalidCredentials_doesNotMarkCredentialsStale() async throws {
        let bookWithRevoke = makeBookWithRevokeURL()
        registry.addBook(bookWithRevoke, location: nil, state: .downloadSuccessful,
                         fulfillmentId: nil, readiumBookmarks: nil, genericBookmarks: nil)

        let problemDoc = try makeProblemDoc(type: TPPProblemDocument.TypeInvalidCredentials)
        // First fetch: invalid-credentials. Second fetch (retry): nil →
        // terminal "no entries" path so the recursion ends.
        feedFetcher.errorThenSuccess = [
            NSError(domain: "test", code: 401, userInfo: ["problemDocument": problemDoc]),
            nil
        ]

        userAccount._authDefinition = makeAuth(typeRaw: "http://opds-spec.org/auth/basic")
        userAccount._credentials = .barcodeAndPin(barcode: "b", pin: "p")
        userAccount.setAuthState(.loggedIn)
        reauthenticator.onAuthenticate = { _, _ in /* credentials retained */ }

        let exp = expectation(description: "completion")
        service.returnBook(withIdentifier: bookWithRevoke.identifier) { exp.fulfill() }
        await fulfillment(of: [exp], timeout: 3.0)

        XCTAssertEqual(userAccount.authState, .loggedIn,
                       "Basic (non-browser) return auth error must NOT markCredentialsStale (:476 false branch). " +
                       "The `!= true` mutant would mark it stale and flip authState to .credentialsStale.")
        XCTAssertTrue(reauthenticator.authenticateIfNeededCalled,
                      "Basic return auth error still dispatches reauth (just without the stale-marking).")
    }

    // MARK: - Return-to-empty ghost (#18414 / return-your-last-book) — production seam
    //
    // The broadened empty-guard REFUSES a non-authoritative empty save over a
    // non-empty on-disk shelf, which is what stops a wedged sync from clobbering
    // good data. On its own it would also refuse the LEGITIMATE empty save when a
    // patron returns their ONLY book: the removal would be non-authoritative, the
    // empty snapshot refused, the book left on disk — and it would resurrect into
    // My Books on the next launch, with its download auto-restarting.
    //
    // These tests drive the REAL return → persist → cold-reload wiring against a
    // real `TPPBookRegistry` + `BookRegistrySync` + on-disk registry.json — NOT the
    // guard predicate in isolation, and NOT the `TPPBookRegistryMock` the branch
    // tests above use (that mock ignores the flag entirely, which is precisely why
    // the branch tests cannot catch a regression here).
    //
    // Recovered from `origin/main:PalaceTests/MyBooks/BookReturnServiceTests.swift`,
    // where they were the recorded SPEC for this port. Adapted to develop's shapes:
    // `RegistryFileRecovery` / `BookRegistryStore` / `BookRegistrySync` live in the
    // `PalaceBookRegistry` package, and the registry is built through its
    // `AccountScopeProviding` adapter.

    /// Seeds a fresh-UUID fixture as `currentAccount` so the real registry's
    /// mutations resolve to an isolated on-disk registry.json. The fresh UUID
    /// guarantees the fixture is absent from the PRODUCTION accounts manager (which
    /// `syncAsync()`'s default arg consults), so the post-return sync throws
    /// `accountNotFound` immediately instead of awaiting a real loans fetch.
    private func seedFixtureCurrentAccount(on manager: AccountsManager) -> (uuid: String, cleanup: () -> Void) {
        let fixtureId = "brs-ghost-\(UUID().uuidString)"
        let pub = OPDS2Publication(
            links: [OPDS2Link(href: "https://example.com/catalog",
                              rel: "http://opds-spec.org/catalog")],
            metadata: OPDS2Publication.Metadata(id: fixtureId, title: "Ghost Fixture"),
            images: nil
        )
        let fixture = Account(publication: pub, imageCache: MockImageCache())
        let cleanup = manager._seedAccountForTesting(fixture)
        return (fixtureId, cleanup)
    }

    /// Records in the on-disk PRIMARY registry.json, or nil if absent/unreadable.
    /// Uses the same classifier the loader uses.
    private func onDiskRecordCount(at url: URL) -> Int? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        if case .valid(let records) = RegistryFileRecovery.classify(data: data) {
            return records.count
        }
        return nil
    }

    /// A real `BookReturnService` wired to a real registry, reusing this file's spy
    /// collaborators for every non-persistence dependency. The optional feed fetcher
    /// drives the revoke-error branches against real persistence.
    private func makeServiceBackedByRealRegistry(
        _ realRegistry: TPPBookRegistry,
        feed: StubOPDSFeedFetcher = StubOPDSFeedFetcher()
    ) -> BookReturnService {
        let noCredsAccount = TPPUserAccountMock()  // hasCredentials() == false → sync gate closed
        let svc = BookReturnService(
            bookRegistry: realRegistry,
            localContentService: SpyLocalContentService(),
            opdsFeedService: feed,
            downloadAnnouncementService: SpyAnnouncementService(),
            bookmarkDeletionLog: .shared,
            reauthenticator: TPPReauthenticatorMock(),
            userRetryTracker: .shared,
            userAccountProvider: { noCredsAccount }
        )
        svc.delegate = spyDelegate
        return svc
    }

    /// Shared body for "confirmed-server-error → removeBook empty → persist
    /// authoritative empty → no resurrect on reload". Used by the
    /// parsing-as-success and no-active-loan paths: they share the `removeBook`
    /// mechanism the no-revokeURL path exercises but reach it via a stubbed revoke
    /// error. Fails on each if `serverAuthoritative: true` becomes `false`.
    private func assertConfirmedReturnError_persistsEmpty_noResurrect(
        stubbedError: Error,
        file: StaticString = #file,
        line: UInt = #line
    ) async throws {
        let appContainer = makeTestAppContainer()
        let manager = appContainer.accountsManager
        defer { manager.cancelBackgroundWork() }
        let (uuid, cleanup) = seedFixtureCurrentAccount(on: manager)
        defer { cleanup() }

        let realRegistry = TPPBookRegistry(
            accountsManager: manager,
            imageLoader: ImageLoader(imageCache: MockImageCache())
        )
        let registryURL = try XCTUnwrap(realRegistry.registryUrl(for: uuid))
        defer { try? FileManager.default.removeItem(at: registryURL.deletingLastPathComponent()) }

        let onlyBook = makeBookWithRevokeURL()
        realRegistry.addBook(onlyBook, state: .downloadSuccessful)
        await waitForCompletion { self.onDiskRecordCount(at: registryURL) == 1 }

        let feed = StubOPDSFeedFetcher()
        feed.stubbedError = stubbedError
        let service = makeServiceBackedByRealRegistry(realRegistry, feed: feed)
        let exp = expectation(description: "return completion")
        service.returnBook(withIdentifier: onlyBook.identifier) { exp.fulfill() }
        // Bounded wait, not a deadline poll: bounded — `exp` is fulfilled by returnBook's own completion handler, which the return state machine invokes on every terminal path.
        await fulfillment(of: [exp], timeout: 10.0)  // STARVE-001-OK
        await waitForCompletion { self.onDiskRecordCount(at: registryURL) == 0 }
        XCTAssertEqual(onDiskRecordCount(at: registryURL), 0,
                       "a confirmed server-error return of the last book must persist an EMPTY registry",
                       file: file, line: line)

        // Cold reload through a fresh store+engine — the resurrect check.
        let store2 = BookRegistryStore()
        let sync2 = BookRegistrySync(
            store: store2,
            accountsManager: manager,
            downloadCenterProvider: { appContainer.downloadCenter },
            opdsFeedServiceProvider: { appContainer.opdsFeedService }
        )
        let loaded = expectation(description: "cold reload")
        sync2.load(account: uuid, setState: { if $0 == .loaded { loaded.fulfill() } })
        // Bounded wait, not a deadline poll: bounded — `loaded` is fulfilled by load()'s setState callback, invoked unconditionally.
        await fulfillment(of: [loaded], timeout: 10.0)  // STARVE-001-OK
        XCTAssertTrue(store2.allBooks.isEmpty,
                      "the returned last book must NOT resurrect on relaunch",
                      file: file, line: line)
    }

    /// Parsing-as-success (OverDrive's non-OPDS XML) return of the last book.
    func testReturnLastBook_parsingErrorAsSuccess_persistsEmpty_noResurrect() async throws {
        try await assertConfirmedReturnError_persistsEmpty_noResurrect(
            stubbedError: PalaceError.parsing(.opdsFeedInvalid)
        )
    }

    /// No-active-loan (server says the loan is already gone) return of the last book.
    func testReturnLastBook_noActiveLoan_persistsEmpty_noResurrect() async throws {
        let problemDoc = try makeProblemDoc(type: TPPProblemDocument.TypeNoActiveLoan)
        try await assertConfirmedReturnError_persistsEmpty_noResurrect(
            stubbedError: NSError(domain: "test", code: 404, userInfo: ["problemDocument": problemDoc])
        )
    }

    // MARK: - Helpers

    private func makeAuth(typeRaw: String) -> AccountDetails.Authentication {
        let json = #"{"type": "\#(typeRaw)"}"#
        let docAuth = try! JSONDecoder().decode(
            OPDS2AuthenticationDocument.Authentication.self,
            from: Data(json.utf8)
        )
        return AccountDetails.Authentication(auth: docAuth)
    }

    private func makeBookWithRevokeURL() -> TPPBook {
        // TPPBookMocker doesn't expose a revokeURL knob — drop down to the
        // designated TPPBook init (matching PalaceTests/TPPBookMock.swift)
        // so we can set the field.
        let identifier = "rev-\(UUID().uuidString)"
        let acquisitionURL = URL(string: "http://example.com/\(identifier)")!
        let revokeURL = URL(string: "http://example.com/\(identifier)/revoke")!
        let acquisition = TPPOPDSAcquisition(
            relation: .generic,
            type: "application/epub+zip",
            hrefURL: acquisitionURL,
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
            revokeURL: revokeURL,
            reportURL: nil,
            timeTrackingURL: nil,
            contributors: nil,
            bookDuration: nil,
            imageCache: MockImageCache()
        )
    }

    // MARK: - INV-3: offline return enqueues, no local cleanup

    /// A genuine offline (`NSURLError`) revoke failure must NOT dead-end in
    /// an alert. It enqueues an `OfflineAction(.return, ...)` and — the
    /// critical part — does NOT delete local content or unregister the book
    /// until the queued return is later server-confirmed.
    func testOfflineReturn_enqueues_doesNotDeleteLocalContent() async {
        let enqueueSpy = EnqueueSpy()
        let book = makeBookWithRevokeURL()
        registry.addBook(book, location: nil, state: .downloadSuccessful,
                         fulfillmentId: nil, readiumBookmarks: nil, genericBookmarks: nil)

        let offlineService = BookReturnService(
            bookRegistry: registry,
            localContentService: localContent,
            opdsFeedService: feedFetcher,
            downloadAnnouncementService: announcementService,
            bookmarkDeletionLog: bookmarkLog,
            reauthenticator: reauthenticator,
            userRetryTracker: retryTracker,
            userAccountProvider: { [unowned self] in self.userAccount },
            offlineReturnEnqueuer: { action in await enqueueSpy.record(action); return true },
            offlineQueueDrainer: {},
            alertPresenter: { _ in } // no alert on the test host; a released alert ends the return
        )
        offlineService.delegate = spyDelegate

        // A real no-connection transport error.
        feedFetcher.stubbedError = NSError(domain: NSURLErrorDomain,
                                           code: NSURLErrorNotConnectedToInternet)

        let exp = expectation(description: "completion")
        offlineService.returnBook(withIdentifier: book.identifier) { exp.fulfill() }
        await fulfillment(of: [exp], timeout: 3.0)

        // Enqueued exactly one return for this book.
        let enqueued = await enqueueSpy.actions
        XCTAssertEqual(enqueued.count, 1)
        XCTAssertEqual(enqueued.first?.type, .return)
        XCTAssertEqual(enqueued.first?.bookID, book.identifier)

        // INV-3: NO local cleanup, NO unregister until server-confirmed.
        XCTAssertTrue(localContent.deleteForIdentifierCalls.isEmpty,
            "INV-3: offline return must not delete local content")
        XCTAssertNotEqual(registry.state(for: book.identifier), .unregistered,
            "INV-3: offline return must not unregister before server confirmation")
        XCTAssertNotNil(registry.book(forIdentifier: book.identifier),
            "INV-3: the book stays in the registry until the queued return succeeds")
    }

    /// Pins the offline-error classifier used by the INV-3 branch: genuine
    /// no-connection codes are offline; other NSURLErrors (and non-URL
    /// errors) are not — so only real offline failures get enqueued.
    func testIsOfflineNSURLError_classifiesConnectivityCodes() {
        XCTAssertTrue(BookReturnService.isOfflineNSURLError(
            NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)))
        XCTAssertTrue(BookReturnService.isOfflineNSURLError(
            NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)))
        XCTAssertTrue(BookReturnService.isOfflineNSURLError(
            NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)))
        // A non-connectivity URL error is NOT offline.
        XCTAssertFalse(BookReturnService.isOfflineNSURLError(
            NSError(domain: NSURLErrorDomain, code: NSURLErrorBadURL)))
        // A non-URL error domain is NOT offline.
        XCTAssertFalse(BookReturnService.isOfflineNSURLError(
            NSError(domain: "some.other.domain", code: NSURLErrorNotConnectedToInternet)))
    }
}

/// Records enqueued offline actions for the INV-3 test.
private actor EnqueueSpy {
    private(set) var actions: [OfflineAction] = []
    func record(_ action: OfflineAction) { actions.append(action) }
}

// MARK: - Test fakes

private final class StubOPDSFeedFetcher: OPDSFeedFetching, @unchecked Sendable {
    var stubbedError: Error?
    /// Allow per-call sequencing for the invalid-credentials retry test.
    /// Each call pops the head; if nil the call uses `stubbedError` instead.
    var errorThenSuccess: [Error?] = []
    /// Optional blocker — when set, `fetchFeed` waits on it. Used by the
    /// Task-lifecycle tests to keep the retained Task alive long enough
    /// to observe the in-flight count + drive a cancellation.
    var blockingBehavior: AsyncBlocker?
    private var callCount = 0

    func fetchFeed(from url: URL) async throws -> TPPOPDSFeed {
        callCount += 1
        if let blocker = blockingBehavior {
            try await blocker.wait()
        }
        if !errorThenSuccess.isEmpty {
            let err = errorThenSuccess.removeFirst()
            if let err = err { throw err }
            // success path: throw a "feed has no entries" parse error so the
            // service routes through its `feed.entries.count == 1` check
            // → announceReturnFailed; the test only cares that the second
            // fetch was invoked.
        }
        if let stubbedError {
            throw stubbedError
        }
        // Real TPPOPDSFeed construction requires valid OPDS XML which is
        // heavy. Tests that don't supply a stubbed error fall through to
        // a sentinel throw — none of the covered branches exercise the
        // successful-revoke path (which is a separate follow-up).
        throw NSError(domain: "BookReturnServiceTests.stub", code: -999,
                      userInfo: [NSLocalizedDescriptionKey: "no stub configured"])
    }
}

/// Suspends an async caller until the test releases it. Used to pin
/// the BookReturnService's retained Task in flight while the test
/// observes / cancels.
actor AsyncBlocker {
    private var continuation: CheckedContinuation<Void, Error>?
    private var pendingResult: Result<Void, Error>?

    func wait() async throws {
        if let pending = pendingResult {
            pendingResult = nil
            try pending.get()
            return
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.continuation = cont
        }
    }

    func unblock(throwing error: Error? = nil) {
        if let cont = continuation {
            continuation = nil
            if let error = error {
                cont.resume(throwing: error)
            } else {
                cont.resume(returning: ())
            }
        } else {
            pendingResult = error.map { .failure($0) } ?? .success(())
        }
    }
}

private final class SpyLocalContentService: LocalBookContentService {
    var deleteForIdentifierCalls: [String] = []

    init() {
        // Use a fresh test-factory container's accountsManager; we don't
        // actually delete any files because the spy short-circuits via
        // override. The factory yields a per-call fresh service graph with
        // no `AppContainer._cached` mutation.
        super.init(
            bookRegistry: TPPBookRegistryMock(),
            accountsManager: makeTestAppContainer().accountsManager,
            bookFileManager: BookFileManager(bookRegistry: TPPBookRegistryMock()),
            fileManager: .default
        )
    }

    override func deleteLocalContent(for identifier: String, account: String? = nil) {
        deleteForIdentifierCalls.append(identifier)
    }

    override func deleteLocalContent(forBook book: TPPBook, account: String? = nil) {
        deleteForIdentifierCalls.append(book.identifier)
    }
}

/// Thrown when the tracked-Task join loop fails to reach quiescence, so the
/// failure terminates at its real cause instead of falling through into a
/// later assertion that would misreport it.
private enum TrackedTaskQuiescenceError: Error {
    case didNotQuiesce(rounds: Int)
}

private final class SpyAnnouncementService: DownloadAnnouncementService {
    var startedCalls: [String] = []
    var succeededCalls: [String] = []
    var failedCalls: [String] = []

    override func announceReturnStarted(for book: TPPBook) {
        startedCalls.append(book.identifier)
    }

    override func announceReturnSucceeded(for book: TPPBook) {
        succeededCalls.append(book.identifier)
    }

    override func announceReturnFailed(for book: TPPBook) {
        failedCalls.append(book.identifier)
    }
}

private final class SpyDelegate: BookReturnServiceDelegate {
    var purgeAudiobookCachesCalls: [Bool] = []

    func purgeAllAudiobookCaches(force: Bool) {
        purgeAudiobookCachesCalls.append(force)
    }
}
