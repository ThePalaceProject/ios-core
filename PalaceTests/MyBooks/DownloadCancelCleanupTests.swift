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

    private let persistenceURL = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("CancelCleanup-\(UUID().uuidString).json")
    private lazy var stateManager = DownloadStateManager(
        taskPersistence: DownloadTaskPersistence(fileURL: persistenceURL))
    private let registry = TPPBookRegistryMock()
    private lazy var queue = DownloadQueueOrchestrator(bookRegistry: registry, stateManager: stateManager)
    private var dispatchedBookIDs: [String] = []
    private lazy var coordinator = DownloadStartCoordinator(
        stateManager: stateManager,
        bookRegistry: registry,
        userAccountProvider: { TPPUserAccountMock() },
        errorActivityTracker: ErrorActivityTracker(),
        queueOrchestrator: queue,
        processUnregistered: { _, _, _ in .downloadNeeded },
        processWithCredentials: { [unowned self] book, _, _ in self.dispatchedBookIDs.append(book.identifier) },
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

    /// Fills the only slot, then asks for `book`, which is parked on the queue.
    private func queueBehindAnotherDownload(_ book: TPPBook) async {
        registry.addBook(book, state: .downloadNeeded)
        await stateManager.downloadCoordinator.registerStart(identifier: "slot-holder")
        await coordinator.startDownloadAsync(for: book)
        await queue.enqueuePendingAsync(book)
        XCTAssertEqual(registry.state(for: book.identifier), .downloading, "precondition: parked on the queue")
        XCTAssertTrue(dispatchedBookIDs.isEmpty, "precondition: not started while the slot is held")
    }

    private func freeTheSlot() async {
        await stateManager.downloadCoordinator.registerCompletion(identifier: "slot-holder")
        await queue.schedulePendingStartsAsync()
    }

    // MARK: - Pending queue

    /// A queued download starts once the slot it waited for frees up.
    func testQueuedDownload_startsWhenTheSlotFrees() async {
        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        await queueBehindAnotherDownload(book)

        await freeTheSlot()

        XCTAssertEqual(dispatchedBookIDs, [book.identifier])
    }

    /// A queued download the patron cancelled stays cancelled when a slot frees.
    func testCancelledQueuedDownload_isNotStartedWhenTheSlotFrees() async {
        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        await queueBehindAnotherDownload(book)

        cancellation.cancelDownload(for: book.identifier)
        await cancellation.lastCancelTeardownTask?.value
        await freeTheSlot()

        XCTAssertEqual(registry.state(for: book.identifier), .downloadNeeded)
        XCTAssertEqual(dispatchedBookIDs, [], "the cancelled book must not start")
        let queued = await stateManager.downloadCoordinator.queueCount
        XCTAssertEqual(queued, 0, "the cancelled book is no longer queued")
    }

    // MARK: - Saved download record

    /// Cancelling a running download drops its saved record, so the next
    /// launch does not restart it.
    func testCancelledRunningDownload_isNotRestartedAtNextLaunch() async {
        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        let task = SyncCancelTask(taskIdentifier: 7_010_001)
        registry.addBook(book, state: .downloading)
        await stateManager.bookIdentifierToDownloadInfo.set(
            book.identifier,
            value: MyBooksDownloadInfo(downloadProgress: 0.3, downloadTask: task, rightsManagement: .none))
        await stateManager.taskIdentifierToBook.set(task.taskIdentifier, value: book)
        persistRecord(for: book, taskIdentifier: task.taskIdentifier)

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
/// coordinator, and cancel's pump reaches the queue.
private final class CenterWiring: DownloadQueueOrchestratorDelegate, DownloadCancellationHandlerDelegate {
    private let coordinator: DownloadStartCoordinator
    private let queue: DownloadQueueOrchestrator

    init(coordinator: DownloadStartCoordinator, queue: DownloadQueueOrchestrator) {
        self.coordinator = coordinator
        self.queue = queue
    }

    func startDownloadAsync(for book: TPPBook, withRequest request: URLRequest?) async {
        await coordinator.startDownloadAsync(for: book, withRequest: request)
    }

    func schedulePendingStartsIfPossible() {
        // The tests pump explicitly with `schedulePendingStartsAsync` so the
        // order is deterministic; the fire-and-forget pump is not needed.
    }
}

private final class SyncCancelTask: MockURLSessionDownloadTask, @unchecked Sendable {
    override func cancel(byProducingResumeData completionHandler: @escaping (Data?) -> Void) {
        completionHandler(nil)
    }
}
