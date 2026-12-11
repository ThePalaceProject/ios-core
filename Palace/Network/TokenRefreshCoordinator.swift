//
//  TokenRefreshCoordinator.swift
//  Palace
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import Foundation

/// Actor that serializes access to the token refresh state and retry queue.
actor TokenRefreshCoordinator {
    var isRefreshing = false
    /// A queued retry, and the fallback account to rebuild it with when the task
    /// itself carries no dispatch-time stamp.
    ///
    /// The account must travel with the task. Requests for different libraries
    /// share this one queue — a task enqueued because a refresh for library A
    /// was already in flight sits next to A's own task — and by the time the
    /// queue drains, the patron may have switched libraries. Rebuilding from
    /// whatever account is current at drain time sends one library's
    /// credentials to another library's server.
    struct QueuedRetry {
        let task: URLSessionTask
        /// FALLBACK ONLY. The account resolved when the refresh was triggered,
        /// which for a caller passing no `accountId` is simply the current
        /// library. The load-bearing value is the dispatch-time stamp read from
        /// the task itself (`TaskProvenance`); this is what the rebuild uses when
        /// a task carries no stamp, which today means download-center tasks.
        let accountIdAtRefreshStart: String?
    }
    var retryQueue: [QueuedRetry] = []
    /// Count of underlying token-refresh attempts that actually took the
    /// single-flight slot (i.e. transitioned `isRefreshing` from false to true).
    /// Read-only; test-observable via `TPPNetworkExecutor.refreshAttemptCount`.
    private(set) var refreshAttemptCount: Int = 0

    /// Monotonic id of the current single-flight refresh, bumped each time the
    /// slot is claimed. Lets a watchdog scheduled for one refresh tell whether
    /// the slot it is policing is still the same one — vs. already completed
    /// and re-claimed by a newer refresh, which it must not disturb.
    private(set) var refreshGeneration: Int = 0

    func setRefreshing(_ value: Bool) {
        if value && !isRefreshing {
            refreshAttemptCount += 1
            refreshGeneration += 1
        }
        isRefreshing = value
    }

    /// Atomically attempts to claim the single-flight refresh slot.
    /// Returns `true` if the caller now owns the in-flight refresh, `false`
    /// if another caller already holds it. This collapses the previous
    /// check-then-act pattern into a single actor-hop so two concurrent
    /// 401s can never both proceed past the guard.
    func tryClaimRefreshSlot() -> Bool {
        guard !isRefreshing else { return false }
        isRefreshing = true
        refreshAttemptCount += 1
        refreshGeneration += 1
        return true
    }

    func currentGeneration() -> Int { refreshGeneration }

    /// Watchdog escape hatch. If the slot is STILL held by the same refresh
    /// generation — i.e. the refresh never completed and never called
    /// `setRefreshing(false)` — force-release it and return the stranded retry
    /// queue so the caller can fail those requests. Returns `nil` when the
    /// refresh already completed normally or a newer one is in progress, in
    /// which case the watchdog must not interfere.
    func forceReleaseIfStuck(generation: Int) -> [QueuedRetry]? {
        guard isRefreshing, refreshGeneration == generation else { return nil }
        isRefreshing = false
        let stranded = retryQueue
        retryQueue.removeAll()
        return stranded
    }

    func resetRefreshAttemptCount() {
        refreshAttemptCount = 0
    }

    func appendToRetryQueue(_ task: URLSessionTask, accountIdAtRefreshStart: String?) {
        retryQueue.append(QueuedRetry(task: task,
                                      accountIdAtRefreshStart: accountIdAtRefreshStart))
    }

    /// Ends the refresh: releases the slot and returns its queue in one step,
    /// so a 401 arriving afterwards claims a new refresh instead of queuing
    /// behind one that has finished. Nil when `generation` no longer owns the
    /// slot: a token request can outlive the watchdog (it retries a timeout),
    /// and by then the slot and queue belong to the refresh that claimed next.
    func finish(ownedBy generation: Int) -> [QueuedRetry]? {
        guard isRefreshing, refreshGeneration == generation else { return nil }
        isRefreshing = false
        let entries = retryQueue
        retryQueue.removeAll()
        return entries
    }

    /// Releases the slot only if `generation` still holds it, so a refresh
    /// finishing after the watchdog cannot free a newer refresh's slot.
    func releaseSlot(ownedBy generation: Int) {
        guard refreshGeneration == generation else { return }
        isRefreshing = false
    }

    // Each token request is a sign-in against the library's catalog system.
    // A refused barcode and PIN are not sent again until they change, a
    // token request succeeds, or the refusal expires (a library server that
    // was down may have refused good credentials); after a server error the
    // next one waits.

    /// Why a refresh is not sent.
    enum Hold {
        case refused
        case paused
    }

    /// The refused barcode and PIN, per account, as a hash, and when the
    /// refusal expires.
    private var refusedCredentials: [String: (credentials: Int, until: Date)] = [:]
    /// Until when token requests wait after a server error, per account.
    private var pausedUntil: [String: Date] = [:]
    /// The failure that started each account's pause.
    private var pauseCauses: [String: NSError] = [:]

    func hold(account: String, credentials: Int, now: Date) -> Hold? {
        if let refusal = refusedCredentials[account], refusal.credentials == credentials, now < refusal.until {
            return .refused
        }
        if let until = pausedUntil[account], now < until { return .paused }
        return nil
    }

    func recordRefusal(account: String, credentials: Int, until: Date) {
        refusedCredentials[account] = (credentials, until)
    }

    func recordFailure(account: String, until: Date, cause: NSError? = nil) {
        pausedUntil[account] = until
        pauseCauses[account] = cause
    }

    /// The failure that started the account's current pause, if it recorded one.
    func pauseCause(account: String) -> NSError? {
        pauseCauses[account]
    }

    /// Whether these credentials were refused before, expired or not. A retry
    /// after the expiry that is refused again opens no sheet: the patron
    /// already saw one, and a sign-in the patron asks for still prompts.
    func hasRefused(account: String, credentials: Int) -> Bool {
        refusedCredentials[account]?.credentials == credentials
    }

    func recordSuccess(account: String) {
        refusedCredentials[account] = nil
        pausedUntil[account] = nil
        pauseCauses[account] = nil
    }
}
