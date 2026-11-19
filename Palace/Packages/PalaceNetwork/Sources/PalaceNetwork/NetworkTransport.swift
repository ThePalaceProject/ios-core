//
//  NetworkTransport.swift
//  The Palace Project
//
//  Pure-transport HTTP layer: owns the URLSession and active tasks
//  (cancelled on account switch) and exposes download.
//  Credentials and sign-in live in the app target's TPPNetworkExecutor,
//  which wraps a Transport and can reach AccountsManager / TPPUserAccount.
//

import Foundation
import PalaceLogging

/// Lock-protected store for the URLSession's active tasks list.
///
/// Intentionally NOT an actor: callers (most importantly `cancelNonEssentialTasks`
/// during account switches) need synchronous completion before the caller
/// proceeds — a fire-and-forget `Task { await actor.… }` would silently break
/// that invariant and let in-flight requests complete against the wrong
/// account's credentials.
///
/// A task stays registered until it is removed, either by `cancelNonEssential`
/// or by the owner when the task's completion is delivered; the store does not
/// observe completion itself.
public final class ActiveTasksStore {
    private var tasks: [URLSessionTask] = []
    private var addedCount = 0
    /// Tasks `cancelNonEssential` cancelled and removed. A request answered 401
    /// stays registered, already completed, while its token refresh runs; if an
    /// account switch retires it in that time, it must not be resent when the
    /// refresh lands.
    private let retired = NSHashTable<URLSessionTask>.weakObjects()
    private let lock = NSLock()

    public func add(_ task: URLSessionTask) {
        lock.lock(); defer { lock.unlock() }
        tasks.append(task)
        addedCount += 1
    }

    // PUBLIC_INTENT: called by TPPNetworkExecutor in the Palace app target to release a request together with its token-refresh retries.
    public func removeAll(where shouldRemove: (URLSessionTask) -> Bool) {
        lock.lock(); defer { lock.unlock() }
        tasks.removeAll(where: shouldRemove)
    }

    /// Number of registered tasks that are not yet finished or cancelling.
    /// Counts only `.running` and `.suspended` (i.e. live URLSession state).
    /// Used by adversarial tests to verify that `cancelNonEssential` drops
    /// the live count to zero. Pure observation — no state mutation.
    public var liveTaskCount: Int {
        lock.lock(); defer { lock.unlock() }
        return tasks.reduce(into: 0) { count, task in
            switch task.state {
            case .running, .suspended:
                count += 1
            case .canceling, .completed:
                break
            @unknown default:
                break
            }
        }
    }

    /// Number of tasks currently held, in any state, including ones already
    /// cancelling, which `liveTaskCount` skips. Pure observation.
    // PUBLIC_INTENT: read by TPPNetworkExecutor in the Palace app target, outside this package.
    public var heldTaskCount: Int {
        lock.lock(); defer { lock.unlock() }
        return tasks.count
    }

    /// Number of tasks ever added, never decremented by removal. Lets a test
    /// assert that no task was created at all without racing the removal that
    /// follows a task's completion. Pure observation.
    // PUBLIC_INTENT: read by TPPNetworkExecutor in the Palace app target, outside this package.
    public var registeredTaskCount: Int {
        lock.lock(); defer { lock.unlock() }
        return addedCount
    }

    @discardableResult
    public func cancelNonEssential() -> Int {
        lock.lock(); defer { lock.unlock() }
        let toCancel = tasks.filter { task in
            guard let url = task.originalRequest?.url else { return true }
            return !Self.isAudiobookRelated(url: url)
        }
        toCancel.forEach { $0.cancel(); retired.add($0) }
        tasks.removeAll { toCancel.contains($0) }
        return toCancel.count
    }

    /// Registers `newTask` as the token-refresh retry of `oldTask`, unless
    /// `cancelNonEssential` retired `oldTask`; then it registers nothing and
    /// returns false. One lock, so a switch cannot retire `oldTask` between the
    /// check and the registration.
    // PUBLIC_INTENT: called by TPPNetworkExecutor in the Palace app target when it resends a request after a token refresh.
    public func addRetry(_ newTask: URLSessionTask, replacing oldTask: URLSessionTask) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !retired.contains(oldTask) else { return false }
        tasks.append(newTask)
        addedCount += 1
        return true
    }

    private static func isAudiobookRelated(url: URL) -> Bool {
        let s = url.absoluteString
        return s.contains("audiobook") ||
            s.contains(".mp3") ||
            s.contains(".m4a") ||
            s.contains("audio") ||
            s.contains("readium") ||
            s.contains("lcp")
    }
}

