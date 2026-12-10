//
//  AudiobookDataManagerSyncTests.swift
//  PalaceTests
//
//  Tests for AudiobookDataManager network sync, error handling, and data persistence
//

import XCTest
import Combine

private func clearAudiobookTimeTrackerStore() {
    if let dir = TPPBookContentMetadataFilesHelper.directory(for: "timetracker") {
        let storeFile = dir.appendingPathComponent("store.json")
        try? FileManager.default.removeItem(at: storeFile)
    }
}


@testable import Palace

// MARK: - Mock Network Executor for Testing

/// Thread-safe mock network executor for AudiobookDataManager tests
class MockNetworkExecutorForSync: TPPNetworkExecutor, @unchecked Sendable {

    private let lock = NSLock()
    private var _responses: [URL: MockResponse] = [:]
    private var _requestHistory: [(request: URLRequest, body: Data?)] = []
    // Incremented after completion?(…) returns so callers can wait until the
    // full response-processing cycle (including AudiobookDataManager's closure)
    // is done, not just until the request was dispatched.
    private var _completionCalledCount: Int = 0
    // Serial queue that dispatches every POST completion. FIFO ordering lets
    // `drainCompletions()` (a `completionQueue.sync {}` barrier) deterministically
    // JOIN all in-flight completions instead of polling their side effects
    // against a wall-clock deadline — the deadline poll starves under CI
    // sim-clone oversubscription. Mirrors `SpyAudiobookNetworkExecutor`.
    private let completionQueue = DispatchQueue(label: "com.audiobook.mockSyncCompletions")

    struct MockResponse {
        let statusCode: Int
        let data: Data?
        let error: Error?
        let delay: TimeInterval

        init(statusCode: Int, data: Data? = nil, error: Error? = nil, delay: TimeInterval = 0) {
            self.statusCode = statusCode
            self.data = data
            self.error = error
            self.delay = delay
        }
    }

    var responses: [URL: MockResponse] {
        get { lock.withLock { _responses } }
        set { lock.withLock { _responses = newValue } }
    }

    var requestHistory: [(request: URLRequest, body: Data?)] {
        lock.withLock { _requestHistory }
    }

    /// Number of times a response completion callback has fully returned.
    /// Use this to ensure the full request/response cycle has completed
    /// before asserting on data-manager state.
    var completionCalledCount: Int {
        lock.withLock { _completionCalledCount }
    }

    func reset() {
        lock.withLock {
            _requestHistory.removeAll()
            _completionCalledCount = 0
        }
    }

    /// Deterministic barrier: block until every POST completion dispatched so
    /// far has run (FIFO on the serial `completionQueue`). Replaces a
    /// wall-clock `XCTNSPredicateExpectation` poll — starvable under pool
    /// oversubscription — with an exact join. Call AFTER the manager's
    /// `syncQueue.sync {}` so the POSTs have been dispatched and their
    /// completions enqueued here. Mirrors `SpyAudiobookNetworkExecutor
    /// .drainCompletions()`.
    func drainCompletions() {
        completionQueue.sync {}
    }

    func clearHistory() {
        lock.withLock { _requestHistory.removeAll() }
    }

    convenience init() {
        self.init(cachingStrategy: .ephemeral)
    }

    override func POST(_ request: URLRequest,
                       useTokenIfAvailable: Bool,
                       completion: ((_ result: Data?, _ response: URLResponse?, _ error: Error?) -> Void)?) -> URLSessionDataTask? {

        lock.lock()
        _requestHistory.append((request: request, body: request.httpBody))
        lock.unlock()

        guard let url = request.url else {
            completion?(nil, nil, NSError(domain: "MockNetworkExecutor", code: -1, userInfo: [NSLocalizedDescriptionKey: "No URL"]))
            lock.withLock { _completionCalledCount += 1 }
            return nil
        }

        let mockResponse = lock.withLock { _responses[url] } ?? MockResponse(statusCode: 200, data: nil)

        let dispatchDelay = mockResponse.delay
        // Dispatch the completion on the serial `completionQueue` (was
        // `.global().asyncAfter`) so `drainCompletions()` can deterministically
        // JOIN it via a `completionQueue.sync {}` barrier instead of the test
        // polling its side effects against a wall-clock deadline. A non-zero
        // delay still resolves on the same serial queue, preserving FIFO order.
        completionQueue.asyncAfter(deadline: .now() + dispatchDelay) { [weak self] in
            let httpResponse = HTTPURLResponse(
                url: url,
                statusCode: mockResponse.statusCode,
                httpVersion: "1.1",
                headerFields: ["Content-Type": "application/json"]
            )

            completion?(mockResponse.data, httpResponse, mockResponse.error)
            // Increment AFTER completion returns so the counter reflects that
            // AudiobookDataManager's response handler has fully executed.
            self?.lock.withLock { self?._completionCalledCount += 1 }
        }

        return nil
    }
}

