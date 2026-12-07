//
//  TPPAccessibilityAnnouncementCenter.swift
//  Palace
//
//  Created by The Palace Project on 2/6/26.
//

import UIKit
import PalaceCatalog

/// Centralized VoiceOver announcements for background events.
///
/// Provides a single place to post `UIAccessibility.announcement`
/// notifications so that VoiceOver announces status changes without
/// moving focus. The center includes deduplication: if the same message
/// is posted within `deduplicationInterval` seconds it is suppressed to
/// avoid flooding the user with repeated announcements.
///
/// **Transition-aware queuing:**
/// When a screen calls `notifyScreenTransition()` on the app's shared center
/// (`AppContainer.accessibilityAnnouncer`), announcements are queued
/// and delivered sequentially after the transition settles, so they don't get
/// cut off by VoiceOver reading new screen elements. Outside transition windows,
/// announcements are delivered immediately (preserving existing behavior).
///
/// **Coalescing:** a book's borrow, download and return messages share one
/// key (its title). While messages wait in the queue, a newer message for
/// the same book replaces the older one, so a fast borrow says only the
/// latest state ("Download completed") instead of every step in turn.
///
/// **Settling:** `whenAnnouncementsSettle(_:)` runs work after the queue is
/// empty and the last announcement finished, so a screen can move VoiceOver
/// focus without cutting off a status message.
// `@unchecked Sendable`: all mutable stored state (progress buckets, recent
// announcements, transition/queue state, pending work item, observers) is
// guarded by `lock` (NSLock); the injected handlers are immutable `let`s.
// Safe to capture `self` in the main-queue dispatch and observer closures.
final class TPPAccessibilityAnnouncementCenter: @unchecked Sendable {
    // Swift 6 `complete`: the injected handlers are stored `let`s captured into
    // `@Sendable` main-queue dispatches (e.g. `[postHandler]` in `announce`), so the
    // handler types are `@Sendable`. `PostHandler` is additionally `@MainActor`
    // because posting a VoiceOver announcement is a main-actor UIKit operation and
    // is only ever invoked on the main queue; the default value calls the
    // `@MainActor` `UIAccessibility.post`. The VoiceOver-running and time providers
    // stay nonisolated `@Sendable` (read from `announce`, which may run off-main);
    // their defaults read thread-safe values.
    typealias PostHandler = @MainActor @Sendable (UIAccessibility.Notification, String) -> Void
    typealias VoiceOverRunningProvider = @Sendable () -> Bool
    typealias TimeProvider = @Sendable () -> Date
    typealias SettleAction = @MainActor @Sendable () -> Void

    private struct QueuedAnnouncement {
        let message: String
        /// Messages with the same key replace each other while queued.
        let coalescingKey: String?
    }

    private let postHandler: PostHandler
    private let scheduler: AnnouncementScheduling
    private let notificationCenter: NotificationCenter
    private let isVoiceOverRunning: VoiceOverRunningProvider
    private let timeProvider: TimeProvider
    private let progressStep: Int
    private let deduplicationInterval: TimeInterval
    private let transitionSettleDelay: TimeInterval
    private let announcementTimeout: TimeInterval
    private let settleGracePeriod: TimeInterval
    private let lock = NSLock()

    private var lastProgressBucketByKey: [String: Int] = [:]
    private var recentAnnouncements: [String: Date] = [:]

    // Transition-aware queuing state
    private var lastTransitionDate: Date?
    private var queuedAnnouncements: [QueuedAnnouncement] = []
    private var isProcessingQueue = false
    private var pendingDrainCancel: AnnouncementScheduling.Cancel?

    // An announcement posted outside the queue is "in flight" until VoiceOver
    // reports it finished or `announcementTimeout` passes.
    private var isImmediateAnnouncementInFlight = false
    private var pendingInFlightCancel: AnnouncementScheduling.Cancel?
    private var settleActions: [SettleAction] = []
    private var announcementFinishedObserver: NSObjectProtocol?
    private var voiceOverStatusObserver: NSObjectProtocol?

