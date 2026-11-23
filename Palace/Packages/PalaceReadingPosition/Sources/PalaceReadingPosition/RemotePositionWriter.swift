//
//  RemotePositionWriter.swift
//  PalaceReadingPosition
//
//  Network-backed `PositionWriter`. Throttles per book, coalesces snapshots
//  inside the window, and wraps each POST in a background task so app
//  suspension does not drop it. A serial queue guards bookkeeping; network
//  calls run off-queue so it never blocks on I/O.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import Foundation
import PalaceLogging

/// Concrete `PositionWriter` that posts via an injected
/// `PositionNetworkAdapter` and applies per-`bookID` throttling.
///
/// Throttle: the first save for a book posts at once and opens a window of
/// `throttle` seconds. Saves inside the window replace one queued snapshot,
/// and one deferred flush posts the newest of them when the window ends.
///
/// Ownership and cancellation:
/// - The writer owns each deferred-flush post: it holds the flush's `Task`
///   until that Task ends and keeps no Task that has finished.
/// - `cancel(for:)` drops the book's queued snapshot, stops a scheduled flush
///   from posting, and cancels a deferred-flush post that is running. It
///   returns after that post's Task has ended. Other books are unaffected.
/// - A post started by `save(_:)` runs in the caller's task, and only the
///   caller can cancel it; the save then throws `PositionWriterError.cancelled`.
///   If that happens before the adapter is called, the save does not use up
///   the throttle window, so the next save posts at once.
/// - A cancelled post stops waiting for the adapter. If the adapter ignores
///   task cancellation (`EPUBPositionAdapter` does), its HTTP request can
///   still reach the server after `cancel(for:)` returns.
/// - A post that completes after cancel changes no writer state: no queued
///   snapshot comes back and no second post starts.
/// - When the background task expires, the running post is cancelled and the
///   background task is ended exactly once. A queued snapshot is kept for its
///   flush.
///
/// Not an `actor`: the writer owns `UIBackgroundTaskIdentifier` lifetime,
/// and `UIApplication.beginBackgroundTask`/`endBackgroundTask` are not
/// actor-isolated. The existing `TPPLastReadPositionPoster.serialQueue`
/// pattern is the template.
public final class RemotePositionWriter: PositionWriter, @unchecked Sendable {

    /// Runs `work` once `delay` seconds have passed.
    typealias FlushScheduler = @Sendable (_ delay: TimeInterval, _ work: @escaping @Sendable () -> Void) -> Void

