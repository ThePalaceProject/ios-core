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
import PalaceCatalog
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
            userAccount: signedInAccount(completion),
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
            expectedBytes: nil,
            stampingAccountOn: task)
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

    /// Signing out of A after switching to B resets A: A's transfer is cancelled
    /// and its saved record dropped, so a completion that still arrives files
    /// nothing under A for whoever signs into A next.
    func testCompletionAfterSigningOutOfTheStartingLibrary_filesNothingUnderIt() async throws {
        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        let task = CancelCountingTask(taskIdentifier: 7_020_005, contentType: DistributorType.EpubZip.rawValue)
        let center = makeCenter(currentAt: libraryB)
        await startUnderA(book, task: task)
        await switchTo(libraryB)

        center.reset(account: libraryA)
        // The reset cleans up in a task it does not return; the completion
        // must meet that cleanup's result, not race it.
        let taskIdentifier = task.taskIdentifier
        let taskMap = self.stateManager.taskIdentifierToBook
        await awaitConditionAsync {
            await taskMap.get(taskIdentifier) == nil
        }
        try await complete(task, on: center)

        XCTAssertEqual(task.cancelCount, 1, "the signed-out library's transfer is cancelled")
        XCTAssertFalse(stateManager.persistedRecords().contains { $0.bookID == book.identifier })
        XCTAssertFalse(isFiled(book, under: libraryA, by: center))
        XCTAssertFalse(isFiled(book, under: libraryB, by: center))
    }
}

/// A patron account with credentials, as a signed-in library has.
private func signedInAccount(_ libraryUUID: String) -> TPPUserAccountMock {
    let account = TPPUserAccountMock(libraryUUID: libraryUUID)
    account.credentials = .token(authToken: "patron-token-\(libraryUUID)")
    return account
}

/// Counts `cancel(byProducingResumeData:)`, which is how a reset cancels.
private final class CancelCountingTask: MockURLSessionDownloadTask, @unchecked Sendable {
    private(set) var cancelCount = 0

    init(taskIdentifier: Int, contentType: String) {
        let url = URL(string: "https://library-a.palace-test.invalid/content/\(taskIdentifier)")!
        super.init(
            taskIdentifier: taskIdentifier,
            request: URLRequest(url: url),
            response: HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                      headerFields: ["Content-Type": contentType]))
    }

    override func cancel(byProducingResumeData completionHandler: @escaping (Data?) -> Void) {
        cancelCount += 1
        completionHandler(nil)
    }
}

// MARK: - Test doubles

/// Never answers, so a re-issued task stays live and can be read back.
private final class SilentURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

private struct CurrentLibraryScope: DownloadAccountScopeProviding {
    let currentAccountID: String?
    var currentAccountAuthSurfaceHosts: Set<String> { [] }
}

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

// MARK: - Filing decisions

/// The destination rule and both writers, against the shared mock delegate:
/// after a switch the content goes under the starting library and the current
/// shelf is not written.
@MainActor
final class DownloadLibrarySwitchFilingTests: XCTestCase {

    private let persistenceURL = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("LibrarySwitchFiling-\(UUID().uuidString).json")
    private let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("LibrarySwitchFiling-\(UUID().uuidString)")
    private lazy var stateManager = DownloadStateManager(
        taskPersistence: DownloadTaskPersistence(fileURL: persistenceURL))
    private lazy var delegate = MockBackgroundDownloadDelegate(
        userAccount: TPPUserAccountMock(libraryUUID: "lib-b"), stateManager: stateManager)
    private lazy var handler = BackgroundDownloadHandler(delegate: delegate)
    private let book = TPPBookMocker.mockBook(distributorType: .EpubZip)