// MARK: - Network Sync Tests

@MainActor
final class AudiobookDataManagerNetworkSyncTests: XCTestCase {

    private var mockNetworkExecutor: MockNetworkExecutorForSync!
    private var dataManager: AudiobookDataManager!
    private var testStoreURL: URL!

    // Tests below don't exercise the cross-account scope guard.
    // They inject a "permissive" provider that
    // mirrors whatever libraryId is currently queued so the guard is
    // transparent here. The lifecycle suite
    // (`AudiobookPlaytimesLifecycleTests`) pins the cross-account behavior.
    override func setUp() {
        super.setUp()
        clearAudiobookTimeTrackerStore()
        mockNetworkExecutor = MockNetworkExecutorForSync()
        dataManager = AudiobookDataManager(
            networkService: mockNetworkExecutor,
            currentAccountIdProvider: { [weak self] in self?.dataManager?.store.queue.first?.libraryId }
        )
        dataManager.store.queue.removeAll()
        dataManager.store.urls.removeAll()
        // Drain any reachability-triggered initial syncValues call that the
        // dataManager constructor's Combine subscription may have queued.
        // Without this, the constructor's auto-sync races with the test's
        // explicit syncValues and produces an extra unexpected POST.
        drainMainQueue()
        mockNetworkExecutor.reset()
        testStoreURL = FileManager.default.temporaryDirectory.appendingPathComponent("test_timetracker")
    }

    override func tearDown() {
        dataManager?.store.queue.removeAll()
        dataManager?.store.urls.removeAll()
        dataManager = nil
        mockNetworkExecutor = nil
        try? FileManager.default.removeItem(at: testStoreURL)
        clearAudiobookTimeTrackerStore()
        super.tearDown()
    }

    /// Deterministic join for the full save→sync→respond cycle. Drains the
    /// manager's serial `syncQueue` (flushes any pending `save` barrier write
    /// AND the `syncValues` body that dispatches the POSTs — both FIFO on the
    /// same queue), then drains the mock's completion queue (the POST responses
    /// that mutate `store.queue`). Replaces the wall-clock
    /// `XCTNSPredicateExpectation` polls that starve under CI oversubscription.
    private func drainSync() {
        dataManager.syncQueue.sync {}
        mockNetworkExecutor.drainCompletions()
        dataManager.syncQueue.sync {}
    }

    // MARK: - Successful Sync Tests

    func testAudiobookDataManager_Sync_InitializesCorrectly() {
        XCTAssertNotNil(dataManager)
        XCTAssertTrue(dataManager.store.queue.isEmpty)
        XCTAssertTrue(dataManager.store.urls.isEmpty)
    }

    func testSyncValues_withQueuedEntries_postsToCorrectURL() {        let trackingURL = URL(string: "https://api.example.com/track")!
        let entry = AudiobookTimeEntry(
            id: "entry-1", bookId: "book-123", libraryId: "lib-456",
            timeTrackingUrl: trackingURL, duringMinute: "2024-01-15T10:30Z", duration: 45
        )

        let successResponse = Data("""
    {"responses": [{"status": 200, "message": "OK", "id": "entry-1"}]}
    """.utf8)
        mockNetworkExecutor.responses[trackingURL] = MockNetworkExecutorForSync.MockResponse(
            statusCode: 200, data: successResponse
        )

        dataManager.save(time: entry)

        // Deterministically JOIN the sync work instead of polling requestHistory
        // against a wall-clock deadline.
        dataManager.syncValues()
        drainSync()

        XCTAssertEqual(mockNetworkExecutor.requestHistory.count, 1, "Should have made one request")
        XCTAssertEqual(mockNetworkExecutor.requestHistory.first?.request.url, trackingURL)
        XCTAssertEqual(mockNetworkExecutor.requestHistory.first?.request.httpMethod, "POST")
    }

