//
//  TPPNetworkExecutorMock.swift
//  The Palace Project
//
//  Created by Ettore Pasquini on 2/3/21.
//  Copyright © 2021 NYPL Labs. All rights reserved.
//

import Foundation
@testable import Palace

/// Transfers the non-Sendable completion across the delivery-queue hop. Safe:
/// it is called exactly once, on `TPPRequestExecutorMock.deliveryQueue`.
/// Resume-once guard for the async bridge above. A continuation resumed twice
/// traps, and a double that fires its callback twice is a thing tests do
/// deliberately.
private final class MockResultCarrier: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if used { return false }
        used = true
        return true
    }
}

private struct SendableResultCompletion: @unchecked Sendable {
    let completion: (NYPLResult<Data>) -> Void
}

/// `@unchecked Sendable`: a test double whose mutable state is configured on the
/// main thread during setup and only read during main-queue delivery — it is
/// never mutated from multiple threads. The waiver documents that confinement.
class TPPRequestExecutorMock: TPPRequestExecuting, @unchecked Sendable {

    private let lock = NSLock()

    /// Production parity: `TPPNetworkExecutor` builds its sessions with
    /// `delegateQueue: nil`, so every completion it delivers arrives on a
    /// background queue, never on main. Delivering on main here made this
    /// double unable to observe a whole class of defect — a completion that
    /// touches main-actor-isolated state without hopping is fatal in Swift 6
    /// and the double rendered it harmless.
    private static let deliveryQueue = DispatchQueue(label: "TPPRequestExecutorMock.delivery")

    private var _requestTimeout: TimeInterval = 60
    var requestTimeout: TimeInterval {
        get { lock.withLock { _requestTimeout } }
        set { lock.withLock { _requestTimeout = newValue } }
    }

    // table of all mock response bodies for given URLs
    private var _responseBodies = [URL: String]()
    var responseBodies: [URL: String] {
        get { lock.withLock { _responseBodies } }
        set { lock.withLock { _responseBodies = newValue } }
    }

    /// When set, ALL requests will fail with this HTTP status code.
    private var _forceFailureStatusCode: Int?
    var forceFailureStatusCode: Int? {
        get { lock.withLock { _forceFailureStatusCode } }
        set { lock.withLock { _forceFailureStatusCode = newValue } }
    }

    /// When set, ALL requests fail with this error and no HTTP response, the
    /// shape an offline device produces.
    private var _forceTransportError: NSError?
    var forceTransportError: NSError? {
        get { lock.withLock { _forceTransportError } }
        set { lock.withLock { _forceTransportError = newValue } }
    }

    /// Every URL passed to `executeRequest`, in call order. Lets tests assert
    /// that a sign-in actually FIRED the credential request (e.g. the
    /// basic/token readiness-race regression where `logIn()` used to silently
    /// no-op before `/patrons/me` was ever requested).
    private var _executedRequestURLs: [URL] = []
    /// Whether each executed request asked for a proactive token refresh,
    /// keyed by URL. Recorded because the flag is not observable any other way:
    /// it is consumed inside the executor, and a caller flipping it changes
    /// which failure arm runs (the 401 branch of
    /// `TPPNetworkExecutor.refreshTokenAndResume` presents the sign-in modal)
    /// without changing any response a test can see.
    private(set) var tokenRefreshByURL: [URL: Bool] {
        get { lock.withLock { _tokenRefreshByURL } }
        set { lock.withLock { _tokenRefreshByURL = newValue } }
    }
    private var _tokenRefreshByURL: [URL: Bool] = [:]

    private(set) var executedRequestURLs: [URL] {
        get { lock.withLock { _executedRequestURLs } }
        set { lock.withLock { _executedRequestURLs = newValue } }
    }

    /// The `accountId` each awaited request named, in order. Recorded because
    /// nothing else can see it: this double answers from its own stubs, so a
    /// caller passing the wrong library — or nil, meaning "whichever library is
    /// selected" — produces an identical response. That defect is real:
    /// Settings signs in and out for a library that is not the selected one.
    private(set) var executedAccountIds: [String?] {
        get { lock.withLock { _executedAccountIds } }
        set { lock.withLock { _executedAccountIds = newValue } }
    }
    private var _executedAccountIds: [String?] = []

