//
//  DownloadQueueOrchestrator.swift
//  Palace
//
//  The pending-download queue: compares the active count against the
//  concurrent-download cap, dequeues up to capacity, and starts each book.
//  Runs whenever the active set shrinks or a download is requested past the
//  cap. MyBooksDownloadCenter's `schedulePendingStartsIfPossible()` /
//  `schedulePendingStartsAsync()` delegate here.
//

import Foundation
import PalaceLogging
import PalaceBookModel
import PalaceBookRegistry
import PalaceUtilities

// MARK: - DownloadQueueOrchestratorDelegate

/// Surface MBDC needs to expose so the orchestrator can spin up the
/// per-book download workflow once a queued book has been dequeued.
protocol DownloadQueueOrchestratorDelegate: AnyObject {
    func startDownloadAsync(for book: TPPBook, withRequest request: URLRequest?) async
    /// The start for a dequeued book that has a resume state. It goes ahead
    /// only while the registry still shows the queue's `.downloading`.
    func startDownloadAsync(for book: TPPBook, withRequest request: URLRequest?, resumingFrom state: TPPBookState) async
}

// MARK: - DownloadQueueOrchestrator

/// Coordinates the pending-download queue: parks books past the
/// concurrency cap with a `.downloading` state, and pumps the
/// queue whenever capacity opens up.
///
/// - Sendable invariant (Swift 6 `complete`-mode): the stored dependencies
///   (`bookRegistry`, `stateManager`) are all `let` bound
///   at init; the only mutable member is `weak var delegate`, assigned exactly
///   once during owner (`MyBooksDownloadCenter`) construction and never
///   reassigned (weak-ref reads + ARC zeroing are atomic). The enqueue / pump
///   paths hop into `Task { }`, touching only the actor-serialized
///   `stateManager.downloadCoordinator`. `@unchecked` only because the stored service types are not
///   themselves `Sendable`.
final class DownloadQueueOrchestrator: @unchecked Sendable {

    weak var delegate: DownloadQueueOrchestratorDelegate?

    private let bookRegistry: TPPBookRegistryProvider
    private let stateManager: DownloadStateManager

    /// `downloadCoordinator` and `maxConcurrentDownloads` resolve through
    /// `stateManager` so the orchestrator and MBDC share the same view of
    /// the download state machine — no duplicated state, no drift.
    private var downloadCoordinator: DownloadCoordinator { stateManager.downloadCoordinator }
    private var maxConcurrentDownloads: Int { stateManager.maxConcurrentDownloads }

    init(
        bookRegistry: TPPBookRegistryProvider,
        stateManager: DownloadStateManager
    ) {
        self.bookRegistry = bookRegistry
        self.stateManager = stateManager
    }

    // MARK: - Enqueue

    /// Parks `book` on the pending-download queue. Sets the registry
    /// state to `.downloading` first so the UI shows a "Downloading"
    /// label immediately — without this the borrow button looks
    /// unresponsive once the active-cap is hit.
    ///
    /// - parameter resumeState: the state the dequeued start resumes from.
    ///   Defaults to the registry state read before the `.downloading` write.
    func enqueuePending(_ book: TPPBook, resumeState: TPPBookState? = nil) {
        let displacedState = resumeState ?? bookRegistry.state(for: book.identifier)
        // CRITICAL UI FIX: Update book state so button shows "Downloading" feedback
        // Otherwise button appears unresponsive when hitting queue limit
        bookRegistry.setState(.downloading, for: book.identifier)

        Task { [weak self] in
            await self?.enqueuePendingAsync(book, displacedState: displacedState)
        }
    }

    /// `enqueuePending` for async callers: the same state write, with the
    /// enqueue awaited rather than left to a `Task`.
    func enqueuePendingAndWait(_ book: TPPBook, resumeState: TPPBookState) async {
        bookRegistry.setState(.downloading, for: book.identifier)
        await enqueuePendingAsync(book, displacedState: resumeState)
    }

    /// Async body of `enqueuePending`: the actor-hopping portion (coordinator
    /// enqueue) that `enqueuePending` fires as a
    /// detached `Task`. Exposed so callers already inside an `async` context
    /// — and tests — can `await` the enqueue to completion deterministically
    /// instead of polling for the resulting queue/notification state. Mirrors
    /// the `schedulePendingStartsIfPossible()` → `schedulePendingStartsAsync()`
    /// split. The synchronous `.downloading` state broadcast stays in
    /// `enqueuePending` (it runs before the Task hop, same as before).
    func enqueuePendingAsync(_ book: TPPBook, displacedState: TPPBookState? = nil) async {
        let resumeState = recordableResumeState(for: book, displacedState)
        await self.downloadCoordinator.enqueuePending(book, resumeState: resumeState)
        let queueSize = await self.downloadCoordinator.queueCount
        Log.debug(#file, "📋 Enqueued '\(book.title)' for download, queue size: \(queueSize)")
    }

    /// No resume state for a book the registry does not hold: the
    /// `.downloading` write does not apply to it, so it still reads as
    /// unregistered and starts like a new request. A held `.unregistered`
    /// book (an evicted expired loan, for example) does get one, so it resumes
    /// through the borrow route. `.downloading` itself is the queue's own
    /// state and is never resumed from.
    private func recordableResumeState(for book: TPPBook, _ state: TPPBookState?) -> TPPBookState? {
        guard let state, state != .downloading,
              bookRegistry.book(forIdentifier: book.identifier) != nil else { return nil }
        return state
    }

    // MARK: - Schedule pending starts

    /// Fire-and-forget kickoff for `schedulePendingStartsAsync()`. The
    /// async variant is also exposed so callers already inside an
    /// `async` context can `await` it directly without re-entering the
    /// Task hop.
    func schedulePendingStartsIfPossible() {
        Task { [weak self] in
            await self?.schedulePendingStartsAsync()
        }
    }

    /// Computes remaining capacity (cap - active), dequeues up to that
    /// many books, and asks the delegate to start each one. No-ops when
    /// already at the cap or when the queue is empty.
    func schedulePendingStartsAsync() async {
        let activeCount = await downloadCoordinator.activeCount
        let capacity = maxConcurrentDownloads - activeCount

        guard capacity > 0 else { return }

        let toStart = await downloadCoordinator.dequeuePending(capacity: capacity)
        guard !toStart.isEmpty else { return }

        let queueRemaining = await downloadCoordinator.queueCount
        Log.info(#file, "📋 Starting \(toStart.count) pending downloads (capacity: \(capacity), queue remaining: \(queueRemaining))")

        for entry in toStart {
            if let resumeState = entry.resumeState {
                await delegate?.startDownloadAsync(for: entry.book, withRequest: nil, resumingFrom: resumeState)
            } else {
                await delegate?.startDownloadAsync(for: entry.book, withRequest: nil)
            }
        }
    }
}
