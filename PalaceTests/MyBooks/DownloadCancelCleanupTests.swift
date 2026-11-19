//
//  DownloadCancelCleanupTests.swift
//  PalaceTests
//
//  What a cancel leaves behind for the pending-download queue and for launch
//  reconciliation, wired the way `MyBooksDownloadCenter` wires them: the
//  queue starts dequeued books through `DownloadStartCoordinator`, and cancel
//  pumps the queue.
//

import XCTest
@testable import Palace
import PalaceBookModel

@MainActor
final class DownloadCancelCleanupTests: XCTestCase {

    private struct Dispatch: Equatable {
        let bookID: String
        let state: TPPBookState
    }

    private let persistenceURL = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("CancelCleanup-\(UUID().uuidString).json")
    private lazy var stateManager = DownloadStateManager(
        taskPersistence: DownloadTaskPersistence(fileURL: persistenceURL))
    private let registry = TPPBookRegistryMock()
    private lazy var queue = DownloadQueueOrchestrator(bookRegistry: registry, stateManager: stateManager)
    private var dispatches: [Dispatch] = []
    private var unregisteredRoute: TPPBookState = .downloadNeeded
    private lazy var coordinator = DownloadStartCoordinator(
        stateManager: stateManager,
        bookRegistry: registry,
        userAccountProvider: { TPPUserAccountMock() },
        errorActivityTracker: ErrorActivityTracker(),
        queueOrchestrator: queue,
        processUnregistered: { [unowned self] _, _, _ in self.unregisteredRoute },
        processWithCredentials: { [unowned self] book, state, _ in
            self.dispatches.append(Dispatch(bookID: book.identifier, state: state))
        },
        requestCredentials: { _ in }
    )
    private lazy var wiring = CenterWiring(coordinator: coordinator, queue: queue)
    private lazy var cancellation: DownloadCancellationHandler = {
        let handler = DownloadCancellationHandler(
            stateManager: stateManager,
            bookRegistry: registry,
            adobeDRMService: AdobeDRMService.shared
        )
        handler.delegate = wiring
        return handler
    }()

    override func setUp() {
        super.setUp()
        stateManager.maxConcurrentDownloads = 1
        queue.delegate = wiring
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: persistenceURL)
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func holdTheSlot(_ holder: String = "slot-holder") async {
        await stateManager.downloadCoordinator.registerStart(identifier: holder)
    }

    private func freeTheSlot(_ holder: String = "slot-holder") async {
        await stateManager.downloadCoordinator.registerCompletion(identifier: holder)
        await queue.schedulePendingStartsAsync()
    }

    /// Asks for `book` while the only slot is held, so it is parked on the
    /// queue. The enqueue is joined, naming the state it was queued from.
    private func queueBehindAnotherDownload(_ book: TPPBook, from state: TPPBookState) async {
        await holdTheSlot()
        await coordinator.startDownloadAsync(for: book)
        await queue.enqueuePendingAsync(book, displacedState: state)
        XCTAssertTrue(dispatches.isEmpty, "precondition: not started while the slot is held")
    }

    private func queueHeldBook(from state: TPPBookState) async -> TPPBook {
        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        registry.addBook(book, state: state)
        await queueBehindAnotherDownload(book, from: state)
        XCTAssertEqual(registry.state(for: book.identifier), .downloading, "precondition: parked on the queue")
        return book
    }

    // MARK: - Pending queue

    /// A queued download starts once the slot it waited for frees up, from
    /// the state it was queued from.
    func testQueuedDownload_startsWhenTheSlotFrees() async {
        let book = await queueHeldBook(from: .downloadNeeded)

        await freeTheSlot()

        XCTAssertEqual(dispatches, [Dispatch(bookID: book.identifier, state: .downloadNeeded)])
    }

    /// A ready hold queued at the cap still routes as a hold when it starts.
    func testQueuedHold_resumesAsAHold() async {
        let book = await queueHeldBook(from: .holding)

        await freeTheSlot()

        XCTAssertEqual(dispatches, [Dispatch(bookID: book.identifier, state: .holding)])
    }