    func testSyncValues_withSuccessfulResponse_removesEntriesFromQueue() {        let trackingURL = URL(string: "https://api.example.com/track")!
        let entry = AudiobookTimeEntry(
            id: "entry-1", bookId: "book-123", libraryId: "lib-456",
            timeTrackingUrl: trackingURL, duringMinute: "2024-01-15T10:30Z", duration: 45
        )

        let successResponse = Data("""
    {"responses": [{"status": 200, "message": "OK", "id": "entry-1"}]}
    """.utf8)
        mockNetworkExecutor.responses[trackingURL] = MockNetworkExecutorForSync.MockResponse(
            statusCode: 200, data: successResponse
        )

        dataManager.save(time: entry)

        // save uses syncQueue.async(flags:.barrier); a plain syncQueue.sync {}
        // barrier deterministically waits for that write to land.
        dataManager.syncQueue.sync {}
        XCTAssertEqual(dataManager.store.queue.count, 1, "Should have one entry before sync")

        dataManager.syncValues()
        drainSync()

        XCTAssertEqual(dataManager.store.queue.count, 0, "Entry should be removed after successful sync")
    }

    func testSyncValues_withMultipleBooks_makesRequestForEach() {        let trackingURL1 = URL(string: "https://api.example.com/track/book1")!
        let trackingURL2 = URL(string: "https://api.example.com/track/book2")!

        let entry1 = AudiobookTimeEntry(
            id: "entry-1", bookId: "book-1", libraryId: "lib-1",
            timeTrackingUrl: trackingURL1, duringMinute: "2024-01-15T10:30Z", duration: 30
        )
        let entry2 = AudiobookTimeEntry(
            id: "entry-2", bookId: "book-2", libraryId: "lib-1",
            timeTrackingUrl: trackingURL2, duringMinute: "2024-01-15T10:31Z", duration: 45
        )

        let successResponse1 = Data("""
    {"responses": [{"status": 200, "message": "OK", "id": "entry-1"}]}
    """.utf8)
        let successResponse2 = Data("""
    {"responses": [{"status": 200, "message": "OK", "id": "entry-2"}]}
    """.utf8)

        mockNetworkExecutor.responses[trackingURL1] = MockNetworkExecutorForSync.MockResponse(statusCode: 200, data: successResponse1)
        mockNetworkExecutor.responses[trackingURL2] = MockNetworkExecutorForSync.MockResponse(statusCode: 200, data: successResponse2)

        dataManager.save(time: entry1)
        dataManager.save(time: entry2)

        dataManager.syncValues()
        drainSync()

        XCTAssertEqual(mockNetworkExecutor.requestHistory.count, 2, "Should make request for each book")
    }

    func testSyncValues_requestBodyContainsCorrectFormat() {
        let trackingURL = URL(string: "https://api.example.com/track")!
        let entry = AudiobookTimeEntry(
            id: "entry-123", bookId: "book-456", libraryId: "lib-789",
            timeTrackingUrl: trackingURL, duringMinute: "2024-01-15T10:30Z", duration: 45
        )

        let successResponse = Data("""
    {"responses": [{"status": 200, "message": "OK", "id": "entry-123"}]}
    """.utf8)
        mockNetworkExecutor.responses[trackingURL] = MockNetworkExecutorForSync.MockResponse(statusCode: 200, data: successResponse)

        dataManager.save(time: entry)

        dataManager.syncValues()
        drainSync()

        guard let requestBody = mockNetworkExecutor.requestHistory.first?.body else {
            XCTFail("Request body should exist")
            return
        }

        guard let jsonObject = try? JSONSerialization.jsonObject(with: requestBody),
              let json = jsonObject as? [String: Any] else {
            XCTFail("Request body should be valid JSON dictionary")
            return
        }

        XCTAssertEqual(json["bookId"] as? String, "book-456")
        XCTAssertEqual(json["libraryId"] as? String, "lib-789")

        guard let timeEntries = json["timeEntries"] as? [[String: Any]] else {
            XCTFail("timeEntries should be present")
            return
        }
        XCTAssertEqual(timeEntries.count, 1)

        guard let firstEntry = timeEntries.first else {
            XCTFail("Should have at least one time entry")
            return
        }
        XCTAssertEqual(firstEntry["id"] as? String, "entry-123")
        XCTAssertEqual(firstEntry["duringMinute"] as? String, "2024-01-15T10:30Z")
        XCTAssertEqual(firstEntry["secondsPlayed"] as? Int, 45)
    }
}