    /// Production flush timer.
    static let afterDelay: FlushScheduler = { delay, work in
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Waits after consecutive 5xx or timed-out posts: the first, second and
    /// third failures, then every later one.
    static let defaultBackoff: [TimeInterval] = [60, 120, 240, 300]

    // MARK: - Dependencies

    private let network: PositionNetworkAdapter
    private let throttle: TimeInterval
    private let backoff: [TimeInterval]
    private let clock: @Sendable () -> Date
    private let scheduleFlush: FlushScheduler
    private let backgroundTasks: PositionBackgroundTasks

    // MARK: - State (guarded by `queue`)

    private let queue = DispatchQueue(
        label: "org.thepalaceproject.palacereadingposition.RemotePositionWriter",
        qos: .utility
    )

    /// Per-book bookkeeping. Keyed by bookID.
    private var state: [String: BookState] = [:]

    /// Writer-owned posts (deferred and final) that are running, keyed by a
    /// token. Each Task removes its own entry when it ends.
    private var ownedFlushes: [UInt64: OwnedFlush] = [:]

    /// `flush(for:)` calls waiting for the book's final post, keyed by bookID.
    private var flushWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    /// Test seam: callers of `waitForFinalRequest(for:)`, keyed by bookID.
    private var finalRequestWatchers: [String: [CheckedContinuation<Void, Never>]] = [:]

    /// Source of flush, task and record tokens.
    private var lastID: UInt64 = 0

    private struct BookState {
        /// Identifies this record. A post that ends after `cancel(for:)`
        /// dropped the record finds another record, or none, and changes nothing.
        let epoch: UInt64
        /// Start time of the most recent post. A periodic post waits for
        /// `throttle` seconds after it.
        var lastPostAttempt: Date = .distantPast
        /// The snapshot waiting for the next post. Older queued snapshots are
        /// dropped when a newer one arrives.
        var queued: PositionSnapshot?
        /// The flush timer scheduled for the queued snapshot. A timer whose ID
        /// no longer matches belongs to a window that a later post replaced.
        var scheduledFlush: UInt64?
        /// A post for this book is in flight. The writer starts no second one.
        var inFlight = false
        /// The snapshot of the last periodic post, when that post failed and no
        /// newer snapshot replaced it. Only a final post sends it again.
        var undelivered: PositionSnapshot?
        /// 5xx or timed-out posts since the last post that succeeded.
        var failures = 0
        /// No periodic post starts before this time.
        var backoffUntil: Date = .distantPast
        /// `flush(for:)` asked for a final post while another post was in flight.
        var finalRequested = false

        init(epoch: UInt64) {
            self.epoch = epoch
        }

        /// The earliest time the next periodic post may start.
        func nextPeriodicPost(throttle: TimeInterval) -> Date {
            max(lastPostAttempt.addingTimeInterval(throttle), backoffUntil)
        }
    }

    private struct OwnedFlush {
        let bookID: String
        let task: Task<Void, Never>
    }

    /// One post, as the bookkeeping that runs when it ends needs it.
    private struct PostTicket: Sendable {
        let bookID: String
        let epoch: UInt64
        let snapshot: PositionSnapshot
        let final: Bool
        let window: Window
    }

    /// How a post ended.
    private enum PostEnd: Sendable {
        case succeeded
        /// Cancelled before the adapter was called.
        case notStarted
        case failed(Error)
    }

    // MARK: - Init

    public convenience init(
        network: PositionNetworkAdapter,
        throttle: TimeInterval = 15.0,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.init(
            network: network,
            throttle: throttle,
            backoff: RemotePositionWriter.defaultBackoff,
            clock: clock,
            scheduleFlush: RemotePositionWriter.afterDelay,
            backgroundTasks: .application
        )
    }

    /// Tests inject the flush timer and the background-task calls.
    init(
        network: PositionNetworkAdapter,
        throttle: TimeInterval,
        backoff: [TimeInterval] = RemotePositionWriter.defaultBackoff,
        clock: @escaping @Sendable () -> Date,
        scheduleFlush: @escaping FlushScheduler,
        backgroundTasks: PositionBackgroundTasks
    ) {
        self.network = network
        self.throttle = throttle
        self.backoff = backoff
        self.clock = clock
        self.scheduleFlush = scheduleFlush
        self.backgroundTasks = backgroundTasks
    }

    // MARK: - PositionWriter

    public func save(_ snapshot: PositionSnapshot) async throws -> ServerPositionID? {
        guard let ticket = await onQueue({ self.decideOnQueue(for: snapshot) }) else {
            return nil
        }
        // Ended after `finishPost`, which may begin the final post's own
        // background task first, so the app is never left without one.
        let post = beginBackgroundPost()
        defer { post.endBackgroundTask() }
        do {
            let id = try await performPost(ticket.snapshot, final: false, on: post)
            await onQueue { self.finishPost(ticket, .succeeded) }
            return id
        } catch is InFlightPost.NotStarted {
            // Nothing reached the adapter, so the next save may post at once.
            await onQueue { self.finishPost(ticket, .notStarted) }
            throw PositionWriterError.cancelled
        } catch {
            await onQueue { self.finishPost(ticket, .failed(error)) }
            throw error
        }
    }

    public func load(for bookID: String) async throws -> PositionSnapshot? {
        try await network.fetch(bookID: bookID)
    }

    public func cancel(for bookID: String) async {
        let (running, waiters) = await onQueue { () -> ([Task<Void, Never>], [CheckedContinuation<Void, Never>]) in
            self.state.removeValue(forKey: bookID)
            let tasks = self.ownedFlushes.values.filter { $0.bookID == bookID }.map(\.task)
            tasks.forEach { $0.cancel() }
            return (tasks, self.flushWaiters.removeValue(forKey: bookID) ?? [])
        }
        for task in running {
            await task.value
        }
        waiters.forEach { $0.resume() }
    }

    // PUBLIC_INTENT: witness for the public `PositionWriter.flush(for:)` requirement; the app calls it across the package boundary.
    public func flush(for bookID: String) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                guard var bookState = self.state[bookID] else {
                    continuation.resume()
                    return
                }
                if bookState.inFlight {
                    // The post in flight ends in `finishPost`, which starts the
                    // final post then.
                    bookState.finalRequested = true
                    self.state[bookID] = bookState
                    self.flushWaiters[bookID, default: []].append(continuation)
                    self.finalRequestWatchers.removeValue(forKey: bookID)?.forEach { $0.resume() }
                    return
                }
                guard let ticket = self.beginFinalPost(&bookState, bookID: bookID) else {
                    continuation.resume()
                    return
                }
                self.state[bookID] = bookState
                self.flushWaiters[bookID, default: []].append(continuation)
                self.startOwnedPost(ticket)
            }
        }
    }

    // MARK: - Decision (serial-queue isolated)

    /// The throttle stamp a post took, and the stamp it replaced.
    private struct Window: Sendable {
        let opened: Date
        let previous: Date
    }

    /// Called from `queue`. Returns the post to start now, or nil when the
    /// snapshot was queued.
    private func decideOnQueue(for snapshot: PositionSnapshot) -> PostTicket? {
        let now = clock()
        let bookID = snapshot.bookID
        var bookState = state[bookID] ?? BookState(epoch: makeID())
        // A newer position replaces one whose post failed.
        bookState.undelivered = nil

        if !bookState.inFlight, now >= bookState.nextPeriodicPost(throttle: throttle) {
            // Posting now supersedes any queued snapshot.
            bookState.queued = nil
            let ticket = beginPost(of: snapshot, final: false, bookID: bookID, bookState: &bookState, now: now)
            state[bookID] = bookState
            return ticket
        }

        bookState.queued = snapshot
        if !bookState.inFlight {
            scheduleFlushIfNeeded(&bookState, bookID: bookID, now: now)
        }
        state[bookID] = bookState
        return nil
    }

    /// Stamps the window and marks the book in flight. A timer scheduled for
    /// the previous window no longer matches and posts nothing. Called from `queue`.
    private func beginPost(of snapshot: PositionSnapshot, final: Bool, bookID: String,
                           bookState: inout BookState, now: Date) -> PostTicket {
        let window = Window(opened: now, previous: bookState.lastPostAttempt)
        bookState.lastPostAttempt = now
        bookState.inFlight = true
        bookState.scheduledFlush = nil
        return PostTicket(bookID: bookID, epoch: bookState.epoch, snapshot: snapshot, final: final, window: window)
    }

    /// Takes the newest snapshot the server does not have yet, queued or
    /// failed, and starts its final post. It skips the window and the backoff.
    /// Called from `queue`.
    private func beginFinalPost(_ bookState: inout BookState, bookID: String) -> PostTicket? {
        bookState.finalRequested = false
        guard let snapshot = bookState.queued ?? bookState.undelivered else { return nil }
        bookState.queued = nil
        bookState.undelivered = nil
        return beginPost(of: snapshot, final: true, bookID: bookID, bookState: &bookState, now: clock())
    }

    /// Records how a post ended, then starts a requested final post or
    /// schedules the queued snapshot. Called from `queue`.
    private func finishPost(_ ticket: PostTicket, _ end: PostEnd) {
        guard var bookState = state[ticket.bookID], bookState.epoch == ticket.epoch else { return }
        bookState.inFlight = false
        switch end {
        case .succeeded:
            bookState.failures = 0
            bookState.backoffUntil = .distantPast
        case .notStarted:
            // Restore the previous stamp unless a later post has taken the window.
            if bookState.lastPostAttempt == ticket.window.opened {
                bookState.lastPostAttempt = ticket.window.previous
            }
        case .failed(let error):
            if Self.isServerOutage(error) {
                bookState.failures += 1
                bookState.backoffUntil = clock().addingTimeInterval(backoffDelay(afterFailures: bookState.failures))
            }
            // A final post that failed is the adapter's to retry.
            if !ticket.final, bookState.queued == nil {
                bookState.undelivered = ticket.snapshot
            }
        }

        let next = bookState.finalRequested ? beginFinalPost(&bookState, bookID: ticket.bookID) : nil
        if next == nil {
            scheduleFlushIfNeeded(&bookState, bookID: ticket.bookID, now: clock())
        }
        state[ticket.bookID] = bookState
        if let next {
            startOwnedPost(next)
        } else {
            flushWaiters.removeValue(forKey: ticket.bookID)?.forEach { $0.resume() }
        }
    }

    /// A 5xx or a timeout: the server is struggling, so periodic posts back off.
    static func isServerOutage(_ error: Error) -> Bool {
        switch error as? PositionWriterError {
        case .timedOut:
            return true
        case .serverError(let statusCode, _):
            return (500...599).contains(statusCode)
        default:
            return false
        }
    }

    /// The wait after the `failures`-th consecutive outage; the last entry repeats.
    private func backoffDelay(afterFailures failures: Int) -> TimeInterval {
        guard !backoff.isEmpty else { return 0 }
        return backoff[max(1, min(failures, backoff.count)) - 1]
    }

    /// Called from `queue`.
    private func makeID() -> UInt64 {
        lastID += 1
        return lastID
    }

    /// Schedules a timer for the queued snapshot unless one is scheduled.
    /// Called from `queue`.
    private func scheduleFlushIfNeeded(_ bookState: inout BookState, bookID: String, now: Date) {
        guard bookState.queued != nil, bookState.scheduledFlush == nil else { return }
        let flushID = makeID()
        bookState.scheduledFlush = flushID
        let delay = max(bookState.nextPeriodicPost(throttle: throttle).timeIntervalSince(now), 0)
        scheduleFlush(delay) { [weak self] in
            guard let self else { return }
            self.queue.async { self.flushOnQueue(bookID: bookID, flushID: flushID) }
        }
    }

    /// Called from `queue` when a flush timer fires.
    private func flushOnQueue(bookID: String, flushID: UInt64) {
        guard var bookState = state[bookID], bookState.scheduledFlush == flushID else { return }
        bookState.scheduledFlush = nil
        guard let queued = bookState.queued else {
            state[bookID] = bookState
            return
        }
        bookState.queued = nil
        let ticket = beginPost(of: queued, final: false, bookID: bookID, bookState: &bookState, now: clock())
        state[bookID] = bookState
        startOwnedPost(ticket)
    }

    /// Starts a writer-owned post and records its Task. Called from `queue`.
    ///
    /// The Task removes its entry with a block on `queue`, and this block
    /// inserts the entry before it returns, so the removal always finds it.
    private func startOwnedPost(_ ticket: PostTicket) {
        let token = makeID()
        let bookID = ticket.bookID
        // Begun here, on `queue`, before the post that ended ends its own.
        let post = beginBackgroundPost()
        let task = Task {
            let end: PostEnd
            do {
                _ = try await self.performPost(ticket.snapshot, final: ticket.final, on: post)
                end = .succeeded
            } catch is InFlightPost.NotStarted {
                Log.info("PalaceReadingPosition", "Deferred flush for \(bookID) was cancelled")
                end = .notStarted
            } catch PositionWriterError.cancelled {
                Log.info("PalaceReadingPosition", "Deferred flush for \(bookID) was cancelled")
                end = .failed(PositionWriterError.cancelled)
            } catch {
                Log.error("PalaceReadingPosition", "Deferred flush for \(bookID) failed: \(error)")
                end = .failed(error)
            }
            self.queue.async {
                self.ownedFlushes[token] = nil
                self.finishPost(ticket, end)
                post.endBackgroundTask()
            }
        }
        ownedFlushes[token] = OwnedFlush(bookID: bookID, task: task)
    }

    private func onQueue<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: body()) }
        }
    }

    // MARK: - Network

    /// A post with its background task already begun. The caller ends it.
    private func beginBackgroundPost() -> InFlightPost {
        let post = InFlightPost(backgroundTasks: backgroundTasks)
        post.beginBackgroundTask()
        return post
    }

    private func performPost(_ snapshot: PositionSnapshot, final: Bool, on post: InFlightPost) async throws -> ServerPositionID {
        let network = self.network
        return try await post.run { try await network.post(snapshot, final: final) }
    }

    // MARK: - Test seams

    /// Number of deferred-flush Tasks the writer holds.
    func ownedFlushTaskCount() async -> Int {
        await onQueue { self.ownedFlushes.count }
    }

    /// Returns after every block already submitted to the writer's queue has run.
    func waitForQueue() async {
        await onQueue {}
    }

    /// Returns once a `flush(for:)` has asked for a final post behind a post in flight.
    func waitForFinalRequest(for bookID: String) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                if self.state[bookID]?.finalRequested == true {
                    continuation.resume()
                } else {
                    self.finalRequestWatchers[bookID, default: []].append(continuation)
                }
            }
        }
    }

    /// The deferred-flush Tasks the writer holds now.
    func ownedFlushTasks() async -> [Task<Void, Never>] {
        await onQueue { self.ownedFlushes.values.map(\.task) }
    }
}

