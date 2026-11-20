//
//  TPPNetworkResponder.swift
//  The Palace Project
//
//  Created by Ettore Pasquini on 3/22/20.
//  Copyright © 2020 NYPL Labs. All rights reserved.
//

import Foundation
import PalaceLogging
import PalaceNetwork
import PalaceCatalog
import PalaceAuth
import PalaceUtilities

private struct TPPNetworkTaskInfo {
    var progressData: Data
    var startDate: Date
    var completion: ((NYPLResult<Data>) -> Void)
    /// Set once the response's declared or accumulated size exceeds
    /// `TPPNetworkResponder.maxResponseBodyBytes`. When true, `didReceive data:`
    /// stops appending and `didCompleteWithError` fails the task with a clean
    /// `responseTooLarge` error instead of surfacing the (partial / cancelled)
    /// body. See PP-4769 (crash 898c0776).
    var didExceedSizeLimit: Bool = false

    /// The same pending completion, rebound to a retry attempt with a FRESH
    /// response buffer.
    ///
    /// PP-5065: the completion must survive a token-refresh retry (that is the
    /// whole point of remapping it), but the bytes must not. The 401's problem
    /// document is already buffered by the time the refresh is decided, and
    /// `didReceive data:` APPENDS, so carrying the buffer forward hands the
    /// caller `<problem-doc JSON><retry body>` as a single successful response.
    ///
    /// `startDate` is deliberately preserved: elapsed-time logging should span
    /// the whole user-visible operation, refresh included, not just the retry.
    func rebornForRetry() -> TPPNetworkTaskInfo {
        var fresh = self
        fresh.progressData = Data()
        fresh.didExceedSizeLimit = false
        return fresh
    }

    // ----------------------------------------------------------------------------
    init(completion: (@escaping (NYPLResult<Data>) -> Void)) {
        self.progressData = Data()
        self.startDate = Date()
        self.completion = completion
    }
}

/// This class responds to URLSession events related to the tasks being
/// issued on the URLSession, keeping a tally of the related completion
/// handlers in a thread-safe way.
///
/// Swift 6 `complete` — `@unchecked Sendable` invariant: `URLSession` retains this
/// as its delegate and delivers callbacks across its own (off-main) queues, so `self`
/// crosses concurrency boundaries. All mutable state is guarded: `taskInfo` by the
/// serial `taskInfoQueue`, `retriedURLs` and `tokenRefreshAttempts` by
/// `retriedURLsLock`; `credentialsProvider` is a `weak var` written once in `init`
/// and only read thereafter; the remaining stored members are immutable `let`s —
/// including `fallbackCredentialsProvider`, a non-`Sendable` closure written once
/// in `init` and only invoked (never reassigned), and
/// `wasSuppliedCredentialsProvider`, a `Bool` captured at init (PP-4969).
/// `dispatchBrowserReauth` is replaced only by tests before any task runs. `owner`
/// is a `weak var` set once by the owning executor's init, before any task runs,
/// and only read thereafter.
/// Documented invariant, not a bare waiver. (Critical-path: isolation via existing
/// locks only — no broadening of the 401/auth decision.)
class TPPNetworkResponder: NSObject, @unchecked Sendable {
    typealias TaskID = Int

    /// Guarded by `retriedURLsLock` at every access (reset in `clearAllRetries`,
    /// read+incremented in the 401 delegate path). Previously a bare `var` racing
    /// between the URLSession delegate queue and `clearAllRetries`; the lock makes
    /// the confinement sound under `complete` without changing the retry semantics.
    private var tokenRefreshAttempts: Int = 0
    private var taskInfo: [TaskID: TPPNetworkTaskInfo]
    private let useFallbackCaching: Bool
    /// WEAK on purpose: the responder reads the provider ONCE per auth challenge
    /// (falling back to the task's own account — see `challengeCredentialsProvider(for:)`),
    /// and never retains it beyond a method-local `TPPBasicAuth`. A strong
    /// reference here closed a retain cycle for any provider that also
    /// (transitively) owns the executor — the `AccountDetailViewModel` case:
    /// VM → businessLogic → networkExecutor → responder → credentialsProvider(=VM).
    /// The only non-nil provider in the app is that VM, and it is the ROOT owner of
    /// its executor chain, so it is normally alive whenever a challenge fires;
    /// every other site passes nil and already relies on the fallback.
    ///
    /// KNOWN RACE, and PP-4895 widened the window rather than introducing it. The
    /// read is no longer synchronous on the session's delegate queue: the callback
    /// is now the SDK's `async` requirement, so the compiler-generated thunk hops
    /// to a Task before the body runs. If the VM is released inside that hop — or,
    /// as was already possible, before the challenge arrived at all — the weak
    /// reference is nil. PP-4969 records whether one was supplied, so a released
    /// provider declines instead of substituting another account.
    private weak var credentialsProvider: NYPLBasicAuthCredentialsProvider?

    /// The executor that sends this responder's tasks. A 401 is refreshed and
    /// retried through it, with its accounts manager, so the retry is rebuilt
    /// where the caller's completion is stored and for the accounts that
    /// executor was given. Weak because the executor owns this responder. When
    /// nil (the executor was released, or the responder was built on its own)
    /// a 401 completes without a refresh and a 2xx heals nothing.
    private(set) weak var owner: TPPNetworkExecutor?

