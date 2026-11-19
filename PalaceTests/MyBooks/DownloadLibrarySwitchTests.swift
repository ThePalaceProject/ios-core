//
//  DownloadLibrarySwitchTests.swift
//  PalaceTests
//
//  A download started under library A that completes after the patron switches
//  libraries. Drives `MyBooksDownloadCenter.handleDownloadCompletion` against a
//  real `TPPBookRegistry`, which reloads its shelf for the library that is
//  current, with one content directory per library.
//

import XCTest
import Combine
import PalaceBookModel
import PalaceDownloads
@testable import Palace
@_spi(Testing) @testable import PalaceBookRegistry

@MainActor
final class DownloadLibrarySwitchTests: PalaceWiringTestCase {

    private let libraryA = "switch-lib-a-\(UUID().uuidString)"
    private let libraryB = "switch-lib-b-\(UUID().uuidString)"
    private let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("LibrarySwitch-\(UUID().uuidString)")
    private let scope = SwitchableLibraryScope()
    private let centerBox = DownloadCenterBox()
    private lazy var stateManager = DownloadStateManager(
        taskPersistence: DownloadTaskPersistence(fileURL: root.appendingPathComponent("download-tasks.json")))
    private lazy var registry: TPPBookRegistry = {
        let root = self.root
        let box = centerBox
        return TPPBookRegistry(
            accountScope: scope,
            imageLoader: MockImageLoader(),
            dependencies: RegistryExternalDependencies(
                downloadService: { box.center! },
                loansFeedFetcher: { OPDSFeedService() },
                sideloadedIdentifiers: { [] },
                registryDirectory: { root.appendingPathComponent("registry-\($0)") },
                onAvailabilityChange: { _, _ in }
            ),
            onIllegalTransition: { _, _, _ in }
        )
    }()