    /// Fired synchronously the instant `executeRequest` records a URL — the
    /// deterministic JOIN seam for tests that need to wake the moment the
    /// request actually fires, instead of polling `executedRequestURLs` on a
    /// wall-clock deadline (which starves under CI parallel oversubscription
    /// and times out even though the request DID fire). A test sets this to
    /// `{ _ in expectation.fulfill() }` and `await`s that expectation.
    private var _onExecuteRequest: (@Sendable (URLRequest) -> Void)?
    var onExecuteRequest: (@Sendable (URLRequest) -> Void)? {
        get { lock.withLock { _onExecuteRequest } }
        set { lock.withLock { _onExecuteRequest = newValue } }
    }

    /// Incremented in `reset()` so that stale GCD blocks from a previous
    /// test skip their completion callback.
    private var _generation: Int = 0
    private var generation: Int {
        get { lock.withLock { _generation } }
        set { lock.withLock { _generation = newValue } }
    }

    init() {
        // add here the responses of all the api calls whose flow you want to verify
        let userProfileURL = URL(string: "https://circulation.librarysimplified.org/NYNYPL/patrons/me/")!
        responseBodies[userProfileURL] = TPPFake.validUserProfileJson
    }

    /// Call in tearDown to invalidate any pending async completions.
    func reset() {
        generation += 1
        executedRequestURLs.removeAll()
        tokenRefreshByURL.removeAll()
        // Drop any join hook so a stale closure can't fire a torn-down
        // expectation on a later test's request.
        onExecuteRequest = nil
        executedAccountIds = []
        forceTransportError = nil
    }

    /// The protocol's only request entry point. Implemented over this double's
    /// own callback machinery so the off-main delivery below is preserved: the
    /// real executor's sessions use `delegateQueue: nil`, and a double that
    /// delivered on main could not observe off-main delivery defects at all.
    func execute(_ req: URLRequest,
                 enableTokenRefresh: Bool,
                 accountId: String?) async -> NYPLResult<Data> {
        executedAccountIds.append(accountId)
        let carried: SendableNetworkResult = await withCheckedContinuation { continuation in
            let once = MockResultCarrier()
            _ = executeRequest(req, enableTokenRefresh: enableTokenRefresh) { result in
                guard once.claim() else { return }   // a double is allowed to fire twice
                continuation.resume(returning: SendableNetworkResult(result: result))
            }
        }
        return carried.result
    }

    func executeRequest(_ req: URLRequest,
                        enableTokenRefresh: Bool,
                        completion: @escaping (NYPLResult<Data>) -> Void) -> URLSessionDataTask? {

        if let reqURL = req.url {
            executedRequestURLs.append(reqURL)
            tokenRefreshByURL[reqURL] = enableTokenRefresh
        }
        // Join seam: notify AFTER recording, so a test woken by this callback
        // reads a URL list that already contains this request.
        onExecuteRequest?(req)

        let capturedGeneration = generation
        let completionBox = SendableResultCompletion(completion: completion)
        Self.deliveryQueue.async { [weak self] in
            guard let self, self.generation == capturedGeneration else { return }
            let completion = completionBox.completion

            guard let url = req.url else {
                completion(.failure(NSError(domain: "Unit tests: empty url",
                                            code: 0, userInfo: nil), nil))
                return
            }

            if let transportError = self.forceTransportError {
                completion(.failure(transportError, nil))
                return
            }

            if let statusCode = self.forceFailureStatusCode {
                let httpResponse = HTTPURLResponse(url: url,
                                                   statusCode: statusCode,
                                                   httpVersion: "1.1",
                                                   headerFields: nil)
                completion(.failure(NSError(domain: "Unit tests: forced \(statusCode)",
                                            code: statusCode, userInfo: nil),
                                    httpResponse))
                return
            }

            guard let responseBody = self.responseBodies[url] else {
                let httpResponse = HTTPURLResponse(url: url,
                                                   statusCode: 404,
                                                   httpVersion: "1.1",
                                                   headerFields: [
                                                    "Date": "Thu, 04 Feb 2021 02:24:08 GMT",
                                                    "Content-Length": "232"])

                completion(.failure(NSError(domain: "Unit tests: 404",
                                            code: 1, userInfo: nil),
                                    httpResponse))
                return
            }

            let responseData = responseBody.data(using: .utf8)!
            let httpResponse = HTTPURLResponse(url: url,
                                               statusCode: 200,
                                               httpVersion: "1.1",
                                               headerFields: [
                                                "Content-Type": "vnd.librarysimplified/user-profile+json",
                                                "Date": "Thu, 04 Feb 2021 02:24:56 GMT",
                                                "Content-Length": "754" ])
            completion(.success(responseData, httpResponse))
        }

        return URLSessionDataTask()
    }
}
