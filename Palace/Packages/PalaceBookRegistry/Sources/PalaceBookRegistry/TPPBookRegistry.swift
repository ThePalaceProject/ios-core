import Foundation
import Combine
import UIKit
import PalaceLogging
import PalaceBookModel

/// `Sendable` (Swift 6 `complete`): the registry is passed to, and captured by,
/// closures/`Task`s across ~60 consumer files (MyBooks, CatalogUI, Reader2,
/// Audiobooks, CarPlay, …). Making the abstraction Sendable is what lets those
/// consumers hold and hop it without each capture site tripping a
/// "non-Sendable `TPPBookRegistryProvider`" diagnostic. Both conformers satisfy
/// it: the production `TPPBookRegistry` is `@unchecked Sendable` (its mutable
/// `_state` is lock-guarded, `syncState` self-synchronised, everything else an
/// immutable `let`); `TPPBookRegistryMock` is `@unchecked Sendable` for
/// single-threaded test use (documented at its declaration).
public protocol TPPBookRegistryProvider: Sendable {
    var registryPublisher: AnyPublisher<[String: TPPBookRegistryRecord], Never> { get }
    var bookStatePublisher: AnyPublisher<(String, TPPBookState), Never> { get }
    /// The library ID of each `reset(_:)` (sign-out and every library reset),
    /// on the main queue, after that library's records are gone. No per-book
    /// state is sent for a reset, so a holder of one of those books (the
    /// audiobook player) learns of it here.
    var accountResetPublisher: AnyPublisher<String, Never> { get }
    /// Sync lifecycle events, delivered on the main queue: `.began` and `.ended`
    /// on each change of `isSyncing`, `.failed` when a sync reports an error.
    var syncEventPublisher: AnyPublisher<RegistrySyncEvent, Never> { get }
    /// Fires on the main queue when the stored records are announced as changed
    /// (an announced mutation, a load, a shelf save). It does not fire when the
    /// account-change observer clears the in-memory records: Holds reads this
    /// event as an answered sync, and a new library's first sync must still show
    /// its placeholder.
    var registryDidChangePublisher: AnyPublisher<Void, Never> { get }
    /// Each change of a book's processing flag from `setProcessing`, on the
    /// main queue.
    var bookProcessingPublisher: AnyPublisher<BookProcessingChange, Never> { get }
    /// Publishes `.failed` for a sync that ran outside `sync()`, such as the
    /// post-return sync, so Holds can show its sync-error banner.
    func reportSyncFailure(errorDocument: [AnyHashable: Any]?)
    /// Publishes `.ended` without a sync. Sign-in sends it when DRM activation
    /// fails, so screens waiting on a sync stop showing progress.
    func reportSyncEnded()
    /// Publishes a registry change that did not come from the stored records,
    /// such as a change to the debug test-holds configuration.
    func notifyRegistryChanged()
    /// Registry LIFECYCLE stream (unloaded → loading → loaded → syncing → synced).
    /// Distinct from `bookStatePublisher`: it fires on load/sync transitions even
    /// when NO per-book state changes — so lifecycle-driven consumers (launch
    /// download reconciliation, post-sign-in sync, the holds badge) don't hang on
    /// a fresh empty-registry sign-in that emits zero per-book events.
    var registryStatePublisher: AnyPublisher<TPPBookRegistry.RegistryState, Never> { get }
    /// Fires when the reservations set changes in a way that leaves book state
    /// untouched (a background sync flipping a hold reserved→ready keeps the book
    /// at `.holding`), so the holds badge can refresh. Hand-fired via
    /// `notifyHoldsChanged()` from the holds/reservation flows.
    var holdsDidChangePublisher: AnyPublisher<Void, Never> { get }
    func notifyHoldsChanged()
    var heldBooks: [TPPBook] { get }
    var myBooks: [TPPBook] { get }
    var isSyncing: Bool { get }
    var state: TPPBookRegistry.RegistryState { get }
    var registryState: TPPBookRegistry.RegistryState { get }
    /// The library whose records the registry holds: set when a load for that
    /// library finishes, nil while a load is pending or after the current library
    /// changes. Until it names the current library, an absent book says nothing
    /// about that library's shelf.
    var loadedAccountID: String? { get }

