//
//  DownloadCompletionOwnershipTests.swift
//  PalaceTests
//
//  `MyBooksDownloadCenter.handleDownloadCompletion` for a plain EPUB: the
//  order of the success write against the lookup-map cleanup, the library the
//  file is filed under, and what a completion does once cancel has torn down.
//

import XCTest
import PalaceBookModel
import PalaceDownloads
@testable import Palace

@MainActor
final class DownloadCompletionOwnershipTests: PalaceWiringTestCase {

    private let libraryA = "completion-ownership-lib-a"
    private lazy var persistenceURL = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("CompletionOwnership-\(UUID().uuidString).json")
    private lazy var stateManager = DownloadStateManager(
        taskPersistence: DownloadTaskPersistence(fileURL: persistenceURL))
    private lazy var contentDirectory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("CompletionOwnership-\(UUID().uuidString)")
    private let requestedAccounts = RequestedAccounts()
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InertNoOpURLProtocol.self]
        return URLSession(configuration: config)
    }()

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: persistenceURL)
        try? FileManager.default.removeItem(at: contentDirectory)
        try await super.tearDown()
    }

    private func makeCenter(registry: TPPBookRegistryMock) throws -> MyBooksDownloadCenter {
        try FileManager.default.createDirectory(at: contentDirectory, withIntermediateDirectories: true)
        let directory = contentDirectory
        let requested = requestedAccounts
        return MyBooksDownloadCenter(
            userAccount: TPPUserAccountMock(libraryUUID: libraryA),
            bookRegistry: registry,
            accountScope: FixedDownloadAccountScope(currentAccountID: libraryA),
            stateManager: stateManager,
            reachability: MockReachability(initiallyConnected: true),
            urlSession: Self.makeCenterSession(),
            directoryProvider: { account in
                requested.append(account)
                return directory
            }
        )
    }

    /// Seeds a running transfer started under library A, as `addDownloadTask`
    /// and `registerStartedTask` leave it.
    private func seedRunningTransfer(_ book: TPPBook, task: URLSessionDownloadTask, registry: TPPBookRegistryMock) async {
        registry.addBook(book, state: .downloading)
        await stateManager.bookIdentifierToDownloadInfo.set(
            book.identifier,
            value: MyBooksDownloadInfo(downloadProgress: 1.0, downloadTask: task, rightsManagement: .none))
        await stateManager.taskIdentifierToBook.set(task.taskIdentifier, value: book)
        await stateManager.downloadCoordinator.registerStart(identifier: book.identifier)
        stateManager.persistStartedTask(
            bookID: book.identifier,
            taskIdentifier: task.taskIdentifier,
            downloadURL: URL(string: "https://library-a.palace-test.invalid/content")!,
            account: libraryA,
            expectedBytes: nil)
    }

    private func writeDownloadedFile() throws -> URL {
        let location = FileManager.default.temporaryDirectory
            .appendingPathComponent("completion-ownership-\(UUID().uuidString).epub")
        try Data("downloaded epub bytes".utf8).write(to: location)
        return location
    }

    // MARK: - Successful fulfillment

    /// `.downloadSuccessful` is written while the book is still in both lookup
    /// maps; the maps, the slot and the durable record are released after it.
    func testSuccessfulCompletion_marksDownloadedBeforeReleasingTheTransfer() async throws {
        let registry = StateWriteRecordingRegistry(stateManager: stateManager, taskIdentifier: 7_003_001)
        let center = try makeCenter(registry: registry)
        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        let task = Self.task(identifier: 7_003_001)
        await seedRunningTransfer(book, task: task, registry: registry)
        let location = try writeDownloadedFile()
        defer { try? FileManager.default.removeItem(at: location) }

        await center.handleDownloadCompletion(session: session, task: task, location: location)

        XCTAssertEqual(registry.stateWrites, [
            StateWrite(state: .downloadSuccessful, infoMapped: true, taskMapped: true)
        ])
        let info = await stateManager.bookIdentifierToDownloadInfo.get(book.identifier)
        let mappedBook = await stateManager.taskIdentifierToBook.get(task.taskIdentifier)
        let activeCount = await stateManager.downloadCoordinator.activeCount
        XCTAssertNil(info)
        XCTAssertNil(mappedBook)
        XCTAssertEqual(activeCount, 0)
        XCTAssertFalse(stateManager.persistedRecords().contains { $0.bookID == book.identifier },
                       "a finished download retires its durable record")
    }

    /// With one library selected throughout, the content is filed in that
    /// library's directory. It does not separate the starting library from the
    /// current one; a library switch mid-download is left to its own fix.
    func testSuccessfulCompletion_underOneLibrary_filesContentInThatLibrary() async throws {
        let registry = TPPBookRegistryMock()
        let center = try makeCenter(registry: registry)
        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        let task = Self.task(identifier: 7_003_002)
        await seedRunningTransfer(book, task: task, registry: registry)
        let location = try writeDownloadedFile()
        defer { try? FileManager.default.removeItem(at: location) }
        requestedAccounts.reset()

        await center.handleDownloadCompletion(session: session, task: task, location: location)

        XCTAssertEqual(registry.state(for: book.identifier), .downloadSuccessful)
        XCTAssertFalse(requestedAccounts.all.isEmpty, "the destination is resolved through the account seam")
        XCTAssertEqual(Set(requestedAccounts.all.compactMap { $0 }), [libraryA])
        let stored = try XCTUnwrap(center.fileUrl(for: book.identifier, account: libraryA))
        XCTAssertEqual(try Data(contentsOf: stored), Data("downloaded epub bytes".utf8))
    }

    // MARK: - Completion after cancel

    /// A finished file that arrives after cancel has cleared the task map is
    /// dropped: the book stays `.downloadNeeded` and nothing is filed.
    func testCompletionAfterCancelTeardown_isDroppedAndLeavesTheBookCancelled() async throws {
        let registry = TPPBookRegistryMock()
        let center = try makeCenter(registry: registry)
        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        let task = CancelCompletingTask(taskIdentifier: 7_003_003)
        await seedRunningTransfer(book, task: task, registry: registry)

        center.cancelDownload(for: book.identifier)
        await center.cancellationHandler.lastCancelTeardownTask?.value
        let location = try writeDownloadedFile()
        defer { try? FileManager.default.removeItem(at: location) }

        await center.handleDownloadCompletion(session: session, task: task, location: location)

        XCTAssertEqual(task.cancelCount, 1)
        XCTAssertEqual(registry.state(for: book.identifier), .downloadNeeded)
        let stored = try XCTUnwrap(center.fileUrl(for: book.identifier, account: libraryA))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stored.path), "nothing is filed for a cancelled download")
        let info = await stateManager.bookIdentifierToDownloadInfo.get(book.identifier)
        XCTAssertNil(info, "the late completion does not re-register the transfer")
    }

    // MARK: - Helpers

    /// The centre takes ownership of the session it is handed and invalidates
    /// it, so each centre gets its own inert one.
    private static func makeCenterSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InertNoOpURLProtocol.self]
        return URLSession(configuration: config)
    }

    private static func task(identifier: Int) -> MockURLSessionDownloadTask {
        let url = URL(string: "https://library-a.palace-test.invalid/content")!
        return MockURLSessionDownloadTask(
            taskIdentifier: identifier,
            request: URLRequest(url: url),
            response: HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": DistributorType.EpubZip.rawValue]))
    }
}