    /// Thread-safe cache of `UIAccessibility.isVoiceOverRunning` (which is
    /// `@MainActor`-isolated under `complete`). `announce(_:)` — the caller of the
    /// VoiceOver provider — can run off the main thread (e.g. background download
    /// progress callbacks), so it needs an off-main-readable value. This lock-backed
    /// box is seeded once on the main actor and refreshed by the
    /// `voiceOverStatusDidChange` observer; the default provider closure reads it
    /// nonisolated. Preserves the prior behavior (the old code read the thread-safe
    /// flag directly off-main) without an off-main `@MainActor` access.
    private let voiceOverRunningCache = LockedFlag(initialValue: false)

    /// Seeds `voiceOverRunningCache` from the real flag on the main actor.
    @MainActor private func seedVoiceOverRunningCache() {
        voiceOverRunningCache.set(UIAccessibility.isVoiceOverRunning)
    }

    init(
        postHandler: @escaping PostHandler = { UIAccessibility.post(notification: $0, argument: $1) },
        isVoiceOverRunning: VoiceOverRunningProvider? = nil,
        timeProvider: @escaping TimeProvider = { Date() },
        scheduler: AnnouncementScheduling = MainQueueAnnouncementScheduler(),
        notificationCenter: NotificationCenter = .default,
        progressStep: Int = 20,
        deduplicationInterval: TimeInterval = 2.0,
        transitionSettleDelay: TimeInterval = 1.5,
        announcementTimeout: TimeInterval = 4.0,
        settleGracePeriod: TimeInterval = 0.5
    ) {
        self.postHandler = postHandler
        // When no provider is injected (production), read the lock-backed
        // VoiceOver-running cache, which is seeded/refreshed on the main actor.
        // Tests inject their own deterministic provider.
        let cache = voiceOverRunningCache
        self.isVoiceOverRunning = isVoiceOverRunning ?? { cache.get() }
        self.timeProvider = timeProvider
        self.scheduler = scheduler
        self.notificationCenter = notificationCenter
        self.progressStep = max(5, progressStep)
        self.deduplicationInterval = deduplicationInterval
        self.transitionSettleDelay = transitionSettleDelay
        self.announcementTimeout = announcementTimeout
        self.settleGracePeriod = settleGracePeriod
        setupObservers()
        // Seed the cache from the real flag. When constructed on the main thread
        // (the production path, via AppContainer) seed SYNCHRONOUSLY so there is
        // no startup window in which `announce()` reads a stale `false` and
        // suppresses a VoiceOver announcement; otherwise seed as soon as we can
        // hop to the main actor.
        if Thread.isMainThread {
            MainActor.assumeIsolated { seedVoiceOverRunningCache() }
        } else {
            Task { @MainActor [weak self] in self?.seedVoiceOverRunningCache() }
        }
    }

    deinit {
        if let observer = announcementFinishedObserver {
            notificationCenter.removeObserver(observer)
        }
        if let observer = voiceOverStatusObserver {
            notificationCenter.removeObserver(observer)
        }
        pendingDrainCancel?()
        pendingInFlightCancel?()
    }

    // MARK: - Screen Transition Awareness

    /// Signal that a screen transition just occurred. Announcements will be
    /// queued and delivered after `transitionSettleDelay` seconds, giving
    /// VoiceOver time to finish reading the new screen content.
    func notifyScreenTransition() {
        lock.lock()
        lastTransitionDate = timeProvider()
        lock.unlock()
    }

    // MARK: - Download Announcements

    func announceDownloadStarted(title: String, identifier: String? = nil) {
        if let identifier {
            lock.lock()
            lastProgressBucketByKey.removeValue(forKey: identifier)
            lock.unlock()
        }
        announce(Strings.DownloadAnnouncements.downloadStarted(title), coalescingKey: Self.bookKey(title))
    }

    func announceDownloadCompleted(title: String) {
        announce(Strings.DownloadAnnouncements.downloadCompleted(title), coalescingKey: Self.bookKey(title))
    }

