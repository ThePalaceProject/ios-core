//
//  DownloadCancelOwnershipContractTests.swift
//  PalaceTests
//
//  Call order of the download task lifecycle and of cancel: when the task is
//  resumed or cancelled relative to the registry write, and what the
//  pending-start pump sees of the lookup maps when it runs.
//

import XCTest
@testable import Palace
import PalaceBookModel

@MainActor
final class DownloadCancelOwnershipContractTests: XCTestCase {

    // XCTest builds one instance per test method, so these are fresh per test.
    private let log = CallLog()
    private let reporter = DownloadProgressReporter()
    private let persistenceURL = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("CancelOwnershipContract-\(UUID().uuidString).json")
    private lazy var stateManager = DownloadStateManager(
        taskPersistence: DownloadTaskPersistence(fileURL: persistenceURL))
    private lazy var registry = RecordingOwnershipRegistry(log: log, reporter: reporter)
    private let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
    private lazy var delegate = RecordingOwnershipDelegate(log: log, stateManager: stateManager, bookID: book.identifier)

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: persistenceURL)
        try super.tearDownWithError()
    }

    private func makeCancellationHandler() -> DownloadCancellationHandler {
        let handler = DownloadCancellationHandler(
            stateManager: stateManager,
            bookRegistry: registry,
            adobeDRMService: AdobeDRMService.shared
        )
        handler.delegate = delegate
        handler.progressReporter = reporter
        return handler
    }

    private func makeLifecycleService() -> DownloadTaskLifecycleService {
        let service = DownloadTaskLifecycleService(
            stateManager: stateManager,
            bookRegistry: registry,
            downloadAnnouncementService: RecordingStartAnnouncements(log: log)
        )
        service.delegate = delegate
        return service
    }

    private func makeTask(_ id: Int, completesCancelSynchronously: Bool = true) -> RecordingOwnershipTask {
        RecordingOwnershipTask(
            taskIdentifier: id, bookID: book.identifier, log: log, registry: registry,
            stateManager: stateManager, completesCancelSynchronously: completesCancelSynchronously)
    }

    /// Seeds what `registerStartedTask` leaves behind for a running transfer.
    private func seedRunningTransfer(_ task: RecordingOwnershipTask) async {
        await stateManager.bookIdentifierToDownloadInfo.set(
            book.identifier,
            value: MyBooksDownloadInfo(downloadProgress: 0.4, downloadTask: task, rightsManagement: .none))
        await stateManager.taskIdentifierToBook.set(task.taskIdentifier, value: book)
        await stateManager.downloadCoordinator.registerStart(identifier: book.identifier)
        registry.addBook(book, state: .downloading)
    }

    // MARK: - Start

    /// Pins the current order, not an intended contract: the maps are filled
    /// before `resume()` (the requirement the service documents), and the
    /// `.downloading` write comes after it. A cancel in that gap can be
    /// overwritten back to `.downloading`; a fix for that re-records this.
    func test_registerStartedTask_currentOrder_resumesBeforeWritingDownloading() async {
        let task = makeTask(31)
        registry.addBook(book, state: .downloadNeeded)
        registry.isRecording = true

        await makeLifecycleService().registerStartedTask(task, book: book, maxConcurrentDownloads: 4)

        ContractSnapshot.assert(log, named: "registerStartedTask_mapsResumeWriteAnnouncePump")
    }

    // MARK: - Cancel with a running task

    /// Cancel releases the LCP transfer flag, writes `.downloadNeeded` before
    /// cancelling the task, and pumps only after both lookup maps are cleared.
    func test_cancel_withRunningTask_writesStateBeforeCancel_thenPumpsWithMapsCleared() async {
        let task = makeTask(41)
        await seedRunningTransfer(task)
        reporter.sendLCPContentDownloadActive(bookIdentifier: book.identifier, active: true)
        let handler = makeCancellationHandler()
        registry.isRecording = true

        handler.cancelDownload(for: book.identifier)
        await handler.lastCancelTeardownTask?.value

        ContractSnapshot.assert(log, named: "cancel_withRunningTask")
        let activeCount = await stateManager.downloadCoordinator.activeCount
        XCTAssertEqual(activeCount, 0, "the cancelled download's slot is released by the teardown")
        let mappedBook = await stateManager.taskIdentifierToBook.get(task.taskIdentifier)
        XCTAssertNil(mappedBook, "the teardown also clears the task map")
    }

    /// The URLSession reports the cancelled task's error after the teardown has
    /// cleared the task map, so the completion handler finds no book and does nothing.
    func test_cancel_thenCancelledErrorAfterTeardown_isIgnored() async {
        let task = makeTask(42)
        await seedRunningTransfer(task)
        let handler = makeCancellationHandler()
        registry.isRecording = true

        handler.cancelDownload(for: book.identifier)
        await handler.lastCancelTeardownTask?.value
        await makeLifecycleService().handleTaskCompletionError(task: task, error: Self.cancelledError)

        ContractSnapshot.assert(log, named: "cancel_thenCancelledErrorAfterTeardown")
    }

    /// The other arrival order: the cancelled error lands while the task map
    /// still names the book. It releases the slot and pumps without failing the
    /// download, so the `.downloadNeeded` cancel wrote is kept.
    func test_cancel_cancelledErrorBeforeTeardown_pumpsWithoutFailing() async {
        let task = makeTask(43, completesCancelSynchronously: false)
        await seedRunningTransfer(task)
        let handler = makeCancellationHandler()
        registry.isRecording = true

        handler.cancelDownload(for: book.identifier)
        await makeLifecycleService().handleTaskCompletionError(task: task, error: Self.cancelledError)
        task.finishCancel()
        await handler.lastCancelTeardownTask?.value

        ContractSnapshot.assert(log, named: "cancel_cancelledErrorBeforeTeardown")
        XCTAssertEqual(registry.state(for: book.identifier), .downloadNeeded)
    }

    // MARK: - Cancel with no task

    /// A queued download is `.downloading` with no task: cancel writes
    /// `.downloadNeeded` and pumps, and there is no task to cancel.
    func test_cancel_queuedWithoutTask_writesStateThenPumps() async {
        registry.addBook(book, state: .downloading)
        let handler = makeCancellationHandler()
        registry.isRecording = true

        handler.cancelDownload(for: book.identifier)
        await handler.lastCancelTeardownTask?.value

        ContractSnapshot.assert(log, named: "cancel_queuedWithoutTask")
    }

    /// Between `registerStart` and `registerStartedTask` the book is still
    /// `.downloadNeeded` with no task, so a cancel in that window is declined:
    /// no state write, no pump, and the slot stays held for the starting task.
    func test_cancel_beforeTaskRegistration_isDeclined() async {
        registry.addBook(book, state: .downloadNeeded)
        await stateManager.downloadCoordinator.registerStart(identifier: book.identifier)
        let handler = makeCancellationHandler()
        registry.isRecording = true

        handler.cancelDownload(for: book.identifier)
        await handler.lastCancelTeardownTask?.value

        XCTAssertEqual(log.snapshot(), [], "a declined cancel has no effects")
        XCTAssertNil(handler.lastCancelTeardownTask, "no teardown is scheduled")
        let activeCount = await stateManager.downloadCoordinator.activeCount
        XCTAssertEqual(activeCount, 1)
    }

    private static let cancelledError = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
}

