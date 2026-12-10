import Foundation
import PalaceNetwork
import Combine
import UIKit
import PalaceUtilities

struct LibraryBook: Codable, Hashable {
    var bookId: String
    var libraryId: String

    init(bookId: String, libraryId: String) {
        self.bookId = bookId
        self.libraryId = libraryId
    }

    init(time: AudiobookTimeEntry) {
        self.init(bookId: time.bookId, libraryId: time.libraryId)
    }
}

struct RequestData: Codable {
    struct TimeEntry: Codable {
        let id: String
        let duringMinute: String
        let secondsPlayed: Int

        init(id: String, duringMinute: String, secondsPlayed: Int) {
            self.id = id
            self.duringMinute = duringMinute
            self.secondsPlayed = secondsPlayed
        }

        init(time: AudiobookTimeEntry) {
            self.id = time.id
            self.duringMinute = time.duringMinute
            self.secondsPlayed = Int(time.duration)
        }

        var description: String {
            return "TimeEntry(id: \(id), duringMinute: \(duringMinute), secondsPlayed: \(secondsPlayed))"
        }
    }

    let libraryId: String
    let bookId: String
    let timeEntries: [TimeEntry]

    init(libraryId: String, bookId: String, timeEntries: [TimeEntry]) {
        self.libraryId = libraryId
        self.bookId = bookId
        self.timeEntries = timeEntries
    }

    init(libraryBook: LibraryBook, timeEntries: [AudiobookTimeEntry]) {
        self.libraryId = libraryBook.libraryId
        self.bookId = libraryBook.bookId
        self.timeEntries = timeEntries.map { TimeEntry(time: $0) }
    }

    var jsonRepresentation: Data? {
        return try? JSONEncoder().encode(self)
    }
}

struct ResponseData: Codable {
    struct ResponseEntry: Codable {
        let status: Int
        let message: String
        let id: String
    }

    let responses: [ResponseEntry]

    init(responses: [ResponseEntry]) {
        self.responses = responses
    }

    init?(data: Data) {
        guard let value = try? JSONDecoder().decodeGuarded(ResponseData.self, from: data) else {
            return nil
        }
        self.init(responses: value.responses)
    }
}

struct AudiobookDataManagerStore: Codable {
    var urls: [LibraryBook: URL] = [:]
    var queue: [AudiobookTimeEntry] = []

    init() { }

    init?(data: Data) {
        guard let value = try? JSONDecoder().decode(AudiobookDataManagerStore.self, from: data) else {
            return nil
        }
        self = value
    }

    var jsonRepresentation: Data? {
        try? JSONEncoder().encode(self)
    }
}