    override func tearDownWithError() throws {
        centerBox.center = nil
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    // MARK: - Harness

    private func contentDirectory(_ account: String?) -> URL? {
        guard let account else { return nil }
        let dir = root.appendingPathComponent("content-\(account)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// The center as it is when the download completes: its user account is the
    /// library that is current then. Built before the registry is used, which
    /// probes it for content and in-flight transfers.
    private func makeCenter(currentAt completion: String) -> MyBooksDownloadCenter {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InertNoOpURLProtocol.self]
        let center = MyBooksDownloadCenter(
            userAccount: TPPUserAccountMock(libraryUUID: completion),
            bookRegistry: registry,
            accountScope: scope,
            stateManager: stateManager,
            reachability: MockReachability(initiallyConnected: true),
            urlSession: URLSession(configuration: config),
            directoryProvider: { [unowned self] in self.contentDirectory($0) }
        )
        centerBox.center = center
        return center
    }

    /// Selects `account` and loads its shelf, as a library switch does.
    private func switchTo(_ account: String) async {
        scope.set(account)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            registry.load(account: account) { done.resume() }
        }
    }

    /// Starts `book` under library A: on A's shelf as `.downloading`, in the
    /// lookup maps, with a saved record naming A.
    private func startUnderA(_ book: TPPBook, task: URLSessionDownloadTask) async {
        await switchTo(libraryA)
        registry.addBook(book, location: nil, state: .downloading, fulfillmentId: nil,
                         readiumBookmarks: nil, genericBookmarks: nil)
        await registry._awaitPendingPersistenceForTesting()
        await stateManager.bookIdentifierToDownloadInfo.set(
            book.identifier,
            value: MyBooksDownloadInfo(downloadProgress: 1.0, downloadTask: task, rightsManagement: .none))
        await stateManager.taskIdentifierToBook.set(task.taskIdentifier, value: book)
        await stateManager.downloadCoordinator.registerStart(identifier: book.identifier)
        stateManager.persistStartedTask(
            bookID: book.identifier,
            taskIdentifier: task.taskIdentifier,
            downloadURL: URL(string: "https://library-a.palace-test.invalid/\(book.identifier)")!,
            account: libraryA,
            expectedBytes: nil)
    }

    private func complete(_ task: URLSessionDownloadTask, on center: MyBooksDownloadCenter) async throws {
        let location = FileManager.default.temporaryDirectory
            .appendingPathComponent("library-switch-\(UUID().uuidString)")
        try Data("downloaded content".utf8).write(to: location)
        await center.handleDownloadCompletion(session: center.inertSessionForTests, task: task, location: location)
    }

    private func isFiled(_ book: TPPBook, under account: String, by center: MyBooksDownloadCenter) -> Bool {
        guard let url = center.fileUrl(for: book, account: account) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    private static func task(_ identifier: Int, contentType: String) -> MockURLSessionDownloadTask {
        let url = URL(string: "https://library-a.palace-test.invalid/content/\(identifier)")!
        return MockURLSessionDownloadTask(
            taskIdentifier: identifier,
            request: URLRequest(url: url),
            response: HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                      headerFields: ["Content-Type": contentType]))
    }

    // MARK: - Tests

    /// A download started under A that completes while B is current is filed
    /// under A, not B, and A's shelf shows it downloaded once A is selected again.
    func testCompletionAfterSwitch_filesUnderTheStartingLibrary() async throws {
        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        let task = Self.task(7_020_001, contentType: DistributorType.EpubZip.rawValue)
        let center = makeCenter(currentAt: libraryB)
        await startUnderA(book, task: task)
        await switchTo(libraryB)

        try await complete(task, on: center)

        XCTAssertTrue(isFiled(book, under: libraryA, by: center), "the content belongs to the library the loan is in")
        XCTAssertFalse(isFiled(book, under: libraryB, by: center))
        await switchTo(libraryA)
        XCTAssertEqual(registry.state(for: book.identifier), .downloadSuccessful)
    }

    /// The same book id on B's shelf is left alone: no file under B and no state
    /// change on B's shelf.
    func testCompletionAfterSwitch_leavesTheSameBookInTheOtherLibraryUntouched() async throws {
        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        let task = Self.task(7_020_002, contentType: DistributorType.EpubZip.rawValue)
        let center = makeCenter(currentAt: libraryB)
        await startUnderA(book, task: task)
        await switchTo(libraryB)
        registry.addBook(book, location: nil, state: .downloadNeeded, fulfillmentId: nil,
                         readiumBookmarks: nil, genericBookmarks: nil)
        await registry._awaitPendingPersistenceForTesting()

        try await complete(task, on: center)

        XCTAssertEqual(registry.state(for: book.identifier), .downloadNeeded)
        XCTAssertFalse(isFiled(book, under: libraryB, by: center))
        XCTAssertTrue(isFiled(book, under: libraryA, by: center))
    }

    /// An audiobook transfer that keeps running in the background across the
    /// switch still lands, under the library it started in.
    func testAudiobookCompletingInTheBackgroundAfterSwitch_landsUnderTheStartingLibrary() async throws {
        let book = TPPBookMocker.mockBook(distributorType: .OpenAccessAudiobook)
        let task = Self.task(7_020_003, contentType: DistributorType.OpenAccessAudiobook.rawValue)
        let center = makeCenter(currentAt: libraryB)
        await startUnderA(book, task: task)
        await switchTo(libraryB)

        try await complete(task, on: center)

        XCTAssertTrue(isFiled(book, under: libraryA, by: center))
        XCTAssertFalse(isFiled(book, under: libraryB, by: center))
        await switchTo(libraryA)
        XCTAssertEqual(registry.state(for: book.identifier), .downloadSuccessful)
    }

    /// Switching away and back before the download completes is the same as no
    /// switch: filed under A and marked downloaded on A's shelf right away.
    func testCompletionAfterSwitchingAwayAndBack_isTheSameAsNoSwitch() async throws {
        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        let task = Self.task(7_020_004, contentType: DistributorType.EpubZip.rawValue)
        let center = makeCenter(currentAt: libraryA)
        await startUnderA(book, task: task)
        await switchTo(libraryB)
        await switchTo(libraryA)

        try await complete(task, on: center)

        XCTAssertTrue(isFiled(book, under: libraryA, by: center))
        XCTAssertFalse(isFiled(book, under: libraryB, by: center))
        XCTAssertEqual(registry.state(for: book.identifier), .downloadSuccessful)
    }
}

// MARK: - Test doubles

/// The selected library, read by both the registry and the download center.
private final class SwitchableLibraryScope: AccountScopeProviding, DownloadAccountScopeProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var accountID: String?

    func set(_ id: String) { lock.withLock { accountID = id } }

    var currentAccountID: String? { lock.withLock { accountID } }
    var currentAccountAuthSurfaceHosts: Set<String> { [] }
    var accountDidChangePublisher: AnyPublisher<Void, Never> {
        Empty<Void, Never>(completeImmediately: false).eraseToAnyPublisher()
    }
    func hasCredentials(forAccount accountID: String) -> Bool { true }
    func loansURL(forAccount accountID: String, readinessTimeout: TimeInterval) async throws -> URL? { nil }
}

/// Lets the registry reach the center built after it, for its content probes.
private final class DownloadCenterBox: @unchecked Sendable {
    var center: MyBooksDownloadCenter?
}

private extension MyBooksDownloadCenter {
    /// `handleDownloadCompletion` takes a session for follow-up requests; none
    /// are made for a plain completion.
    var inertSessionForTests: URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InertNoOpURLProtocol.self]
        return URLSession(configuration: config)
    }
}
