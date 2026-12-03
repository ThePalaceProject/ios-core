//
//  TPPNetworkExecutor.swift
//  The Palace Project
//
//  Created by Ettore Pasquini on 3/19/20.
//  Copyright © 2020 NYPL Labs. All rights reserved.
//

import Foundation
import PalaceLogging
import PalaceNetwork
// `@preconcurrency`: PalaceAuth's `TokenResponse` (an `@objcMembers` class) is not
// Sendable-audited and crosses the `@Sendable` token-refresh Task in
// `refreshTokenAndResume` via the `Result<TokenResponse, Error>` continuation.
// Honest ceiling until PalaceAuth annotates `TokenResponse: Sendable`; recorded in
// RIPPLES.md as the preferred upstream fix.
@preconcurrency import PalaceAuth

/// Carries a result across the async path's single continuation.
///
/// `NYPLResult` holds a `URLResponse?` and an existential `TPPUserFriendlyError`,
/// neither `Sendable`, so it cannot cross a continuation boundary unaided.
/// Confining that one unsafe claim here is the point: it is what lets every
/// caller `await` a request with no carrier and no hop of its own, which is the
/// debt the async path exists to retire. Safe because the box resumes exactly
/// once and the value is read on the awaiting actor, never concurrently.
struct SendableNetworkResult: @unchecked Sendable {
    let result: NYPLResult<Data>
}

enum NYPLResult<SuccessInfo> {
    case success(SuccessInfo, URLResponse?)
    case failure(TPPUserFriendlyError, URLResponse?)
}

/// Provenance travelling with a `URLSessionTask`, for facts the task's own
/// request cannot answer later.
///
/// PP-4986: when a 401 queues a request for retry, the rebuild needs the account
/// the request was ORIGINALLY dispatched for. Resolving it at retry time — or
/// even at 401 time — reads whichever library is selected then, which is the
/// leak: a patron who switched libraries mid-download had the new library's
/// bearer sent to the old library's server.
///
/// `taskDescription` is an app-owned `String?` that never reaches the wire and
/// survives the task, which is exactly the right carrier. It is a SHARED field
/// though — `DownloadTaskPersistence.adoptableTask` has already earmarked it for
/// a book id — so this encodes `key=value;` pairs rather than claiming the whole
/// string, and a future book-id key can be added without disturbing this one.
enum TaskProvenance {
    /// CONSTRAINT: values must not contain `;` or `=`. Nothing escapes them, so a
    /// value carrying either is silently truncated or dropped on the next parse.
    /// Account ids are UUID URNs and cannot; a future co-tenant key must check.
    private static let accountKey = "acct"
    /// The executor whose session created the task; see
    /// `TPPNetworkExecutor.sentOnOwnSession(_:)`.
    static let sessionKey = "sess"
    /// Shared by a request and the retries it moves to after a token refresh,
    /// so delivering the request's completion releases all of them from the
    /// active-tasks store.
    static let registrationKey = "reg"
    /// Present when a 401 must complete as a plain failure: no stale marking,
    /// token refresh, retry or browser re-authentication.
    private static let noAuthRecoveryKey = "noauth"

    static func disableAuthRecovery(on task: URLSessionTask) {
        set("1", forKey: noAuthRecoveryKey, on: task)
    }

    static func skipsAuthRecovery(_ task: URLSessionTask) -> Bool {
        value(forKey: noAuthRecoveryKey, of: task) != nil
    }

    /// Present when the response is never read back, so it is not stored in
    /// the URL cache. Separate from `noAuthRecoveryKey`: the catalog preload
    /// skips auth recovery but its response is worth caching.
    private static let noCacheKey = "nocache"

    static func disableResponseCaching(on task: URLSessionTask) {
        set("1", forKey: noCacheKey, on: task)
    }

    static func skipsResponseCaching(_ task: URLSessionTask) -> Bool {
        value(forKey: noCacheKey, of: task) != nil
    }

    static func setAccount(_ accountId: String?, on task: URLSessionTask) {
        guard let accountId, !accountId.isEmpty else { return }
        var fields = parse(task.taskDescription)
        fields[accountKey] = accountId
        task.taskDescription = encode(fields)
    }

    static func account(of task: URLSessionTask) -> String? {
        parse(task.taskDescription)[accountKey]
    }

    /// Whether the download's starting library held credentials when it
    /// started; see `BackgroundDownloadHandler.startingLibraryKeepsDownload`.
    private static let startedWithCredentialsKey = "cred"

    static func setStartedWithCredentials(_ held: Bool?, on task: URLSessionTask) {
        guard let held else { return }
        set(held ? "1" : "0", forKey: startedWithCredentialsKey, on: task)
    }

    static func startedWithCredentials(of task: URLSessionTask) -> Bool? {
        switch value(forKey: startedWithCredentialsKey, of: task) {
        case "1": return true
        case "0": return false
        default: return nil
        }
    }

    /// The co-tenant entry point. `DownloadTaskPersistence` instructs a future
    /// book-id author to add their key *through here* rather than assigning
    /// `taskDescription` directly — but that instruction was unfollowable until
    /// this existed, and the erasure it warns about was therefore untestable.
    static func set(_ value: String?, forKey key: String, on task: URLSessionTask) {
        guard let value, !value.isEmpty, !key.isEmpty else { return }
        var fields = parse(task.taskDescription)
        fields[key] = value
        task.taskDescription = encode(fields)
    }

    static func value(forKey key: String, of task: URLSessionTask) -> String? {
        parse(task.taskDescription)[key]
    }

    private static func encode(_ fields: [String: String]) -> String {
        fields.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: ";")
    }

    private static func parse(_ description: String?) -> [String: String] {
        guard let description, !description.isEmpty else { return [:] }
        var out: [String: String] = [:]
        for pair in description.split(separator: ";") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            out[String(parts[0])] = String(parts[1])
        }
        return out
    }
}

/// Actor that serializes access to the token refresh state and retry queue.
private actor TokenRefreshCoordinator {
    var isRefreshing = false
    /// A queued retry, and the fallback account to rebuild it with when the task
    /// itself carries no dispatch-time stamp.
    ///
    /// The account must travel with the task. Requests for different libraries
    /// share this one queue — a task enqueued because a refresh for library A
    /// was already in flight sits next to A's own task — and by the time the
    /// queue drains, the patron may have switched libraries. Rebuilding from
    /// whatever account is current at drain time sends one library's
    /// credentials to another library's server (PP-4986).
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
}

/// Carries a non-`Sendable` completion closure across a `@Sendable` `Task`
/// boundary (the token-refresh continuations in `refreshTokenAndResume` and
/// `executeTokenRefresh`). Each boxed completion is invoked at most once, and the
/// producing method serializes its use, so `@unchecked Sendable` is sound. This is
/// the isolation-preserving alternative to marking the public completion parameters
/// `@Sendable`, which would ripple onto every caller. Mirrors `ImageCompletionBox`.
private final class CompletionBox<T>: @unchecked Sendable {
    let call: (T) -> Void
    init(_ call: @escaping (T) -> Void) { self.call = call }
}

/// Carries a non-`Sendable` token-refresh `Result` across the `@Sendable` `Task`
/// boundary inside `refreshTokenAndResume`. The `Result<TokenResponse, Error>`
/// value is produced on the refresh completion callback and consumed exactly once
/// inside the follow-up `Task`, so single-ownership handoff makes `@unchecked
/// Sendable` sound — the honest alternative to marking the completion `@Sendable`
/// (which would ripple onto the public `executeTokenRefresh` signature) or waiting
/// on `TokenResponse: Sendable` from PalaceAuth. Mirrors `CompletionBox`.
private final class CompletionResultBox: @unchecked Sendable {
    let result: Result<TokenResponse, Error>
    init(_ result: Result<TokenResponse, Error>) { self.result = result }
}

