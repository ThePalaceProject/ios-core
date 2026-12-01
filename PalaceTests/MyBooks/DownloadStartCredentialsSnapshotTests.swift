//
//  DownloadStartCredentialsSnapshotTests.swift
//  PalaceTests
//
//  A download that completes after a library switch is discarded only when its
//  starting library held credentials when the download started and holds none
//  now (a real sign-out). The snapshot is taken at start and kept with the task.
//

import XCTest
import PalaceBookModel
import PalaceDownloads
@testable import Palace

final class DownloadStartCredentialsSnapshotTests: XCTestCase {

    private let persistenceURL = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("StartCredentials-\(UUID().uuidString).json")
    private let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("StartCredentials-\(UUID().uuidString)")
    private lazy var stateManager = DownloadStateManager(
        taskPersistence: DownloadTaskPersistence(fileURL: persistenceURL))
    private lazy var delegate = MockBackgroundDownloadDelegate(
        userAccount: TPPUserAccountMock(libraryUUID: "lib-b"), stateManager: stateManager)
    private lazy var handler = BackgroundDownloadHandler(delegate: delegate)
    private let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
    private let downloadURL = URL(string: "https://library-a.palace-test.invalid/content")!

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

    // MARK: - The rule, every cell

    /// Credentials at start x credentials at completion x the library's sign-in
    /// answer (needs sign-in, needs none, details not loaded).
    func testKeepRule_withASnapshot_discardsOnlyASignOutSinceStart() {
        let cells: [(start: Bool, now: Bool, needsSignIn: Bool?, keeps: Bool)] = [
            (true, true, true, true), (true, true, false, true), (true, true, nil, true),
            (true, false, true, false), (true, false, false, false), (true, false, nil, false),
            (false, true, true, true), (false, true, false, true), (false, true, nil, true),
            (false, false, true, true), (false, false, false, true), (false, false, nil, true),
        ]
        for cell in cells {
            XCTAssertEqual(
                BackgroundDownloadHandler.startingLibraryKeepsDownload(
                    startedWithCredentials: cell.start, hasCredentialsNow: cell.now,
                    libraryNeedsSignIn: cell.needsSignIn),
                cell.keeps,
                "start=\(cell.start) now=\(cell.now) needsSignIn=\(String(describing: cell.needsSignIn))")
        }
    }

    /// A record written before the snapshot existed keeps the library-level answer.
    func testKeepRule_withoutASnapshot_usesTheLibrarysSignInAnswer() {
        let cells: [(now: Bool, needsSignIn: Bool?, keeps: Bool)] = [
            (true, true, true), (true, false, true), (true, nil, true),
            (false, true, false), (false, false, true), (false, nil, false),
        ]
        for cell in cells {
            XCTAssertEqual(
                BackgroundDownloadHandler.startingLibraryKeepsDownload(
                    startedWithCredentials: nil, hasCredentialsNow: cell.now,
                    libraryNeedsSignIn: cell.needsSignIn),
                cell.keeps,
                "now=\(cell.now) needsSignIn=\(String(describing: cell.needsSignIn))")
        }
    }

    // MARK: - Completion after a switch

    private func stageStartingLibrary(signedIn: Bool) -> URL {
        let starting = dir.appendingPathComponent("starting.epub")
        delegate.fileUrls[book.identifier] = dir.appendingPathComponent("current.epub")
        delegate.fileUrlsByAccount["lib-a/\(book.identifier)"] = starting
        let account = TPPUserAccountMock(libraryUUID: "lib-a")
        if signedIn { account.credentials = .token(authToken: "patron-token-lib-a") }
        delegate.accountsForCapturedId["lib-a"] = account
        registry.addBook(book, state: .downloading)
        return starting
    }

    private func recordStart(account: String = "lib-a", startedWithCredentials: Bool?) {
        stateManager.persistStartedTask(
            bookID: book.identifier, taskIdentifier: 1, downloadURL: downloadURL,
            account: account, expectedBytes: nil, startedWithCredentials: startedWithCredentials)
    }

    private func downloadedFile() throws -> URL {
        let source = dir.appendingPathComponent("download-\(UUID().uuidString)")
        try Data("downloaded content".utf8).write(to: source)
        return source
    }

    /// An open library (no credentials at start) whose details are not loaded
    /// when the download finishes after a switch still gets its book.
    func testMoveFile_libraryWithoutCredentialsAtStart_detailsNotLoaded_filesUnderIt() throws {
        let starting = stageStartingLibrary(signedIn: false)
        recordStart(startedWithCredentials: false)

        let moved = handler.moveFile(at: try downloadedFile(), toDestinationForBook: book,
                                     forDownloadTask: MockURLSessionDownloadTask(taskIdentifier: 1))

        XCTAssertTrue(moved)
        XCTAssertTrue(FileManager.default.fileExists(atPath: starting.path))
    }