    func sync(completion: ((_ errorDocument: [AnyHashable: Any]?, _ newBooks: Bool) -> Void)?)
    func sync()
    func load()
    func updatedBookMetadata(_ book: TPPBook) -> TPPBook?
    func coverImage(for book: TPPBook, handler: @escaping (_ image: UIImage?) -> Void)
    func setProcessing(_ processing: Bool, for bookIdentifier: String)
    func processing(forIdentifier bookIdentifier: String) -> Bool
    func state(for bookIdentifier: String?) -> TPPBookState
    func readiumBookmarks(forIdentifier identifier: String) -> [TPPReadiumBookmark]
    func setLocation(_ location: TPPBookLocation?, forIdentifier identifier: String)
    /// Updates the in-memory position now and writes it to disk as `persistence` says.
    func setLocation(_ location: TPPBookLocation?, forIdentifier identifier: String, persistence: RegistryPositionPersistence)
    /// Writes every `.coalesced` position that has not reached disk yet, and
    /// returns after the write has finished.
    func flushPendingPositions()
    /// Replaces the stored location without a registry save of its own; the
    /// value reaches disk with the next save. For a refinement of a position
    /// that `setLocation` has just persisted. No default: a conformer
    /// that forwarded to `setLocation` would hide a second save from callers.
    func setLocationDeferringSave(_ location: TPPBookLocation?, forIdentifier identifier: String)
    /// `setLocation(_:forIdentifier:)` for a book of the library `account`
    /// names; nil means the selected library. An audiobook keeps playing after
    /// the patron selects another library, and its position is kept in its own
    /// library's registry file.
    func setLocation(_ location: TPPBookLocation?, forIdentifier identifier: String, account: String?)
    /// `setLocationDeferringSave(_:forIdentifier:)` for a book of `account`.
    /// Does nothing when that library's shelf is not the one in memory.
    func setLocationDeferringSave(_ location: TPPBookLocation?, forIdentifier identifier: String, account: String?)
    func location(forIdentifier identifier: String) -> TPPBookLocation?
    func add(_ bookmark: TPPReadiumBookmark, forIdentifier identifier: String)
    func delete(_ bookmark: TPPReadiumBookmark, forIdentifier identifier: String)
    func replace(_ oldBookmark: TPPReadiumBookmark, with newBookmark: TPPReadiumBookmark, forIdentifier identifier: String)
    func genericBookmarksForIdentifier(_ bookIdentifier: String) -> [TPPBookLocation]
    func addOrReplaceGenericBookmark(_ location: TPPBookLocation, forIdentifier bookIdentifier: String)
    func addGenericBookmark(_ location: TPPBookLocation, forIdentifier bookIdentifier: String)
    func deleteGenericBookmark(_ location: TPPBookLocation, forIdentifier bookIdentifier: String)
    /// Replaces, in place, the stored record that `isSameRecord(as: oldLocation)`.
    /// Does nothing when that record is no longer stored.
    func replaceGenericBookmark(_ oldLocation: TPPBookLocation, with newLocation: TPPBookLocation, forIdentifier: String)
    /// Removes the one stored record that `isSameRecord(as: location)`, leaving
    /// other records at the same position alone.
    func deleteGenericBookmark(identicalTo location: TPPBookLocation, forIdentifier bookIdentifier: String)
    func addBook(_ book: TPPBook, location: TPPBookLocation?, state: TPPBookState, fulfillmentId: String?, readiumBookmarks: [TPPReadiumBookmark]?, genericBookmarks: [TPPBookLocation]?)
    func removeBook(forIdentifier bookIdentifier: String)
    /// Server-authority-aware removal. `serverAuthoritative: true` marks the
    /// removal's persist as the result of a CONFIRMED server action (a 2xx
    /// return/revoke, a no-active-loan problem doc, or a no-revokeURL book whose
    /// removal has no server to confirm) so the resulting save is allowed to
    /// persist an EMPTY registry over a non-empty on-disk shelf.
    ///
    /// This is the return-to-empty path. Without it, returning your ONLY book
    /// leaves the book on disk — the empty save is refused as a suspected #18414
    /// wedge — and it resurrects on relaunch. Non-confirmed removals (a wedge, or
    /// an incidental teardown save) stay `false` and remain refused, which is what
    /// preserves the #18414 guard.
    func removeBook(forIdentifier bookIdentifier: String, serverAuthoritative: Bool)
    func updateAndRemoveBook(_ book: TPPBook)
    /// Server-authority-aware sibling of `updateAndRemoveBook` — see
    /// `removeBook(forIdentifier:serverAuthoritative:)`. Used by the confirmed
    /// (2xx) revoke return path so a return-to-empty persists.
    func updateAndRemoveBook(_ book: TPPBook, serverAuthoritative: Bool)
    func setState(_ state: TPPBookState, for bookIdentifier: String)
    func book(forIdentifier bookIdentifier: String?) -> TPPBook?
    func fulfillmentId(forIdentifier bookIdentifier: String?) -> String?
    func setFulfillmentId(_ fulfillmentId: String, for bookIdentifier: String)
    func with(account: String, perform block: (_ registry: TPPBookRegistry) -> Void)

    // Image loading methods
    func cachedThumbnailImage(for book: TPPBook) -> UIImage?
    func thumbnailImage(for book: TPPBook?, handler: @escaping (_ image: UIImage?) -> Void)
    func thumbnailImages(forBooks books: Set<TPPBook>, handler: @escaping (_ bookIdentifiersToImages: [String: UIImage]) -> Void)
}

public extension TPPBookRegistryProvider {
    /// Registries that do not track their load report none, so callers that gate
    /// on it treat them as not loaded.
    var loadedAccountID: String? { nil }

    /// Default forwards to the non-authoritative removal. Only registries that
    /// PERSIST to disk (the concrete `TPPBookRegistry`) override these to thread the
    /// flag into `BookRegistrySync.save`'s server-authority gate (HelpSpot #18414).
    /// Test doubles that mutate only in-memory state inherit this default, so adding
    /// the parameterized requirement does not force every double to implement it.
    func removeBook(forIdentifier bookIdentifier: String, serverAuthoritative: Bool) {
        removeBook(forIdentifier: bookIdentifier)
    }

    func updateAndRemoveBook(_ book: TPPBook, serverAuthoritative: Bool) {
        updateAndRemoveBook(book)
    }

    /// Registries that do not persist have no disk write to coalesce, so every
    /// mode is an ordinary `setLocation`.
    func setLocation(_ location: TPPBookLocation?, forIdentifier identifier: String, persistence: RegistryPositionPersistence) {
        setLocation(location, forIdentifier: identifier)
    }

    func flushPendingPositions() {}

    /// Registries without per-library files hold one shelf, so the library
    /// changes nothing.
    func setLocation(_ location: TPPBookLocation?, forIdentifier identifier: String, account: String?) {
        setLocation(location, forIdentifier: identifier)
    }

    func setLocationDeferringSave(_ location: TPPBookLocation?, forIdentifier identifier: String, account: String?) {
        setLocationDeferringSave(location, forIdentifier: identifier)
    }
}

// TPPBookRegistryData and TPPBookRegistryKey defined in TPPBookRegistryRecord.swift

/// Sendable holder for the `AnyCancellable` of a self-cancelling `@Sendable`
/// Combine subscription (the one-shot `waitForLoadThenRunSync` sink). The
/// subscription's own closure clears the box on first match, so the closure must
/// reference a stable box rather than capture-and-mutate a `var` (which the
/// `targeted` checker rejects as "mutated after capture by sendable closure").
/// The cancellable is written exactly once, right after `sink` returns, and set
/// to `nil` from inside the sink — write-once-then-clear confinement on `.main`,
/// not a race waiver.
private final class CancellableBox: @unchecked Sendable {
    var cancellable: AnyCancellable?
}

/// Sendable carrier for the sync-completion closure captured by the `@Sendable`
/// state-change observer block in `waitForLoadThenRunSync`. The closure is a
/// non-Sendable `(([AnyHashable: Any]?, Bool) -> Void)?`; wrapping it lets the
/// observer capture this box instead of the raw value, clearing the
/// `complete`-mode "capture … in a '@Sendable' closure" diagnostic without
/// rippling `@Sendable` onto `sync`/`runSync`'s public completion parameter.
///
/// `@unchecked Sendable` invariant: `completion` is stored once at construction
/// and only ever READ, then invoked on the main queue (where the observer fires
/// and `runSync` runs). No cross-thread mutation. Mirrors `SyncCallbacks` in
/// `BookRegistrySync`.
private final class SyncCompletionBox: @unchecked Sendable {
    let completion: ((_ errorDocument: [AnyHashable: Any]?, _ newBooks: Bool) -> Void)?
    init(_ completion: ((_ errorDocument: [AnyHashable: Any]?, _ newBooks: Bool) -> Void)?) {
        self.completion = completion
    }
}