/// Carries a `refreshToken(accountId:)` outcome across its checked
/// continuation. `NYPLResult<Data>` holds an `Error` existential and a
/// `URLResponse?`, so it is not `Sendable`.
///
/// - Sendable invariant: `value` is set once at init and read once by the
///   awaiting caller. `CancellableContinuationBox` resumes exactly once, so
///   there is no concurrent access.
struct RefreshOutcomeBox: @unchecked Sendable {
    let value: NYPLResult<Data>
    init(_ value: NYPLResult<Data>) { self.value = value }
}

/// `@unchecked Sendable`: lets the executor satisfy the now-`Sendable`
/// `NetworkClient` boundary (`URLSessionNetworkClient` holds one) and be captured
/// across concurrency domains as it already is in production. The conformance is
/// honest, not a blanket silence — every stored property is immutable-after-init
/// or independently synchronized:
///   • `transport` / `responder` — `let`; the executor's own thread-safe
///     `URLSession` and its delegate. Each executor refreshes and retries its
///     own requests through them, so several executors can coexist.
///   • `sessionTaskTag` — `let`, set at init.
///   • `tokenCoordinator` — a `private actor` (its `isRefreshing`/`retryQueue`
///     state is actor-isolated).
///   • `_accountsManager` — `var`, but assigned ONLY in the DI initializers
///     (never mutated after construction; nil otherwise → lazy production read).
///   • `tokenRefreshWatchdogSeconds` — `var` with ZERO mutation sites repo-wide;
///     effectively constant after init.
///   • `presentSignInAfterRefusedRefresh` — `var`, replaced only by tests before
///     any refresh starts; production never writes it.
/// NOT `final`: three PalaceTests mocks subclass this for stubbing
/// (SpyAudiobookNetworkExecutor, MockNetworkExecutorForSync, RecordingExecutorMock).
/// They add only test-only or lock-guarded state, so they don't defeat the
/// assertion; `final` would break the test-target build.
@objc class TPPNetworkExecutor: NSObject, @unchecked Sendable {
    let transport: NetworkTransport
    /// Stamped on every request this executor sends; see `makeSessionDataTask(with:)`.
    let clientIdentity: ClientIdentity
    private let tokenCoordinator = TokenRefreshCoordinator()
    /// Marks the tasks this executor's session creates. See `sentOnOwnSession(_:)`.
    let sessionTaskTag = UUID().uuidString

    /// Ceiling on a single token refresh before the watchdog force-releases a
    /// wedged slot. Set comfortably above the shared session's resource
    /// timeout (60s) so it only ever fires on a genuine wedge, never on a
    /// slow-but-progressing refresh. Overridable so tests can drive it fast.
    static let defaultTokenRefreshWatchdogSeconds: TimeInterval = 75
    var tokenRefreshWatchdogSeconds: TimeInterval = TPPNetworkExecutor.defaultTokenRefreshWatchdogSeconds

    /// Shows the sign-in sheet after the token endpoint refuses the stored
    /// credentials. Replaceable so tests can observe whether it ran; the
    /// container is read only when it is called, never during init.
    var presentSignInAfterRefusedRefresh: @MainActor () -> Void = {
        AppContainer.production().signInModalSheetPresenter
            .presentSignInModalForCurrentAccount(completion: nil)
    }

    // `internal` (default) rather than `private` so adversarial tests can
    // wire a completion onto a synthetic task before invoking
    // `refreshTokenAndResume(task:)`. The responder is otherwise only ever
    // touched by the executor itself; production callers must keep going
    // through the executor's higher-level GET / PUT / POST / DELETE surface.
    let responder: TPPNetworkResponder
    private var _accountsManager: TPPLibraryAccountsProvider?
    var accountsManager: TPPLibraryAccountsProvider {
        _accountsManager ?? AppContainer.production().accountsManager
    }

    init(credentialsProvider: NYPLBasicAuthCredentialsProvider? = nil,
         cachingStrategy: NYPLCachingStrategy,
         delegateQueue: OperationQueue? = nil,
         clientIdentity: ClientIdentity = .app) {
        self.clientIdentity = clientIdentity
        self.responder = TPPNetworkResponder(credentialsProvider: credentialsProvider,
                                             useFallbackCaching: cachingStrategy == .fallback)
        self.transport = NetworkTransport(delegate: self.responder,
                                          cachingStrategy: cachingStrategy,
                                          requestTimeout: TPPNetworkExecutor.defaultRequestTimeout,
                                          delegateQueue: delegateQueue)
        // accountsManager is lazy — accessed on first use, not during init
        // This avoids circular singleton deadlock: TPPNetworkExecutor ↔ AccountsManager
        super.init()
        responder.bind(to: self)
    }

    /// Test-friendly initializer allowing a custom URLSessionConfiguration (e.g., with custom URLProtocol classes)
    init(credentialsProvider: NYPLBasicAuthCredentialsProvider? = nil,
         cachingStrategy: NYPLCachingStrategy,
         sessionConfiguration: URLSessionConfiguration,
         delegateQueue: OperationQueue? = nil,
         clientIdentity: ClientIdentity = .app) {
        self.clientIdentity = clientIdentity
        self.responder = TPPNetworkResponder(credentialsProvider: credentialsProvider,
                                             useFallbackCaching: cachingStrategy == .fallback)
        self.transport = NetworkTransport(delegate: self.responder,
                                          sessionConfiguration: sessionConfiguration,
                                          delegateQueue: delegateQueue,
                                          cachingStrategy: cachingStrategy,
                                          requestTimeout: TPPNetworkExecutor.defaultRequestTimeout)
        // accountsManager is lazy — avoids circular init deadlock
        super.init()
        responder.bind(to: self)
    }

    /// DI-friendly initializer for testing. A `nil` `accountsManager` resolves
    /// the container's manager on first use: `AppContainer` builds the shared
    /// executor while it holds its build lock, so a container read in this
    /// init would re-enter that lock and abort the launch (PP-4980).
    init(credentialsProvider: NYPLBasicAuthCredentialsProvider? = nil,
         cachingStrategy: NYPLCachingStrategy,
         accountsManager: TPPLibraryAccountsProvider? = nil,
         delegateQueue: OperationQueue? = nil,
         clientIdentity: ClientIdentity = .app) {
        self.clientIdentity = clientIdentity
        self.responder = TPPNetworkResponder(credentialsProvider: credentialsProvider,
                                             useFallbackCaching: cachingStrategy == .fallback)
        self.transport = NetworkTransport(delegate: self.responder,
                                          cachingStrategy: cachingStrategy,
                                          requestTimeout: TPPNetworkExecutor.defaultRequestTimeout,
                                          delegateQueue: delegateQueue)
        self._accountsManager = accountsManager
        super.init()
        responder.bind(to: self)
    }