// MARK: - Spies

/// Records registry writes once recording is on, with whether the LCP content
/// transfer flag was still set at the time of the write.
private final class RecordingOwnershipRegistry: TPPBookRegistryMock, @unchecked Sendable {
    private let log: CallLog
    private let reporter: DownloadProgressReporter
    var isRecording = false

    init(log: CallLog, reporter: DownloadProgressReporter) {
        self.log = log
        self.reporter = reporter
        super.init()
    }

    override func setState(_ state: TPPBookState, for bookIdentifier: String) {
        if isRecording {
            log.record("registry.setState", args: [
                "state": state.stringValue(),
                "lcpTransferActive": reporter.isLCPContentTransferActive(for: bookIdentifier)
            ])
        }
        super.setState(state, for: bookIdentifier)
    }

    override func addBook(_ book: TPPBook, location: TPPBookLocation? = nil, state: TPPBookState, fulfillmentId: String? = nil, readiumBookmarks: [TPPReadiumBookmark]? = nil, genericBookmarks: [TPPBookLocation]? = nil) {
        if isRecording {
            log.record("registry.addBook", args: ["state": state.stringValue()])
        }
        super.addBook(book, location: location, state: state, fulfillmentId: fulfillmentId, readiumBookmarks: readiumBookmarks, genericBookmarks: genericBookmarks)
    }
}