    func announceDownloadFailed(title: String) {
        announce(Strings.DownloadAnnouncements.downloadFailed(title), coalescingKey: Self.bookKey(title))
    }

    // MARK: - Borrow Announcements

    func announceBorrowStarted(title: String) {
        announce(Strings.DownloadAnnouncements.borrowStarted(title), coalescingKey: Self.bookKey(title))
    }

    func announceBorrowSucceeded(title: String) {
        announce(Strings.DownloadAnnouncements.borrowSucceeded(title), coalescingKey: Self.bookKey(title))
    }

    func announceBorrowFailed(title: String) {
        announce(Strings.DownloadAnnouncements.borrowFailed(title), coalescingKey: Self.bookKey(title))
    }

    // MARK: - Return Announcements

    func announceReturnStarted(title: String) {
        announce(Strings.DownloadAnnouncements.returnStarted(title), coalescingKey: Self.bookKey(title))
    }

    func announceReturnSucceeded(title: String) {
        announce(Strings.DownloadAnnouncements.returnSucceeded(title), coalescingKey: Self.bookKey(title))
    }

    func announceReturnFailed(title: String) {
        announce(Strings.DownloadAnnouncements.returnFailed(title), coalescingKey: Self.bookKey(title))
    }

    // MARK: - Retry Announcements

    func announceRetryingBorrow(title: String) {
        announce(Strings.DownloadAnnouncements.retryingBorrow(title))
    }

    func announceRetryingReturn(title: String) {
        announce(Strings.DownloadAnnouncements.retryingReturn(title))
    }

    func announceRetryingDownload(title: String) {
        announce(Strings.DownloadAnnouncements.retryingDownload(title))
    }

    // MARK: - Download Progress

    func announceDownloadProgress(title: String, identifier: String, progress: Double) {
        let percent = progressPercent(progress)
        guard percent < 100 else { return }
        let bucket = progressBucket(for: percent)
        guard shouldAnnounceProgress(identifier: identifier, bucket: bucket) else { return }
        announce(Strings.DownloadAnnouncements.downloadProgress(title, percent), coalescingKey: Self.bookKey(title))
    }

    func resetProgress(identifier: String) {
        lock.lock()
        lastProgressBucketByKey[identifier] = Int.max
        lock.unlock()
    }

    // MARK: - Search Announcements

    func announceSearchResults(query: String, count: Int) {
        if count > 0 {
            announce(Strings.SearchAnnouncements.searchResultsFound(query, count: count))
        } else {
            announce(Strings.SearchAnnouncements.noSearchResults(query))
        }
    }

    func announceSearchFailed() {
        announce(Strings.SearchAnnouncements.searchFailed())
    }

    func announceLoadingMoreResults() {
        announce(Strings.SearchAnnouncements.loadingMoreResults())
    }

    func announceAdditionalResultsLoaded(count: Int) {
        guard count > 0 else { return }
        announce(Strings.SearchAnnouncements.additionalResultsLoaded(count))
    }

    // MARK: - Error / Status Announcements

    /// Announces an error message without moving VoiceOver focus.
    /// Duplicate messages within `deduplicationInterval` are suppressed.
    func announceError(_ message: String) {
        announce(Strings.StatusAnnouncements.errorOccurred(message))
    }

    /// Announces a titled status message, e.g. an error alert title + body.
    func announceStatus(title: String, message: String) {
        announce(Strings.StatusAnnouncements.actionFailed(title: title, message: message))
    }

    // MARK: - General Purpose

    /// Post an arbitrary status message as a VoiceOver announcement.
    /// Respects deduplication: the same `message` within `deduplicationInterval`
    /// seconds will be suppressed automatically.
    func announceMessage(_ message: String) {
        announce(message)
    }

    // MARK: - Settling