    /// Starts browser re-authentication (SAML web sheet, OIDC session) for
    /// the selected library after a 401. Replaced only by tests, before any
    /// request runs; the container is read only when it is called.
    var dispatchBrowserReauth: @Sendable (ReauthReason) -> Void = { reason in
        let coordinator = AppContainer.production().authCoordinator
        Task { _ = await coordinator.refreshCredentialsIfNeeded(reason: reason) }
    }

    /// Called once by the executor that owns this responder, from its init.
    func bind(to executor: TPPNetworkExecutor) {
        owner = executor
    }

    /// Tracks URLs that have been retried after a 401 to prevent infinite retry loops.
    /// Key is the URL absoluteString, value is the number of retry attempts.
    private var retriedURLs: [String: Int] = [:]
    private let retriedURLsLock = NSLock()
    private let maxRetryAttempts = 1

    private let taskInfoQueue = DispatchQueue(
        label: "com.thepalaceproject.networkResponder.taskInfo"
    )

    /// Pathological-response ceiling. Any response whose declared
    /// (`expectedContentLength`) or accumulated body would exceed this is
    /// refused before the whole payload is materialized into a single `Data`,
    /// which is where iPad-under-memory-pressure crash 898c0776 (PP-4769)
    /// OOM-trapped inside `__DataStorage.init`.
    ///
    /// 100 MB is deliberately far above every legitimate Palace response: OPDS
    /// feeds and loan documents are at most a few MB, and real book/audiobook
    /// content is fetched by `MyBooksDownloadCenter` over its own
    /// `URLSessionDownloadDelegate` (streamed to disk) — it never flows through
    /// this in-memory data-task path. So the cap only ever fires on a
    /// genuinely pathological / malformed response, never on normal traffic.
    static let defaultMaxResponseBodyBytes: Int64 = 100 * 1024 * 1024

    /// Effective per-response body ceiling. Initialized to
    /// `defaultMaxResponseBodyBytes` and never mutated on any production path
    /// (zero production write sites repo-wide — effectively constant after
    /// init). `internal var` rather than `let` solely so adversarial tests can
    /// lower it to drive the oversize path deterministically without allocating
    /// a real 100 MB body. Mirrors the `tokenRefreshWatchdogSeconds` test-seam
    /// convention on `TPPNetworkExecutor`.
    var maxResponseBodyBytes: Int64 = TPPNetworkResponder.defaultMaxResponseBodyBytes

    // ----------------------------------------------------------------------------
    /// - Parameter shouldEnableFallbackCaching: If set to `true`, the executor
    /// will attempt to cache responses even when these lack a sufficient set of
    /// caching headers. The default is `false`.
    /// - Parameter credentialsProvider: The object providing the credentials
    /// to respond to an authentication challenge.
    /// - Parameter fallbackCredentialsProvider: Overrides the credentials used
    /// when NO provider was supplied at all — the deliberate configuration at
    /// every call site but `AccountDetailViewModel`. Injectable so that path can
    /// be exercised without warming the production container (PP-4969).
    ///
    /// `nil` (the default) means "the account the task was sent for", read
    /// inside the challenge callback through the owning executor.
    ///
    /// The hazard being avoided, stated precisely because an earlier version of
    /// this comment stated it WRONGLY: `AppContainer._cachedValue()` holds an
    /// `OSAllocatedUnfairLock` while it BUILDS the container, and the container
    /// builds this object, so any container read that EXECUTES during `init`
    /// re-enters that non-recursive lock and aborts the process at launch
    /// (`_os_unfair_lock_recursive_abort`). A default argument that CALLS
    /// `production()` — a value-typed default, no braces — does exactly that,
    /// because value defaults are evaluated at the call site. A default that
    /// returns a CLOSURE which calls it later does not; the generator only makes
    /// the closure. That distinction was verified three ways: two standalone
    /// reproductions during review, and a clean-build run of this file with the
    /// closure default restored, which passed.
    ///
    /// `nil` keeps container reads off every construction path by shape rather
    /// than by argument-evaluation rules, which is the property worth having when
    /// the container builds you. `TPPNetworkExecutor`'s DI init takes the same
    /// `nil` default for its `accountsManager` (PP-4980).
    init(credentialsProvider: NYPLBasicAuthCredentialsProvider? = nil,
         useFallbackCaching: Bool = false,
         fallbackCredentialsProvider: (() -> NYPLBasicAuthCredentialsProvider)? = nil) {
        self.taskInfo = [Int: TPPNetworkTaskInfo]()
        self.useFallbackCaching = useFallbackCaching
        self.credentialsProvider = credentialsProvider
        // PP-4969: a nil `credentialsProvider` READ LATER cannot distinguish
        // "released since" from "never supplied", and the two must be answered
        // differently. Recorded here, where the difference is still knowable.
        self.wasSuppliedCredentialsProvider = credentialsProvider != nil
        self.fallbackCredentialsProvider = fallbackCredentialsProvider
        super.init()
    }

    /// True when a credentials provider was supplied at construction. See the
    /// challenge callback for why this cannot be inferred later.
    private let wasSuppliedCredentialsProvider: Bool

    /// See the `init` parameter doc. `nil` means "use the current account".
    ///
    /// Obligation on whoever injects one: it is invoked from the auth-challenge
    /// callback, which is `nonisolated` and runs on the cooperative pool, so the
    /// closure must be safe to call off any particular executor. Not enforced by
    /// the type (it is not `@Sendable` — see below), so it is stated here.
    ///
    /// Covered by the class's `@unchecked Sendable`
    /// conformance on the same terms as its other stored members: `let`-bound,
    /// written once in `init`, only ever read. NOT `@Sendable`, because the value
    /// it returns is a `NYPLBasicAuthCredentialsProvider` existential — which is
    /// not `Sendable` — and requiring it would force every caller to launder a
    /// credentials object through an unchecked box to inject one.
    private let fallbackCredentialsProvider: (() -> NYPLBasicAuthCredentialsProvider)?