    /// Asking again for a book that is still queued does not start it.
    func testRepeatStartForAQueuedBook_doesNotStartIt() async {
        let book = await queueHeldBook(from: .downloadNeeded)

        await coordinator.startDownloadAsync(for: book)

        XCTAssertEqual(dispatches, [])
    }

    /// A queued download the patron cancelled stays cancelled when a slot frees.
    func testCancelledQueuedDownload_isNotStartedWhenTheSlotFrees() async {
        let book = await queueHeldBook(from: .downloadNeeded)

        cancellation.cancelDownload(for: book.identifier)
        await cancellation.lastCancelTeardownTask?.value
        await freeTheSlot()

        XCTAssertEqual(registry.state(for: book.identifier), .downloadNeeded)
        XCTAssertEqual(dispatches, [], "the cancelled book must not start")
        let queued = await stateManager.downloadCoordinator.queueCount
        XCTAssertEqual(queued, 0, "the cancelled book is no longer queued")
    }

    /// A cancel that lands after the dequeue but before the start runs keeps
    /// the book cancelled.
    func testCancelAfterDequeue_beforeTheStartRuns_keepsItCancelled() async {
        let book = await queueHeldBook(from: .downloadNeeded)
        wiring.beforeStart = { [unowned self] in
            self.cancellation.cancelDownload(for: book.identifier)
            await self.cancellation.lastCancelTeardownTask?.value
        }

        await freeTheSlot()

        XCTAssertEqual(registry.state(for: book.identifier), .downloadNeeded)
        XCTAssertEqual(dispatches, [])
    }

    /// Cancel, queue again from another state, then dequeue: the start uses
    /// the state of the second queueing.
    func testCancelThenRequeue_resumesFromTheNewState() async {
        let book = await queueHeldBook(from: .holding)
        cancellation.cancelDownload(for: book.identifier)
        await cancellation.lastCancelTeardownTask?.value
        XCTAssertEqual(registry.state(for: book.identifier), .downloadNeeded)

        await coordinator.startDownloadAsync(for: book)
        await queue.enqueuePendingAsync(book, displacedState: .downloadNeeded)
        await freeTheSlot()

        XCTAssertEqual(dispatches, [Dispatch(bookID: book.identifier, state: .downloadNeeded)])
    }

    /// A dequeued start that finds the cap full again is queued again with
    /// the state it resumed from, not the queue's own `.downloading`.
    func testRequeueAfterDequeue_keepsTheOriginalState() async {
        let book = await queueHeldBook(from: .holding)
        var raced = false
        wiring.beforeStart = { [unowned self] in
            guard !raced else { return }
            raced = true
            await self.holdTheSlot("racer")
        }

        await freeTheSlot()
        XCTAssertEqual(dispatches, [], "precondition: the cap was full again, so it was queued again")
        await freeTheSlot("racer")

        XCTAssertEqual(dispatches, [Dispatch(bookID: book.identifier, state: .holding)])
    }

    /// A book the registry does not hold is queued without a resume state, so
    /// a later queueing after the borrow resumes from the state it had then.
    func testUnheldBookQueued_thenBorrowedAndQueuedAgain_resumesFromTheBorrowedState() async {
        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        unregisteredRoute = .unregistered
        await queueBehindAnotherDownload(book, from: .unregistered)
        await freeTheSlot()
        XCTAssertEqual(dispatches, [Dispatch(bookID: book.identifier, state: .unregistered)],
                       "precondition: the unheld book starts through the borrow route")

        dispatches = []
        await stateManager.downloadCoordinator.registerCompletion(identifier: book.identifier)
        registry.addBook(book, state: .downloadNeeded)
        await queueBehindAnotherDownload(book, from: .downloadNeeded)
        await freeTheSlot()

        XCTAssertEqual(dispatches, [Dispatch(bookID: book.identifier, state: .downloadNeeded)])
    }