/// A `Bool` that auto-resets to `false` after `delay` seconds, firing `onChange`
/// on every edge. Used by `TPPBookRegistry` to publish `.began`/`.ended`.
///
/// `@unchecked Sendable` invariant: `_value` and `resetTask` are the only mutable
/// state and BOTH are guarded by `lock`. The setter's edge callback (`onChange`)
/// and its reset scheduling run OUTSIDE the lock (only reading a snapshotted flag
/// captured inside it) so a re-entrant `value = false` from the reset work item —
/// which runs on a fresh main-queue stack after the lock has been released — takes
/// the lock cleanly rather than deadlocking. `onChange` is invoked with the SAME
/// old!=new edge semantics as the former `willSet`, preserving notification
/// ordering; the reset scheduling matches the former `didSet` exactly.
/// Being self-synchronised means `TPPBookRegistry` does NOT need its own
/// `stateLock` to guard `syncState` — this type owns its concurrency.
private final class BoolWithDelay: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private let switchBackDelay: Double
    private var resetTask: DispatchWorkItem?
    private let onChange: ((_ value: Bool) -> Void)?
    private var _value: Bool = false

    init(delay: Double = 5, onChange: ((_ value: Bool) -> Void)? = nil) {
        self.switchBackDelay = delay
        self.onChange = onChange
    }

    var value: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            return _value
        }
        set {
            lock.lock()
            let didChange = _value != newValue
            _value = newValue
            let task: DispatchWorkItem?
            let previousTask = resetTask
            if newValue {
                let work = DispatchWorkItem { [weak self] in
                    self?.value = false
                }
                resetTask = work
                task = work
            } else {
                resetTask = nil
                task = nil
            }
            lock.unlock()

            // Fire the edge callback + (re)schedule the reset OUTSIDE the lock,
            // preserving the former willSet(edge)/didSet(schedule) ordering and
            // side effects without holding the lock across `onChange` or the
            // async dispatch.
            if didChange {
                onChange?(newValue)
            }
            previousTask?.cancel()
            if let task {
                DispatchQueue.main.asyncAfter(deadline: .now() + switchBackDelay, execute: task)
            }
        }
    }
}

/// Thin facade over three focused collaborators, completing the decomposition
/// started in commit `5a1ae2a42`:
///   - `BookRegistryStore` owns the in-memory record dictionary + Combine publishers.
///   - `BookRegistrySync` owns disk load, server sync, save, and orphan recovery.
///   - `BookmarkManager` owns bookmark + reading-location CRUD.
///
/// The facade keeps:
///   - the `RegistryState` enum + public `state` getter
///   - the `BoolWithDelay` that publishes the sync `.began` / `.ended` events
///   - the account-change observer (`accountScope.accountDidChangePublisher`)
///   - the `TPPBookRegistrySyncing` / `TPPBookRegistryProvider` conformance
///   - the shared singleton + account-scoped temporary-instance factory
///
/// Every mutation captures `accountScope.currentAccountID` synchronously
/// at dispatch time and passes it through to the collaborators. A mutation
/// queued on account A executing after the user has switched to account B
/// still persists to A's registry file — otherwise cross-account
/// contamination produces the "books downloaded, but opens to 401 re-auth
/// loop" symptom.
///
/// `@unchecked Sendable` (Swift 6 `complete`): the facade's only mutable stored
/// state is `_state` (guarded by `stateLock`) and `syncState` (a self-synchronised
/// `BoolWithDelay`). Every other stored property is an immutable `let`: the three
/// collaborators (`store` — itself `@unchecked Sendable` via its `syncQueue`;
/// `syncEngine` — `@unchecked Sendable`; `bookmarks` — a `BookmarkManager`
/// whose every stored property is an immutable `let` that routes all mutation
/// through `store`'s barriers, thread-safe though not itself annotated
/// `Sendable`), the external deps
/// (`accountsManager`, `imageLoader`), and `syncEventSubject`. The one remaining
/// `var accountDidChangeCancellable` is written once during `init`'s
/// `setupAccountDidChangeObserver()` (on the constructing thread, before the
/// instance escapes) and only read/torn-down thereafter, so it carries no
/// cross-thread write race.
// Not an NSObject: no Objective-C code references this class or its notifications.
public class TPPBookRegistry: @unchecked Sendable {
    public enum RegistryState: Int, Sendable {
        case unloaded, loading, loaded, syncing, synced
    }

    // MARK: - Collaborators

    private let store: BookRegistryStore
    private let syncEngine: BookRegistrySync
    private let bookmarks: BookmarkManager

    // MARK: - External dependencies

    /// Value-only account scope. The facade reads only `currentAccountID` (synchronously, at every
    /// mutation dispatch — the account-capture discipline) and subscribes to
    /// `accountDidChangePublisher`; no Account/AccountsManager type crosses the boundary.
    private let accountScope: any AccountScopeProviding
    /// The external collaborators (download service, loans fetcher, sideload set,
    /// directory rule, availability hook), forwarded to the sync engine + store and
    /// re-used to build the account-scoped temporary instance in `with(account:)`.
    private let dependencies: RegistryExternalDependencies
    /// Image-loading umbrella. Required — must be threaded through from the
    /// `AppContainer` graph (or a test mock). NEVER take a default that
    /// resolves via `AppContainer.production()` here — TPPBookRegistry is
    /// constructed inside `_cached`'s own dispatch_once, so a default arg
    /// would re-enter the once and SIGTRAP (the cycle that motivated Phase
    /// 6.6's singleton kill).
    private let imageLoader: ImageLoading

    private var accountDidChangeCancellable: AnyCancellable?