    func testStoreBook_libraryWithoutCredentialsAtStart_detailsNotLoaded_storesUnderIt() throws {
        let starting = stageStartingLibrary(signedIn: false)
        recordStart(startedWithCredentials: false)

        let outcome = handler.storeBook(book, withFileAtURL: try downloadedFile(),
                                        forDownloadTask: MockURLSessionDownloadTask(taskIdentifier: 1))

        XCTAssertEqual(outcome, .storedUnderStartingLibrary)
        XCTAssertTrue(FileManager.default.fileExists(atPath: starting.path))
    }

    /// A patron who signed out after starting loses the download even where
    /// the library reports it needs no sign-in.
    func testMoveFile_signedOutSinceStart_libraryNeedingNoSignIn_discards() throws {
        let starting = stageStartingLibrary(signedIn: false)
        delegate.librariesNeedingSignIn["lib-a"] = false
        recordStart(startedWithCredentials: true)
        let source = try downloadedFile()

        let moved = handler.moveFile(at: source, toDestinationForBook: book,
                                     forDownloadTask: MockURLSessionDownloadTask(taskIdentifier: 1))

        XCTAssertTrue(moved, "a deliberate discard is not a failure")
        XCTAssertFalse(FileManager.default.fileExists(atPath: starting.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func testStoreBook_signedOutSinceStart_detailsNotLoaded_discards() throws {
        let starting = stageStartingLibrary(signedIn: false)
        recordStart(startedWithCredentials: true)

        let outcome = handler.storeBook(book, withFileAtURL: try downloadedFile(),
                                        forDownloadTask: MockURLSessionDownloadTask(taskIdentifier: 1))

        XCTAssertEqual(outcome, .discardedNotHeld)
        XCTAssertFalse(FileManager.default.fileExists(atPath: starting.path))
    }

    func testStoreBook_stillSignedIn_detailsNotLoaded_storesUnderIt() throws {
        let starting = stageStartingLibrary(signedIn: true)
        recordStart(startedWithCredentials: true)

        let outcome = handler.storeBook(book, withFileAtURL: try downloadedFile(),
                                        forDownloadTask: MockURLSessionDownloadTask(taskIdentifier: 1))

        XCTAssertEqual(outcome, .storedUnderStartingLibrary)
        XCTAssertTrue(FileManager.default.fileExists(atPath: starting.path))
    }

    /// The task's own snapshot wins over the per-book record, matching how the
    /// task's starting library wins over a record a later write restamped.
    func testMoveFile_usesTheTasksSnapshotOverTheRecord() throws {
        let starting = stageStartingLibrary(signedIn: false)
        recordStart(startedWithCredentials: true)
        let task = MockURLSessionDownloadTask(taskIdentifier: 1)
        TaskProvenance.setAccount("lib-a", on: task)
        TaskProvenance.setStartedWithCredentials(false, on: task)

        let moved = handler.moveFile(at: try downloadedFile(), toDestinationForBook: book, forDownloadTask: task)

        XCTAssertTrue(moved)
        XCTAssertTrue(FileManager.default.fileExists(atPath: starting.path))
    }

    /// A record restamped for another library does not lend that library's
    /// snapshot to a task that started elsewhere and carries no snapshot.
    func testMoveFile_recordForAnotherLibrary_doesNotSupplyTheSnapshot() throws {
        let starting = stageStartingLibrary(signedIn: false)
        recordStart(account: "lib-b", startedWithCredentials: false)
        let task = MockURLSessionDownloadTask(taskIdentifier: 1)
        TaskProvenance.setAccount("lib-a", on: task)
        let source = try downloadedFile()

        let moved = handler.moveFile(at: source, toDestinationForBook: book, forDownloadTask: task)

        XCTAssertTrue(moved, "a deliberate discard is not a failure")
        XCTAssertFalse(FileManager.default.fileExists(atPath: starting.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    /// With no snapshot, a library that reports it needs no sign-in still gets
    /// the download, and one whose details are not loaded does not.
    func testMoveFile_noSnapshot_libraryNeedingNoSignIn_filesUnderIt() throws {
        let starting = stageStartingLibrary(signedIn: false)
        delegate.librariesNeedingSignIn["lib-a"] = false
        recordStart(startedWithCredentials: nil)

        let moved = handler.moveFile(at: try downloadedFile(), toDestinationForBook: book,
                                     forDownloadTask: MockURLSessionDownloadTask(taskIdentifier: 1))

        XCTAssertTrue(moved)
        XCTAssertTrue(FileManager.default.fileExists(atPath: starting.path))
    }

    func testStoreBook_noSnapshot_detailsNotLoaded_discards() throws {
        let starting = stageStartingLibrary(signedIn: false)
        recordStart(startedWithCredentials: nil)

        let outcome = handler.storeBook(book, withFileAtURL: try downloadedFile(),
                                        forDownloadTask: MockURLSessionDownloadTask(taskIdentifier: 1))

        XCTAssertEqual(outcome, .discardedNotHeld)
        XCTAssertFalse(FileManager.default.fileExists(atPath: starting.path))
    }

    // MARK: - Where the snapshot is kept

    func testPersistStartedTask_recordsTheSnapshot_andStampsTheTask() {
        let task = MockURLSessionDownloadTask(taskIdentifier: 1)

        stateManager.persistStartedTask(
            bookID: book.identifier, taskIdentifier: 1, downloadURL: downloadURL, account: "lib-a",
            expectedBytes: nil, startedWithCredentials: false, stampingAccountOn: task)

        XCTAssertEqual(stateManager.persistedRecords().first?.startedWithCredentials, false)
        XCTAssertEqual(TaskProvenance.startedWithCredentials(of: task), false)
    }

    /// Background downloads outlive the app, so the snapshot is read back from
    /// disk by a later launch.
    func testSnapshot_survivesARelaunch() {
        recordStart(startedWithCredentials: true)

        let relaunched = DownloadTaskPersistence(fileURL: persistenceURL)

        XCTAssertEqual(relaunched.all().first?.startedWithCredentials, true)
    }

    func testRecordWrittenBeforeTheSnapshot_decodesWithoutOne() throws {
        let json = """
        [{"bookID": "book-1", "taskIdentifier": 3, "downloadURL": "https://x.test/b",
          "account": "lib-a", "startedAt": 0}]
        """

        let records = try JSONDecoder().decode([PersistedDownloadRecord].self, from: Data(json.utf8))

        XCTAssertNil(records.first?.startedWithCredentials)
    }

    /// A re-issue (acquisition follow-up, bearer hop, transfer retry) keeps the
    /// snapshot of the download it replaces, on the record and the new task.
    func testPersistReissuedTask_carriesTheSnapshotForward() {
        for held in [false, true] {
            recordStart(startedWithCredentials: held)
            let reissued = MockURLSessionDownloadTask(taskIdentifier: 2)

            stateManager.persistReissuedTask(
                bookID: book.identifier, taskIdentifier: 2, downloadURL: downloadURL, stampingAccountOn: reissued)

            XCTAssertEqual(stateManager.persistedRecords().first?.startedWithCredentials, held, "held=\(held)")
            XCTAssertEqual(TaskProvenance.startedWithCredentials(of: reissued), held, "held=\(held)")
        }
    }

    // MARK: - The start path takes the snapshot

    @MainActor
    func testPersistStartedTaskRecord_snapshotsWhetherTheLibraryHeldCredentials() throws {
        for signedIn in [true, false] {
            let account = TPPUserAccountMock(libraryUUID: "lib-a")
            if signedIn { account.credentials = .token(authToken: "patron-token") }
            let storeURL = dir.appendingPathComponent("center-\(signedIn).json")
            let centerState = DownloadStateManager(taskPersistence: DownloadTaskPersistence(fileURL: storeURL))
            let center = MyBooksDownloadCenter(
                userAccount: account, bookRegistry: TPPBookRegistryMock(),
                accountScope: FixedDownloadAccountScope(accountID: "lib-a"), stateManager: centerState)
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            let task = session.downloadTask(with: downloadURL)

            center.persistStartedTaskRecord(task: task, book: book, request: URLRequest(url: downloadURL))

            XCTAssertEqual(centerState.persistedRecords().first?.startedWithCredentials, signedIn, "signedIn=\(signedIn)")
            XCTAssertEqual(TaskProvenance.startedWithCredentials(of: task), signedIn, "signedIn=\(signedIn)")
        }
    }
}

private final class FixedDownloadAccountScope: DownloadAccountScopeProviding, @unchecked Sendable {
    let currentAccountID: String?
    init(accountID: String) { currentAccountID = accountID }
    var currentAccountAuthSurfaceHosts: Set<String> { [] }
}