    override func setUpWithError() throws {
        try super.setUpWithError()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: persistenceURL)
        try? FileManager.default.removeItem(at: dir)
        try super.tearDownWithError()
    }

    private var registry: TPPBookRegistryMock { delegate.bookRegistry as! TPPBookRegistryMock }

    private func record(account: String) {
        stateManager.persistStartedTask(
            bookID: book.identifier, taskIdentifier: 1,
            downloadURL: URL(string: "https://library-a.palace-test.invalid/\(book.identifier)")!,
            account: account, expectedBytes: nil)
    }

    /// The current library's file and the starting library's file for `book`.
    private func stageDestinations() -> (current: URL, starting: URL) {
        let current = dir.appendingPathComponent("current.epub")
        let starting = dir.appendingPathComponent("starting.epub")
        delegate.fileUrls[book.identifier] = current
        delegate.fileUrlsByAccount["lib-a/\(book.identifier)"] = starting
        delegate.accountsForCapturedId["lib-a"] = signedInAccount("lib-a")
        return (current, starting)
    }

    private func downloadedFile() throws -> URL {
        let source = dir.appendingPathComponent("download-\(UUID().uuidString)")
        try Data("downloaded content".utf8).write(to: source)
        return source
    }

    private func destination(started: String?, current: String?) -> BackgroundDownloadHandler.ContentDestination? {
        BackgroundDownloadHandler.contentDestination(
            for: book, startedAccountID: started, currentAccountID: current, delegate: delegate)
    }

    func testDestination_startedUnderAnotherLibrary_isThatLibrarysFile_andLeavesTheShelf() {
        let urls = stageDestinations()

        XCTAssertEqual(destination(started: "lib-a", current: "lib-b"),
                       .init(url: urls.starting, marksCurrentShelf: false))
    }

    func testDestination_startedUnderTheCurrentLibrary_isTheCurrentFile_andMarksTheShelf() {
        let urls = stageDestinations()

        XCTAssertEqual(destination(started: "lib-b", current: "lib-b"),
                       .init(url: urls.current, marksCurrentShelf: true))
    }

    func testDestination_withNoRecordedLibrary_isTheCurrentFile() {
        let urls = stageDestinations()

        XCTAssertEqual(destination(started: nil, current: "lib-b"), .init(url: urls.current, marksCurrentShelf: true))
        XCTAssertEqual(destination(started: "", current: "lib-b"), .init(url: urls.current, marksCurrentShelf: true))
    }

    func testMoveFile_afterASwitch_filesUnderTheStartingLibrary_andLeavesTheCurrentShelf() throws {
        let urls = stageDestinations()
        registry.addBook(book, state: .downloadNeeded)
        record(account: "lib-a")

        let moved = handler.moveFile(at: try downloadedFile(), toDestinationForBook: book,
                                     forDownloadTask: MockURLSessionDownloadTask(taskIdentifier: 1))

        XCTAssertTrue(moved)
        XCTAssertTrue(FileManager.default.fileExists(atPath: urls.starting.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls.current.path))
        XCTAssertEqual(registry.state(for: book.identifier), .downloadNeeded)
    }

    func testStoreBook_afterASwitch_filesUnderTheStartingLibrary_andLeavesTheCurrentShelf() throws {
        let urls = stageDestinations()
        registry.addBook(book, state: .downloadNeeded)
        record(account: "lib-a")

        let outcome = handler.storeBook(book, withFileAtURL: try downloadedFile(),
                                        forDownloadTask: MockURLSessionDownloadTask(taskIdentifier: 1))

        XCTAssertEqual(outcome, .storedUnderStartingLibrary, "tells the caller not to mark the current shelf")
        XCTAssertTrue(FileManager.default.fileExists(atPath: urls.starting.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls.current.path))
        XCTAssertEqual(registry.state(for: book.identifier), .downloadNeeded)
    }

    func testStoreBook_withoutASwitch_marksTheCurrentShelf() throws {
        let urls = stageDestinations()
        registry.addBook(book, state: .downloading)
        record(account: "lib-b")

        let outcome = handler.storeBook(book, withFileAtURL: try downloadedFile(),
                                        forDownloadTask: MockURLSessionDownloadTask(taskIdentifier: 1))

        XCTAssertEqual(outcome, .stored)
        XCTAssertTrue(FileManager.default.fileExists(atPath: urls.current.path))
        XCTAssertEqual(registry.state(for: book.identifier), .downloadSuccessful)
    }

    /// A library the patron signed out of gets nothing back: the download is
    /// discarded like one for a returned book, and neither library is written.
    func testMoveFile_afterASwitch_intoASignedOutLibrary_discardsTheDownload() throws {
        let urls = stageDestinations()
        delegate.accountsForCapturedId["lib-a"] = TPPUserAccountMock(libraryUUID: "lib-a")
        registry.addBook(book, state: .downloadNeeded)
        record(account: "lib-a")
        let source = try downloadedFile()

        let moved = handler.moveFile(at: source, toDestinationForBook: book,
                                     forDownloadTask: MockURLSessionDownloadTask(taskIdentifier: 1))

        XCTAssertTrue(moved, "a deliberate discard is not a failure")
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls.starting.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls.current.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(registry.state(for: book.identifier), .downloadNeeded)
    }

    /// A library that needs no sign-in has no credentials to lose, so a
    /// download started there is still filed under it.
    func testMoveFile_afterASwitch_intoALibraryWithoutSignIn_filesUnderIt() throws {
        let urls = stageDestinations()
        let anonymousLibrary = TPPUserAccountMock(libraryUUID: "lib-a")
        anonymousLibrary.authDefinition = try anonymousAuthentication()
        delegate.accountsForCapturedId["lib-a"] = anonymousLibrary
        delegate.librariesNeedingSignIn["lib-a"] = false
        registry.addBook(book, state: .downloadNeeded)
        record(account: "lib-a")

        let moved = handler.moveFile(at: try downloadedFile(), toDestinationForBook: book,
                                     forDownloadTask: MockURLSessionDownloadTask(taskIdentifier: 1))

        XCTAssertTrue(moved)
        XCTAssertTrue(FileManager.default.fileExists(atPath: urls.starting.path))
    }

    /// The library-level answer decides, not the patron's first or stored auth
    /// method: a library that offers anonymous access first and a sign-in
    /// method later still needs a patron, so a signed-out download is discarded.
    func testMoveFile_afterASwitch_libraryWithASignInMethodAfterAnAnonymousOne_signedOut_discards() throws {
        let urls = stageDestinations()
        let signedOut = TPPUserAccountMock(libraryUUID: "lib-a")
        signedOut.authDefinition = try anonymousAuthentication()
        delegate.accountsForCapturedId["lib-a"] = signedOut
        delegate.librariesNeedingSignIn["lib-a"] = true
        registry.addBook(book, state: .downloadNeeded)
        record(account: "lib-a")

        let moved = handler.moveFile(at: try downloadedFile(), toDestinationForBook: book,
                                     forDownloadTask: MockURLSessionDownloadTask(taskIdentifier: 1))

        XCTAssertTrue(moved, "a deliberate discard is not a failure")
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls.starting.path))
    }

    /// Resetting library A leaves alone a task that library B started for the
    /// same book id, even while the saved record still names A.
    func testResetOfAnotherLibrary_doesNotCancelTheCurrentLibrarysTaskForTheSameBook() async {
        let center = MyBooksDownloadCenter(
            bookRegistry: TPPBookRegistryMock(), stateManager: stateManager,
            reachability: MockReachability(initiallyConnected: true),
            urlSession: URLSession(configuration: .ephemeral))
        let task = CancelCountingTask(taskIdentifier: 7_030_002, contentType: DistributorType.EpubZip.rawValue)
        TaskProvenance.setAccount("lib-b", on: task)
        await stateManager.bookIdentifierToDownloadInfo.set(
            book.identifier,
            value: MyBooksDownloadInfo(downloadProgress: 0.2, downloadTask: task, rightsManagement: .none))
        record(account: "lib-a")

        center.reset(account: "lib-a")

        XCTAssertEqual(task.cancelCount, 0, "B's download is not A's to cancel")
        XCTAssertNotNil(stateManager.bookIdentifierToDownloadInfo.syncGet(book.identifier))
    }

    private func anonymousAuthentication() throws -> AccountDetails.Authentication {
        let json = """
        {"id": "https://cm.example.com/OPEN/authentication_document", "title": "Open Library",
         "authentication": [{"type": "\(AccountDetails.AuthType.anonymous.rawValue)", "description": "Open"}]}
        """
        let doc = try OPDS2AuthenticationDocument.fromData(try XCTUnwrap(json.data(using: .utf8)))
        return AccountDetails.Authentication(auth: try XCTUnwrap(doc.authentication?.first))
    }

    func testStoreBook_afterASwitch_intoASignedOutLibrary_discardsTheDownload() throws {
        let urls = stageDestinations()
        delegate.accountsForCapturedId["lib-a"] = TPPUserAccountMock(libraryUUID: "lib-a")
        registry.addBook(book, state: .downloadNeeded)
        record(account: "lib-a")

        let outcome = handler.storeBook(book, withFileAtURL: try downloadedFile(),
                                        forDownloadTask: MockURLSessionDownloadTask(taskIdentifier: 1))

        XCTAssertEqual(outcome, .discardedNotHeld)
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls.starting.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls.current.path))
    }

    /// An empty file under the starting library would read as downloaded when
    /// that library's shelf next loads, so it is not left there.
    func testMoveFile_afterASwitch_emptyDownload_leavesNothingUnderTheStartingLibrary() throws {
        let urls = stageDestinations()
        registry.addBook(book, state: .downloadNeeded)
        record(account: "lib-a")
        let empty = dir.appendingPathComponent("empty-\(UUID().uuidString)")
        try Data().write(to: empty)

        let moved = handler.moveFile(at: empty, toDestinationForBook: book,
                                     forDownloadTask: MockURLSessionDownloadTask(taskIdentifier: 1))

        XCTAssertFalse(moved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls.starting.path))
    }

    func testStoreBook_afterASwitch_emptyDownload_leavesNothingUnderTheStartingLibrary() throws {
        let urls = stageDestinations()
        registry.addBook(book, state: .downloadNeeded)
        record(account: "lib-a")
        let empty = dir.appendingPathComponent("empty-\(UUID().uuidString)")
        try Data().write(to: empty)

        let outcome = handler.storeBook(book, withFileAtURL: empty,
                                        forDownloadTask: MockURLSessionDownloadTask(taskIdentifier: 1))

        XCTAssertEqual(outcome, .failed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls.starting.path))
    }

    /// The task's own starting library wins over the per-book record, which a
    /// later write can have restamped with the current library.
    func testMoveFile_usesTheTasksStartingLibraryOverTheRecord() throws {
        let urls = stageDestinations()
        registry.addBook(book, state: .downloadNeeded)
        record(account: "lib-b")
        let task = MockURLSessionDownloadTask(taskIdentifier: 1)
        TaskProvenance.setAccount("lib-a", on: task)

        let moved = handler.moveFile(at: try downloadedFile(), toDestinationForBook: book, forDownloadTask: task)

        XCTAssertTrue(moved)
        XCTAssertTrue(FileManager.default.fileExists(atPath: urls.starting.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls.current.path))
    }

    /// A transient-error retry after the switch re-issues the transfer under the
    /// library it started in, on the record and on the new task.
    func testTransferRetryAfterASwitch_keepsTheStartingLibrary() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SilentURLProtocol.self]
        let session = URLSession(configuration: config)
        let center = MyBooksDownloadCenter(
            bookRegistry: TPPBookRegistryMock(),
            accountScope: CurrentLibraryScope(currentAccountID: "lib-b"),
            stateManager: stateManager,
            reachability: MockReachability(initiallyConnected: true),
            urlSession: session)
        let task = MockURLSessionDownloadTask(
            taskIdentifier: 7_030_001,
            request: URLRequest(url: URL(string: "https://library-a.palace-test.invalid/\(book.identifier)")!))
        await stateManager.taskIdentifierToBook.set(task.taskIdentifier, value: book)
        record(account: "lib-a")

        let retried = await center.maybeRetryTransientTransfer(task: task, error: NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut))

        XCTAssertTrue(retried)
        let saved = stateManager.persistedRecords().first { $0.bookID == book.identifier }
        XCTAssertEqual(saved?.account, "lib-a")
        // The re-issued task is registered, and resumed, in a later Task; read
        // it from the lookup map once it is there rather than from the session.
        await awaitConditionAsync { [stateManager, book] in
            stateManager.bookIdentifierToDownloadInfo.syncGet(book.identifier) != nil
        }
        let reissued = stateManager.bookIdentifierToDownloadInfo.syncGet(book.identifier)?.downloadTask
        XCTAssertEqual(reissued?.taskIdentifier, saved?.taskIdentifier)
        XCTAssertEqual(reissued.flatMap { TaskProvenance.account(of: $0) }, "lib-a",
                       "the re-issued task carries the starting library too")
    }

    // MARK: - The .lcpa fetch account

    func testStartedAccount_isTheRecordedLibrary_orNilWhenUnrecorded() {
        let center = MyBooksDownloadCenter(
            bookRegistry: TPPBookRegistryMock(), stateManager: stateManager,
            reachability: MockReachability(initiallyConnected: true),
            urlSession: URLSession(configuration: .ephemeral))
        XCTAssertNil(center.startedAccountID(for: book))

        record(account: "")
        XCTAssertNil(center.startedAccountID(for: book), "an empty id is not a recorded library")

        record(account: "lib-a")
        XCTAssertEqual(center.startedAccountID(for: book), "lib-a")
    }

    /// The completion path's `.lcpa` fetch is given the starting library first.
    /// `handleDownloadCompletion` cannot reach that fetch with a real LCP book in
    /// a unit test, so this reads the call the way
    /// `LocalBookContentServiceTests` reads its account argument.
    func testCompletionFetch_usesTheStartingLibraryBeforeTheCurrentOne() throws {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Palace/MyBooks/MyBooksDownloadCenter.swift")
        let lines = try String(contentsOf: source, encoding: .utf8).components(separatedBy: .newlines)
        let call = try XCTUnwrap(lines.first { $0.contains("startLCPContentFetchIfNeeded(") && !$0.contains("func ") })

        XCTAssertTrue(call.contains("account: startedAccountID(for: book) ?? accountsManager.currentAccountId"),
                      "actual call: \(call.trimmingCharacters(in: .whitespaces))")
    }
}