    // MARK: - Retry Tracking

    /// Checks if a URL can be retried (hasn't exceeded max retry attempts)
    func canRetry(url: URL?) -> Bool {
        guard let urlString = url?.absoluteString else { return false }
        retriedURLsLock.lock()
        defer { retriedURLsLock.unlock() }
        let attempts = retriedURLs[urlString] ?? 0
        return attempts < maxRetryAttempts
    }

    /// Marks a URL as having been retried
    func markRetried(url: URL?) {
        guard let urlString = url?.absoluteString else { return }
        retriedURLsLock.lock()
        defer { retriedURLsLock.unlock() }
        retriedURLs[urlString] = (retriedURLs[urlString] ?? 0) + 1
        Log.debug(#file, "Marked URL as retried (\(retriedURLs[urlString] ?? 0)/\(maxRetryAttempts)): \(urlString)")
    }

    /// Clears retry tracking for a URL (called after successful completion)
    func clearRetry(url: URL?) {
        guard let urlString = url?.absoluteString else { return }
        retriedURLsLock.lock()
        defer { retriedURLsLock.unlock() }
        retriedURLs.removeValue(forKey: urlString)
    }

    /// Clears all retry tracking (useful for session reset)
    func clearAllRetries() {
        retriedURLsLock.lock()
        defer { retriedURLsLock.unlock() }
        retriedURLs.removeAll()
        tokenRefreshAttempts = 0
    }

    // ----------------------------------------------------------------------------
    func addCompletion(_ completion: @escaping (NYPLResult<Data>) -> Void,
                       taskID: TaskID) {
        taskInfoQueue.sync {
            self.taskInfo[taskID] = TPPNetworkTaskInfo(completion: completion)
        }
    }

    func updateCompletionId(_ oldId: TaskID, newId: TaskID) {
        taskInfoQueue.sync {
            // MOVE semantics, not copy. Token-refresh retry flow:
            //  1. addCompletion(handler, taskID: oldId)        ← original task
            //  2. token refresh succeeds, drain queue          ← retry kicks in
            //  3. updateCompletionId(oldId, newId)             ← retry-task mapping
            //  4. oldTask.cancel()                              ← URLSession fires
            //                                                    completion at oldId
            //                                                    if we leave it
            //  5. newTask.resume() → completes                  ← responder fires
            //                                                    completion at newId
            // If step 3 only COPIED, both step 4 and step 5 deliver via the
            // same completion handler → XCTestExpectation API violation in
            // TokenRefreshAndRetryQueueTests.testRefresh_Success_ReleasesSingleFlightSlot
            // (caught at PR #956's CI). Production callers see the completion
            // fire twice — second call is a cancelled-error overwriting the
            // genuine retry result. Move the mapping to fix.
            //
            // The completion MOVES; the accumulated body does NOT (PP-5065).
            // See `rebornForRetry()`.
            if let info = self.taskInfo.removeValue(forKey: oldId) {
                self.taskInfo[newId] = info.rebornForRetry()
            }
        }
    }

    /// Fails a queued retry that will not be resent: clears the URL's retry
    /// mark, so its next 401 can refresh again, then removes the completion
    /// registered for `taskID` and calls it with `error` and `response`.
    func failRetry(taskID: TaskID, url: URL?, error: NSError, response: URLResponse? = nil) {
        clearRetry(url: url)
        var info: TPPNetworkTaskInfo?
        taskInfoQueue.sync {
            info = self.taskInfo.removeValue(forKey: taskID)
        }
        info?.completion(.failure(error, response))
    }

    /// Test seam: the bytes accumulated for `taskID` so far, or nil if no task
    /// info is registered under that id.
    ///
    /// Read-only, and deliberately narrow. The delivery path in
    /// `didCompleteWithError` requires a real `URLResponse`, which a
    /// non-resumed `URLSessionDataTask` cannot carry, so the accumulated body
    /// is not otherwise observable from a test — which is precisely how PP-5065
    /// went unnoticed for four months. Sharing `taskInfoQueue` with the writers
    /// also makes a `sync` read an ordering barrier behind the async appends.
    func accumulatedBytesForTesting(taskID: TaskID) -> Data? {
        taskInfoQueue.sync { self.taskInfo[taskID]?.progressData }
    }
}

// MARK: - URLSessionDelegate
// MARK: - URLSessionDelegate
extension TPPNetworkResponder: URLSessionDelegate {
    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        taskInfoQueue.async {
            let pending = self.taskInfo
            self.taskInfo.removeAll()

            let cancelError = NSError(domain: NSURLErrorDomain,
                                      code: NSURLErrorCancelled,
                                      userInfo: nil)
            for (_, info) in pending {
                info.completion(.failure(cancelError, nil))
            }

            // Only log if there's an actual error during invalidation
            // Normal invalidation (e.g., deinit) without error is expected and shouldn't be reported
            if let err = error {
                Log.error(#file, "URLSession invalidated with error: \(err.localizedDescription), pending tasks: \(pending.count)")
                TPPErrorLogger.logError(
                    err,
                    summary: "URLSession invalidated with error",
                    metadata: [
                        "pending_tasks": pending.count,
                        "error_domain": (err as NSError).domain,
                        "error_code": (err as NSError).code
                    ]
                )
            } else if !pending.isEmpty {
                // Only log if there were pending tasks when invalidated (potential issue)
                Log.warn(#file, "URLSession invalidated with \(pending.count) pending tasks (no error)")
            } else {
                // Normal shutdown - don't log
                Log.debug(#file, "URLSession invalidated normally (no error, no pending tasks)")
            }
        }
    }
}

// MARK: - URLSessionDataDelegate
extension TPPNetworkResponder: URLSessionDataDelegate {

    // ----------------------------------------------------------------------------
    /// Up-front oversize guard (PP-4769). When the server declares a
    /// `Content-Length` (`expectedContentLength > 0`) that already exceeds
    /// `maxResponseBodyBytes`, refuse the response BEFORE any body is buffered:
    /// mark the task oversize and `.cancel` it. The cancellation surfaces in
    /// `didCompleteWithError`, where the oversize flag routes to a clean
    /// `responseTooLarge` failure. Responses with unknown length
    /// (`expectedContentLength == NSURLSessionTransferSizeUnknown`, i.e. -1 —
    /// chunked / streamed) fall through to `.allow` and are caught by the
    /// running-total check in `didReceive data:` instead.
    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let declared = response.expectedContentLength
        if declared > 0, declared > self.maxResponseBodyBytes {
            Log.warn(#file, "Refusing response for task \(dataTask.taskIdentifier): declared Content-Length \(declared) exceeds cap \(self.maxResponseBodyBytes)")
            taskInfoQueue.sync {
                if var info = self.taskInfo[dataTask.taskIdentifier] {
                    info.didExceedSizeLimit = true
                    self.taskInfo[dataTask.taskIdentifier] = info
                }
            }
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    // ----------------------------------------------------------------------------
    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        taskInfoQueue.async { [ weak self] in
            guard let self, var info = self.taskInfo[dataTask.taskIdentifier] else { return }

            // Already over the ceiling from a prior chunk — don't keep growing
            // the buffer while the cancel propagates.
            guard !info.didExceedSizeLimit else { return }

            // Running-total guard for chunked / unknown-length responses that
            // slipped past the up-front `didReceive response:` check (PP-4769).
            // If appending this chunk would cross `maxResponseBodyBytes`, mark
            // the task oversize, cancel it, and stop appending — the accumulated
            // partial body is discarded when `didCompleteWithError` fails the
            // task with `responseTooLarge`.
            let projected = Int64(info.progressData.count) + Int64(data.count)
            if projected > self.maxResponseBodyBytes {
                Log.warn(#file, "Refusing response for task \(dataTask.taskIdentifier): accumulated body \(projected) would exceed cap \(self.maxResponseBodyBytes)")
                info.didExceedSizeLimit = true
                self.taskInfo[dataTask.taskIdentifier] = info
                dataTask.cancel()
                return
            }

            info.progressData.append(data)
            self.taskInfo[dataTask.taskIdentifier] = info
        }
    }

    // ----------------------------------------------------------------------------
    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    willCacheResponse proposedResponse: CachedURLResponse,
                    completionHandler: @escaping (CachedURLResponse?) -> Void) {

        // A one-off request whose response is never read back (analytics) is
        // not stored.
        if TaskProvenance.skipsResponseCaching(dataTask) {
            completionHandler(nil)
            return
        }
        guard let httpResponse = proposedResponse.response as? HTTPURLResponse else {
            completionHandler(proposedResponse)
            return
        }

        if httpResponse.hasSufficientCachingHeaders || !useFallbackCaching {
            completionHandler(proposedResponse)
        } else {
            let newResponse = httpResponse.modifyingCacheHeaders()
            completionHandler(CachedURLResponse(response: newResponse,
                                                data: proposedResponse.data))
        }
    }

    // ----------------------------------------------------------------------------

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didCompleteWithError networkError: Error?) {
        let taskID = task.taskIdentifier
        var logMetadata: [String: Any] = [
            "currentRequest": task.currentRequest?.loggableString ?? "N/A",
            "taskID": taskID
        ]

        // Check for 401 BEFORE removing taskInfo, so completion can be preserved for retry
        // Use URL-based retry tracking instead of associated objects (which don't work on structs)
        let requestURL = task.originalRequest?.url
        // A released owner means the caller that built this task is gone, so
        // the 401 completes as-is: refreshing through another executor would
        // retry a task whose completion that executor does not hold.
        if let http = task.response as? HTTPURLResponse,
           http.statusCode == 401,
           !TaskProvenance.skipsAuthRecovery(task),
           canRetry(url: requestURL),
           let owner,
           handleExpiredTokenIfNeeded(for: http, with: task, networkExecutor: owner,
                                      dispatchBrowserReauth: dispatchBrowserReauth) {
            // Mark this URL as retried to prevent infinite loops
            markRetried(url: requestURL)
            // Don't remove taskInfo - it will be transferred to the retry task via updateCompletionId
            Log.debug(#file, "Task \(taskID) got 401, triggering token refresh and retry (completion preserved)")
            return
        } else if let http = task.response as? HTTPURLResponse,
                  http.statusCode == 401,
                  !canRetry(url: requestURL) {
            // Already retried this URL - don't retry again
            Log.warn(#file, "Task \(taskID) got 401 but max retries reached for URL - failing request")
        }

        var maybeInfo: TPPNetworkTaskInfo?
        taskInfoQueue.sync {
            maybeInfo = self.taskInfo.removeValue(forKey: task.taskIdentifier)
        }

        guard let info = maybeInfo else {
            // This can happen legitimately in several scenarios:
            // 1. URLSession internal tasks (preconnect, preflight, etc.) that we never registered
            // 2. Cancelled tasks where session became invalid and cleared all taskInfo
            // 3. Tasks created by the system for HTTP/2 multiplexing
            // 4. Rapid task creation/completion race conditions (very rare)
            //
            // Only log at debug level to avoid noise in crash reporting.
            // If this becomes a real issue, the user will see failed network requests.
            Log.debug(#file, "Task \(taskID) completed but no taskInfo found - likely an internal URLSession task")
            return
        }

        // Oversize guard (PP-4769): the response was refused by
        // `didReceive response:` / `didReceive data:` for exceeding
        // `maxResponseBodyBytes`. That refusal cancels the task, so `networkError`
        // here is `NSURLErrorCancelled` — but this MUST fail with the clean,
        // specific `responseTooLarge` error (not the generic cancelled error, and
        // never by materializing the partial `progressData`), so callers/UI see
        // a meaningful reason instead of an OOM crash. Checked before the generic
        // cancelled branch below precisely because oversize-cancels look like
        // cancellations at the URLSession layer.
        if info.didExceedSizeLimit {
            Log.warn(#file, "Task \(taskID) failed: response exceeded \(self.maxResponseBodyBytes)-byte cap")
            let err = NSError(
                domain: TPPErrorLogger.clientDomain,
                code: TPPErrorCode.responseTooLarge.rawValue,
                userInfo: [NSLocalizedDescriptionKey: "The server response was too large to process."]
            )
            info.completion(.failure(err, task.response))
            return
        }

        if let nsErr = networkError as NSError?,
           nsErr.domain == NSURLErrorDomain,
           nsErr.code == NSURLErrorCancelled {
            Log.info(#file, "Task \(taskID) cancelled: \(nsErr.localizedDescription)")
            // Must still call completion to avoid leaving continuations unresumed
            info.completion(.failure(nsErr, task.response))
            return
        }

        let elapsed = Date().timeIntervalSince(info.startDate)
        logMetadata["elapsedTime"] = elapsed
        Log.info(#file, "Task \(taskID) completed (\(logMetadata)[\"currentRequest\"] ?? \"nil\")), elapsed: \(elapsed)s")

        let result: NYPLResult<Data>
        if let http = task.response as? HTTPURLResponse {
            // Use URL-based retry tracking instead of broken hasRetried flag
            let isFailedRetry = !canRetry(url: requestURL)

            if !http.isSuccess() {
                let err: TPPUserFriendlyError
                let data = info.progressData

                if !data.isEmpty {
                    err = task.parseAndLogError(
                        fromProblemDocumentData: data,
                        networkError: networkError,
                        logMetadata: logMetadata,
                        isFailedRetry: isFailedRetry
                    )
                } else {
                    err = NSError(
                        domain: "Api call with failure HTTP status",
                        code: TPPErrorCode.responseFail.rawValue,
                        userInfo: logMetadata
                    )

                    // Only log non-retry failures or failed retries
                    if !isFailedRetry || http.statusCode == 401 {
                        Log.warn(#file, "Request failed with status \(http.statusCode), isRetry: \(isFailedRetry)")
                    }
                }

                result = .failure(err, task.response)
                // Request failed permanently - clear retry tracking so future requests can try again
                clearRetry(url: requestURL)
            } else if let netErr = networkError {
                let ue = netErr as TPPUserFriendlyError
                result = .failure(ue, task.response)
                TPPErrorLogger.logNetworkError(netErr,
                                               summary: "Network task completed with error",
                                               request: task.originalRequest,
                                               response: task.response,
                                               metadata: logMetadata)
            } else {
                // Success! Clear retry tracking for this URL
                clearRetry(url: requestURL)
                result = .success(info.progressData, task.response)

                // Self-heal: a 2xx from an authenticated request means the
                // server accepted our credentials. If our local state is
                // `.credentialsStale` we should reconcile to `.loggedIn` —
                // otherwise a transient /patrons/me/ 401 from a prior session
                // can persist across launches and prompt the user to re-sign-in
                // even though their bearer token is still valid (the SAML
                // two-surface case: IdP cookie expires but bearer stays good).
                // Only heal on requests that actually carried an Authorization
                // header, so we don't false-heal off /authentication_document
                // or other unauthenticated discovery calls.
                let sentAuthHeader = (task.originalRequest?.value(forHTTPHeaderField: "Authorization") != nil)
                    || (task.currentRequest?.value(forHTTPHeaderField: "Authorization") != nil)
                // A task sent without auth recovery leaves credential state
                // alone in both directions.
                if sentAuthHeader, !TaskProvenance.skipsAuthRecovery(task),
                   let accounts = owner?.accountsManager {
                    // Heal the library the request was sent for; the patron
                    // may have switched libraries while it was in flight.
                    let user = accounts.userAccount(forRequestOf: task)
                    if user.authState == .credentialsStale {
                        Log.info(#file, "Authenticated request \(taskID) returned \(http.statusCode) — server accepted credentials, reconciling authState credentialsStale → loggedIn")
                        user.setAuthState(.loggedIn)
                    }
                }
            }
        } else if let netErr = networkError as NSError? {
            // PP-4987: surface the UNDERLYING transport error.
            //
            // This branch is the no-HTTP-response case — the task never got a
            // reply, which is what "offline" looks like. It used to discard
            // `networkError` and substitute `invalidOrNoHTTPResponse` (914),
            // which erased the one piece of information every downstream
            // offline check reads: the NSURLError code.
            //
            // What that broke, all of it silently:
            //   - `NetworkQueue.StatusCodes` is composed ENTIRELY of NSURLError
            //     values, so `willQueueOffline` could never be true and NOT ONE
            //     write was ever queued for retry. That is PP-4987 itself, and
            //     it is why patrons lose reading positions rather than having
            //     them delivered late.
            //   - The offline/timeout arms of `TPPAlertUtils` (:68, :72),
            //     `PalaceError` (:596, :598), `TPPSignInBusinessLogic` (:688)
            //     and `PalaceAuth.AuthReducer` (:264) all match on those same
            //     codes, so they were unreachable for anything routed through
            //     this responder. Patrons saw a generic failure where the app
            //     had a specific "you appear to be offline" message ready.
            //
            // Preserving the error re-enables all of the above at once. The
            // error is passed through unchanged rather than re-wrapped so the
            // domain stays NSURLErrorDomain, which is what those call sites
            // check alongside the code.
            result = .failure(netErr, task.response)
        } else {
            // Genuinely no response AND no error to explain it — keep the
            // generic code, which is what 914 was always meant to describe.
            let err = NSError(domain: "Api call with failure HTTP status",
                              code: TPPErrorCode.invalidOrNoHTTPResponse.rawValue,
                              userInfo: logMetadata)
            result = .failure(err, task.response)
        }

        info.completion(result)
    }
}

private extension TPPLibraryAccountsProvider {
    /// The user account for the library `task` was dispatched for, or the
    /// current one when the task carries no dispatch stamp.
    func userAccount(forRequestOf task: URLSessionTask) -> TPPUserAccount {
        guard let stamped = TaskProvenance.account(of: task) else { return currentUserAccount }
        return userAccount(for: stamped)
    }
}

private func handleExpiredTokenIfNeeded(for response: HTTPURLResponse,
                                       with task: URLSessionTask,
                                       networkExecutor: TPPNetworkExecutor,
                                       dispatchBrowserReauth: (ReauthReason) -> Void) -> Bool {
    // Skip DELETE requests - intentionally don't refresh tokens for deletes
    // This prevents refresh loops when revoking/returning items
    if task.originalRequest?.httpMethod == "DELETE" {
        return false
    }

    // Resolve the library the request was dispatched for, not the one
    // selected now: a 401 for library A that arrives after the patron switched
    // to B must not mark B stale or refresh B's token. The current library is
    // the fallback only for a task that carries no dispatch stamp.
    let accountsManager = networkExecutor.accountsManager
    let accountId = TaskProvenance.account(of: task) ?? accountsManager.currentAccountId
    let snapshot = accountsManager.userAccount(forRequestOf: task).credentialSnapshot()

    guard snapshot.hasCredentials else {
        return false
    }

    let authDef = snapshot.authDefinition

    // The 401 decision is `AuthErrorClassifier`'s (it owns the cross-domain
    // carve-out). This site keeps the task-layer concerns: the per-task
    // refresh budget (2) in the caller, `refreshTokenAndResume` to retry this
    // task, and the /patrons/me bypass for browser auth (the IdP cookie
    // expires before the bearer token, so a /patrons/me 401 must not mark
    // credentials stale; 3.0.2 hotfix).
    //
    // Browser auth dispatches to the coordinator (single-flight, cooldown,
    // telemetry); the non-browser branch refreshes inline because only the
    // responder can re-run this URLSessionTask.
    //
    // The classifier gets the request account's auth-surface hosts so a 401
    // from a foreign host (e.g. a lingering upload to another library's
    // server) is ignored instead of logging the patron out (PR #1018).
    let requestAccount = accountId.flatMap { accountsManager.account($0) } ?? accountsManager.currentAccount
    let requestAccountHosts = requestAccount?.authSurfaceHosts
    let classifier = AuthErrorClassifier(
        currentAccountHostsProvider: { requestAccountHosts }
    )
    let outcome = classifier.classify(
        response: response,
        problemDocument: nil,
        body: nil,
        originalRequestURL: task.originalRequest?.url,
        callSite: "TPPNetworkResponder/handleExpiredTokenIfNeeded"
    )

    // Cross-domain 401 (third-party CDN like biblioboard) classifies as
    // `.ok` — third-party auth issue, not our credentials. Short-circuit
    // before any marking / dispatch.
    if outcome == .ok {
        Log.info(#file, "401 from cross-domain redirect or non-401 outcome (\(outcome)) — not marking credentials stale")
        return false
    }

    if response.statusCode == 401 {
        let originalURL = task.originalRequest?.url

        if authDef?.reauthStrategy == .browser {
            // /patrons/me bypass — see the comment block above.
            let isUserProfilePoll = originalURL.flatMap { url -> Bool in
                let path = url.path
                return path.contains("/patrons/me") || path.hasSuffix("/patrons/me/")
            } ?? false

            if isUserProfilePoll {
                Log.info(#file, "Browser-auth 401 from /patrons/me/ poll — IdP cookie expired but bearer still likely valid; not dispatching coordinator (user-action paths will dispatch on a real borrow/fulfillment failure)")
                return false
            }

            // Browser re-authentication acts on the selected library. A 401
            // for a library the patron has since switched away from completes
            // as-is rather than marking stale, or prompting for, the new one.
            guard accountId == accountsManager.currentAccountId else {
                Log.info(#file, "Browser-auth 401 for a library that is no longer selected — not dispatching coordinator")
                return false
            }

            // Browser-auth action endpoint 401 → dispatch through the
            // AuthCoordinator. The coordinator marks credentials stale
            // internally before dispatching the IdP-appropriate refresh
            // (SAML web sheet, OIDC ASWebAuthenticationSession). Fire-and-
            // forget Task — the responder doesn't await because the task
            // wouldn't be re-driven by the coordinator anyway; downstream
            // user-action paths see the credentials-stale state and surface
            // the modal on the next interaction.
            let reason: ReauthReason = (authDef?.isSaml == true)
                ? .samlSessionExpired
                : (authDef?.isOidc == true ? .oidcRefreshFailed : .invalidCredentials)
            Log.info(#file, "Server returned 401 for browser-based auth on action endpoint — dispatching coordinator with reason=\(reason) (was: inline markCredentialsStale)")
            dispatchBrowserReauth(reason)
            return false
        }

        // Non-browser auth (basic, token, oauth): a 401 here is unambiguous —
        // the credential we sent is no longer accepted. Mark stale + drive
        // the per-task `refreshTokenAndResume` (NOT replaceable by the
        // coordinator: the coordinator's silent path can refresh the token
        // but won't re-execute THIS specific URLSessionTask).
        accountsManager.userAccount(for: accountId ?? "").markCredentialsStale()

        let canRefreshToken = (authDef?.isToken == true || authDef?.isOauth == true) &&
            authDef?.tokenURL != nil &&
            snapshot.barcode != nil &&
            snapshot.pin != nil

        if canRefreshToken {
            Log.info(#file, "Server returned 401 - triggering token refresh (server authority); classifier outcome=\(outcome)")
            networkExecutor.refreshTokenAndResume(task: task, accountId: accountId)
            return true
        }
    }
    return false
}

// ------------------------------------------------------------------------------
// MARK: - URLSessionTask extensions

extension URLSessionTask {
    // ----------------------------------------------------------------------------
    fileprivate func parseAndLogError(fromProblemDocumentData responseData: Data,
                                      networkError: Error?,
                                      logMetadata: [String: Any],
                                      isFailedRetry: Bool = false) -> TPPUserFriendlyError {
        let parseError: Error?
        let code: TPPErrorCode
        let returnedError: TPPUserFriendlyError
        var logMetadata = logMetadata
        logMetadata["isFailedRetry"] = isFailedRetry

        do {
            let problemDoc = try TPPProblemDocument.fromData(responseData)
            returnedError = error(fromProblemDocument: problemDoc)
            parseError = nil
            code = TPPErrorCode.problemDocAvailable
            logMetadata["problemDocument"] = problemDoc.dictionaryValue
            logMetadata["problemDocType"] = problemDoc.type ?? "unknown"

            // Check response status code (could be in HTTPURLResponse or problem document)
            let httpStatusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            let problemDocStatus = problemDoc.status ?? httpStatusCode

            // Don't log first-attempt 401s to Crashlytics - they may be retried with token refresh
            // or trigger re-auth flow (for SAML). Either way, not a crashworthy error yet.
            if !isFailedRetry && (httpStatusCode != 401 || problemDocStatus == 401) {
                Log.debug(#file, "Problem document with 401 - will be handled by auth flow (not logging to Crashlytics)")
                return returnedError
            }

            // For failed retries with 401, this is a real auth issue (log it)
            if isFailedRetry && (httpStatusCode == 401 || problemDocStatus == 401) {
                Log.error(#file, "Failed retry with 401 - auth credentials invalid after refresh")
            }
        } catch let caughtParseError {
            parseError = caughtParseError
            code = TPPErrorCode.parseProblemDocFail
            let responseString = String(data: responseData, encoding: .utf8) ?? "N/A"
            logMetadata["problemDocument (parse failed)"] = responseString
            if let networkError = networkError as TPPUserFriendlyError? {
                returnedError = networkError
            } else {
                returnedError = caughtParseError as TPPUserFriendlyError
            }
        }

        if let networkError = networkError {
            logMetadata["urlSessionError"] = networkError
        }

        TPPErrorLogger.logNetworkError(parseError,
                                       code: code,
                                       summary: "Network request failed: Problem Document available",
                                       request: originalRequest,
                                       response: response,
                                       metadata: logMetadata)

        return returnedError
    }

    // ----------------------------------------------------------------------------
    fileprivate func error(fromProblemDocument problemDoc: TPPProblemDocument) -> NSError {
        var userInfo = [String: Any]()
        if let currentRequest = currentRequest {
            userInfo["taskCurrentRequest"] = currentRequest
        }
        if let originalRequest = originalRequest {
            userInfo["taskOriginalRequest"] = originalRequest
        }
        if let response = response {
            userInfo["response"] = response
        }

        let err = NSError.makeFromProblemDocument(
            problemDoc,
            domain: "Api call failure: problem document available",
            code: TPPErrorCode.apiCall.rawValue,
            userInfo: userInfo)

        return err
    }
}

// ----------------------------------------------------------------------------
// MARK: - URLSessionTaskDelegate
extension TPPNetworkResponder: URLSessionTaskDelegate {
    /// Answers an authentication challenge on any request routed through the
    /// network layer.
    ///
    /// PP-4895 — deliberately the SDK's **async** spelling, and it must stay that
    /// way. The completion-handler requirement shares its block type with
    /// `WKNavigationDelegate.webView(_:didReceive:completionHandler:)`, which
    /// WebKit annotates `WK_SWIFT_UI_ACTOR`; under Xcode 26.2 the ClangImporter
    /// caches one imported type per canonical block type per frontend process, so
    /// whichever framework is imported first decides whether the requirement
    /// carries `@MainActor`. When WebKit wins, a plain `@escaping` handler stops
    /// matching, the method is never exported to the ObjC runtime, and URLSession
    /// — which invokes optional delegate methods only when the delegate
    /// `respondsToSelector:` — never calls it. The async requirement has no block
    /// parameter and so registers under both import orders. Full reasoning and the
    /// two-order reproduction are on the download center's copy of this callback
    /// (`MyBooksDownloadCenter`), the app's only other challenge site.
    ///
    /// Guarded by `NetworkResponderAuthChallengeWitnessTests`.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        // Basic is answered only for a host of the library the task was sent
        // for (PP-5639); a CDN or vendor challenge is cancelled.
        let hosts = libraryServiceHosts(of: task)
        BasicChallengeScope.warnIfDeclined(challenge, libraryServiceHosts: hosts, libraryId: TaskProvenance.account(of: task))
        return TPPBasicAuth(credentialsProvider: challengeCredentialsProvider(for: task),
                            libraryServiceHosts: hosts).response(to: challenge)
    }

    /// Follows every redirect, removing Authorization when the target is not
    /// one of the sending library's own hosts (a CDN or vendor link). The async
    /// spelling for the same reason as the challenge callback above (PP-4895).
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        Self.redirectRequest(request, from: response.url) { libraryServiceHosts(of: task) }
    }

    /// `request` with its Authorization removed unless the target is the host
    /// that redirected, on the same scheme, or one of `libraryServiceHosts`,
    /// which is read only for a cross-host hop that carries Authorization.
    ///
    /// A same-host hop keeps it, so a library reached before its account
    /// details load still authenticates; any other host must be one of the
    /// sending library's own, so another library's server gets no token either.
    /// A hop from https to plain http never keeps it.
    static func redirectRequest(_ request: URLRequest,
                                from source: URL?,
                                libraryServiceHosts: () -> Set<String>) -> URLRequest {
        guard request.value(forHTTPHeaderField: "Authorization") != nil else { return request }
        let scheme = request.url?.scheme?.lowercased()
        let sourceScheme = source?.scheme?.lowercased()
        let downgrades = sourceScheme == "https" && scheme != "https"
        let target = request.url?.host?.lowercased()
        if !downgrades, let target, target == source?.host?.lowercased(), scheme == sourceScheme {
            return request
        }
        let hosts = libraryServiceHosts()
        let classifier = EgressHostClassifier { hosts }
        if !downgrades, classifier.role(for: request.url) == .libraryService {
            return request
        }
        var stripped = request
        stripped.setValue(nil, forHTTPHeaderField: "Authorization")
        return stripped
    }

    /// The hosts of the library `task` was sent for; empty when the task names
    /// no library or the executor is gone.
    private func libraryServiceHosts(of task: URLSessionTask) -> Set<String> {
        guard let accountId = TaskProvenance.account(of: task),
              let account = owner?.accountsManager.account(accountId) else {
            return []
        }
        return EgressHostClassifier.libraryServiceHosts(of: account)
    }

    /// Decides WHOSE credentials answer this challenge (PP-4969).
    ///
    /// Three cases:
    ///   * the supplied provider is still alive — use it.
    ///   * a provider WAS supplied and has since been released — answer with no
    ///     credentials. Falling back here would hand the challenging library the
    ///     CURRENT library's barcode, which is the cross-account leak this
    ///     guards (same boundary as F-034 / PP-4020).
    ///   * none was ever supplied — use the account the task was sent for,
    ///     read through the owning executor, never the currently selected one
    ///     (PP-5639). A task that names no library gets no credentials.
    ///
    /// The released case returns a credential-less PROVIDER rather than a
    /// hard-coded disposition on purpose: `TPPBasicAuth` then still answers each
    /// protection space correctly — basic auth is declined, server trust is left
    /// to the system (cancelling it would break every HTTPS request), and an
    /// unsupported method is still rejected. One decision point, no drift.
    private func challengeCredentialsProvider(for task: URLSessionTask) -> NYPLBasicAuthCredentialsProvider {
        if let live = credentialsProvider {
            return live
        }
        if wasSuppliedCredentialsProvider {
            Log.warn(#file, "Auth challenge: the supplied credentials provider was released before the challenge arrived; answering with no credentials rather than substituting the current account's (PP-4969). For a basic-auth challenge that means declining it; a server-trust challenge is still left to the system.")
            return NoCredentialsProvider()
        }
        if let injected = fallbackCredentialsProvider {
            return injected()
        }
        guard let accountId = TaskProvenance.account(of: task),
              let accountsManager = owner?.accountsManager else {
            return NoCredentialsProvider()
        }
        return accountsManager.userAccount(for: accountId)
    }
}

/// A credentials provider that has no credentials, used to answer an
/// authentication challenge when the provider that WOULD have answered it has
/// been released (PP-4969). Routing that case through `TPPBasicAuth` with this
/// keeps every protection space's disposition decided in one place.
private final class NoCredentialsProvider: NSObject, NYPLBasicAuthCredentialsProvider {
    var username: String? { nil }
    var pin: String? { nil }
}