/// One network post: the adapter call, the task waiting for it, and the
/// background task around it.
///
/// Cancelling the waiting task, or the background task expiring, ends the
/// wait with `PositionWriterError.cancelled` and cancels the adapter call
/// without waiting for it to return. Before the adapter is called, the wait
/// ends with `NotStarted` instead.
///
/// `@unchecked Sendable`: all mutable state is guarded by `lock`.
private final class InFlightPost: @unchecked Sendable {
    /// The post was cancelled before the adapter was called.
    struct NotStarted: Error, Equatable {}

    private let lock = NSLock()
    private let backgroundTasks: PositionBackgroundTasks
    private var waiter: CheckedContinuation<ServerPositionID, Error>?
    private var adapterCall: Task<Void, Never>?
    private var abandoned = false
    private var backgroundID: Int?
    private var endRequested = false
    private var backgroundEnded = false

    init(backgroundTasks: PositionBackgroundTasks) {
        self.backgroundTasks = backgroundTasks
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// UIKit may run the expiration handler before `begin` returns the
    /// identifier; the end it requested then happens here.
    func beginBackgroundTask() {
        let id = backgroundTasks.begin { self.expire() }
        let endNow = locked { () -> Bool in
            backgroundID = id
            guard endRequested, !backgroundEnded else { return false }
            backgroundEnded = true
            return true
        }
        if endNow {
            backgroundTasks.end(id)
        }
    }

    /// Ends the background task. Both the expiration handler and the post's
    /// exit call this; only the first call ends it.
    func endBackgroundTask() {
        let id = locked { () -> Int? in
            endRequested = true
            guard let id = backgroundID, !backgroundEnded else { return nil }
            backgroundEnded = true
            return id
        }
        if let id {
            backgroundTasks.end(id)
        }
    }

    func run(_ call: @escaping @Sendable () async throws -> ServerPositionID) async throws -> ServerPositionID {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let started = locked { () -> Bool in
                    guard !abandoned else { return false }
                    waiter = continuation
                    adapterCall = Task {
                        let result: Result<ServerPositionID, Error>
                        do {
                            result = .success(try await call())
                        } catch {
                            result = .failure(error)
                        }
                        self.deliver(result)
                    }
                    return true
                }
                if !started {
                    continuation.resume(throwing: NotStarted())
                }
            }
        } onCancel: {
            abandon()
        }
    }

    private func deliver(_ result: Result<ServerPositionID, Error>) {
        let waiter = locked { () -> CheckedContinuation<ServerPositionID, Error>? in
            defer { self.waiter = nil }
            return self.waiter
        }
        waiter?.resume(with: result)
    }

    private func abandon() {
        let (waiter, call) = locked { () -> (CheckedContinuation<ServerPositionID, Error>?, Task<Void, Never>?) in
            abandoned = true
            defer { self.waiter = nil }
            return (self.waiter, adapterCall)
        }
        call?.cancel()
        waiter?.resume(throwing: PositionWriterError.cancelled)
    }

    private func expire() {
        abandon()
        endBackgroundTask()
    }
}
