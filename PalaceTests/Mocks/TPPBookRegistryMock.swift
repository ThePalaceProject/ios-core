import Foundation
import Combine
import UIKit
@testable import Palace
import PalaceBookModel
@testable import PalaceBookRegistry

/// `@unchecked Sendable`: `TPPBookRegistryProvider` is `Sendable` (so production
/// consumers can capture the registry across concurrency domains), and this mock
/// HONORS that contract: all mutable state (`_registry`, `_myBooks`, `_state`,
/// `_isSyncing`, `_mockImages`, …) is guarded by a single `NSLock`, matching the
/// thread-safety production `TPPBookRegistry` provides via its split-lock
/// (ba4a03c69). Concurrency tests may legitimately share one instance across
/// tasks/threads.
///
/// Locking rules:
/// - Public methods take the lock EXACTLY ONCE and delegate any work shared
///   between public entry points to private UNLOCKED `_`-prefixed helpers
///   (`preloadData` → `_addGenericBookmark`). No public method calls another
///   public method while holding the lock. `NSRecursiveLock` is deliberately
///   not used — it would mask lock-ordering mistakes.
/// - Combine `send(...)` calls happen OUTSIDE the
///   lock: a synchronous subscriber re-entering the mock must not deadlock.
/// - Direct `registry`/`myBooks`/… property access (used single-threaded by
///   many tests) goes through locked computed accessors; record-object
///   mutation via that path (`mock.registry[id]?.state = …`) remains a
///   single-threaded convenience — concurrent access must use the protocol
///   methods, which mutate records under the lock.
class TPPBookRegistryMock: NSObject, TPPBookRegistryProvider, @unchecked Sendable {

    private let lock = NSLock()

    /// Records the libraryID(s) passed to `reset` so tests can assert the
    /// registry was reset for the expected (active) library only.
    private var _resetCalledLibraryIDs: [String] = []
    private(set) var resetCalledLibraryIDs: [String] {
        get { lock.withLock { _resetCalledLibraryIDs } }
        set { lock.withLock { _resetCalledLibraryIDs = newValue } }
    }

    // MARK: - Publishers
    private let registrySubject = CurrentValueSubject<[String: TPPBookRegistryRecord], Never>([:])
    private let bookStateSubject = CurrentValueSubject<(String, TPPBookState), Never>(("", .unregistered))
    private let accountResetSubject = PassthroughSubject<String, Never>()

    private var _isSyncing: Bool = false
    var isSyncing: Bool {
        get { lock.withLock { _isSyncing } }
        set { lock.withLock { _isSyncing = newValue } }
    }

    private var _myBooks: [TPPBook] = []
    var myBooks: [TPPBook] {
        get { lock.withLock { _myBooks } }
        set { lock.withLock { _myBooks = newValue } }
    }

    private var _state: TPPBookRegistry.RegistryState = .loaded
    var state: TPPBookRegistry.RegistryState {
        get { lock.withLock { _state } }
        set {
            lock.withLock { _state = newValue }
            // Feed the lifecycle publisher OUTSIDE the lock (re-entrancy rule),
            // mirroring production's `state` setter. Tests drive lifecycle-keyed
            // observers by assigning `mock.state = .loaded`.
            registryStateSubject.send(newValue)
        }
    }
    var registryState: TPPBookRegistry.RegistryState { state }

    private var _loadedAccountID: String?
    /// Which library the mock claims to have loaded; nil until a test sets it.
    var loadedAccountID: String? {
        get { lock.withLock { _loadedAccountID } }
        set { lock.withLock { _loadedAccountID = newValue } }
    }

    var registryPublisher: AnyPublisher<[String: TPPBookRegistryRecord], Never> {
        registrySubject.eraseToAnyPublisher()
    }

    var bookStatePublisher: AnyPublisher<(String, TPPBookState), Never> {
        bookStateSubject.eraseToAnyPublisher()
    }