    /// A book the registry does not hold still starts once dequeued, even when
    /// the unregistered route classified it as `.downloadNeeded`: the queue's
    /// `.downloading` write does not apply to it, so there is nothing to resume.
    func testUnheldBookQueuedAsDownloadNeeded_startsWhenTheSlotFrees() async {
        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        unregisteredRoute = .downloadNeeded
        await queueBehindAnotherDownload(book, from: .downloadNeeded)

        await freeTheSlot()

        XCTAssertEqual(dispatches, [Dispatch(bookID: book.identifier, state: .downloadNeeded)])
    }

    /// A book the registry holds as `.unregistered` (an evicted expired loan,
    /// for example) that is queued at the cap resumes as `.unregistered`, the
    /// borrow route, instead of staying at `.downloading` with no task.
    func testHeldUnregisteredBookQueued_resumesThroughTheBorrowRoute() async {
        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        registry.addBook(book, state: .unregistered)
        unregisteredRoute = .unregistered
        await holdTheSlot()
        await coordinator.startDownloadAsync(for: book)
        XCTAssertEqual(registry.state(for: book.identifier), .downloading, "precondition: parked on the queue")
        XCTAssertTrue(dispatches.isEmpty, "precondition: not started while the slot is held")

        await freeTheSlot()

        XCTAssertEqual(dispatches, [Dispatch(bookID: book.identifier, state: .unregistered)])
    }

    /// A start request for a book that is `.downloading` with no download info
    /// and is not queued is skipped as a duplicate, even after an earlier
    /// queue cycle for the same book.
    func testDuplicateStart_whileDownloadingWithoutInfo_isSkipped() async {
        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        unregisteredRoute = .unregistered
        await queueBehindAnotherDownload(book, from: .unregistered)
        await freeTheSlot()
        dispatches = []
        await stateManager.downloadCoordinator.registerCompletion(identifier: book.identifier)
        registry.addBook(book, state: .downloading)

        await coordinator.startDownloadAsync(for: book)

        XCTAssertEqual(dispatches, [])
    }

    // MARK: - Saved download record

    /// Cancelling a running download drops its saved record, so the next
    /// launch does not restart it.
    func testCancelledRunningDownload_isNotRestartedAtNextLaunch() async {
        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        let task = CancelTask(taskIdentifier: 7_010_001)
        registry.addBook(book, state: .downloading)
        await seedTransfer(book, task: task)

        cancellation.cancelDownload(for: book.identifier)
        await cancellation.lastCancelTeardownTask?.value

        XCTAssertEqual(registry.state(for: book.identifier), .downloadNeeded)
        XCTAssertFalse(stateManager.persistedRecords().contains { $0.bookID == book.identifier })
        XCTAssertEqual(relaunchDecisions(for: book), [])
    }

    /// The no-task cancel path drops a saved record too, for a book whose
    /// record outlived its task.
    func testCancelledDownloadWithoutTask_isNotRestartedAtNextLaunch() async {
        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        registry.addBook(book, state: .downloading)
        persistRecord(for: book, taskIdentifier: 7_010_002)

        cancellation.cancelDownload(for: book.identifier)
        await cancellation.lastCancelTeardownTask?.value

        XCTAssertEqual(registry.state(for: book.identifier), .downloadNeeded)
        XCTAssertFalse(stateManager.persistedRecords().contains { $0.bookID == book.identifier })
        XCTAssertEqual(relaunchDecisions(for: book), [])
    }

    /// The cancel teardown only removes what belongs to the cancelled task: a
    /// retry that registered its own task before the teardown ran keeps its
    /// download info, slot and saved record.
    func testCancelTeardown_afterARetryRegistered_leavesTheRetryAlone() async {
        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        let cancelled = CancelTask(taskIdentifier: 7_010_003, completesSynchronously: false)
        registry.addBook(book, state: .downloading)
        await seedTransfer(book, task: cancelled)
        cancellation.cancelDownload(for: book.identifier)

        let retry = CancelTask(taskIdentifier: 7_010_004)
        await seedTransfer(book, task: retry)
        cancelled.finishCancel()
        await cancellation.lastCancelTeardownTask?.value

        let info = await stateManager.bookIdentifierToDownloadInfo.get(book.identifier)
        XCTAssertEqual(info?.downloadTask.taskIdentifier, retry.taskIdentifier)
        XCTAssertEqual(stateManager.persistedRecords().filter { $0.bookID == book.identifier }.map(\.taskIdentifier),
                       [retry.taskIdentifier])
        let active = await stateManager.downloadCoordinator.activeCount
        XCTAssertEqual(active, 1, "the retry keeps its slot")
        let oldMapping = await stateManager.taskIdentifierToBook.get(cancelled.taskIdentifier)
        XCTAssertNil(oldMapping, "the cancelled task's mapping is still removed")
    }