    private func setupAccountDidChangeObserver() {
        accountDidChangeCancellable = accountScope.accountDidChangePublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                // The store still holds the outgoing account's shelf here, so its
                // pending positions can be written to its own file.
                self.flushPendingPositions()
                // Invalidate UI-visible state synchronously BEFORE kicking off the
                // async load. Without this, MyBooks keeps showing the previous
                // account's registry for the duration of the load — the user can
                // tap a book that belongs to the wrong account and trigger
                // mutations against a mismatched auth context.
                //
                // CurrentValueSubject is thread-safe; emitting the empty dictionary
                // on the main thread is the lightest-weight way to force UI readers
                // (`heldBooks`, `myBooks`, `allBooks`, `state(for:)` derived from
                // the subject) to see an empty list until the new load completes.
                self.store.registrySubject.send([:])
                self.setLoadedAccountID(nil)
                self.state = .loading
                // Chain sync() off load's completion so it never runs against an
                // empty in-memory store. Previously this used an `asyncAfter(+1s)`
                // heuristic, which raced on slow disks: if load's disk I/O hadn't
                // finished when sync() fired, sync would rebuild the registry from
                // feed-only data and save it to disk, wiping every previously-
                // downloaded book's state back to .downloadNeeded.
                self.load { [weak self] in
                    self?.sync()
                }
            }
    }

    // MARK: - State + publishers

    /// Guards every read and write of `_state`.
    ///
    /// `@unchecked Sendable` invariant (the crux of this type's thread-safety):
    ///   `_state` is written from BookRegistrySync's background `Task`/main-thread
    ///   `setState:` callbacks (`self?.state = newState`), from `reset(_:)`, and
    ///   from the account-change observer; it is read cross-thread by the `sync()`
    ///   guard (`state == .unloaded`), by `registryState`, and by the
    ///   `TPPBookRegistryProvider.state` accessor. Serialising all `_state` access
    ///   through this lock, together with `syncState` being self-synchronised
    ///   (`BoolWithDelay` owns its own lock), is what lets the facade be
    ///   `@unchecked Sendable`.
    ///
    ///   The lock is held ONLY for the trivial get/set of `_state`; no store call,
    ///   disk I/O, event send, or `syncState` access happens inside it. The
    ///   `syncState.value` derivation and the sync-event send both run
    ///   AFTER the lock is released, preserving the former `didSet` ordering
    ///   (`_state` write → derive syncState → send) while keeping the
    ///   critical section incapable of deadlocking against
    ///   `BookRegistryStore.syncQueue` or `BoolWithDelay.lock`.
    private let stateLock = NSLock()

    private var _state: RegistryState = .unloaded

    /// Guarded by `stateLock`, like `_state`.
    private var _loadedAccountID: String?

    // PUBLIC_INTENT: TPPBookRegistryProvider requirement read by the app's offline queue.
    public var loadedAccountID: String? {
        stateLock.lock(); defer { stateLock.unlock() }
        return _loadedAccountID
    }

    private func setLoadedAccountID(_ accountID: String?) {
        stateLock.lock()
        _loadedAccountID = accountID
        stateLock.unlock()
    }

    /// Transition ordering is IDENTICAL to the pre-lock `didSet`: write `_state`,
    /// derive `syncState.value`, then emit the lifecycle signal — all preserved,
    /// only the `_state` storage is now serialised.
    public private(set) var state: RegistryState {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _state }
        set {
            stateLock.lock()
            _state = newValue
            stateLock.unlock()
            // Side effects run outside the lock; `syncState` is self-synchronised.
            // State changes are published only through `registryStateSubject`
            // (delivered on `.main`), not a notification.
            syncState.value = (newValue == .syncing)
            registryStateSubject.send(newValue)
        }
    }

    private let syncState: BoolWithDelay

    /// Sends `.began`/`.ended` only when the syncing flag actually changes.
    private static func makeSyncState(sendingTo events: PassthroughSubject<RegistrySyncEvent, Never>) -> BoolWithDelay {
        BoolWithDelay { value in
            events.send(value ? .began : .ended)
        }
    }

    public private(set) var isSyncing: Bool {
        get { syncState.value }
        set { }
    }

    /// `syncState` edges, failures from `sync()`, and the `report…` calls all
    /// feed this one subject, so listeners see them in the order they happened.
    private let syncEventSubject: PassthroughSubject<RegistrySyncEvent, Never>

    // PUBLIC_INTENT: witness for the public TPPBookRegistryProvider requirement; the app target subscribes to it.
    public var syncEventPublisher: AnyPublisher<RegistrySyncEvent, Never> {
        syncEventSubject
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    // PUBLIC_INTENT: witness for the public TPPBookRegistryProvider requirement; the app target subscribes to it.
    public var registryDidChangePublisher: AnyPublisher<Void, Never> {
        store.registryDidChangeSubject
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    // PUBLIC_INTENT: witness for the public TPPBookRegistryProvider requirement; the app target subscribes to it.
    public var bookProcessingPublisher: AnyPublisher<BookProcessingChange, Never> {
        store.processingChangeSubject.eraseToAnyPublisher()
    }

    // PUBLIC_INTENT: witness for a public TPPBookRegistryProvider requirement; called from app-target services across the package boundary.
    public func reportSyncFailure(errorDocument: [AnyHashable: Any]?) {
        syncEventSubject.send(.failed(detail: Self.syncFailureDetail(from: errorDocument)))
    }

    // PUBLIC_INTENT: witness for a public TPPBookRegistryProvider requirement; called from app-target services across the package boundary.
    public func reportSyncEnded() {
        syncEventSubject.send(.ended)
    }

    // PUBLIC_INTENT: witness for a public TPPBookRegistryProvider requirement; called from app-target services across the package boundary.
    public func notifyRegistryChanged() {
        store.registryDidChangeSubject.send(())
    }

    /// The patron-facing text of a sync error document: `detail`, else `title`.
    static func syncFailureDetail(from errorDocument: [AnyHashable: Any]?) -> String? {
        guard let errorDocument,
              let text = (errorDocument["detail"] as? String) ?? (errorDocument["title"] as? String),
              !text.isEmpty
        else { return nil }
        return text
    }

    /// Lifecycle stream, fed from the `state` setter on every transition.
    /// `CurrentValueSubject` (not `Passthrough`) so a late subscriber immediately
    /// sees the current lifecycle state plus every future transition — the
    /// level-triggered semantics the deleted notification's observers relied on
    /// (they re-read `self.state` on each post). Seeded `.unloaded` to match the
    /// initial `_state`.
    private let registryStateSubject = CurrentValueSubject<RegistryState, Never>(.unloaded)

    public var registryStatePublisher: AnyPublisher<RegistryState, Never> {
        registryStateSubject
            .receive(on: RunLoop.main)
            .eraseToAnyPublisher()
    }

    /// Hand-fired holds-changed signal (see protocol doc). `PassthroughSubject`
    /// because there is no meaningful "current" holds-change value to replay.
    private let holdsDidChangeSubject = PassthroughSubject<Void, Never>()

    private let accountResetSubject = PassthroughSubject<String, Never>()

    // PUBLIC_INTENT: witness for the public TPPBookRegistryProvider requirement the audiobook session observes.
    public var accountResetPublisher: AnyPublisher<String, Never> {
        accountResetSubject
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    public var holdsDidChangePublisher: AnyPublisher<Void, Never> {
        holdsDidChangeSubject
            .receive(on: RunLoop.main)
            .eraseToAnyPublisher()
    }

    public func notifyHoldsChanged() {
        holdsDidChangeSubject.send(())
    }

    // MARK: - Transition enforcement

    /// Invoked by `setState` when asked to perform a transition that is NOT in
    /// `TPPBookState.allowedTransitions`. The write still happens (state is never
    /// dropped); this only reports the violation. Injectable so tests can observe
    /// the DEBUG path without tripping `assertionFailure` and crashing the suite.
    public typealias IllegalTransitionHandler =
        @Sendable (_ from: TPPBookState, _ to: TPPBookState, _ bookIdentifier: String) -> Void

    public static let defaultIllegalTransitionHandler: IllegalTransitionHandler = { from, to, bookIdentifier in
        let message = "🚫 Illegal book-state transition for '\(bookIdentifier)': "
            + "\(from.stringValue()) → \(to.stringValue()) — not in TPPBookState.allowedTransitions. "
            + "Applying anyway (state is never dropped)."
        #if DEBUG
        assertionFailure(message)
        #else
        Log.error(#file, message)
        #endif
    }

    private let onIllegalTransition: IllegalTransitionHandler

    public var registryPublisher: AnyPublisher<[String: TPPBookRegistryRecord], Never> {
        store.registrySubject
            .receive(on: RunLoop.main)
            .eraseToAnyPublisher()
    }

    public var bookStatePublisher: AnyPublisher<(String, TPPBookState), Never> {
        store.bookStateSubject
            .receive(on: RunLoop.main)
            .eraseToAnyPublisher()
    }

    // MARK: - Init

    /// Construct the app-scoped registry.
    /// `accountScope` is the value-only account surface (inversion); `dependencies`
    /// carries the lazily-resolved external collaborators (download service, loans
    /// fetcher, sideload set, directory rule, availability hook) — supplied by the
    /// composition root instead of hard-coded `AppContainer.production()` closures, so
    /// the package holds no edge to AppContainer. The lazy-resolution timing is
    /// unchanged: AppContainer builds the registry before the download center, and the
    /// provider closures defer resolution to first use.
    public init(
        accountScope: any AccountScopeProviding,
        imageLoader: ImageLoading,
        dependencies: RegistryExternalDependencies,
        onIllegalTransition: @escaping IllegalTransitionHandler = TPPBookRegistry.defaultIllegalTransitionHandler
    ) {
        self.accountScope = accountScope
        self.imageLoader = imageLoader
        self.dependencies = dependencies
        self.onIllegalTransition = onIllegalTransition
        let syncEvents = PassthroughSubject<RegistrySyncEvent, Never>()
        self.syncEventSubject = syncEvents
        self.syncState = Self.makeSyncState(sendingTo: syncEvents)
        let store = BookRegistryStore(onAvailabilityChange: dependencies.onAvailabilityChange)
        let sync = BookRegistrySync(
            store: store,
            accountScope: accountScope,
            dependencies: dependencies
        )
        self.store = store
        self.syncEngine = sync
        // The save / saveSync closures always persist to the account the CALLER
        // passes in — never `accountsManager.currentAccount` looked up at
        // closure-execution time. Every caller (facade mutation or bookmark
        // wrapper) captures currentAccount synchronously at the moment of
        // dispatch.
        self.bookmarks = BookmarkManager(
            store: store,
            save: { [weak sync] account in sync?.save(for: account) },
            savePosition: { [weak sync] account, identifiers in sync?.savePosition(for: account, identifiers: identifiers) },
            saveSync: { [weak sync] account in sync?.saveSync(for: account) },
            now: dependencies.positionClock
        )
        setupAccountDidChangeObserver()
    }

    /// Account-scoped temporary instance used by `with(account:perform:)` to
    /// run a block against a *different* registry file than the current one.
    /// Inherits `accountScope` + `dependencies` from the calling facade — no
    /// default arg, no AppContainer lookup, so the cycle that motivated 6.6 can't
    /// sneak back.
    fileprivate init(account: String, accountScope: any AccountScopeProviding, imageLoader: ImageLoading, dependencies: RegistryExternalDependencies) {
        self.accountScope = accountScope
        self.imageLoader = imageLoader
        self.dependencies = dependencies
        self.onIllegalTransition = TPPBookRegistry.defaultIllegalTransitionHandler
        let syncEvents = PassthroughSubject<RegistrySyncEvent, Never>()
        self.syncEventSubject = syncEvents
        self.syncState = Self.makeSyncState(sendingTo: syncEvents)
        let store = BookRegistryStore(onAvailabilityChange: dependencies.onAvailabilityChange)
        let sync = BookRegistrySync(
            store: store,
            accountScope: accountScope,
            dependencies: dependencies,
            allowsPerBookStorage: false
        )
        self.store = store
        self.syncEngine = sync
        self.bookmarks = BookmarkManager(
            store: store,
            save: { [weak sync] account in sync?.save(for: account) },
            savePosition: { [weak sync] account, identifiers in sync?.savePosition(for: account, identifiers: identifiers) },
            saveSync: { [weak sync] account in sync?.saveSync(for: account) },
            now: dependencies.positionClock
        )
        syncEngine.load(account: account) { [weak self] newState in self?.state = newState }
    }

    public func with(account: String, perform block: (_ registry: TPPBookRegistry) -> Void) {
        block(TPPBookRegistry(account: account, accountScope: accountScope, imageLoader: imageLoader, dependencies: dependencies))
    }

    // MARK: - Load / sync / save / reset (delegate to BookRegistrySync)

    public func registryUrl(for account: String) -> URL? {
        return syncEngine.registryUrl(for: account)
    }

    public func load(account: String? = nil, completion: (() -> Void)? = nil) {
        // The sync engine resolves the same account synchronously in this call.
        let loadingAccount = account ?? accountScope.currentAccountID
        syncEngine.load(account: account, setState: { [weak self] newState in
            guard let self else { return }
            // Set before the state is published, so a `.loaded` observer reads it.
            switch newState {
            case .loaded: self.setLoadedAccountID(loadingAccount)
            case .loading, .unloaded: self.setLoadedAccountID(nil)
            case .syncing, .synced: break
            }
            self.state = newState
        }, completion: completion)
    }

    public func load() { load(account: nil, completion: nil) }

    public func sync(completion: ((_ errorDocument: [AnyHashable: Any]?, _ newBooks: Bool) -> Void)? = nil) {
        // `BookRegistrySync.sync` bails when state is `.unloaded`/`.loading`
        // to protect against the feed-only reconciliation path overwriting
        // on-disk records — but post-sign-in (and any other caller hitting
        // a not-yet-loaded registry) legitimately wants a sync.
        //
        // Two races land us here in production for SAML re-auth:
        //   (a) state == .unloaded — sign-out cleared the in-memory store
        //       and nothing has triggered a re-load yet.
        //   (b) state == .loading — a load is already in flight; calling
        //       `load()` again returns its completion immediately via the
        //       duplicate-skip guard inside BookRegistrySync, so chaining
        //       sync off `load()`'s completion misses the in-flight load
        //       and runs sync against still-unloaded state.
        //
        // Both cases: subscribe to `registryStatePublisher` and run
        // sync once state reaches `.loaded`/`.synced`. Then kick off a
        // load (no-op if one is already in flight). Either path drives
        // the lifecycle publisher to the .loaded transition.
        if state == .unloaded || state == .loading {
            waitForLoadThenRunSync(completion: completion)
            if state == .unloaded {
                load()
            }
            return
        }
        runSync(completion: completion)
    }

    public func sync() { sync(completion: nil) }

    /// Subscribes to `registryStatePublisher` and runs sync the first time state
    /// reaches `.loaded`/`.synced`. The subscription cancels itself on first match
    /// so it's a one-shot.
    ///
    /// This MUST key on the lifecycle publisher, not `bookStatePublisher`: a fresh
    /// empty-registry sign-in (SAML re-auth) loads zero books, so no per-book event
    /// is ever emitted — a `bookStatePublisher` subscriber would wait forever and
    /// the post-sign-in sync would never run.
    private func waitForLoadThenRunSync(completion: ((_ errorDocument: [AnyHashable: Any]?, _ newBooks: Bool) -> Void)?) {
        // Box `completion` (a non-Sendable function value) so the `@Sendable` sink
        // captures a Sendable carrier instead of the raw closure — otherwise
        // `complete` mode reports "capture of 'completion' … in a '@Sendable'
        // closure". The sink fires on `.main` (publisher's `receive(on:)`), where
        // `runSync` (and thus the completion) already runs; boxing is behavior-neutral.
        let completionBox = SyncCompletionBox(completion)
        // The self-cancelling one-shot sink lives in a Sendable box for the same
        // reason the old token did: the `@Sendable` closure must reference a stable
        // box, never capture-and-mutate a `var`.
        let cancellableBox = CancellableBox()
        cancellableBox.cancellable = registryStatePublisher.sink { [weak self] newState in
            guard let self else {
                cancellableBox.cancellable = nil
                return
            }
            if newState == .loaded || newState == .synced {
                cancellableBox.cancellable = nil
                self.runSync(completion: completionBox.completion)
            }
        }
    }

    private func runSync(completion: ((_ errorDocument: [AnyHashable: Any]?, _ newBooks: Bool) -> Void)?) {
        let priorState = state
        syncEngine.sync(currentState: priorState, setState: { [weak self] newState in
            self?.state = newState
        }, completion: { [weak self] errorDocument, newBooks in
            if let errorDocument {
                self?.reportSyncFailure(errorDocument: errorDocument)
            }
            completion?(errorDocument, newBooks)
        })
    }

    public func validateDownloadedContent() {
        syncEngine.validateDownloadedContent()
    }

    public func reset(_ account: String) {
        if loadedAccountID == account { setLoadedAccountID(nil) }
        state = .unloaded
        bookmarks.dropPendingPositions(for: account)
        syncEngine.reset(account)
        accountResetSubject.send(account)
    }

    public func saveSync() {
        guard let account = accountScope.currentAccountID else { return }
        syncEngine.saveSync(for: account)
    }

    // MARK: - Read-only queries (delegate directly to store — thread-safe via its sync queue)

    public var allBooks: [TPPBook] { store.allBooks }
    public var heldBooks: [TPPBook] { store.heldBooks }
    public var myBooks: [TPPBook] { store.myBooks }

    public func book(forIdentifier bookIdentifier: String?) -> TPPBook? {
        return store.book(forIdentifier: bookIdentifier)
    }

    public func state(for bookIdentifier: String?) -> TPPBookState {
        return store.state(for: bookIdentifier)
    }

    public func fulfillmentId(forIdentifier bookIdentifier: String?) -> String? {
        return store.fulfillmentId(forIdentifier: bookIdentifier)
    }

    public func processing(forIdentifier bookIdentifier: String) -> Bool {
        return store.processing(forIdentifier: bookIdentifier)
    }

    // MARK: - Mutations

    public func addBook(
        _ book: TPPBook,
        location: TPPBookLocation? = nil,
        state: TPPBookState = .downloadNeeded,
        fulfillmentId: String? = nil,
        readiumBookmarks: [TPPReadiumBookmark]? = nil,
        genericBookmarks: [TPPBookLocation]? = nil
    ) {
        imageLoader.thumbnailImage(for: book) { _ in }
        Log.info(#file, "📚 ADDING BOOK to registry: \(book.identifier), state: \(state.stringValue())")
        Log.info(#file, "📚 Initial bookmarks - readium: \(readiumBookmarks?.count ?? 0), generic: \(genericBookmarks?.count ?? 0)")

        let account = accountScope.currentAccountID
        store.addBook(
            book,
            location: location,
            state: state,
            fulfillmentId: fulfillmentId,
            readiumBookmarks: readiumBookmarks,
            genericBookmarks: genericBookmarks
        ) { [weak self, syncEngine] _ in
            guard let self else { return }
            if let account { syncEngine.save(for: account) }
            DispatchQueue.main.async {
                self.store.bookStateSubject.send((book.identifier, state))
            }
        }
    }

    public func removeBook(forIdentifier bookIdentifier: String) {
        removeBook(forIdentifier: bookIdentifier, serverAuthoritative: false)
    }

    public func removeBook(forIdentifier bookIdentifier: String, serverAuthoritative: Bool) {
        guard !bookIdentifier.isEmpty else {
            Log.error(#file, "removeBook called with empty bookIdentifier")
            return
        }
        let account = accountScope.currentAccountID
        store.removeBook(forIdentifier: bookIdentifier) { [weak self, syncEngine] removedBook, _ in
            guard let self else { return }
            Log.info(#file, "📚 REMOVING BOOK from registry: \(bookIdentifier)")
            if let account { syncEngine.save(for: account, serverAuthoritative: serverAuthoritative) }
            DispatchQueue.main.async {
                self.store.bookStateSubject.send((bookIdentifier, .unregistered))
                if let book = removedBook {
                    self.imageLoader.thumbnailImage(for: book) { _ in }
                }
            }
        }
    }

    public func updateBook(_ book: TPPBook) {
        let account = accountScope.currentAccountID
        store.updateBook(book) { [weak self, syncEngine] previousState, nextState, _ in
            guard let self else { return }
            if let account { syncEngine.save(for: account) }
            if nextState != previousState {
                DispatchQueue.main.async {
                    self.store.bookStateSubject.send((book.identifier, nextState))
                }
            }
        }
    }

    public func updateAndRemoveBook(_ book: TPPBook) {
        updateAndRemoveBook(book, serverAuthoritative: false)
    }

    public func updateAndRemoveBook(_ book: TPPBook, serverAuthoritative: Bool) {
        imageLoader.thumbnailImage(for: book) { _ in }
        let account = accountScope.currentAccountID
        store.updateAndRemoveBook(book) { [weak self, syncEngine] _ in
            guard let self else { return }
            if let account { syncEngine.save(for: account, serverAuthoritative: serverAuthoritative) }
            DispatchQueue.main.async {
                self.store.bookStateSubject.send((book.identifier, .unregistered))
            }
        }
    }

    public func setState(_ state: TPPBookState, for bookIdentifier: String) {
        let previousState = self.state(for: bookIdentifier)
        if previousState != state {
            Log.debug(#file, "📊 State transition for '\(bookIdentifier)': \(previousState.stringValue()) → \(state.stringValue())")
            // Enforce the declared legal-transition set at the single mutation
            // seam. On violation, report (assert in DEBUG, log in RELEASE) but
            // STILL APPLY the write below — a dropped state would strand a book.
            if !TPPBookState.canTransition(from: previousState, to: state) {
                onIllegalTransition(previousState, state, bookIdentifier)
            }
        }
        let account = accountScope.currentAccountID
        store.setState(state, for: bookIdentifier) { [weak self, syncEngine] in
            guard let self else { return }
            if let account { syncEngine.save(for: account) }
            DispatchQueue.main.async {
                self.store.bookStateSubject.send((bookIdentifier, state))
            }
        }
    }

    public func setFulfillmentId(_ fulfillmentId: String, for bookIdentifier: String) {
        let account = accountScope.currentAccountID
        store.setFulfillmentId(fulfillmentId, for: bookIdentifier)
        if let account { syncEngine.save(for: account) }
    }

    public func setProcessing(_ processing: Bool, for bookIdentifier: String) {
        store.setProcessing(processing, for: bookIdentifier)
    }

    public func updatedBookMetadata(_ book: TPPBook) -> TPPBook? {
        let account = accountScope.currentAccountID
        let result = store.updatedBookMetadata(book)
        if result != nil, let account { syncEngine.save(for: account) }
        return result
    }

    // MARK: - Test-only deterministic-join seam

    /// Test-only: await the store's pending barrier writes (S1) THEN one
    /// main-queue hop, so the registry's state broadcasts have been delivered.
    ///
    /// Bounded in both stages:
    ///  1. `store._awaitPendingWritesForTesting()` drains the write barrier —
    ///     every prior mutation block plus its `onComplete` has run. Each of
    ///     those synchronously enqueues its `DispatchQueue.main.async`
    ///     re-broadcast (`registry` `didSet` snapshot post, and the per-mutation
    ///     `bookStateSubject.send` hops at ~617/633/648/661/682) BEFORE the
    ///     barrier completes.
    ///  2. One `DispatchQueue.main.async` hop then runs strictly AFTER all those
    ///     already-enqueued broadcasts by FIFO ordering on the main queue, and
    ///     resumes the continuation exactly once — never a bare `await` that
    ///     could hang, and no sleep/poll/clock.
    ///
    /// Deliberately does NOT await the account switch-back debounce
    /// (`asyncAfter` ~line 160): that is a UX timer, not fire-and-forget work;
    /// tests asserting switch-back drive it explicitly.
    @_spi(Testing) public func _awaitPendingWritesForTesting() async {
        await store._awaitPendingWritesForTesting()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { cont.resume() }
        }
    }

    /// Test-only: the position save of `identifiers` for the current library,
    /// called from outside a store write. Production calls it inside one.
    @_spi(Testing) public func _savePositionForTesting(_ identifiers: Set<String>) {
        guard let account = accountScope.currentAccountID else { return }
        syncEngine.savePosition(for: account, identifiers: identifiers)
    }

    /// Test-only: like `_awaitPendingWritesForTesting`, but ALSO drains the sync
    /// engine's async disk-write queue so a subsequent ON-DISK assertion is
    /// race-free. Order is load-bearing: drain the store-write barrier FIRST (so
    /// each mutation's `onComplete` has run and ENQUEUED its `save(...)` disk
    /// write), THEN drain the disk-write queue (so those writes have flushed).
    /// Deterministic replacement for a registry-changed deadline wait in the
    /// account-capture persistence contract tests.
    @_spi(Testing) public func _awaitPendingPersistenceForTesting() async {
        await _awaitPendingWritesForTesting()
        await syncEngine._awaitPendingDiskWritesForTesting()
    }

    // MARK: - Cover / thumbnail images

    public func cachedThumbnailImage(for book: TPPBook) -> UIImage? {
        let simpleKey = book.identifier
        let thumbnailKey = "\(book.identifier)_thumbnail"
        return book.imageCache.get(for: simpleKey) ?? book.imageCache.get(for: thumbnailKey)
    }

    public func thumbnailImage(
        for book: TPPBook?,
        handler: @escaping (_ image: UIImage?) -> Void
    ) {
        guard let book else { handler(nil); return }
        imageLoader.thumbnailImage(for: book, completion: handler)
    }

    public func thumbnailImages(
        forBooks books: Set<TPPBook>,
        handler: @escaping (_ bookIdentifiersToImages: [String: UIImage]) -> Void
    ) {
        let group = DispatchGroup()
        var result = [String: UIImage]()
        for book in books {
            group.enter()
            imageLoader.thumbnailImage(for: book) { image in
                if let img = image { result[book.identifier] = img }
                group.leave()
            }
        }
        group.notify(queue: .main) { handler(result) }
    }

    public func coverImage(
        for book: TPPBook,
        handler: @escaping (_ image: UIImage?) -> Void
    ) {
        imageLoader.coverImage(for: book, completion: handler)
    }
}

// MARK: - TPPBookRegistryProvider conformance — bookmark + location CRUD
//
// Each mutating bookmark wrapper captures `currentAccountId` synchronously and
// passes it through to the collaborator, so a save queued here lands in the
// registry owned by the account that issued the mutation — regardless of
// whether the user has switched libraries while the async barrier was pending.

extension TPPBookRegistry: TPPBookRegistryProvider {
    public var registryState: RegistryState { state }

    // Bookmark/location mutations mirror the addBook pattern in the main class:
    // capture `currentAccount?.uuid` synchronously (so a library switch mid-flight
    // can't retarget the save to the wrong account), then pass it
    // through to the collaborator. BookmarkManager performs the in-memory mutation
    // unconditionally and skips save-to-disk when account is nil.

    public func setLocation(_ location: TPPBookLocation?, forIdentifier bookIdentifier: String) {
        setLocation(location, forIdentifier: bookIdentifier, persistence: .immediate)
    }

    // PUBLIC_INTENT: TPPBookRegistryProvider requirement called by the app's EPUB position poster.
    public func setLocation(_ location: TPPBookLocation?, forIdentifier bookIdentifier: String, persistence: RegistryPositionPersistence) {
        bookmarks.setLocation(location, forIdentifier: bookIdentifier,
                              account: accountScope.currentAccountID, persistence: persistence)
    }

    // PUBLIC_INTENT: TPPBookRegistryProvider requirement called by the app delegate and the EPUB reader.
    public func flushPendingPositions() {
        let loadedAccount = loadedAccountID
        bookmarks.flushPendingPositions(loadedAccount: loadedAccount)
        // With per-book files in use, this is where registry.json catches up
        // with the position files.
        if let loadedAccount { syncEngine.writeSingleFileIfBehind(for: loadedAccount) }
        syncEngine.waitForPendingDiskWrites()
    }

    // PUBLIC_INTENT: witness for the public TPPBookRegistryProvider requirement, which the app target calls across the package boundary.
    public func setLocationDeferringSave(_ location: TPPBookLocation?, forIdentifier bookIdentifier: String) {
        bookmarks.setLocationDeferringSave(location, forIdentifier: bookIdentifier)
    }

    public func setLocationSync(_ location: TPPBookLocation?, forIdentifier bookIdentifier: String) {
        bookmarks.setLocationSync(location, forIdentifier: bookIdentifier,
                                   account: accountScope.currentAccountID)
    }

    // PUBLIC_INTENT: witness for the public TPPBookRegistryProvider requirement the audiobook session calls.
    public func setLocation(_ location: TPPBookLocation?, forIdentifier bookIdentifier: String, account: String?) {
        switch positionShelf(for: account) {
        case .inMemory(let shelfAccount):
            bookmarks.setLocation(location, forIdentifier: bookIdentifier, account: shelfAccount, persistence: .immediate)
        case .otherLibrary(let library):
            syncEngine.writeLocation(location, forIdentifier: bookIdentifier, inRegistryOf: library)
        }
    }

    // PUBLIC_INTENT: called by the audiobook session's termination save in the app target.
    public func setLocationSync(_ location: TPPBookLocation?, forIdentifier bookIdentifier: String, account: String?) {
        switch positionShelf(for: account) {
        case .inMemory(let shelfAccount):
            bookmarks.setLocationSync(location, forIdentifier: bookIdentifier, account: shelfAccount)
        case .otherLibrary(let library):
            syncEngine.writeLocation(location, forIdentifier: bookIdentifier, inRegistryOf: library)
        }
    }

    // PUBLIC_INTENT: witness for the public TPPBookRegistryProvider requirement, which the app target calls across the package boundary.
    public func setLocationDeferringSave(_ location: TPPBookLocation?, forIdentifier bookIdentifier: String, account: String?) {
        // The refinement only adds the server annotation id, and the next
        // position save replaces the location, so another library's file is
        // not read and rewritten for it.
        guard case .inMemory = positionShelf(for: account) else { return }
        bookmarks.setLocationDeferringSave(location, forIdentifier: bookIdentifier)
    }

    private enum PositionShelf {
        /// The store's shelf takes the change; saves go to this library's file.
        case inMemory(String?)
        /// That library's shelf is not in memory; only its file can take the change.
        case otherLibrary(String)
    }

    /// Where a position of a book of `account` is written. The store holds
    /// `loadedAccountID`'s shelf, which can differ from the selected library
    /// until the switch has been handled. Callers are on the main thread, where
    /// the switch is handled, so the answer holds until the change is queued.
    private func positionShelf(for account: String?) -> PositionShelf {
        guard let account else { return .inMemory(accountScope.currentAccountID) }
        let loaded = loadedAccountID
        if account == loaded { return .inMemory(account) }
        // While the selected library's load is pending, a store change queued
        // now runs after that load.
        if loaded == nil, account == accountScope.currentAccountID { return .inMemory(account) }
        return .otherLibrary(account)
    }

    public func location(forIdentifier bookIdentifier: String) -> TPPBookLocation? {
        return bookmarks.location(forIdentifier: bookIdentifier)
    }

    public func readiumBookmarks(forIdentifier bookIdentifier: String) -> [TPPReadiumBookmark] {
        return bookmarks.readiumBookmarks(forIdentifier: bookIdentifier)
    }

    public func add(_ bookmark: TPPReadiumBookmark, forIdentifier bookIdentifier: String) {
        bookmarks.addReadiumBookmark(bookmark, forIdentifier: bookIdentifier,
                                      account: accountScope.currentAccountID)
    }

    public func delete(_ bookmark: TPPReadiumBookmark, forIdentifier bookIdentifier: String) {
        bookmarks.deleteReadiumBookmark(bookmark, forIdentifier: bookIdentifier,
                                         account: accountScope.currentAccountID)
    }

    public func replace(_ oldBookmark: TPPReadiumBookmark, with newBookmark: TPPReadiumBookmark, forIdentifier bookIdentifier: String) {
        bookmarks.replaceReadiumBookmark(oldBookmark, with: newBookmark,
                                          forIdentifier: bookIdentifier,
                                          account: accountScope.currentAccountID)
    }

    public func genericBookmarksForIdentifier(_ bookIdentifier: String) -> [TPPBookLocation] {
        return bookmarks.genericBookmarks(forIdentifier: bookIdentifier)
    }

    public func addOrReplaceGenericBookmark(_ location: TPPBookLocation, forIdentifier bookIdentifier: String) {
        bookmarks.addOrReplaceGenericBookmark(location, forIdentifier: bookIdentifier,
                                               account: accountScope.currentAccountID)
    }

    public func addGenericBookmark(_ location: TPPBookLocation, forIdentifier bookIdentifier: String) {
        bookmarks.addGenericBookmark(location, forIdentifier: bookIdentifier,
                                      account: accountScope.currentAccountID)
    }

    public func deleteGenericBookmark(_ location: TPPBookLocation, forIdentifier bookIdentifier: String) {
        bookmarks.deleteGenericBookmark(location, forIdentifier: bookIdentifier,
                                         account: accountScope.currentAccountID)
    }

    public func replaceGenericBookmark(_ oldLocation: TPPBookLocation, with newLocation: TPPBookLocation, forIdentifier bookIdentifier: String) {
        bookmarks.replaceGenericBookmark(oldLocation, with: newLocation,
                                          forIdentifier: bookIdentifier,
                                          account: accountScope.currentAccountID)
    }

    // PUBLIC_INTENT: witness for the public TPPBookRegistryProvider requirement, like its generic-bookmark siblings.
    public func deleteGenericBookmark(identicalTo location: TPPBookLocation, forIdentifier bookIdentifier: String) {
        bookmarks.deleteGenericBookmark(identicalTo: location, forIdentifier: bookIdentifier,
                                         account: accountScope.currentAccountID)
    }
}

// TPPBookLocation extensions in TPPBookLocation.swift