/// The app's one play-time uploader (`AppContainer.playtimeUploader`).
/// Sends on `uploadTriggers` and on reconnect. An entry leaves the queue only
/// when the server answers for it; while its send is in flight no other
/// trigger sends it again.
///
/// - Sendable invariant: `AudiobookDataManager` is captured by the `@Sendable`
///   closures it schedules onto `syncQueue` (barrier writes + the sync loop),
///   the `beginBackgroundTask` expiration handler, the current-library change
///   subscription, and the `networkService.POST` completion. It is safe to share
///   across those boundaries because:
///   1. Every stored dependency (`syncQueue`, `audiobookLogger`,
///      `networkService`, `currentAccountIdProvider`) is a `let` — immutable after
///      `init`.
///   2. The mutable state (`store`, `inFlight`, `sendCount`) is read and written EXCLUSIVELY
///      through the serial `syncQueue` (`.async`/`.async(flags:.barrier)`/`.sync`),
///      POST answers included, so there is no unsynchronized shared mutation.
///      `subscriptions` is written only during `init`, before any escape.
///   Hence `@unchecked Sendable` rather than a compiler-checked conformance — the
///   `syncQueue` discipline is the invariant the compiler cannot see, and
///   `TPPNetworkExecutor` is not Sendable-audited.
class AudiobookDataManager: @unchecked Sendable {
    private var subscriptions: Set<AnyCancellable> = []
    /// Serial dispatch queue that owns all writes to `store`. Internal so
    /// tests can `syncQueue.sync {}` to wait for pending barrier writes.
    let syncQueue = DispatchQueue(label: "com.audiobook.syncQueue")
    var store = AudiobookDataManagerStore()
    /// Entries sent and not yet answered, by the send that carries them. Not
    /// persisted: after a relaunch nothing is in flight.
    private var inFlight: [String: Int] = [:]
    private var sendCount = 0
    private let audiobookLogger = AudiobookFileLogger.shared
    private let networkService: TPPNetworkExecutor
    /// Cross-account scope guard for playtimes uploads (PR #1018 follow-up).
    ///
    /// Returns the UUID of the currently-selected library. The `syncValues()`
    /// loop compares each queued `LibraryBook.libraryId` against this value
    /// and skips uploads whose library is not the active one; the entries
    /// stay in the queue and flush after the user switches back.
    private let currentAccountIdProvider: @Sendable () -> String?
    init(networkService: TPPNetworkExecutor = AppContainer.production().networkExecutor,
         currentAccountIdProvider: @escaping @Sendable () -> String? = { AppContainer.production().accountsManager.currentAccountId },
         currentLibraryChanges: AnyPublisher<CurrentLibraryChange, Never> = AppContainer.production().accountsManager.currentLibraryChangePublisher,
         uploadTriggers: AnyPublisher<Void, Never> = Empty().eraseToAnyPublisher()) {
        self.networkService = networkService
        self.currentAccountIdProvider = currentAccountIdProvider

        uploadTriggers
            .sink { [weak self] in self?.syncValues() }
            .store(in: &subscriptions)

        AppContainer.production().reachability.connectivityPublisher
            .filter { $0 } // Only sync when connected
            .sink { [weak self] _ in self?.syncValues() }
            .store(in: &subscriptions)

        loadStore()
        subscribeToAccountChanges(currentLibraryChanges)
    }

    /// The cross-account scope decision lives in `syncValues()`'s
    /// per-`libraryBook` guard, so a library change leaves the queue alone:
    /// entries queued for the prior library MUST be preserved so they flush
    /// when the user switches back. Destructive queue clear on switch would
    /// lose playtimes for any book the user toggles between.
    ///
    /// A library switch cancels in-flight network tasks, so an answer may
    /// never arrive; the switch releases every in-flight entry for the next
    /// send. A late answer then releases nothing (see `inFlight`).
    private func subscribeToAccountChanges(_ changes: AnyPublisher<CurrentLibraryChange, Never>) {
        changes
            .sink { [weak self] _ in
                guard let self else { return }
                self.releaseInFlightSends()
                self.audiobookLogger.logEvent(
                    forBookId: "",
                    event: "Account changed — cross-account playtimes uploads will be deferred to next foreground sync"
                )
            }
            .store(in: &subscriptions)
    }

    func save(time: AudiobookTimeEntry) {
        syncQueue.async(flags: .barrier) {
            self.store.urls[LibraryBook(time: time)] = time.timeTrackingUrl
            self.store.queue.append(time)
            self.saveStore()
        }
    }

    /// Waits for the writes already queued on `syncQueue`. A barrier work item
    /// rather than a semaphore, so the waiting thread's priority is donated to
    /// the queue. Never call it from `syncQueue`.
    @discardableResult
    func flushPendingWrites(timeout: TimeInterval) -> Bool {
        let drained = DispatchWorkItem(flags: .barrier) {}
        syncQueue.async(execute: drained)
        return drained.wait(timeout: .now() + timeout) == .success
    }

        private func reachabilityStatusChanged(_ notification: Notification) {
        if let isConnected = notification.object as? Bool, isConnected {
            syncValues()
        }
    }