    /// Runs `action` on the main actor once no announcement is queued or still
    /// being spoken. When nothing is pending it waits `settleGracePeriod` first:
    /// a download callback can change the book's state on a background thread
    /// just before it posts "Download completed", and that message must be
    /// spoken before focus moves.
    func whenAnnouncementsSettle(_ action: @escaping SettleAction) {
        guard !enqueueSettleActionIfBusy(action) else { return }
        scheduler.schedule(after: settleGracePeriod) { [weak self] in
            guard let self, self.enqueueSettleActionIfBusy(action) else {
                action()
                return
            }
        }
    }

    /// Holds `action` until speech settles and returns true, or returns false when idle.
    private func enqueueSettleActionIfBusy(_ action: @escaping SettleAction) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard isProcessingQueue || isImmediateAnnouncementInFlight else { return false }
        settleActions.append(action)
        return true
    }

    // MARK: - Private — Announcement Delivery

    private static func bookKey(_ title: String) -> String { "book:\(title)" }

    private func announce(_ message: String, coalescingKey: String? = nil) {
        guard isVoiceOverRunning() else { return }
        guard !message.isEmpty else { return }
        guard shouldAnnounce(message: message) else { return }

        lock.lock()
        if isProcessingQueue || isInTransitionPeriod() {
            if let coalescingKey {
                queuedAnnouncements.removeAll { $0.coalescingKey == coalescingKey }
            }
            queuedAnnouncements.append(QueuedAnnouncement(message: message, coalescingKey: coalescingKey))
            if !isProcessingQueue {
                isProcessingQueue = true
                let delay = remainingTransitionDelay()
                lock.unlock()
                scheduleQueueDrain(after: delay)
            } else {
                lock.unlock()
            }
        } else {
            isImmediateAnnouncementInFlight = true
            pendingInFlightCancel?()
            lock.unlock()
            let postHandler = postHandler
            scheduler.schedule(after: 0) { postHandler(.announcement, message) }
            let cancel = scheduler.schedule(after: announcementTimeout) { [weak self] in
                self?.finishImmediateAnnouncement()
            }
            lock.lock()
            pendingInFlightCancel = cancel
            lock.unlock()
        }
    }

    // MARK: - Private — Queue Processing

    private func scheduleQueueDrain(after delay: TimeInterval) {
        scheduler.schedule(after: delay) { [weak self] in
            self?.drainNext()
        }
    }

    @MainActor
    private func drainNext() {
        lock.lock()
        guard !queuedAnnouncements.isEmpty else {
            isProcessingQueue = false
            pendingDrainCancel?()
            pendingDrainCancel = nil
            let actions = takeSettleActionsIfIdle()
            lock.unlock()
            actions.forEach { $0() }
            return
        }
        let message = queuedAnnouncements.removeFirst().message
        lock.unlock()

        postHandler(.announcement, message)

        let cancel = scheduler.schedule(after: announcementTimeout) { [weak self] in
            self?.drainNext()
        }
        lock.lock()
        pendingDrainCancel = cancel
        lock.unlock()
    }

    @MainActor
    private func onAnnouncementFinished() {
        lock.lock()
        if isImmediateAnnouncementInFlight {
            lock.unlock()
            finishImmediateAnnouncement()
            lock.lock()
        }
        guard isProcessingQueue else {
            lock.unlock()
            return
        }
        pendingDrainCancel?()
        pendingDrainCancel = nil
        lock.unlock()

        scheduler.schedule(after: 0.15) { [weak self] in
            self?.drainNext()
        }
    }

    @MainActor
    private func finishImmediateAnnouncement() {
        lock.lock()
        isImmediateAnnouncementInFlight = false
        pendingInFlightCancel?()
        pendingInFlightCancel = nil
        let actions = takeSettleActionsIfIdle()
        lock.unlock()
        actions.forEach { $0() }
    }

    /// Call with `lock` held.
    private func takeSettleActionsIfIdle() -> [SettleAction] {
        guard !isProcessingQueue, !isImmediateAnnouncementInFlight else { return [] }
        let actions = settleActions
        settleActions = []
        return actions
    }

    // MARK: - Private — Transition Helpers

    private func isInTransitionPeriod() -> Bool {
        guard let lastTransition = lastTransitionDate else { return false }
        return timeProvider().timeIntervalSince(lastTransition) < transitionSettleDelay
    }

    private func remainingTransitionDelay() -> TimeInterval {
        guard let lastTransition = lastTransitionDate else { return 0 }
        return max(0, transitionSettleDelay - timeProvider().timeIntervalSince(lastTransition))
    }

    // MARK: - Private — Observer Setup

    private func setupObservers() {
        announcementFinishedObserver = notificationCenter.addObserver(
            forName: UIAccessibility.announcementDidFinishNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.onAnnouncementFinished() }
        }

        // Refresh the off-main-readable VoiceOver-running cache whenever the OS
        // toggles VoiceOver. Delivered on `.main`, so the `@MainActor`
        // `UIAccessibility.isVoiceOverRunning` read is valid.
        voiceOverStatusObserver = notificationCenter.addObserver(
            forName: UIAccessibility.voiceOverStatusDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.seedVoiceOverRunningCache() }
        }
    }

    // MARK: - Private — Deduplication

    private func shouldAnnounce(message: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = timeProvider()
        if let lastTime = recentAnnouncements[message],
           now.timeIntervalSince(lastTime) < deduplicationInterval {
            return false
        }
        recentAnnouncements[message] = now
        recentAnnouncements = recentAnnouncements.filter { _, time in
            now.timeIntervalSince(time) < deduplicationInterval
        }
        return true
    }

    // MARK: - Private — Progress Helpers

    private func progressPercent(_ progress: Double) -> Int {
        let clamped = max(0.0, min(1.0, progress))
        return Int((clamped * 100.0).rounded(.down))
    }

    private func progressBucket(for percent: Int) -> Int {
        guard percent > 0 else { return 0 }
        return (percent / progressStep) * progressStep
    }

    private func shouldAnnounceProgress(identifier: String, bucket: Int) -> Bool {
        guard bucket > 0 else { return false }
        lock.lock()
        defer { lock.unlock() }
        let lastBucket = lastProgressBucketByKey[identifier] ?? -progressStep
        guard bucket > lastBucket else { return false }
        lastProgressBucketByKey[identifier] = bucket
        return true
    }
}