    var accountResetPublisher: AnyPublisher<String, Never> {
        accountResetSubject.eraseToAnyPublisher()
    }

    /// Sends what `reset(_:)` sends for `accountID`, without clearing records.
    func simulateAccountReset(_ accountID: String) {
        accountResetSubject.send(accountID)
    }

    /// Delivered on the main queue after a hop, as production delivers: a test
    /// drains the main queue (or waits on an expectation) before asserting, and
    /// a `@MainActor` subscriber is never called from a background sender.
    private let syncEventSubject = PassthroughSubject<RegistrySyncEvent, Never>()
    var syncEventPublisher: AnyPublisher<RegistrySyncEvent, Never> {
        syncEventSubject
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    private let registryDidChangeSubject = PassthroughSubject<Void, Never>()
    var registryDidChangePublisher: AnyPublisher<Void, Never> {
        registryDidChangeSubject
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    /// Drives `syncEventPublisher` as the real registry's sync would.
    func sendSyncEvent(_ event: RegistrySyncEvent) {
        syncEventSubject.send(event)
    }

    /// Drives `registryDidChangePublisher` as a real registry save would.
    func sendRegistryDidChange() {
        registryDidChangeSubject.send(())
    }

    private var _reportedSyncFailures: [String?] = []
    /// The `detail` of each `reportSyncFailure` call, in order.
    var reportedSyncFailures: [String?] { lock.withLock { _reportedSyncFailures } }

    func reportSyncFailure(errorDocument: [AnyHashable: Any]?) {
        let detail = TPPBookRegistry.syncFailureDetail(from: errorDocument)
        lock.withLock { _reportedSyncFailures.append(detail) }
        syncEventSubject.send(.failed(detail: detail))
    }

    private var _reportSyncEndedCount = 0
    var reportSyncEndedCount: Int { lock.withLock { _reportSyncEndedCount } }

    func reportSyncEnded() {
        lock.withLock { _reportSyncEndedCount += 1 }
        syncEventSubject.send(.ended)
    }

    private var _notifyRegistryChangedCount = 0
    var notifyRegistryChangedCount: Int { lock.withLock { _notifyRegistryChangedCount } }

    func notifyRegistryChanged() {
        lock.withLock { _notifyRegistryChangedCount += 1 }
        registryDidChangeSubject.send(())
    }

    /// `PassthroughSubject` (not `CurrentValueSubject`) so tests get deterministic
    /// emission counts: a subscriber sees ONLY the transitions driven after it
    /// subscribes, with no seeded replay to confound the empty-registry hang guard.
    private let registryStateSubject = PassthroughSubject<TPPBookRegistry.RegistryState, Never>()
    var registryStatePublisher: AnyPublisher<TPPBookRegistry.RegistryState, Never> {
        registryStateSubject.eraseToAnyPublisher()
    }

    private let holdsDidChangeSubject = PassthroughSubject<Void, Never>()
    var holdsDidChangePublisher: AnyPublisher<Void, Never> {
        holdsDidChangeSubject.eraseToAnyPublisher()
    }

    func notifyHoldsChanged() {
        holdsDidChangeSubject.send(())
    }

    private var _syncCallCount = 0
    /// Calls to either `sync` overload.
    var syncCallCount: Int { lock.withLock { _syncCallCount } }
    private var _loadCallCount = 0
    var loadCallCount: Int { lock.withLock { _loadCallCount } }

    func sync(completion: ((_ errorDocument: [AnyHashable: Any]?, _ newBooks: Bool) -> Void)?) {
        lock.withLock { _syncCallCount += 1 }
        completion?(nil, false)
    }

    func load() {
        lock.withLock { _loadCallCount += 1 }
    }

    // MARK: - Mock Data Storage
    private var _registry = [String: TPPBookRegistryRecord]()
    var registry: [String: TPPBookRegistryRecord] {
        get { lock.withLock { _registry } }
        set { lock.withLock { _registry = newValue } }
    }
    private var _processingBooks = Set<String>()

    var heldBooks: [TPPBook] {
        lock.withLock {
            _registry.values
                .filter { $0.state == .holding }
                .map { $0.book }
        }
    }

    // MARK: - TPPBookRegistryProvider Methods

    func coverImage(for book: TPPBook, handler: @escaping (UIImage?) -> Void) {
        // Simulate fetching a cover image
        let mockImage = UIImage(systemName: "book.fill")
        handler(mockImage)
    }

    func setProcessing(_ processing: Bool, for bookIdentifier: String) {
        lock.withLock {
            if processing {
                _processingBooks.insert(bookIdentifier)
            } else {
                _processingBooks.remove(bookIdentifier)
            }
        }
        processingSubject.send(BookProcessingChange(bookIdentifier: bookIdentifier, isProcessing: processing))
    }

    /// Sends synchronously on the caller's thread, unlike the real registry,
    /// which sends on main; subscribers that hop to main see no difference.
    var bookProcessingPublisher: AnyPublisher<BookProcessingChange, Never> {
        processingSubject.eraseToAnyPublisher()
    }
    private let processingSubject = PassthroughSubject<BookProcessingChange, Never>()

    func processing(forIdentifier bookIdentifier: String) -> Bool {
        lock.withLock { _processingBooks.contains(bookIdentifier) }
    }

    func state(for bookIdentifier: String?) -> TPPBookState {
        guard let bookIdentifier = bookIdentifier else { return .unregistered }
        return lock.withLock { _registry[bookIdentifier]?.state ?? .unregistered }
    }

    func readiumBookmarks(forIdentifier identifier: String) -> [TPPReadiumBookmark] {
        lock.withLock { _registry[identifier]?.readiumBookmarks ?? [] }
    }

    func setLocation(_ location: TPPBookLocation?, forIdentifier identifier: String) {
        lock.withLock { _registry[identifier]?.location = location }
    }

    func setLocationDeferringSave(_ location: TPPBookLocation?, forIdentifier identifier: String) {
        lock.withLock { _registry[identifier]?.location = location }
    }

    /// The library each `setLocation(_:forIdentifier:account:)` named, in order.
    private var _locationWriteAccounts: [String?] = []
    var locationWriteAccounts: [String?] { lock.withLock { _locationWriteAccounts } }

    /// Records the library, then writes through `setLocation(_:forIdentifier:)`,
    /// which subclasses override to count or hold writes.
    func setLocation(_ location: TPPBookLocation?, forIdentifier identifier: String, account: String?) {
        lock.withLock { _locationWriteAccounts.append(account) }
        setLocation(location, forIdentifier: identifier)
    }

    func location(forIdentifier identifier: String) -> TPPBookLocation? {
        lock.withLock { _registry[identifier]?.location }
    }

    func add(_ bookmark: TPPReadiumBookmark, forIdentifier identifier: String) {
        lock.withLock { _registry[identifier]?.readiumBookmarks?.append(bookmark) }
    }

    func delete(_ bookmark: TPPReadiumBookmark, forIdentifier identifier: String) {
        lock.withLock { _registry[identifier]?.readiumBookmarks?.removeAll { $0 == bookmark } }
    }

    func replace(_ oldBookmark: TPPReadiumBookmark, with newBookmark: TPPReadiumBookmark, forIdentifier identifier: String) {
        lock.withLock {
            // Same rules as the production registry: match the instance, then the
            // server ID; drop other records that carry the new server ID.
            guard var stored = _registry[identifier]?.readiumBookmarks,
                  let index = stored.firstIndex(where: { $0 === oldBookmark })
                    ?? oldBookmark.annotationId.flatMap({ id in stored.firstIndex { $0.annotationId == id } }) else { return }
            stored[index] = newBookmark
            if let serverId = newBookmark.annotationId {
                stored = stored.enumerated()
                    .filter { $0.offset == index || $0.element.annotationId != serverId }
                    .map(\.element)
            }
            _registry[identifier]?.readiumBookmarks = stored
        }
    }

    func genericBookmarksForIdentifier(_ bookIdentifier: String) -> [TPPBookLocation] {
        lock.withLock { _registry[bookIdentifier]?.genericBookmarks ?? [] }
    }

    func addOrReplaceGenericBookmark(_ location: TPPBookLocation, forIdentifier bookIdentifier: String) {
        lock.withLock {
            if let index = _registry[bookIdentifier]?.genericBookmarks?.firstIndex(where: { $0.isSimilarTo(location) }) {
                _registry[bookIdentifier]?.genericBookmarks?[index] = location
            } else {
                _addGenericBookmark(location, forIdentifier: bookIdentifier)
            }
        }
    }

    func preloadData(bookIdentifier: String, locations: [TPPBookLocation]) {
        lock.withLock {
            _registry[bookIdentifier]?.genericBookmarks = []
            locations.forEach { _addGenericBookmark($0, forIdentifier: bookIdentifier) }
        }
    }

    func addGenericBookmark(_ location: TPPBookLocation, forIdentifier bookIdentifier: String) {
        lock.withLock { _addGenericBookmark(location, forIdentifier: bookIdentifier) }
    }

    /// Unlocked helper — callers MUST hold `lock`.
    private func _addGenericBookmark(_ location: TPPBookLocation, forIdentifier bookIdentifier: String) {
        _registry[bookIdentifier]?.genericBookmarks?.append(location)
    }

    func deleteGenericBookmark(_ location: TPPBookLocation, forIdentifier bookIdentifier: String) {
        lock.withLock { _registry[bookIdentifier]?.genericBookmarks?.removeAll { $0.isSimilarTo(location) } }
    }

    /// Identity match, as in the production BookmarkManager
    /// (GenericBookmarkReplaceParityTests keeps the two in step).
    func replaceGenericBookmark(_ oldLocation: TPPBookLocation, with newLocation: TPPBookLocation, forIdentifier bookIdentifier: String) {
        lock.withLock {
            if let index = _registry[bookIdentifier]?.genericBookmarks?.firstIndex(where: { $0.isSameRecord(as: oldLocation) }) {
                _registry[bookIdentifier]?.genericBookmarks?[index] = newLocation
            }
        }
    }

    func deleteGenericBookmark(identicalTo location: TPPBookLocation, forIdentifier bookIdentifier: String) {
        lock.withLock {
            if let index = _registry[bookIdentifier]?.genericBookmarks?.firstIndex(where: { $0.isSameRecord(as: location) }) {
                _registry[bookIdentifier]?.genericBookmarks?.remove(at: index)
            }
        }
    }

    func addBook(_ book: TPPBook, location: TPPBookLocation? = nil, state: TPPBookState, fulfillmentId: String? = nil, readiumBookmarks: [TPPReadiumBookmark]? = nil, genericBookmarks: [TPPBookLocation]? = nil) {
        let record = TPPBookRegistryRecord(
            book: book,
            location: location,
            state: state,
            fulfillmentId: fulfillmentId,
            readiumBookmarks: readiumBookmarks ?? [],
            genericBookmarks: genericBookmarks ?? []
        )
        let snapshot: [String: TPPBookRegistryRecord] = lock.withLock {
            _registry[book.identifier] = record
            return _registry
        }
        // Subject sends OUTSIDE the lock (re-entrancy rule).
        registrySubject.send(snapshot)
        bookStateSubject.send((book.identifier, state))

        // `registryDidChangePublisher` delivers on main, so an off-main caller
        // (the async borrow path) never runs a `@MainActor` subscriber off main.
        registryDidChangeSubject.send(())
    }

    func removeBook(forIdentifier bookIdentifier: String) {
        let snapshot: [String: TPPBookRegistryRecord] = lock.withLock {
            _registry.removeValue(forKey: bookIdentifier)
            return _registry
        }
        registrySubject.send(snapshot)
        bookStateSubject.send((bookIdentifier, .unregistered))
    }

    /// Keeps the record, as the real registry does: a returned book stays
    /// registered as `.unregistered` until a load or a sync drops it.
    func updateAndRemoveBook(_ book: TPPBook) {
        let snapshot: [String: TPPBookRegistryRecord]? = lock.withLock {
            guard let record = _registry[book.identifier] else { return nil }
            record.book = book
            record.state = .unregistered
            return _registry
        }
        guard let snapshot else { return }
        registrySubject.send(snapshot)
        bookStateSubject.send((book.identifier, .unregistered))
    }

    func setState(_ state: TPPBookState, for bookIdentifier: String) {
        lock.withLock { _registry[bookIdentifier]?.state = state }
        bookStateSubject.send((bookIdentifier, state))
    }

    func book(forIdentifier bookIdentifier: String?) -> TPPBook? {
        guard let bookIdentifier = bookIdentifier else { return nil }
        return lock.withLock { _registry[bookIdentifier]?.book }
    }

    func fulfillmentId(forIdentifier bookIdentifier: String?) -> String? {
        guard let bookIdentifier = bookIdentifier else { return nil }
        return lock.withLock { _registry[bookIdentifier]?.fulfillmentId }
    }

    func setFulfillmentId(_ fulfillmentId: String, for bookIdentifier: String) {
        lock.withLock { _registry[bookIdentifier]?.fulfillmentId = fulfillmentId }
    }

    func with(account: String, perform block: (_ registry: TPPBookRegistry) -> Void) {
        // Mock implementation does not support account-specific operations
    }

    // MARK: - Image Loading (for snapshot testing)

    /// Mock image storage for testing
    private var _mockImages: [String: UIImage] = [:]
    var mockImages: [String: UIImage] {
        get { lock.withLock { _mockImages } }
        set { lock.withLock { _mockImages = newValue } }
    }

    func cachedThumbnailImage(for book: TPPBook) -> UIImage? {
        lock.withLock { _mockImages[book.identifier] }
    }

    func thumbnailImage(for book: TPPBook?, handler: @escaping (UIImage?) -> Void) {
        guard let book = book else {
            handler(nil)
            return
        }
        // Return mock image or generate a placeholder
        if let cached = lock.withLock({ _mockImages[book.identifier] }) {
            handler(cached)
        } else {
            // Return a system image as placeholder
            handler(UIImage(systemName: "book.fill"))
        }
    }

    func thumbnailImages(forBooks books: Set<TPPBook>, handler: @escaping ([String: UIImage]) -> Void) {
        let result: [String: UIImage] = lock.withLock {
            var images: [String: UIImage] = [:]
            for book in books {
                if let img = _mockImages[book.identifier] {
                    images[book.identifier] = img
                }
            }
            return images
        }
        handler(result)
    }

    func updatedBookMetadata(_ book: TPPBook) -> TPPBook? {
        lock.withLock { _registry[book.identifier]?.book }
    }

    /// Helper to set a mock image for testing
    func setMockImage(_ image: UIImage, for bookIdentifier: String) {
        lock.withLock { _mockImages[bookIdentifier] = image }
    }
}

extension TPPBookRegistryMock: TPPBookRegistrySyncing {
    // MARK: - Syncing
    func reset(_ libraryAccountUUID: String) {
        lock.withLock {
            _resetCalledLibraryIDs.append(libraryAccountUUID)
            _isSyncing = false
            _registry.removeAll()
        }
    }

    func sync() {
        lock.withLock {
            _syncCallCount += 1
            _isSyncing = true
            // Mock completes synchronously - no delay needed for tests
            _isSyncing = false
        }
    }

    func save() {
        // No-op for mock
    }
}