    /// Seeds what `addDownloadTask` and `registerStartedTask` leave behind.
    private func seedTransfer(_ book: TPPBook, task: URLSessionDownloadTask) async {
        await stateManager.bookIdentifierToDownloadInfo.set(
            book.identifier,
            value: MyBooksDownloadInfo(downloadProgress: 0.3, downloadTask: task, rightsManagement: .none))
        await stateManager.taskIdentifierToBook.set(task.taskIdentifier, value: book)
        await stateManager.downloadCoordinator.registerStart(identifier: book.identifier)
        persistRecord(for: book, taskIdentifier: task.taskIdentifier)
    }

    private func persistRecord(for book: TPPBook, taskIdentifier: Int) {
        stateManager.persistStartedTask(
            bookID: book.identifier,
            taskIdentifier: taskIdentifier,
            downloadURL: URL(string: "https://library-a.palace-test.invalid/\(taskIdentifier)")!,
            account: "cancel-cleanup-lib",
            expectedBytes: nil)
    }

    /// What launch reconciliation would do with the saved records, with no
    /// live tasks left after a relaunch.
    private func relaunchDecisions(for book: TPPBook) -> [ReconcileDecision] {
        DownloadReconciliation.reconcile(
            persisted: stateManager.persistedRecords(),
            liveTasks: [:],
            registryStates: [book.identifier: registry.state(for: book.identifier)])
    }
}

// MARK: - Test doubles

/// Stands in for `MyBooksDownloadCenter`: dequeued books start through the
/// coordinator, and cancel's pump reaches the queue. `beforeStart` runs
/// between the dequeue and the start, the window a concurrent event can hit.
private final class CenterWiring: DownloadQueueOrchestratorDelegate, DownloadCancellationHandlerDelegate {
    private let coordinator: DownloadStartCoordinator
    private let queue: DownloadQueueOrchestrator
    var beforeStart: (() async -> Void)?

    init(coordinator: DownloadStartCoordinator, queue: DownloadQueueOrchestrator) {
        self.coordinator = coordinator
        self.queue = queue
    }

    func startDownloadAsync(for book: TPPBook, withRequest request: URLRequest?) async {
        await beforeStart?()
        await coordinator.startDownloadAsync(for: book, withRequest: request)
    }

    func startDownloadAsync(for book: TPPBook, withRequest request: URLRequest?, resumingFrom state: TPPBookState) async {
        await beforeStart?()
        await coordinator.startDownloadAsync(for: book, withRequest: request, resumingFrom: state)
    }

    func schedulePendingStartsIfPossible() {
        // The tests pump explicitly with `schedulePendingStartsAsync` so the
        // order is deterministic; the fire-and-forget pump is not needed.
    }
}

/// Completes `cancel(byProducingResumeData:)` synchronously unless the test
/// holds the completion back to order something before the teardown.
private final class CancelTask: MockURLSessionDownloadTask, @unchecked Sendable {
    private let completesSynchronously: Bool
    private var heldCompletion: ((Data?) -> Void)?

    init(taskIdentifier: Int, completesSynchronously: Bool = true) {
        self.completesSynchronously = completesSynchronously
        super.init(taskIdentifier: taskIdentifier)
    }

    override func cancel(byProducingResumeData completionHandler: @escaping (Data?) -> Void) {
        if completesSynchronously {
            completionHandler(nil)
        } else {
            heldCompletion = completionHandler
        }
    }

    func finishCancel() {
        heldCompletion?(nil)
        heldCompletion = nil
    }
}