    func syncValues(_: Date? = nil) {
        // Background task so the sync completes if the app is backgrounded.
        // The identifier is shared across several `@Sendable` closures, so it
        // lives in a lock-backed token that hops to main for the
        // `UIApplication` calls. `begin` is enqueued on main before any `end`.
        let backgroundTask = BackgroundTaskToken()
        backgroundTask.begin(named: "AudiobookTimeSync")

        syncQueue.async { [weak self] in
            guard let self = self else {
                backgroundTask.end()
                return
            }

            // An entry in flight is answered by its own send; sending it again
            // would count the same seconds twice.
            let unsent = self.store.queue.filter { self.inFlight[$0.id] == nil }
            let queuedLibraryBooks: Set<LibraryBook> = Set(unsent.map { LibraryBook(time: $0) })

            // Cross-account scope guard: a playtime for another library would
            // be sent with the wrong credentials, 401, and be attributed to the
            // active account (PR #1018). Skipped entries stay queued. `nil`
            // (no active library) skips every upload.
            let activeAccountId = self.currentAccountIdProvider()
            let postableLibraryBooks = queuedLibraryBooks.filter { $0.libraryId == activeAccountId }
            let skippedLibraryBooks = queuedLibraryBooks.subtracting(postableLibraryBooks)

            for skipped in skippedLibraryBooks {
                self.audiobookLogger.logEvent(
                    forBookId: skipped.bookId,
                    event: """
                        Skipping cross-account playtimes upload:
                        Book Library ID: \(skipped.libraryId)
                        Active Library ID: \(activeAccountId ?? "nil")
                        Entries retained in queue for flush on switch-back.
                        """
                )
                TPPErrorLogger.logError(nil, summary: "Skipping cross-account playtimes upload", metadata: [
                    "bookLibraryId": skipped.libraryId,
                    "activeLibraryId": activeAccountId ?? "nil",
                    "bookId": skipped.bookId
                ])
            }

            // Track pending requests to end background task when all complete.
            // Skipped (cross-account) entries do NOT count toward pendingCount —
            // they produce no completion callback, so counting them would leak
            // the background task until iOS reclaims it.
            let pendingCount = postableLibraryBooks.count
            // Lock-backed completion counter — mutated from each POST completion
            // (`@Sendable`) closure. A reference box keeps the shared count
            // race-free without capturing a mutable local `var` across the
            // concurrency boundary.
            let completion = SyncCompletionCounter()
            let finishOne: @Sendable () -> Void = {
                if completion.increment() >= pendingCount {
                    backgroundTask.end()
                }
            }

            // If no postable entries (queue empty OR every entry is cross-
            // account), end background task immediately so iOS doesn't bill
            // the app for an open background slot that will never close.
            if pendingCount == 0 {
                backgroundTask.end()
                return
            }

            for libraryBook in postableLibraryBooks {
                let requestData = RequestData(
                    libraryBook: libraryBook,
                    timeEntries: unsent.filter { libraryBook == LibraryBook(time: $0) }
                )

                self.audiobookLogger.logEvent(
                    forBookId: libraryBook.bookId,
                    event: """
                        Preparing to upload time entries:
                        Book ID: \(libraryBook.bookId)
                        Library ID: \(libraryBook.libraryId)
                        Time Entries: \(requestData.timeEntries.map { "\($0)" }.joined(separator: ", "))
                        """
                )

                if let requestUrl = self.store.urls[libraryBook], let requestBody = requestData.jsonRepresentation {
                    var request = self.networkService.request(for: requestUrl)
                    request.httpMethod = "POST"
                    request.httpBody = requestBody
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.applyCustomUserAgent()

                    self.sendCount += 1
                    let send = self.sendCount
                    let sentIds = requestData.timeEntries.map(\.id)
                    for id in sentIds { self.inFlight[id] = send }

                    self.networkService.POST(request, useTokenIfAvailable: true) { [weak self] result, response, error in
                        guard let self else {
                            finishOne()
                            return
                        }
                        // The answer is handled on `syncQueue`, like every other
                        // read and write of the queue.
                        self.syncQueue.async {
                            defer { finishOne() }
                            for id in sentIds where self.inFlight[id] == send {
                                self.inFlight[id] = nil
                            }
                            self.handleUploadResponse(
                                libraryBook: libraryBook,
                                requestUrl: requestUrl,
                                requestBody: requestBody,
                                result: result,
                                response: response,
                                error: error
                            )
                        }
                    }
                } else {
                    // No request made for this book, count as complete
                    finishOne()
                }
            }
        }
    }