// MARK: - Test doubles

private struct FixedDownloadAccountScope: DownloadAccountScopeProviding {
    let currentAccountID: String?
    var currentAccountAuthSurfaceHosts: Set<String> { [] }
}

/// Accounts the content-directory seam was asked for, in order.
private final class RequestedAccounts: @unchecked Sendable {
    private let lock = NSLock()
    private var accounts: [String?] = []

    var all: [String?] { lock.withLock { accounts } }
    func append(_ account: String?) { lock.withLock { accounts.append(account) } }
    func reset() { lock.withLock { accounts.removeAll() } }
}

private struct StateWrite: Equatable {
    let state: TPPBookState
    let infoMapped: Bool
    let taskMapped: Bool
}

/// Records each `setState` with whether the book was still in the lookup maps.
private final class StateWriteRecordingRegistry: TPPBookRegistryMock, @unchecked Sendable {
    private let stateManager: DownloadStateManager
    private let taskIdentifier: Int
    private let lock = NSLock()
    private var _stateWrites: [StateWrite] = []

    init(stateManager: DownloadStateManager, taskIdentifier: Int) {
        self.stateManager = stateManager
        self.taskIdentifier = taskIdentifier
        super.init()
    }

    var stateWrites: [StateWrite] { lock.withLock { _stateWrites } }

    override func setState(_ state: TPPBookState, for bookIdentifier: String) {
        let mappedBook = stateManager.taskIdentifierToBook.syncGet(taskIdentifier)
        let write = StateWrite(
            state: state,
            infoMapped: stateManager.bookIdentifierToDownloadInfo.syncGet(bookIdentifier) != nil,
            taskMapped: mappedBook?.identifier == bookIdentifier)
        lock.withLock { _stateWrites.append(write) }
        super.setState(state, for: bookIdentifier)
    }
}

/// Completes `cancel(byProducingResumeData:)` synchronously, as a session does
/// for a task it has not started delivering.
private final class CancelCompletingTask: MockURLSessionDownloadTask, @unchecked Sendable {
    private(set) var cancelCount = 0

    override func cancel(byProducingResumeData completionHandler: @escaping (Data?) -> Void) {
        cancelCount += 1
        completionHandler(nil)
    }
}