/// Pure HTTP transport. Owns a URLSession and an active-tasks registry.
/// Auth, retries, and credential plumbing live above this layer.
@objc public final class NetworkTransport: NSObject {
    #if DEBUG
    public private(set) var urlSession: URLSession
    #else
    public let urlSession: URLSession
    #endif

    public let activeTasksStore = ActiveTasksStore()

    private let cachingStrategy: NYPLCachingStrategy
    private let requestTimeout: TimeInterval
    private let delegateQueue: OperationQueue?
    private weak var delegate: URLSessionDelegate?

    public init(delegate: URLSessionDelegate?,
         cachingStrategy: NYPLCachingStrategy,
         requestTimeout: TimeInterval,
         delegateQueue: OperationQueue? = nil) {
        self.cachingStrategy = cachingStrategy
        self.requestTimeout = requestTimeout
        self.delegateQueue = delegateQueue
        self.delegate = delegate
        let config = TPPCaching.makeURLSessionConfiguration(
            caching: cachingStrategy,
            requestTimeout: requestTimeout)
        self.urlSession = URLSession(configuration: config,
                                     delegate: delegate,
                                     delegateQueue: delegateQueue)
        super.init()
    }

    /// Test-friendly initializer with an explicit URLSessionConfiguration
    /// (e.g. one that registers a custom URLProtocol class).
    public init(delegate: URLSessionDelegate?,
         sessionConfiguration: URLSessionConfiguration,
         delegateQueue: OperationQueue? = nil,
         cachingStrategy: NYPLCachingStrategy = .fallback,
         requestTimeout: TimeInterval) {
        self.cachingStrategy = cachingStrategy
        self.requestTimeout = requestTimeout
        self.delegateQueue = delegateQueue
        self.delegate = delegate
        self.urlSession = URLSession(configuration: sessionConfiguration,
                                     delegate: delegate,
                                     delegateQueue: delegateQueue)
        super.init()
    }

    deinit {
        urlSession.finishTasksAndInvalidate()
    }

    // MARK: - Session lifecycle

    /// Default URLSession config the transport will use when caller doesn't
    /// supply a custom one. Exposed for callers that need to inspect cache
    /// policy without poking at `urlSession.configuration`.
    public var requestCachePolicy: NSURLRequest.CachePolicy {
        urlSession.configuration.requestCachePolicy
    }

    #if DEBUG
    /// Recreate the URLSession to pick up newly-registered URLProtocol classes
    /// (e.g. MockBackendURLProtocol). Called by MockBackendService when
    /// activating/deactivating the mock backend.
    public func recreateSession() {
        urlSession.finishTasksAndInvalidate()
        let config = TPPCaching.makeURLSessionConfiguration(
            caching: cachingStrategy,
            requestTimeout: requestTimeout)
        urlSession = URLSession(configuration: config,
                                delegate: delegate,
                                delegateQueue: delegateQueue)
        Log.info(#file, "NetworkTransport: session recreated")
    }
    #endif

    // MARK: - Send / download

    /// Create + resume a download task. Not added to the active-tasks store
    /// today — historical behavior; callers manage download lifecycle directly.
    @discardableResult
    public func download(_ request: URLRequest) -> URLSessionDownloadTask {
        let task = urlSession.downloadTask(with: request)
        task.resume()
        return task
    }

    // MARK: - Active tasks control

    /// Cancels all active tasks not related to audiobook streaming. Called
    /// during account switches to prevent in-flight requests from completing
    /// against the wrong account's credentials. Synchronous on purpose — see
    /// `ActiveTasksStore` doc-comment.
    @objc public func cancelNonEssentialTasks() {
        let count = activeTasksStore.cancelNonEssential()
        Log.info(#file, "Cancelled \(count) non-essential tasks during account switch")
    }

    // MARK: - Cache

    @objc public func clearCache() {
        urlSession.configuration.urlCache?.removeAllCachedResponses()
    }

    /// Bytes the response cache holds in memory now (PP-5509).
    // PUBLIC_INTENT: read by the app target's memory event record.
    public var cacheMemoryUsage: Int {
        urlSession.configuration.urlCache?.currentMemoryUsage ?? 0
    }
}