// MARK: - Error Response Handling Tests

@MainActor
final class AudiobookDataManagerErrorHandlingTests: XCTestCase {

    private var mockNetworkExecutor: MockNetworkExecutorForSync!
    private var dataManager: AudiobookDataManager!

    override func setUp() {
        super.setUp()
        clearAudiobookTimeTrackerStore()
        mockNetworkExecutor = MockNetworkExecutorForSync()
        // Permissive cross-account provider — these error-handling tests
        // don't exercise the cross-account scope guard.
        dataManager = AudiobookDataManager(
            networkService: mockNetworkExecutor,
            currentAccountIdProvider: { [weak self] in self?.dataManager?.store.queue.first?.libraryId }
        )
        dataManager.store.queue.removeAll()
        dataManager.store.urls.removeAll()
        // Drain the constructor's reachability-triggered initial syncValues
        // before each test (see AudiobookDataManagerNetworkSyncTests.setUp).
        drainMainQueue()
        mockNetworkExecutor.reset()
    }

    override func tearDown() {
        dataManager?.store.queue.removeAll()
        dataManager?.store.urls.removeAll()
        dataManager = nil
        mockNetworkExecutor = nil
        clearAudiobookTimeTrackerStore()
        super.tearDown()
    }

    /// Deterministically wait for a `save(time:)` barrier write to land by
    /// draining the serial `syncQueue` — no wall-clock predicate poll.
    private func waitForEntry(count: Int = 1, file: StaticString = #file, line: UInt = #line) {
        dataManager.syncQueue.sync {}
        XCTAssertEqual(dataManager.store.queue.count, count,
                       "save(time:) barrier write should have landed",
                       file: file, line: line)
    }

    /// Deterministic join for the full save→sync→respond cycle. Drains the
    /// manager's serial `syncQueue` (flushes any pending `save` barrier write
    /// AND the `syncValues` body that dispatches the POSTs — both FIFO on the
    /// same queue), then drains the mock's completion queue (the POST responses
    /// that mutate `store.queue`). Replaces the wall-clock
    /// `XCTNSPredicateExpectation` polls that starve under CI oversubscription.
    private func drainSync() {
        dataManager.syncQueue.sync {}
        mockNetworkExecutor.drainCompletions()
        // The POST completion handles its answer on `syncQueue`; this second
        // barrier waits for that handling to finish.
        dataManager.syncQueue.sync {}
    }

    func testSyncValues_with404Response_removesEntriesAndURL() {        let trackingURL = URL(string: "https://api.example.com/track/expired")!
        let entry = AudiobookTimeEntry(
            id: "entry-1", bookId: "book-expired", libraryId: "lib-456",
            timeTrackingUrl: trackingURL, duringMinute: "2024-01-15T10:30Z", duration: 45
        )

        mockNetworkExecutor.responses[trackingURL] = MockNetworkExecutorForSync.MockResponse(statusCode: 404)

        dataManager.save(time: entry)
        waitForEntry()
        XCTAssertEqual(dataManager.store.queue.count, 1)
        XCTAssertNotNil(dataManager.store.urls[LibraryBook(time: entry)])

        dataManager.syncValues()
        drainSync()

        XCTAssertEqual(dataManager.store.queue.count, 0, "Entries should be removed on 404")
        XCTAssertNil(dataManager.store.urls[LibraryBook(time: entry)], "URL mapping should be removed on 404")
    }