    /// Must run on `syncQueue`. A 404 drops the book's entries; a parsed
    /// answer drops the entries it names; anything else keeps them queued.
    private func handleUploadResponse(
        libraryBook: LibraryBook,
        requestUrl: URL,
        requestBody: Data,
        result: Data?,
        response: URLResponse?,
        error: Error?
    ) {
        if let response = response as? HTTPURLResponse {
            if response.statusCode == 404 {
                TPPErrorLogger.logError(nil, summary: "Audiobook tracker data no longer valid", metadata: [
                    "libraryId": libraryBook.libraryId,
                    "bookId": libraryBook.bookId,
                    "requestUrl": requestUrl,
                    "requestBody": String(data: requestBody, encoding: .utf8) ?? "" // no-opaque-egress: book, library and entry IDs with minutes played, no patron or device identifier
                ])

                audiobookLogger.logEvent(forBookId: libraryBook.bookId, event: """
                    Removing time entries due to 404:
                    Book ID: \(libraryBook.bookId)
                    Library ID: \(libraryBook.libraryId)
                    """)

                store.queue.removeAll { $0.bookId == libraryBook.bookId && $0.libraryId == libraryBook.libraryId }
                store.urls.removeValue(forKey: libraryBook)
                saveStore()
                return
            } else if !response.isSuccess() {
                TPPErrorLogger.logError(error, summary: "Error uploading audiobook tracker data", metadata: [
                    "libraryId": libraryBook.libraryId,
                    "bookId": libraryBook.bookId,
                    "requestUrl": requestUrl,
                    "requestBody": String(data: requestBody, encoding: .utf8) ?? "", // no-opaque-egress: book, library and entry IDs with minutes played, no patron or device identifier
                    "responseCode": response.statusCode,
                    "responseBody": String(data: (result ?? Data()), encoding: .utf8) ?? ""
                ])

                audiobookLogger.logEvent(forBookId: libraryBook.bookId, event: """
                    Failed to upload time entries:
                    Book ID: \(libraryBook.bookId)
                    Error: \(error?.localizedDescription ?? "Unknown error")
                    Response Code: \(response.statusCode)
                    """)
            }
        }

        guard let data = result, let responseData = ResponseData(data: data) else { return }
        for responseEntry in responseData.responses {
            if responseEntry.status >= 400 {
                TPPErrorLogger.logError(error, summary: "Error entry in audiobook tracker response", metadata: [
                    "libraryId": libraryBook.libraryId,
                    "bookId": libraryBook.bookId,
                    "requestUrl": requestUrl,
                    "requestBody": String(data: requestBody, encoding: .utf8) ?? "", // no-opaque-egress: book, library and entry IDs with minutes played, no patron or device identifier
                    "entryId": responseEntry.id,
                    "entryStatus": responseEntry.status,
                    "entryMessage": responseEntry.message
                ])
            } else {
                audiobookLogger.logEvent(forBookId: libraryBook.bookId, event: """
                    Successfully uploaded time entry: \(responseEntry.id)
                    """)
            }
        }

        removeSynchronizedEntries(ids: responseData.responses.map { $0.id })
        cleanUpUrls()
    }

    private func loadStore() {
        guard let storeUrl, FileManager.default.fileExists(atPath: storeUrl.path) else {
            return
        }
        do {
            let data = try Data(contentsOf: storeUrl)
            if let store = AudiobookDataManagerStore(data: data) {
                self.store = store
            }
        } catch {
            TPPErrorLogger.logError(error, summary: "AudiobookDataManager error opening time tracker store")
        }
    }

    private func saveStore() {
        guard let storeDirectoryUrl, let storeUrl else {
            return
        }
        do {
            if !FileManager.default.fileExists(atPath: storeDirectoryUrl.path) {
                try FileManager.default.createDirectory(at: storeDirectoryUrl, withIntermediateDirectories: true)
            }
            storeDirectoryUrl.excludeFromBackup()
            try store.jsonRepresentation?.write(to: storeUrl)
        } catch {
            TPPErrorLogger.logError(error, summary: "AudiobookDataManager error saving time tracker store")
        }
    }