    /// Full-DI initializer used by adversarial tests that need BOTH a custom
    /// `URLSessionConfiguration` (for `URLProtocol`-based stubbing) and an
    /// injected `TPPLibraryAccountsProvider` (so the executor's per-account
    /// credential reads target a test-controlled mock instead of
    /// `AppContainer.production().accountsManager`). No production caller
    /// needs both seams at once; this exists for token-refresh / retry-queue
    /// coverage where the executor's token-refresh code path reads from
    /// `self.accountsManager` and writes via `setAuthToken` on the resolved
    /// `TPPUserAccount`. See `TokenRefreshAndRetryQueueTests` for the
    /// motivating scenarios.
    init(credentialsProvider: NYPLBasicAuthCredentialsProvider? = nil,
         cachingStrategy: NYPLCachingStrategy,
         sessionConfiguration: URLSessionConfiguration,
         accountsManager: TPPLibraryAccountsProvider,
         delegateQueue: OperationQueue? = nil,
         clientIdentity: ClientIdentity = .app) {
        self.clientIdentity = clientIdentity
        self.responder = TPPNetworkResponder(credentialsProvider: credentialsProvider,
                                             useFallbackCaching: cachingStrategy == .fallback)
        self.transport = NetworkTransport(delegate: self.responder,
                                          sessionConfiguration: sessionConfiguration,
                                          delegateQueue: delegateQueue,
                                          cachingStrategy: cachingStrategy,
                                          requestTimeout: TPPNetworkExecutor.defaultRequestTimeout)
        self._accountsManager = accountsManager
        super.init()
        responder.bind(to: self)
    }

    #if DEBUG
    /// Recreate the underlying URLSession so it picks up any newly-registered
    /// URLProtocol classes (e.g. MockBackendURLProtocol). Delegates to the
    /// transport.
    func recreateSession() {
        transport.recreateSession()
        Log.info(#file, "TPPNetworkExecutor: session recreated for mock backend")
    }
    #endif

    /// Number of underlying token-refresh attempts that have taken the
    /// single-flight slot since process start (or last reset). Concurrent
    /// 401s that coalesce behind an in-flight refresh do NOT increment this.
    /// Exposed for adversarial tests; safe to read from any context.
    var refreshAttemptCount: Int {
        get async { await tokenCoordinator.refreshAttemptCount }
    }

    /// Test-only: resets the refresh-attempt counter to zero. Does not affect
    /// in-flight refresh state.
    func resetRefreshAttemptCount() async {
        await tokenCoordinator.resetRefreshAttemptCount()
    }

    /// Self-healing guard against a wedged token refresh.
    ///
    /// If a refresh ever fails to call `setRefreshing(false)` (e.g. its
    /// completion never fires, or `self` deallocates before the completion
    /// runs), `isRefreshing` would stay `true` forever — and because every
    /// later token-authed request coalesces behind the in-flight refresh, they
    /// would all queue and hang until the app is force-quit. That matches the
    /// "main catalog hangs across library switches until restart" report.
    ///
    /// This fires `tokenRefreshWatchdogSeconds` after the slot is claimed and,
    /// if the SAME refresh generation still holds it, force-releases the slot
    /// and fails the stranded queue so the system recovers on its own.
    private func scheduleTokenRefreshWatchdog(generation: Int) {
        let timeout = tokenRefreshWatchdogSeconds
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard let self else { return }
            guard let stranded = await self.tokenCoordinator.forceReleaseIfStuck(generation: generation) else {
                return // refresh completed normally, or a newer one took over
            }
            Log.error(#file, "Token refresh watchdog fired after \(timeout)s — force-releasing wedged refresh (generation \(generation)); failing \(stranded.count) stranded request(s)")
            let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut,
                                userInfo: [NSLocalizedDescriptionKey: "Token refresh did not finish"])
            stranded.forEach { self.failQueuedRetry($0.task, error: error) }
        }
    }

    /// Test windows into the token-refresh coordinator so the watchdog
    /// contract can be locked deterministically, without real timing. Plain
    /// `internal` (matching the existing `refreshAttemptCount` accessor
    /// convention) rather than a `#if DEBUG` block the blast-radius gate flags.
    var isTokenRefreshingForTesting: Bool {
        get async { await tokenCoordinator.isRefreshing }
    }
    func claimTokenRefreshSlotForTesting() async -> Bool {
        await tokenCoordinator.tryClaimRefreshSlot()
    }
    func currentTokenRefreshGenerationForTesting() async -> Int {
        await tokenCoordinator.currentGeneration()
    }
    func pendingTokenRetryCountForTesting() async -> Int {
        await tokenCoordinator.retryQueue.count
    }
    func appendTokenRetryForTesting(_ task: URLSessionTask,
                                    accountIdAtRefreshStart: String? = nil) async {
        await tokenCoordinator.appendToRetryQueue(
            task, accountIdAtRefreshStart: accountIdAtRefreshStart)
    }
    func setTokenRefreshingForTesting(_ value: Bool) async {
        await tokenCoordinator.setRefreshing(value)
    }
    func forceReleaseStuckTokenRefreshForTesting(generation: Int) async -> [URLSessionTask]? {
        // Existing watchdog tests assert on the stranded TASKS; the account
        // each carried is not part of that contract, so unwrap rather than
        // widen the seam and ripple into them.
        await tokenCoordinator.forceReleaseIfStuck(generation: generation)?.map(\.task)
    }

    func GET(_ reqURL: URL,
             useTokenIfAvailable: Bool = true,
             completion: @escaping (_ result: NYPLResult<Data>) -> Void) {
        let req = request(for: reqURL, useTokenIfAvailable: useTokenIfAvailable)
        _ = executeRequest(req, enableTokenRefresh: useTokenIfAvailable, completion: completion)
    }

    /// Cancels all active tasks that are not related to audiobook streaming.
    /// Called during account switches to prevent requests from completing with
    /// the wrong account's credentials. Synchronous on purpose — see
    /// `ActiveTasksStore` doc-comment.
    @objc func cancelNonEssentialTasks() {
        transport.cancelNonEssentialTasks()
    }

    /// Number of in-flight tasks the transport currently holds — i.e. tasks
    /// in `.running` or `.suspended` URLSessionTask state. Read-only
    /// observation surface for tests that need to verify
    /// `cancelNonEssentialTasks` actually drops the live count. Production
    /// callers must not use this for control flow; the transport's task
    /// registry is the source of truth.
    var liveTaskCount: Int {
        transport.activeTasksStore.liveTaskCount
    }

    /// Number of tasks the executor has ever handed to the transport.
    /// Read-only observation surface for tests that assert a request was
    /// never created; a task resumed and cancelled at once may never reach
    /// its URLProtocol, so a protocol-side count cannot show that.
    var registeredTaskCount: Int {
        transport.activeTasksStore.registeredTaskCount
    }

    /// Number of tasks the transport still holds, in any state. Read-only
    /// observation surface for tests that assert completed tasks are released.
    var heldTaskCount: Int {
        transport.activeTasksStore.heldTaskCount
    }
}

// `executeTokenRefresh(username:password:tokenURL:accountId:completion:)`
// is defined further down on `TPPNetworkExecutor` (no `accountId` default
// parameter is needed for protocol witness selection at the test seam
// callers — see §10.2 of `docs/Testing/Test_Seams_Refactor_Plan.md`).
extension TPPNetworkExecutor: TokenRefreshing { }

extension TPPNetworkExecutor: TPPRequestExecuting {
    @discardableResult
    func executeRequest(_ req: URLRequest, enableTokenRefresh: Bool, completion: @escaping (_: NYPLResult<Data>) -> Void) -> URLSessionDataTask? {
        executeRequest(req, enableTokenRefresh: enableTokenRefresh, accountId: nil, completion: completion)
    }