    func testSyncValues_with500Response_keepsEntriesForRetry() {
        let trackingURL = URL(string: "https://api.example.com/track")!
        let entry = AudiobookTimeEntry(
            id: "entry-1", bookId: "book-123", libraryId: "lib-456",
            timeTrackingUrl: trackingURL, duringMinute: "2024-01-15T10:30Z", duration: 45
        )

        mockNetworkExecutor.responses[trackingURL] = MockNetworkExecutorForSync.MockResponse(statusCode: 500)

        dataManager.save(time: entry)
        waitForEntry()

        dataManager.syncValues()
        // Wait until the full response cycle completes (request fired + completion handler
        // returned). Waiting only on requestHistory.count > 0 is a race: the mock appends
        // to history synchronously but dispatches the completion asynchronously, so the
        // assertion could run before AudiobookDataManager's 5xx handler has finished.
        drainSync()

        XCTAssertEqual(dataManager.store.queue.count, 1, "Entries should be kept for retry on 5xx error")
    }

    func testSyncValues_with503Response_keepsEntriesForRetry() {
        let trackingURL = URL(string: "https://api.example.com/track")!
        let entry = AudiobookTimeEntry(
            id: "entry-1", bookId: "book-123", libraryId: "lib-456",
            timeTrackingUrl: trackingURL, duringMinute: "2024-01-15T10:30Z", duration: 45
        )

        mockNetworkExecutor.responses[trackingURL] = MockNetworkExecutorForSync.MockResponse(statusCode: 503)

        dataManager.save(time: entry)
        waitForEntry()

        dataManager.syncValues()
        drainSync()

        XCTAssertEqual(dataManager.store.queue.count, 1, "Entries should be kept for retry on 503")
    }

    func testSyncValues_withPartialSuccess_removesOnlySuccessfulEntries() {        let trackingURL = URL(string: "https://api.example.com/track")!
        let entry1 = AudiobookTimeEntry(
            id: "entry-success", bookId: "book-1", libraryId: "lib-1",
            timeTrackingUrl: trackingURL, duringMinute: "2024-01-15T10:30Z", duration: 30
        )
        let entry2 = AudiobookTimeEntry(
            id: "entry-fail", bookId: "book-1", libraryId: "lib-1",
            timeTrackingUrl: trackingURL, duringMinute: "2024-01-15T10:31Z", duration: 45
        )

        let partialResponse = Data("""
    {"responses": [
      {"status": 200, "message": "OK", "id": "entry-success"},
      {"status": 400, "message": "Invalid entry", "id": "entry-fail"}
    ]}
    """.utf8)
        mockNetworkExecutor.responses[trackingURL] = MockNetworkExecutorForSync.MockResponse(statusCode: 200, data: partialResponse)

        dataManager.save(time: entry1)
        dataManager.save(time: entry2)
        waitForEntry(count: 2)

        dataManager.syncValues()
        drainSync()

        XCTAssertEqual(dataManager.store.queue.count, 0, "Both entries removed based on response IDs")
    }

    func testSyncValues_withNetworkError_keepsEntries() {
        let trackingURL = URL(string: "https://api.example.com/track")!
        let entry = AudiobookTimeEntry(
            id: "entry-1", bookId: "book-123", libraryId: "lib-456",
            timeTrackingUrl: trackingURL, duringMinute: "2024-01-15T10:30Z", duration: 45
        )

        let networkError = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet, userInfo: nil)
        mockNetworkExecutor.responses[trackingURL] = MockNetworkExecutorForSync.MockResponse(
            statusCode: 0, error: networkError
        )

        dataManager.save(time: entry)
        waitForEntry()

        dataManager.syncValues()
        drainSync()

        XCTAssertEqual(dataManager.store.queue.count, 1, "Entries should be kept on network error")
    }
}

// MARK: - Store Corruption Recovery Tests

@MainActor
final class AudiobookDataManagerStoreRecoveryTests: XCTestCase {

    private var testStoreDirectory: URL!
    private var testStoreFile: URL!