/// Records the delegate callbacks of both the cancellation handler and the
/// task lifecycle service, with what the lookup maps held at the time.
private final class RecordingOwnershipDelegate: DownloadCancellationHandlerDelegate, DownloadTaskLifecycleServiceDelegate {
    private let log: CallLog
    private let stateManager: DownloadStateManager
    private let bookID: String

    init(log: CallLog, stateManager: DownloadStateManager, bookID: String) {
        self.log = log
        self.stateManager = stateManager
        self.bookID = bookID
    }

    func schedulePendingStartsIfPossible() {
        log.record("pump.schedulePendingStarts", args: [
            "infoMapped": stateManager.bookIdentifierToDownloadInfo.syncGet(bookID) != nil
        ])
    }

    func logBookDownloadFailure(_ book: TPPBook, reason: String, downloadTask: URLSessionTask, metadata: [String: Any]?) {
        log.record("delegate.logBookDownloadFailure", args: ["reason": reason])
    }

    func failDownloadWithAlert(for book: TPPBook, withMessage message: String?) {
        log.record("delegate.failDownloadWithAlert")
    }
}

private final class RecordingStartAnnouncements: DownloadAnnouncementService {
    private let log: CallLog

    init(log: CallLog) {
        self.log = log
        super.init()
    }

    override func announceDownloadStarted(for book: TPPBook) {
        log.record("announce.downloadStarted")
    }
}

/// Records `resume()` and `cancel(byProducingResumeData:)` with the registry
/// state and map contents at that moment. The cancel completion runs
/// synchronously unless the test holds it back to order a callback before it.
private final class RecordingOwnershipTask: URLSessionDownloadTask, @unchecked Sendable {
    private let _taskIdentifier: Int
    private let bookID: String
    private let log: CallLog
    private let registry: RecordingOwnershipRegistry
    private let stateManager: DownloadStateManager
    private let completesCancelSynchronously: Bool
    private var heldCancelCompletion: ((Data?) -> Void)?

    init(
        taskIdentifier: Int,
        bookID: String,
        log: CallLog,
        registry: RecordingOwnershipRegistry,
        stateManager: DownloadStateManager,
        completesCancelSynchronously: Bool = true
    ) {
        self._taskIdentifier = taskIdentifier
        self.bookID = bookID
        self.log = log
        self.registry = registry
        self.stateManager = stateManager
        self.completesCancelSynchronously = completesCancelSynchronously
        super.init()
    }

    override var taskIdentifier: Int { _taskIdentifier }

    override func resume() {
        log.record("task.resume", args: [
            "registryState": registry.state(for: bookID).stringValue(),
            "infoMapped": stateManager.bookIdentifierToDownloadInfo.syncGet(bookID) != nil,
            "taskMapped": stateManager.taskIdentifierToBook.syncGet(_taskIdentifier) != nil
        ])
    }

    override func cancel() {
        log.record("task.cancel")
    }

    override func cancel(byProducingResumeData completionHandler: @escaping (Data?) -> Void) {
        log.record("task.cancelByProducingResumeData", args: [
            "registryState": registry.state(for: bookID).stringValue()
        ])
        if completesCancelSynchronously {
            completionHandler(nil)
        } else {
            heldCancelCompletion = completionHandler
        }
    }

    func finishCancel() {
        heldCancelCompletion?(nil)
        heldCancelCompletion = nil
    }

    override func suspend() {}
}