    /// PP-4986: `accountId` names the library this request was BUILT for. nil
    /// means "the current one", which is what every caller meant before this
    /// existed — so the behaviour of the two-argument form is unchanged.
    func executeRequest(_ req: URLRequest,
                        enableTokenRefresh: Bool,
                        accountId requestedAccountId: String?,
                        completion: @escaping (_: NYPLResult<Data>) -> Void) -> URLSessionDataTask? {
        switch preflight(enableTokenRefresh: enableTokenRefresh,
                         accountId: requestedAccountId) {
        case .dispatch(let accountId):
            return performDataTask(with: req, accountId: accountId, completion: completion)

        case .refreshThenDispatch(let accountId):
            Log.info(#file, "Token near expiry - proactively refreshing before request")
            refreshTokenAndResume(task: nil, accountId: accountId, presentsSignInOnFailure: storedTokenHasExpired(for: accountId)) { [weak self] _ in
                guard let self else { return }
                _ = self.performDataTask(with: self.withCurrentBearer(req, accountId: accountId),
                                         accountId: accountId, completion: completion)
            }
            return nil
        }
    }

    /// What both request entry points must settle before dispatching: whose
    /// credentials apply, and whether the token needs refreshing first.
    ///
    /// Shared so the two cannot drift. They differ in how they carry the task
    /// — the callback form hands its `URLSessionDataTask` back to the caller,
    /// the async form keeps it in a box so the await stays cancellable — but
    /// not in when a refresh happens, and a request authenticating as the
    /// wrong library or skipping a refresh is a sign-in failure either way.
    private enum RequestPreflight {
        case dispatch(accountId: String?)
        case refreshThenDispatch(accountId: String?)
    }

    /// A refused early refresh asks the patron to sign in only when this is
    /// true. A token that is still valid goes out with the request, and if the
    /// server rejects it the 401 path refreshes and asks then. A library-server
    /// outage refuses the refresh while the current token still works, which
    /// opened a sheet for nothing.
    private func storedTokenHasExpired(for accountId: String?) -> Bool {
        let userAccount = accountId.flatMap { accountsManager.userAccount(for: $0) } ?? accountsManager.currentUserAccount
        return UserAccountAuthHelper.isTokenExpired(credentials: userAccount.credentials)
    }

    private func preflight(enableTokenRefresh: Bool,
                           accountId requestedAccountId: String?) -> RequestPreflight {
        // PP-4986: nil means the currently selected library, which is what
        // every caller meant before `accountId` existed.
        let accountId = requestedAccountId ?? accountsManager.currentAccountId
        let userAccount = accountId.flatMap { accountsManager.userAccount(for: $0) }
            ?? accountsManager.currentUserAccount

        // SAML auth uses cookies, not tokens - proceed directly
        if let authDefinition = userAccount.authDefinition, authDefinition.isSaml {
            return .dispatch(accountId: accountId)
        }

        // Proactive token refresh: if token will expire soon, refresh before the request
        if enableTokenRefresh,
           userAccount.authTokenNearExpiry,
           let authDef = userAccount.authDefinition,
           authDef.isToken || authDef.isOauth,
           authDef.tokenURL != nil {
            return .refreshThenDispatch(accountId: accountId)
        }

        return .dispatch(accountId: accountId)
    }

    /// Native async request. The only request entry point on
    /// `TPPRequestExecuting`, and the reason the completion forms were removed
    /// from it: a completion typed `(NYPLResult<Data>) -> Void` cannot say
    /// where it runs, so a closure formed in a `@MainActor` context inherits
    /// that isolation, type-checks, and is then invoked on a background queue
    /// — the PP-5299 crash class. A continuation resumes on the awaiting
    /// caller's actor, so there is nothing for a caller to remember.
    ///
    /// The account resolution, the SAML short-circuit and the near-expiry
    /// refresh are shared with the callback form through `preflight`, so the
    /// two entry points cannot disagree about which credentials apply. Only
    /// the task plumbing differs: the one continuation sits where the real
    /// boundary is — URLSession's callback — and `setTask` makes the await
    /// cancellable, which a wrapper over `executeRequest` could not be, since
    /// that form returns its task to its caller.
    ///
    /// Returns `NYPLResult` rather than throwing: the failure case carries the
    /// `URLResponse`, and sign-in reads problem documents off error responses.
    func execute(_ req: URLRequest,
                 enableTokenRefresh: Bool,
                 accountId requestedAccountId: String?) async -> NYPLResult<Data> {
        switch preflight(enableTokenRefresh: enableTokenRefresh,
                         accountId: requestedAccountId) {
        case .dispatch(let accountId):
            return await dataTask(req, accountId: accountId)

        case .refreshThenDispatch(let accountId):
            // Nobody is waiting on a refresh for a request already cancelled.
            guard !Task.isCancelled else { return Self.cancelledResult }
            Log.info(#file, "Token near expiry - proactively refreshing before request")
            // Boxed like the request below: a refresh callback firing twice
            // would otherwise trap on a double resume. A cancel ends this wait
            // without cancelling the refresh, which other requests share;
            // `dataTask` then sends nothing. `URLSessionNetworkClient` relies on
            // this to free catalog fetches cancelled mid-refresh.
            let refreshed = CancellableContinuationBox<Void>()
            _ = try? await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                    refreshed.install(c)
                    refreshTokenAndResume(task: nil, accountId: accountId, presentsSignInOnFailure: storedTokenHasExpired(for: accountId)) { _ in
                        refreshed.finish(.success(()))
                    }
                }
            } onCancel: {
                refreshed.cancel()
            }
            return await dataTask(withCurrentBearer(req, accountId: accountId), accountId: accountId)
        }
    }