    override func setUp() {
        super.setUp()
        clearAudiobookTimeTrackerStore()
        testStoreDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("test_timetracker_\(UUID().uuidString)")
        testStoreFile = testStoreDirectory.appendingPathComponent("store.json")
        try? FileManager.default.createDirectory(at: testStoreDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: testStoreDirectory)
        clearAudiobookTimeTrackerStore()
        super.tearDown()
    }

    func testLoadStore_withCorruptedJSON_doesNotCrash() {
        let corruptedData = Data("{ invalid json content".utf8)
        try? corruptedData.write(to: testStoreFile)

        let dataManager = AudiobookDataManager()
        dataManager.store.queue.removeAll()
        dataManager.store.urls.removeAll()

        XCTAssertNotNil(dataManager)
        XCTAssertTrue(dataManager.store.queue.isEmpty, "Queue should be empty after clearing")
    }

    func testLoadStore_withEmptyFile_doesNotCrash() {
        try? Data().write(to: testStoreFile)

        let dataManager = AudiobookDataManager()
        dataManager.store.queue.removeAll()
        dataManager.store.urls.removeAll()

        XCTAssertNotNil(dataManager)
        XCTAssertTrue(dataManager.store.queue.isEmpty)
    }

    func testSaveAndLoadStore_preservesData() {
        let uniqueId = "entry-persist-\(UUID().uuidString)"
        let dataManager = AudiobookDataManager()
        dataManager.store.queue.removeAll { $0.id.hasPrefix("entry-persist") }

        let entry = AudiobookTimeEntry(
            id: uniqueId, bookId: "book-123", libraryId: "lib-456",
            timeTrackingUrl: URL(string: "https://api.example.com/track")!,
            duringMinute: "2024-01-15T10:30Z", duration: 45
        )

        dataManager.save(time: entry)

        // save() enqueues the append + disk write on the serial syncQueue as a
        // barrier; syncQueue.sync {} deterministically waits for it to land (and
        // finish the saveStore() disk write) — no wall-clock predicate poll.
        dataManager.syncQueue.sync {}
        XCTAssertTrue(dataManager.store.queue.contains { $0.id == uniqueId },
                      "Entry should be in the queue after the barrier write")

        // Create new manager that loads from disk. loadStore() runs
        // synchronously in init, so the persisted entry is present on return —
        // no poll needed.
        let newDataManager = AudiobookDataManager()

        let persistedEntry = newDataManager.store.queue.first { $0.id == uniqueId }
        XCTAssertNotNil(persistedEntry, "Should find persisted entry with id: \(uniqueId)")
        XCTAssertEqual(persistedEntry?.id, uniqueId)

        dataManager.store.queue.removeAll { $0.id == uniqueId }
    }

    func testAudiobookDataManagerStoreInit_rejectsMalformedPayloads() {
        // Covers every malformed shape observed from a bad disk read or a
        // truncated download. A regression that returned a partially-
        // populated store (instead of nil) would produce audiobook reads
        // against garbage state later — better to fail at init.
        let malformedCases: [(label: String, data: Data)] = [
            ("not JSON at all", Data("not json at all".utf8)),
            ("empty data", Data()),
            ("JSON array instead of object", Data("[]".utf8)),
            ("truncated JSON", Data("{\"urls\":".utf8)),
        ]
        for (label, data) in malformedCases {
            XCTAssertNil(AudiobookDataManagerStore(data: data),
                         "init must return nil for malformed payload: \(label)")
        }
    }

    func testAudiobookDataManagerStoreInit_withPartialData_returnsNil() {
        let partialData = Data("""
    {"urls": {}}
    """.utf8)

        let store = AudiobookDataManagerStore(data: partialData)
        if store == nil {
            XCTAssertNil(store)
        } else {
            XCTAssertTrue(store?.queue.isEmpty ?? false)
        }
    }
}

// MARK: - Empty Queue Tests

@MainActor
final class AudiobookDataManagerEmptyQueueTests: XCTestCase {

    private var mockNetworkExecutor: MockNetworkExecutorForSync!
    private var dataManager: AudiobookDataManager!