// MARK: - Scheduling

/// Runs the announcement center's delayed work on the main actor. Injected so
/// tests can step the queue without real timers.
protocol AnnouncementScheduling: Sendable {
    typealias Cancel = @Sendable () -> Void

    @discardableResult
    func schedule(after delay: TimeInterval, _ work: @escaping @MainActor @Sendable () -> Void) -> Cancel
}

/// Production scheduler: the main dispatch queue.
struct MainQueueAnnouncementScheduler: AnnouncementScheduling {
    @discardableResult
    func schedule(after delay: TimeInterval, _ work: @escaping @MainActor @Sendable () -> Void) -> Cancel {
        let item = DispatchWorkItem {
            // Only ever run from the main queue below.
            MainActor.assumeIsolated { work() }
        }
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        } else {
            DispatchQueue.main.async(execute: item)
        }
        let box = WorkItemBox(item)
        return { box.cancel() }
    }

    private final class WorkItemBox: @unchecked Sendable {
        // DispatchWorkItem.cancel() is thread-safe.
        private let item: DispatchWorkItem
        init(_ item: DispatchWorkItem) { self.item = item }
        func cancel() { item.cancel() }
    }
}

// MARK: - LockedFlag

/// Minimal lock-protected `Bool`, readable/writable from any thread. Backs the
/// off-main VoiceOver-running cache in `TPPAccessibilityAnnouncementCenter`.
/// Mirrors the `AccountBoolFlag` lock-backed-`Bool` precedent.
private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(initialValue: Bool) { self.value = initialValue }

    func get() -> Bool { lock.withLock { value } }
    func set(_ newValue: Bool) { lock.withLock { value = newValue } }
}