    /// The single continuation in the async path: URLSession's completion is
    /// the boundary, so this is where bridging belongs.
    private func dataTask(_ req: URLRequest, accountId: String?) async -> NYPLResult<Data> {
        let box = CancellableContinuationBox<SendableNetworkResult>()
        let bridged: SendableNetworkResult? = try? await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.install(continuation)
                // Cancelled before dispatch, including during a refresh: the
                // cancellation handler settles the box, so send nothing.
                guard !Task.isCancelled else { return }
                let task = performDataTask(with: req, accountId: accountId) { result in
                    box.finish(.success(SendableNetworkResult(result: result)))
                }
                box.setTask(task)
            }
        } onCancel: {
            box.cancel()
        }
        return bridged?.result ?? Self.cancelledResult
    }

    /// What an `execute` await returns when its Task is cancelled.
    private static var cancelledResult: NYPLResult<Data> {
        .failure(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled), nil)
    }

    /// Sends `req` once for library `accountId` (nil: the selected one) with
    /// no proactive refresh, and a 401 completes as a failure without any
    /// credential recovery. For background requests nobody waits on, where a
    /// sign-in prompt or a stale mark would be out of place. `storesResponse:
    /// false` also keeps the response out of the URL cache.
    @discardableResult
    func executeWithoutAuthRecovery(_ req: URLRequest,
                                    accountId: String?,
                                    storesResponse: Bool = true,
                                    completion: @escaping (_: NYPLResult<Data>) -> Void) -> URLSessionDataTask {
        performDataTask(with: req,
                        accountId: accountId ?? accountsManager.currentAccountId,
                        recoversAuth: false,
                        storesResponse: storesResponse,
                        completion: completion)
    }

    private func performDataTask(with request: URLRequest,
                                 accountId: String?,
                                 recoversAuth: Bool = true,
                                 storesResponse: Bool = true,
                                 completion: @escaping (_: NYPLResult<Data>) -> Void) -> URLSessionDataTask {
        let task = makeSessionDataTask(with: request)
        if !recoversAuth {
            TaskProvenance.disableAuthRecovery(on: task)
        }
        if !storesResponse {
            TaskProvenance.disableResponseCaching(on: task)
        }
        // Stamp the account this task is being DISPATCHED for. Unlike
        // `currentAccountId` read later, this cannot drift under a library
        // switch — which is the whole defect (PP-4986).
        //
        // Scope, stated precisely because an earlier draft of this comment
        // asserted an invariant that does not hold: an entry point given no
        // `accountId` resolves the currently selected library and discards
        // whatever account the caller built the request for, so a request built
        // for a non-current library is stamped with the selected one.
        // `TPPSignInBusinessLogic.makeRequest` builds for an arbitrary library
        // on Settings sign-in and sign-out (`TPPSignInBusinessLogic.swift:433`;
        // `:1100` branches on whether that library is the selected one), as does
        // `NotificationService.deleteToken(for:)` — see the note below.
        //
        // Those sign-in paths now name their library: the protocol requirement
        // is `execute(_:enableTokenRefresh:accountId:)` and Settings sign-in
        // awaits it with `accountId: libraryAccountID`
        // (`TPPSignInBusinessLogic.swift:521`). `Account.getProfileDocument`
        // passes `accountId: self.uuid` through the same awaited `execute`
        // (`Account+profileDocument.swift:101`); it used this file's completion
        // form until PP-5301 converted it.
        //
        // Still not covered: `NotificationService.deleteToken(for:)`. It
        // dispatches through `addBearerAndExecute`, which takes no account and
        // calls the two-argument form, so naming the account at the caller
        // cannot reach it. It runs for arbitrary accounts and is wrong at
        // dispatch rather than only on retry, which makes it a wider
        // pre-existing defect than this comment's change addressed. Closing it
        // needs `accountId` on `addBearerAndExecute`.
        TaskProvenance.setAccount(accountId, on: task)
        // Release the task when its completion is delivered: on success,
        // failure, cancel, session invalidation, or after a 401 when the
        // retry it moved to finishes. Removed before the caller's completion
        // runs, so the caller observes the store already updated.
        let registration = UUID().uuidString
        TaskProvenance.set(registration, forKey: TaskProvenance.registrationKey, on: task)
        let activeTasks = transport.activeTasksStore
        responder.addCompletion({ result in
            activeTasks.removeAll {
                TaskProvenance.value(forKey: TaskProvenance.registrationKey, of: $0) == registration
            }
            completion(result)
        }, taskID: task.taskIdentifier)
        activeTasks.add(task)
        task.resume()
        return task
    }
}

extension TPPNetworkExecutor {
    private func createErrorForRetryFailure() -> NSError {
        return NSError(
            domain: TPPErrorLogger.clientDomain,
            code: TPPErrorCode.invalidCredentials.rawValue,
            userInfo: [NSLocalizedDescriptionKey: "Unauthorized HTTP after token refresh attempt"]
        )
    }
}

extension TPPNetworkExecutor {
    /// Bytes the response cache holds in memory now (PP-5509).
    var cacheMemoryUsage: Int {
        transport.cacheMemoryUsage
    }

    @objc func clearCache() {
        transport.clearCache()
    }
}

extension TPPNetworkExecutor {
    /// Legacy class-func bearer-auth applier. Resolves credentials through
    /// `AppContainer.production().accountsManager.currentUserAccount` — which
    /// re-reads the "current" account on every call. During a library swap
    /// mid-download that resolution can transiently point at the wrong
    /// account (the swap window), producing the spurious-login-modal class
    /// of bugs.
    ///
    /// **Prefer the instance overload `bearerAuthorized(request:accountId:)`
    /// for any new call site.** It uses the executor's injected
    /// `accountsManager` and an explicit captured `accountId`, deterministically
    /// closing the swap window.
    ///
    /// This static remains for legacy Objective-C / non-injected call sites
    /// where threading a captured accountId would require lifting a lot of
    /// upstream code. It is the **only** place in the file that resolves
    /// `currentUserAccount` — that invariant is asserted by
    /// `MyBooksDownloadCenterAccountIdThreadingTests`.
    @objc class func bearerAuthorized(request: URLRequest) -> URLRequest {
        var request = request
        let snapshot = AppContainer.production().accountsManager.currentUserAccount.credentialSnapshot()