    private var storeDirectoryUrl: URL? {
        return TPPBookContentMetadataFilesHelper.directory(for: "timetracker")
    }

    private var storeUrl: URL? {
        return storeDirectoryUrl?.appendingPathComponent("store.json")
    }

    private func cleanUpUrls() {
        let remainingLibraryBooks: Set<LibraryBook> = Set(store.queue.map { LibraryBook(time: $0) })
        store.urls = store.urls.filter { remainingLibraryBooks.contains($0.key) }
        saveStore()
    }

    private func removeSynchronizedEntries(ids: [String]) {
        store.queue = store.queue.filter { !ids.contains($0.id) }
        saveStore()
    }
}

/// Lock-backed holder for the `UIBackgroundTaskIdentifier` used by
/// `syncValues`. The id is shared-mutable across the `beginBackgroundTask`
/// expiration handler and every POST-completion `@Sendable` closure; the lock
/// serializes access and makes the holder `Sendable`.
///
/// The token also owns the two `UIApplication.shared` touches. Because
/// `UIApplication.shared` is `@MainActor`-isolated, both `beginBackgroundTask`
/// and `endBackgroundTask` are performed inside a `DispatchQueue.main.async`
/// hop (mirroring `TPPBackgroundExecutor`), so callers on any queue — the
/// `syncQueue.async` body and the per-request POST completions — can drive the
/// lifecycle without a main-actor-isolation error and without forcing
/// `@MainActor` onto `AudiobookDataManager`.
///
/// - Sendable invariant: `id` is only ever read/written under `lock`. `end()`
///   is idempotent — it ends the task at most once and resets to `.invalid`,
///   preserving the original code's "begin once, end once" semantics even if
///   two completion paths race to finish. The main-queue is FIFO, so a `begin`
///   enqueued before any `end` always runs first.
private final class BackgroundTaskToken: @unchecked Sendable {
    private let lock = NSLock()
    private var id: UIBackgroundTaskIdentifier = .invalid

    private func set(_ newId: UIBackgroundTaskIdentifier) {
        lock.lock()
        id = newId
        lock.unlock()
    }

    /// Begins the background task on the main actor and stores its identifier.
    /// The expiration handler ends the task via `end()` (also main-hopped).
    func begin(named name: String) {
        DispatchQueue.main.async { [self] in
            let newId = UIApplication.shared.beginBackgroundTask(withName: name) { [self] in
                end()
            }
            set(newId)
        }
    }

    func end() {
        DispatchQueue.main.async { [self] in
            lock.lock()
            let current = id
            id = .invalid
            lock.unlock()
            if current != .invalid {
                UIApplication.shared.endBackgroundTask(current)
            }
        }
    }
}

/// Lock-backed completion counter for `syncValues`' per-request POST callbacks.
/// Replaces the previous `var completedCount` + `NSLock` local pair so the
/// count can be mutated from `@Sendable` completion closures without capturing
/// a mutable local `var` across the concurrency boundary.
///
/// - Sendable invariant: `count` is only mutated inside `increment()` under
///   `lock`, which returns the post-increment value atomically.
private final class SyncCompletionCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    /// Atomically increments and returns the new value.
    func increment() -> Int {
        lock.lock()
        count += 1
        let value = count
        lock.unlock()
        return value
    }
}

extension AudiobookDataManager: DataManager {
    func save(time: TimeEntry) {
        guard let timeEntry = time as? AudiobookTimeEntry else {
            return
        }
        save(time: timeEntry)
    }
}

// MARK: - Library switch

extension AudiobookDataManager: AccountScopedResetting {
    /// Releases every in-flight entry before the switch cancels its request,
    /// so the next send carries it.
    func resetForAccountSwitch() {
        releaseInFlightSends()
    }

    fileprivate func releaseInFlightSends() {
        syncQueue.async(flags: .barrier) { self.inFlight.removeAll() }
    }
}