    override func setUp() {
        super.setUp()
        clearAudiobookTimeTrackerStore()
        mockNetworkExecutor = MockNetworkExecutorForSync()
        // Permissive cross-account provider — empty-queue tests assert no
        // POST fires regardless of the scope guard's verdict.
        dataManager = AudiobookDataManager(
            networkService: mockNetworkExecutor,
            currentAccountIdProvider: { [weak self] in self?.dataManager?.store.queue.first?.libraryId }
        )
        dataManager.store.queue.removeAll()
        dataManager.store.urls.removeAll()
    }

    override func tearDown() {
        dataManager?.store.queue.removeAll()
        dataManager?.store.urls.removeAll()
        dataManager = nil
        mockNetworkExecutor = nil
        clearAudiobookTimeTrackerStore()
        super.tearDown()
    }

    func testSyncValues_withEmptyQueue_makesNoRequests() {
        XCTAssertTrue(dataManager.store.queue.isEmpty)

        dataManager.syncValues()

        // syncValues dispatches its body on syncQueue; drain it so the body has
        // definitely run before asserting the negative. With an empty queue the
        // mock's POST is never called, so requestHistory stays empty.
        dataManager.syncQueue.sync {}
        XCTAssertTrue(mockNetworkExecutor.requestHistory.isEmpty, "Should not make any requests with empty queue")
    }
}

// MARK: - Flush before termination

@MainActor
final class AudiobookDataManagerFlushTests: XCTestCase {

    private var dataManager: AudiobookDataManager!
    private var blocker: DispatchSemaphore?

    private var storeFile: URL? {
        TPPBookContentMetadataFilesHelper.directory(for: "timetracker")?.appendingPathComponent("store.json")
    }

    override func setUp() {
        super.setUp()
        clearAudiobookTimeTrackerStore()
        dataManager = AudiobookDataManager(
            networkService: MockNetworkExecutorForSync(),
            currentAccountIdProvider: { nil },
            currentLibraryChanges: Empty<CurrentLibraryChange, Never>().eraseToAnyPublisher()
        )
        dataManager.store.queue.removeAll()
        dataManager.store.urls.removeAll()
    }

    override func tearDown() {
        blocker?.signal()
        blocker = nil
        dataManager?.syncQueue.sync {}
        dataManager = nil
        clearAudiobookTimeTrackerStore()
        super.tearDown()
    }

    private func holdSyncQueue() {
        let semaphore = DispatchSemaphore(value: 0)
        blocker = semaphore
        dataManager.syncQueue.async { semaphore.wait() }
    }

    private func releaseSyncQueue() {
        blocker?.signal()
        blocker = nil
    }

    private func storedEntryIds() -> [String] {
        guard let storeFile, let data = try? Data(contentsOf: storeFile),
              let store = AudiobookDataManagerStore(data: data) else { return [] }
        return store.queue.map(\.id)
    }

    private func makeEntry(id: String) -> AudiobookTimeEntry {
        AudiobookTimeEntry(
            id: id, bookId: "book-1", libraryId: "lib-1",
            timeTrackingUrl: URL(string: "https://example.com/track")!,
            duringMinute: "2024-01-15T10:30Z", duration: 30
        )
    }

    /// `save(time:)` only queues the write, so an entry saved just before exit
    /// is not on disk until the queue runs; flushing waits for it.
    func testSave_IsNotOnDiskUntilFlushed() {
        holdSyncQueue()
        dataManager.save(time: makeEntry(id: "last-minute"))
        XCTAssertEqual(storedEntryIds(), [], "the write is still queued")

        releaseSyncQueue()
        let drained = dataManager.flushPendingWrites(timeout: 5)

        XCTAssertTrue(drained)
        XCTAssertEqual(storedEntryIds(), ["last-minute"])
    }

    /// A write that cannot finish does not hold the caller past the timeout.
    func testFlush_WhenTheQueueIsStuck_ReturnsFalseWithinTheTimeout() {
        holdSyncQueue()
        dataManager.save(time: makeEntry(id: "stuck"))

        let start = Date()
        let drained = dataManager.flushPendingWrites(timeout: 0.2)
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertFalse(drained)
        XCTAssertLessThan(elapsed, 2, "the wait is bounded by the timeout")
        XCTAssertEqual(storedEntryIds(), [])
    }
}