        if let authToken = snapshot.authToken, !authToken.isEmpty {
            let tokenPrefix = String(authToken.prefix(8))
            Log.debug(#file, "Adding Bearer token (prefix: \(tokenPrefix)...) to request for \(request.url?.host ?? "unknown")")
            request.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        } else {
            Log.warn(#file, "No auth token available for request to \(request.url?.host ?? "unknown") - hasCredentials: \(snapshot.hasCredentials)")
            request.setValue("", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// Apply the bearer token for an explicit `accountId`, eliminating the
    /// transient `currentUserAccount` re-resolution window observed during
    /// library swaps mid-download. The resolved snapshot is taken against
    /// the executor's injected `accountsManager`, never through
    /// `AppContainer.production()` — that singleton read is reserved for
    /// the legacy no-arg overload above (the migration tail).
    ///
    /// Pass `nil` to fall back to the resolver — same behavior as the legacy
    /// `bearerAuthorized(request:)` class func, but routed through the
    /// instance so tests can substitute an injected `accountsManager`. Pass
    /// a real UUID captured at download START to pin credentials to the
    /// originally-selected account; downstream library swaps cannot affect
    /// the resulting Authorization header.
    @objc func bearerAuthorized(request: URLRequest, accountId: String?) -> URLRequest {
        var request = request
        // When `accountId` is non-nil, resolve directly against the
        // injected accountsManager. When nil, fall back to `currentAccountId`
        // — the legacy resolver path, but contained to this single instance
        // method so test executors can supply a fixed accountsManager.
        let resolvedId = accountId ?? accountsManager.currentAccountId ?? ""
        let snapshot = accountsManager.userAccount(for: resolvedId).credentialSnapshot()

        if let authToken = snapshot.authToken, !authToken.isEmpty {
            let tokenPrefix = String(authToken.prefix(8))
            Log.debug(#file, "Adding Bearer token (prefix: \(tokenPrefix)...) to request for \(request.url?.host ?? "unknown") (accountId: \(accountId ?? "<resolver-fallback>"))")
            request.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        } else {
            Log.warn(#file, "No auth token available for request to \(request.url?.host ?? "unknown") - hasCredentials: \(snapshot.hasCredentials), accountId: \(accountId ?? "<resolver-fallback>")")
            request.setValue("", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    @objc func download(_ reqURL: URL,
                        completion: @escaping (_ result: Data?, _ response: URLResponse?, _ error: Error?) -> Void) -> URLSessionDownloadTask {
        let req = request(for: reqURL)
        let completionWrapper: (_ result: NYPLResult<Data>) -> Void = { result in
            switch result {
            case let .success(data, response): completion(data, response, nil)
            case let .failure(error, response): completion(nil, response, error)
            }
        }

        let task = transport.urlSession.downloadTask(with: req)
        markSentOnOwnSession(task)
        // Fifth producer. It registers with the responder, so a 401 reaches the
        // retry queue like any other task. Zero production callers today (tests
        // only), which is why it was missed — but "no caller" is a fact about
        // now, not a property of the code, and stamping it costs one line.
        TaskProvenance.setAccount(accountsManager.currentAccountId, on: task)
        responder.addCompletion(completionWrapper, taskID: task.taskIdentifier)
        task.resume()

        return task
    }

    @objc func addBearerAndExecute(_ request: URLRequest,
                                   completion: @escaping (_ result: Data?, _ response: URLResponse?, _ error: Error?) -> Void) -> URLSessionDataTask? {
        let req = TPPNetworkExecutor.bearerAuthorized(request: request)
        let completionWrapper: (_ result: NYPLResult<Data>) -> Void = { result in
            switch result {
            case let .success(data, response): completion(data, response, nil)
            case let .failure(error, response): completion(nil, response, error)
            }
        }
        return executeRequest(req, enableTokenRefresh: false, completion: completionWrapper)
    }

    @objc func GET(_ reqURL: URL,
                   cachePolicy: NSURLRequest.CachePolicy = .useProtocolCachePolicy,
                   useTokenIfAvailable: Bool = true,
                   completion: @escaping (_ result: Data?, _ response: URLResponse?, _ error: Error?) -> Void) -> URLSessionDataTask? {
        GET(request: request(for: reqURL), cachePolicy: cachePolicy, useTokenIfAvailable: useTokenIfAvailable, completion: completion)
    }

    @objc func GET(request: URLRequest,
                   cachePolicy: NSURLRequest.CachePolicy = .useProtocolCachePolicy,
                   useTokenIfAvailable: Bool,
                   completion: @escaping (_ result: Data?, _ response: URLResponse?, _ error: Error?) -> Void) -> URLSessionDataTask? {
        if request.httpMethod != "GET" {
            var newRequest = request
            newRequest.httpMethod = "GET"
            return GET(request: newRequest, cachePolicy: cachePolicy, useTokenIfAvailable: useTokenIfAvailable, completion: completion)
        }

        var updatedReq = request
        updatedReq.cachePolicy = cachePolicy

        let completionWrapper: (_ result: NYPLResult<Data>) -> Void = { result in
            switch result {
            case let .success(data, response): completion(data, response, nil)
            case let .failure(error, response): completion(nil, response, error)
            }
        }
        return executeRequest(updatedReq, enableTokenRefresh: useTokenIfAvailable, completion: completionWrapper)
    }

    @objc func PUT(_ reqURL: URL,
                   useTokenIfAvailable: Bool,
                   completion: @escaping (_ result: Data?, _ response: URLResponse?, _ error: Error?) -> Void) -> URLSessionDataTask? {
        PUT(request: request(for: reqURL), useTokenIfAvailable: useTokenIfAvailable, completion: completion)
    }

    @objc func PUT(request: URLRequest,
                   useTokenIfAvailable: Bool,
                   completion: @escaping (_ result: Data?, _ response: URLResponse?, _ error: Error?) -> Void) -> URLSessionDataTask? {
        if request.httpMethod != "PUT" {
            var newRequest = request
            newRequest.httpMethod = "PUT"
            return PUT(request: newRequest, useTokenIfAvailable: useTokenIfAvailable, completion: completion)
        }

        let completionWrapper: (_ result: NYPLResult<Data>) -> Void = { result in
            switch result {
            case let .success(data, response): completion(data, response, nil)
            case let .failure(error, response): completion(nil, response, error)
            }
        }
        return executeRequest(request, enableTokenRefresh: useTokenIfAvailable, completion: completionWrapper)
    }

    @discardableResult
    @objc
    func POST(_ request: URLRequest,
              useTokenIfAvailable: Bool,
              completion: ((_ result: Data?, _ response: URLResponse?, _ error: Error?) -> Void)?) -> URLSessionDataTask? {
        if request.httpMethod != "POST" {
            var newRequest = request
            newRequest.httpMethod = "POST"
            return POST(newRequest, useTokenIfAvailable: useTokenIfAvailable, completion: completion)
        }

        let completionWrapper: (_ result: NYPLResult<Data>) -> Void = { result in
            switch result {
            case let .success(data, response): completion?(data, response, nil)
            case let .failure(error, response): completion?(nil, response, error)
            }
        }
        return executeRequest(request, enableTokenRefresh: useTokenIfAvailable, completion: completionWrapper)
    }

    @discardableResult
    @objc
    func DELETE(_ request: URLRequest,
                useTokenIfAvailable: Bool,
                completion: ((_ result: Data?, _ response: URLResponse?, _ error: Error?) -> Void)?) -> URLSessionDataTask? {
        if request.httpMethod != "DELETE" {
            var newRequest = request
            newRequest.httpMethod = "DELETE"
            return DELETE(newRequest, useTokenIfAvailable: useTokenIfAvailable, completion: completion)
        }

        let completionWrapper: (_ result: NYPLResult<Data>) -> Void = { result in
            switch result {
            case let .success(data, response): completion?(data, response, nil)
            case let .failure(error, response): completion?(nil, response, error)
            }
        }
        return executeRequest(request, enableTokenRefresh: false, completion: completionWrapper)
    }

    /// Set to `true` in the `userInfo` of the failure reported when a
    /// `task: nil` refresh finds another refresh already holding the slot.
    static let refreshInProgressKey = "TPPNetworkExecutorRefreshInProgress"

    /// - Parameter presentsSignInOnFailure: `false` for refreshes nobody is
    ///   looking at (the offline queue drains in the background) and for an
    ///   early refresh of a token that has not expired
    ///   (`storedTokenHasExpired(for:)`). A refused refresh still marks the
    ///   credentials stale; only the sheet is skipped.
    func refreshTokenAndResume(task: URLSessionTask?,
                               accountId: String? = nil,
                               presentsSignInOnFailure: Bool = true,
                               completion: ((_ result: NYPLResult<Data>) -> Void)? = nil) {
        let capturedAccountId = accountId ?? accountsManager.currentAccountId
        // Box the non-`Sendable` completion so it can cross the `@Sendable` Task
        // boundaries below (this Task and the nested token-refresh continuation)
        // without rippling `@Sendable` onto the public signature.
        let completionBox = completion.map { CompletionBox($0) }
        Task { [weak self] in
            guard let self = self else {
                let error = NSError(domain: TPPErrorLogger.clientDomain, code: TPPErrorCode.invalidCredentials.rawValue, userInfo: [NSLocalizedDescriptionKey: "Network executor deallocated"])
                completionBox?.call(NYPLResult.failure(error, nil))
                return
            }

            // A task from another session (the download center's background
            // downloads) is left to the session that owns it: a data-task retry
            // here would drop its bytes and cancel the download, and its
            // identifier can match a live request in this responder. The refresh
            // still runs, and the caller's completion is called directly.
            let ownTask = task.flatMap { self.sentOnOwnSession($0) ? $0 : nil }

            // A completion passed with a task replaces the one the responder
            // holds for it; every outcome below then completes the task through
            // the responder, exactly once.
            if let ownTask, let completionBox {
                self.responder.addCompletion(completionBox.call, taskID: ownTask.taskIdentifier)
            }

            // Atomic check-and-claim: only one caller can take the refresh slot.
            let claimed = await self.tokenCoordinator.tryClaimRefreshSlot()

            if !claimed {
                Log.debug(#file, "Token refresh already in progress, queueing task for retry")
                if let ownTask {
                    await self.tokenCoordinator.appendToRetryQueue(ownTask, accountIdAtRefreshStart: capturedAccountId)
                } else {
                    let error = NSError(domain: TPPErrorLogger.clientDomain,
                                        code: TPPErrorCode.invalidCredentials.rawValue,
                                        userInfo: [NSLocalizedDescriptionKey: "Token refresh in progress",
                                                   Self.refreshInProgressKey: true])
                    completionBox?.call(NYPLResult.failure(error, nil))
                }
                return
            }

            // Arm the self-healing watchdog for THIS refresh. Safe even if we
            // bail out below (e.g. missing credentials) — that path sets
            // isRefreshing=false, so the watchdog finds nothing stuck.
            let refreshGeneration = await self.tokenCoordinator.currentGeneration()
            self.scheduleTokenRefreshWatchdog(generation: refreshGeneration)

            // Use per-account instance to prevent TOCTOU races: without this,
            // another thread could switch libraryUUID between sharedAccount()
            // and the .username/.pin reads, sending Account B's credentials
            // to Account A's token endpoint.
            let snapshot = self.accountsManager.userAccount(for: capturedAccountId ?? self.accountsManager.currentAccountId ?? "").credentialSnapshot()
            guard let username = snapshot.barcode, !username.isEmpty,
                  let password = snapshot.pin,
                  let tokenURL = snapshot.authDefinition?.tokenURL else {
                Log.error(#file, "Cannot refresh token: missing credentials or tokenURL for account \(capturedAccountId ?? "nil")")
                await self.tokenCoordinator.releaseSlot(ownedBy: refreshGeneration)
                let error = NSError(domain: TPPErrorLogger.clientDomain, code: TPPErrorCode.invalidCredentials.rawValue, userInfo: [NSLocalizedDescriptionKey: "Cannot request token with empty credentials"])
                if let ownTask {
                    self.failQueuedRetry(ownTask, error: error)
                } else {
                    completionBox?.call(NYPLResult.failure(error, nil))
                }
                return
            }

            let authType = snapshot.authDefinition?.authType.rawValue ?? "unknown"
            Log.info(#file, "Refreshing token for auth type: \(authType), account: \(capturedAccountId ?? "current")")

            if let ownTask {
                await self.tokenCoordinator.appendToRetryQueue(ownTask, accountIdAtRefreshStart: capturedAccountId)
            }

            // Stored only if the account still holds this card when the token
            // arrives: the patron may have signed out meanwhile.
            self.requestToken(username: username, password: password, tokenURL: tokenURL,
                              accountId: capturedAccountId, onlyIfStoredBarcodeMatches: true) { [weak self] result in
                guard let self else { return }
                // Box the non-`Sendable` `Result<TokenResponse, Error>` before the
                // `sending` `Task` closure below. `TokenResponse` is not yet
                // Sendable-audited upstream (PalaceAuth) and the `Error` existential
                // is never Sendable, so `result` cannot be captured directly into
                // the Task without the "passing closure as a 'sending' parameter"
                // diagnostic. The box is produced here and consumed exactly once
                // inside the Task — same isolation-preserving carrier pattern as
                // `CompletionBox`. Behavior unchanged.
                let resultBox = CompletionResultBox(result)
                Task {
                    switch resultBox.result {
                    case .success(let tokenResponse):
                        Log.info(#file, "Token refresh successful for account \(capturedAccountId ?? "current"), expires in \(tokenResponse.expiresIn)s")

                        let queuedTasks = await self.tokenCoordinator.finish(ownedBy: refreshGeneration) ?? []
                        var newTasks = [URLSessionTask]()

                        for queued in queuedTasks {
                            let oldTask = queued.task
                            guard let originalRequest = oldTask.originalRequest,
                                  originalRequest.url != nil else {
                                if self.sentOnOwnSession(oldTask) {
                                    let message = "The request could not be rebuilt after a token refresh"
                                    self.failQueuedRetry(oldTask, error: NSError(domain: TPPErrorLogger.clientDomain,
                                                                                 code: TPPErrorCode.responseFail.rawValue,
                                                                                 userInfo: [NSLocalizedDescriptionKey: message]))
                                }
                                continue
                            }

                            // Rebuild for the account the ORIGINAL request was made
                            // for, not whichever library is current now. The queue is
                            // shared across libraries and the patron may have switched
                            // while these were waiting, so resolving credentials here
                            // sends one library's bearer to another's server (PP-4986).
                            // The task's own provenance first: that is the
                            // account the request was DISPATCHED for, stamped in
                            // `performDataTask` and immune to a library switch
                            // between dispatch and retry. `accountIdAtRefreshStart`
                            // is the fallback for tasks that predate the stamp or
                            // were injected by a test seam; resolving from the
                            // CURRENT account is what leaked (PP-4986).
                            let stamped = TaskProvenance.account(of: oldTask)
                            if stamped == nil {
                                // The only production tasks reaching here unstamped
                                // are ones created outside `performDataTask` — the
                                // download center's background session. Those still
                                // resolve the account current at 401, i.e. they still
                                // leak. Say so rather than fall back in silence.
                                let host = oldTask.originalRequest?.url?.host ?? "unknown-host"
                                Log.warn(#file, "Retry has no dispatch provenance (host: \(host)); falling back to the account current at refresh-start — this request may authenticate as the wrong library (PP-4986). All five known producers stamp; an unstamped task here is a producer the census did not predict.")
                            }
                            let rebuildAccountId = stamped ?? queued.accountIdAtRefreshStart
                            // Per-account snapshot of the dispatch account, as in `request(for:accountId:)`.
                            let resolvedId = rebuildAccountId ?? self.accountsManager.currentAccountId ?? ""
                            let snapshot = self.accountsManager.userAccount(for: resolvedId).credentialSnapshot()
                            guard let mutableRequest = self.resendableRetry(of: oldTask, original: originalRequest,
                                                                            credentials: snapshot) else { continue }
                            let newTask = self.makeSessionDataTask(with: mutableRequest)
                            // A retry can itself 401. Without this the second
                            // round loses provenance and falls back to current.
                            TaskProvenance.setAccount(rebuildAccountId, on: newTask)
                            // Registered like the request it replaces, so an
                            // account switch can cancel it while it is in flight.
                            if let registration = TaskProvenance.value(forKey: TaskProvenance.registrationKey, of: oldTask) {
                                TaskProvenance.set(registration, forKey: TaskProvenance.registrationKey, on: newTask)
                                // An account switch retired the request while the
                                // refresh ran: its caller hears a cancellation, as
                                // for a request cancelled in flight.
                                guard self.transport.activeTasksStore.addRetry(newTask, replacing: oldTask) else {
                                    newTask.cancel()
                                    self.failQueuedRetry(oldTask, error: NSError(domain: NSURLErrorDomain,
                                                                                 code: NSURLErrorCancelled))
                                    continue
                                }
                            }
                            // The responder keys completions by identifier, which
                            // another session's task can share with a live request here.
                            if self.sentOnOwnSession(oldTask) {
                                self.responder.updateCompletionId(oldTask.taskIdentifier, newId: newTask.taskIdentifier)
                            }
                            newTasks.append(newTask)
                            oldTask.cancel()
                        }

                        Log.info(#file, "Retrying \(newTasks.count) failed request(s) with new token")
                        newTasks.forEach { $0.resume() }

                        if ownTask == nil {
                            completionBox?.call(NYPLResult.success(Data(), nil))
                        }

                    case .failure(let error):
                        Log.error(#file, "Failed to refresh token with error: \(error.localizedDescription)")

                        let failedTasks = await self.tokenCoordinator.finish(ownedBy: refreshGeneration) ?? []

                        if let nsError = error as? NSError, nsError.code == 401 {
                            Log.info(#file, "Token refresh failed due to invalid credentials - marking credentials stale for account \(capturedAccountId ?? "current")")
                            await MainActor.run {
                                // capturedAccountId is bound at refresh-start time by the closure
                                // capture, so this mark-stale is already scoped to the originating
                                // account, not the current account at 401-receipt time.
                                // no-host-scoping: closure-bound capturedAccountId (see comment above)
                                self.accountsManager.userAccount(for: capturedAccountId ?? self.accountsManager.currentAccountId ?? "").markCredentialsStale()
                                if presentsSignInOnFailure,
                                   capturedAccountId == nil || capturedAccountId == self.accountsManager.currentAccountId {
                                    self.presentSignInAfterRefusedRefresh()
                                }
                            }
                        }

                        // Preserve any RFC 7807 problem document that TokenRequest
                        // already embedded (e.g. "Expired Card") so the sign-in UI
                        // can show the server-supplied reason instead of falling
                        // back to "Invalid Credentials" on token refresh failure.
                        let userInfo: [String: Any] = [
                            NSLocalizedDescriptionKey: "Token refresh failed: \(error.localizedDescription)"
                        ]
                        let nsError: NSError
                        if let upstreamProblemDoc = (error as NSError).problemDocument {
                            nsError = NSError.makeFromProblemDocument(
                                upstreamProblemDoc,
                                domain: TPPErrorLogger.clientDomain,
                                code: TPPErrorCode.invalidCredentials.rawValue,
                                userInfo: userInfo)
                        } else {
                            nsError = NSError(domain: TPPErrorLogger.clientDomain,
                                              code: TPPErrorCode.invalidCredentials.rawValue,
                                              userInfo: userInfo)
                        }
                        // Failed after the stale mark above, so a caller that
                        // reads the account's state on failure sees it.
                        failedTasks.forEach { self.failQueuedRetry($0.task, error: nsError) }
                        if ownTask == nil {
                            completionBox?.call(NYPLResult.failure(nsError, nil))
                        }
                    }
                }
            }
        }
    }

    func executeTokenRefresh(username: String, password: String, tokenURL: URL, accountId: String? = nil, completion: @escaping (Result<TokenResponse, Error>) -> Void) {
        // The sign-in token exchange: the account may hold no card yet, so the
        // token is stored unconditionally.
        requestToken(username: username, password: password, tokenURL: tokenURL,
                     accountId: accountId, onlyIfStoredBarcodeMatches: false, completion: completion)
    }

    private func requestToken(username: String,
                              password: String,
                              tokenURL: URL,
                              accountId: String?,
                              onlyIfStoredBarcodeMatches: Bool,
                              completion: @escaping (Result<TokenResponse, Error>) -> Void) {
        guard !username.isEmpty else {
            // Note: empty password is valid for pinless libraries (PP-4045).
            // Only guard against empty username.
            Log.error(#file, "Cannot request token with empty username")
            let error = NSError(domain: TPPErrorLogger.clientDomain, code: TPPErrorCode.invalidCredentials.rawValue,
                                userInfo: [NSLocalizedDescriptionKey: "Cannot request token with empty username"])
            completion(.failure(error))
            return
        }

        let session = self.transport.urlSession
        // Box the non-`Sendable` completion so it can cross the `@Sendable` Task
        // boundary below; invoked exactly once.
        let completionBox = CompletionBox(completion)
        Task {
            let tokenRequest = TokenRequest(url: tokenURL, username: username, password: password,
                                            userAgent: self.clientIdentity.userAgent)
            let result = await tokenRequest.execute(session: session)

            switch result {
            case .success(let tokenResponse):
                let targetAccount = self.accountsManager.userAccount(for: accountId ?? self.accountsManager.currentAccountId ?? "")
                let stored: Bool
                if onlyIfStoredBarcodeMatches {
                    stored = targetAccount.setRefreshedAuthToken(
                        tokenResponse.accessToken,
                        barcode: username,
                        pin: password,
                        expirationDate: tokenResponse.expirationDate
                    )
                } else {
                    targetAccount.setAuthToken(
                        tokenResponse.accessToken,
                        barcode: username,
                        pin: password,
                        expirationDate: tokenResponse.expirationDate
                    )
                    stored = true
                }
                guard stored else {
                    Log.info(#file, "Token refresh answered after the account's credentials changed; not storing it")
                    completionBox.call(.failure(NSError(
                        domain: TPPErrorLogger.clientDomain,
                        code: TPPErrorCode.invalidCredentials.rawValue,
                        userInfo: [NSLocalizedDescriptionKey: "Credentials changed during token refresh"])))
                    return
                }
                targetAccount.markLoggedIn()
                completionBox.call(.success(tokenResponse))
            case .failure(let error):
                completionBox.call(.failure(error))
            }
        }
    }
}

// MARK: - Continuation safety helper

/// Thread-safe one-shot guard for `withCheckedThrowingContinuation` bridges.
/// Calling `tryConsume()` returns `true` exactly once for the lifetime of the
/// instance; subsequent calls return `false`. Use to guarantee a continuation
/// is resumed at most once even if the underlying completion handler is
/// invoked multiple times by a buggy producer.
private final class ContinuationGuard {
    private var consumed = false
    private let lock = NSLock()
    func tryConsume() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if consumed { return false }
        consumed = true
        return true
    }
}

/// Bridges structured-concurrency cancellation into the completion-handler API.
///
/// A `CheckedContinuation` is resumed ONLY by its completion handler.
/// `Task.cancel()` sets a flag; it cannot resume a suspended continuation. So a
/// bare `withCheckedThrowingContinuation` bridge whose HTTP completion never
/// fires leaves the awaiting Task suspended forever — and, because every
/// `Task.isCancelled` check in a caller sits BETWEEN awaits, that task is
/// permanently undrainable. `AccountRegistryLoader`'s crawl hit exactly this:
/// `cancelAndDrainBackgroundWork TIMED OUT ... crawl did not observe cancellation`,
/// repeating every 3s and degrading a whole test run.
///
/// This box makes cancellation terminal from either side, resuming exactly once:
///   • the HTTP completion arrives  → `finish(_:)`
///   • the awaiting Task is cancelled → `cancel()` cancels the URLSession task
///     (when the underlying call exposes one) AND resumes with `CancellationError`.
///
/// Cancellation that arrives BEFORE the continuation is installed is retained
/// and applied on `install(_:)`, so the early-cancel race cannot strand a caller.
/// Internal rather than private so `TPPRequestExecuting`'s async bridge can
/// reuse it instead of growing a second resume-once guard.
final class CancellableContinuationBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var task: URLSessionTask?
    nonisolated(unsafe) private var pendingResult: Result<T, Error>?
    private var settled = false

    /// Install the continuation. If cancellation (or a completion) already
    /// landed, resume immediately rather than suspending forever.
    func install(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        if let pending = pendingResult {
            pendingResult = nil
            lock.unlock()
            continuation.resume(with: pending)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    /// Store the in-flight request so cancellation can tear it down. If
    /// cancellation already arrived, cancel it on the spot.
    func setTask(_ task: URLSessionTask?) {
        lock.lock()
        if settled {
            lock.unlock()
            task?.cancel()
            return
        }
        self.task = task
        lock.unlock()
    }

    /// Resume with the network outcome. No-op once settled.
    func finish(_ result: sending Result<T, Error>) {
        lock.lock()
        if settled { lock.unlock(); return }
        settled = true
        let continuation = self.continuation
        self.continuation = nil
        self.task = nil
        // Consume `result` on exactly ONE path. Storing it and also resuming
        // with it puts the same value in two regions, which the Swift 6 sending
        // check rejects (`T` is not constrained Sendable here).
        if let continuation {
            lock.unlock()
            continuation.resume(with: result)
        } else {
            pendingResult = result
            lock.unlock()
        }
    }

    /// Cancel the request and unblock the awaiting Task.
    func cancel() {
        lock.lock()
        let inFlight = task
        task = nil
        lock.unlock()
        inFlight?.cancel()
        finish(.failure(CancellationError()))
    }
}
