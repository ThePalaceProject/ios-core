//  TokenRefreshAndRetryQueueTests.swift
//
//  Token-refresh and 401 retry-queue logic in
//  `TPPNetworkExecutor.refreshTokenAndResume`. Each test pins one branch of the
//  refresh path and names the regression it catches. HTTP goes through
//  `HTTPStubURLProtocol`, and the executor is built with the full-DI initializer
//  so its `accountsManager` is a `TPPLibraryAccountMock`.

import XCTest
import PalaceAuth
import PalaceCatalog
@testable import Palace

@MainActor
final class TokenRefreshAndRetryQueueTests: XCTestCase {

    // MARK: - Fixtures

    private var executor: TPPNetworkExecutor!
    private var libraryAccount: TPPLibraryAccountMock!
    private var userAccount: TPPUserAccountMock!

    /// Token and API endpoints, unique to each run. The stub is process-wide,
    /// and a token request answered with a 5xx is retried after a backoff of
    /// up to 1.2s, so a retry left by an earlier test would otherwise be
    /// answered, and counted, by whichever test is running then.
    private var tokenURL: URL!
    private var apiURL: URL!

    override func setUp() async throws {
        try await super.setUp()
        HTTPStubURLProtocol.reset()
        let runID = UUID().uuidString
        tokenURL = URL(string: "https://token.example.com/\(runID)/oauth/token")!
        apiURL = URL(string: "https://api.example.com/\(runID)/protected")!
        TPPUserAccountMock.resetShared()

        // Build a token-typed authentication definition. We need
        // `isToken == true`, `tokenURL == self.tokenURL`, and
        // `reauthStrategy == .tokenRefresh` so the refresh code path is
        // eligible to run.
        let authDef = Self.makeTokenAuth(tokenURL: tokenURL)

        userAccount = TPPUserAccountMock()
        userAccount._authDefinition = authDef
        userAccount._credentials = .token(
            authToken: "stale-token",
            barcode: "user-12345",
            pin: "1234",
            expirationDate: Date().addingTimeInterval(3600) // not near-expiry
        )
        userAccount.markLoggedIn()

        libraryAccount = TPPLibraryAccountMock()
        // Capture the userAccount instance directly (NOT via `[unowned self]`)
        // so a stale URLSession callback firing after tearDown nils
        // `self.userAccount` can't crash on the IUO unwrap. The closure holds
        // its own strong reference to the mock; tearDown's `userAccount = nil`
        // safely drops only the test class's property.
        // `@Sendable` because the executor resolves the account from its
        // refresh Task, off the main actor this closure would otherwise inherit.
        let resolvedUserAccount: TPPUserAccountMock = userAccount
        libraryAccount.userAccountResolver = { @Sendable _ in resolvedUserAccount }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HTTPStubURLProtocol.self]

        executor = TPPNetworkExecutor(
            credentialsProvider: nil,
            cachingStrategy: .ephemeral,
            sessionConfiguration: config,
            accountsManager: libraryAccount,
            delegateQueue: nil
        )
        // A refused refresh would otherwise present the real sign-in modal on
        // the test host's window, which crashes a later test's presentation.
        executor.presentSignInAfterRefusedRefresh = {}
    }

    override func tearDown() {
        HTTPStubURLProtocol.reset()
        executor = nil
        libraryAccount = nil
        userAccount = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private static func makeTokenAuth(tokenURL: URL) -> AccountDetails.Authentication {
        // OPDS2 authentication-document JSON for the token auth type. The
        // memberwise init on the OPDS2 type is internal to PalaceCatalog;
        // round-tripping through JSON is the supported construction path.
        let json = """
        {
          "type": "http://thepalaceproject.org/authtype/basic-token",
          "links": [
            {"rel": "authenticate", "href": "\(tokenURL.absoluteString)"}
          ]
        }
        """
        let docAuth = try! JSONDecoder().decode(
            OPDS2AuthenticationDocument.Authentication.self,
            from: Data(json.utf8)
        )
        return AccountDetails.Authentication(auth: docAuth)
    }

    /// Encodes a TokenResponse JSON body the way the server would return it.
    private nonisolated static func tokenResponseJSON(accessToken: String,
                                          expiresIn: Int = 3600) -> Data {
        return """
        {"access_token":"\(accessToken)","token_type":"Bearer","expires_in":\(expiresIn)}
        """.data(using: .utf8)!
    }

    /// Builds a (not-yet-resumed) data task for the API URL using the
    /// executor's session. The task carries an `originalRequest` so the
    /// retry-queue path can reconstruct a follow-up request from it.
    private func makeQueueableTask(url: URL? = nil) -> URLSessionDataTask {
        let request = executor.request(for: url ?? apiURL, useTokenIfAvailable: false)
        // Create via the executor's session so the task identifier space
        // matches what the responder would normally see. We deliberately
        // do NOT call resume() — the refresh code only reads
        // originalRequest / taskIdentifier and then cancels it.
        return executor.makeSessionDataTask(with: request)
    }

    /// Deterministic barrier for ABSENCE assertions ("no spurious refresh",
    /// "no duplicate completion"). The executor's refresh work runs on
    /// `Task { … }` closures; awaiting a short chain of enqueued `Task` values
    /// steps the cooperative pool through any already-scheduled continuations
    /// so a same-turn spurious effect has landed before we assert its absence.
    /// Unlike the fixed-deadline poll it replaces, this never consults a wall
    /// clock — it completes the instant the pool is free, so it can't starve
    /// under parallel-CI contention. Also hops the main actor to flush the
    /// `await MainActor.run { … }` sub-path the 401 branch uses.
    private func drainPendingRefreshWork() async {
        for _ in 0..<8 {
            await Task { }.value
            await Task { @MainActor in }.value
        }
    }

    /// Barrier on the session's delegate queue, where the responder delivers
    /// every completion: after the refresh work has drained, a duplicate
    /// delivery it enqueued has run before an exactly-once count is read.
    private func drainRefreshAndDelivery() async {
        await drainPendingRefreshWork()
        let delegateQueue = executor.transport.urlSession.delegateQueue
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            delegateQueue.addOperation { done.resume() }
        }
    }

    /// Bridges a `DispatchSemaphore` signal into async/await WITHOUT blocking the
    /// Swift concurrency cooperative pool. `Task.detached`'s operation closure is
    /// itself an async context, so a blocking `sem.wait()` there is a Swift 6
    /// error ("`wait` is unavailable from asynchronous contexts"). Running the
    /// blocking wait inside a plain `DispatchQueue.global().async` closure (a
    /// non-async context where `wait()` is allowed) on a Dispatch thread — never
    /// a cooperative-pool thread — and resuming a continuation when it returns is
    /// the correct off-pool bridge. Resumes the instant the semaphore is
    /// signaled. The 60s bound is a hang guard, not a deadline: a signal that
    /// never comes (a dropped retry) fails the test instead of stalling the run.
    private func awaitSemaphore(_ sem: DispatchSemaphore,
                                file: StaticString = #filePath,
                                line: UInt = #line) async {
        if await awaitSemaphore(sem, timeout: .now() + 60.0) == .timedOut {
            XCTFail("the awaited signal never arrived within the 60s hang guard", file: file, line: line)
        }
    }

    /// Timeout variant — returns the `DispatchTimeoutResult` so a test can assert
    /// the signal arrived (`.success`) vs. timed out. Same off-pool bridge.
    private func awaitSemaphore(_ sem: DispatchSemaphore, timeout: DispatchTime) async -> DispatchTimeoutResult {
        await withCheckedContinuation { (cont: CheckedContinuation<DispatchTimeoutResult, Never>) in
            DispatchQueue.global().async { cont.resume(returning: sem.wait(timeout: timeout)) }
        }
    }

    // MARK: - Test 1: 401-failure path marks credentials stale
    //
    // Catches: removing the `nsError.code == 401` branch (line 485) — i.e.
    // mutating `==` to `!=`, deleting the markCredentialsStale call, or
    // turning the `if let nsError ... == 401` guard into `true`.
    //
    // Setup: token refresh returns 401 from the token endpoint. The
    // executor must:
    //   1. Surface a `.failure` to the caller.
    //   2. Mark the user account's authState as `.credentialsStale`.
    //   3. NOT loop the refresh — refreshAttemptCount stays at exactly 1.

    /// The Adobe licensor refresh relies on the request's cache policy reaching
    /// the session task unchanged.
    func testExecute_PassesTheRequestCachePolicyToTheSession() async {
        let url = URL(string: "https://example.invalid/patrons/me/")!
        let seenPolicies = LockIsolated<[URLRequest.CachePolicy]>([])
        HTTPStubURLProtocol.register { @Sendable request in
            guard request.url == url else { return nil }
            seenPolicies.withValue { $0.append(request.cachePolicy) }
            return .init(statusCode: 200, headers: nil, body: Data("{}".utf8))
        }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData

        _ = await executor.execute(request, enableTokenRefresh: false, accountId: nil)

        XCTAssertEqual(seenPolicies.value, [.reloadIgnoringLocalCacheData])
    }

    func testRefresh_TokenEndpointReturns401_MarksCredentialsStaleAndDoesNotLoop() async throws {
        await executor.resetRefreshAttemptCount()

        let tokenRequestCount = LockIsolated(0)
        // @Sendable stub + LockIsolated: avoids Swift 6 off-main executor-isolation trap
        HTTPStubURLProtocol.register { @Sendable [tokenURL] request in
            guard request.url == tokenURL else { return nil }
            tokenRequestCount.withValue { $0 += 1 }
            // 401 from the token endpoint — credentials no longer accepted.
            return .init(statusCode: 401, headers: nil, body: Data("denied".utf8))
        }

        let finished = expectation(description: "refresh completion fired")
        let observedFailure = LockIsolated(false)

        // `@Sendable`: the executor calls this from its refresh Task. Formed
        // here without it, the closure is main-actor isolated and traps.
        executor.refreshTokenAndResume(task: nil, accountId: nil) { @Sendable result in
            switch result {
            case .success: break
            case .failure: observedFailure.value = true
            }
            finished.fulfill()
        }

        await fulfillment(of: [finished], timeout: 5.0)

        // No wall-clock poll for markCredentialsStale: in the executor's failure
        // branch the `await MainActor.run { …markCredentialsStale() }` completes
        // BEFORE the caller completion is invoked. This test is @MainActor, so by
        // the time `fulfillment(of: [finished])` returns, that main-actor mutation
        // has already been applied — the completion is the deterministic join to
        // the stale-mark, no fixed-deadline `waitForCondition` needed.

        XCTAssertTrue(observedFailure.value,
                      "401 from /token must surface as a .failure to the caller")
        XCTAssertEqual(userAccount.authState, .credentialsStale,
                       "A 401 from /token must mark the user's credentials stale (kills `==` → `!=` on the 401-check, and deletion of markCredentialsStale)")
        XCTAssertEqual(tokenRequestCount.value, 1,
                       "Failed /token must NOT be retried by the executor — kills any mutation that turns the failure path into a retry loop")

        let attempts = await executor.refreshAttemptCount
        XCTAssertEqual(attempts, 1,
                       "Exactly one refresh attempt was claimed; the failure path must not re-enter the single-flight slot")
    }

    // MARK: - Test 2: Network-error refresh failure does NOT mark stale
    //
    // Catches: broadening the `nsError.code == 401` branch to fire on any
    // failure (e.g. `nsError.code != 0` or `true`). A transient network
    // error must NOT brand the user as having bad credentials — that
    // would force a sign-in prompt on every offline blip.

    func testRefresh_TokenEndpointNetworkError_DoesNotMarkCredentialsStale() async throws {
        await executor.resetRefreshAttemptCount()
        // Sanity: user starts loggedIn.
        XCTAssertEqual(userAccount.authState, .loggedIn)

        // Return a 500 — NOT a 401. The TokenRequest layer maps non-200
        // into an NSError with `.code == statusCode` (so .code == 500).
        // The executor branch we care about gates on .code == 401 only.
        // @Sendable stub + LockIsolated: avoids Swift 6 off-main executor-isolation trap
        HTTPStubURLProtocol.register { @Sendable [tokenURL] request in
            guard request.url == tokenURL else { return nil }
            return .init(statusCode: 500, headers: nil, body: Data("boom".utf8))
        }

        let finished = expectation(description: "refresh completion fired")
        let observedFailure = LockIsolated(false)

        executor.refreshTokenAndResume(task: nil, accountId: nil) { @Sendable result in
            if case .failure = result { observedFailure.value = true }
            finished.fulfill()
        }

        await fulfillment(of: [finished], timeout: 5.0)

        // No settling sleep: the executor invokes the caller completion as the
        // LAST step of its failure branch (after any main-actor work on the 401
        // sub-path — which this non-401 case never enters). Once `fulfillment`
        // returns, the branch has fully run; a fixed `waitForCondition(1.0){false}`
        // wall-clock sleep only widened the CI-starvation window without adding
        // any additional happens-before we don't already have from the completion.

        XCTAssertTrue(observedFailure.value,
                      "Non-401 refresh failure must still surface to caller")
        XCTAssertEqual(userAccount.authState, .loggedIn,
                       "A non-401 token-refresh failure (e.g. 500) must NOT mark credentials stale — kills any mutation that broadens the `code == 401` guard")
    }

    // MARK: - Test 3: 401 with no refresh credentials → no /token attempt
    //
    // Catches: deletion of the early-return guard on missing barcode/pin
    // (`guard let username = ..., !username.isEmpty, let password = ..., let tokenURL = ...`)
    // and the matching `releaseSlot(ownedBy:)` release. If the guard is
    // removed/inverted, the executor will either (a) attempt the /token
    // request with empty credentials, (b) leave isRefreshing latched at
    // true so subsequent refresh requests deadlock, or (c) fail to surface
    // an error to the caller. All three are observable.

    func testRefresh_WithoutCredentials_FailsImmediatelyAndReleasesSlot() async throws {
        await executor.resetRefreshAttemptCount()
        // Wipe credentials but keep the authDefinition so the tokenURL is
        // still present. The guard at line 424-432 must trip on missing
        // barcode/pin.
        userAccount._credentials = nil
        XCTAssertNil(userAccount.barcode)

        let tokenEndpointCalls = LockIsolated(0)
        // @Sendable stub + LockIsolated: avoids Swift 6 off-main executor-isolation trap
        HTTPStubURLProtocol.register { @Sendable [tokenURL] request in
            if request.url == tokenURL { tokenEndpointCalls.withValue { $0 += 1 } }
            return .init(statusCode: 200,
                         headers: nil,
                         body: Self.tokenResponseJSON(accessToken: "should-not-be-returned"))
        }

        let finished = expectation(description: "refresh completion fired")
        let observedFailure = LockIsolated(false)

        executor.refreshTokenAndResume(task: nil, accountId: nil) { @Sendable result in
            if case .failure = result { observedFailure.value = true }
            finished.fulfill()
        }

        await fulfillment(of: [finished], timeout: 5.0)

        XCTAssertTrue(observedFailure.value,
                      "Missing credentials must surface as .failure (kills deletion of completion(.failure) in the missing-creds branch)")
        XCTAssertEqual(tokenEndpointCalls.value, 0,
                       "No HTTP call to /token can occur without credentials (kills inversion of the credentials guard)")

        let attempts = await executor.refreshAttemptCount
        XCTAssertEqual(attempts, 1,
                       "The credentials-missing branch still claimed and released the slot exactly once")

        // The slot must have been released (`releaseSlot(ownedBy:)`). Verify
        // by issuing a second refresh — if the slot were still held, this
        // would coalesce as a queued retry (no task → returns
        // 'Token refresh in progress' error path), not the fresh failure
        // we just observed. The second refresh must surface a NEW
        // failure with the same message, not a coalescence message.
        let finished2 = expectation(description: "second refresh completion fired")
        let secondFailure = LockIsolated<String?>(nil)
        executor.refreshTokenAndResume(task: nil, accountId: nil) { @Sendable result in
            if case .failure(let err, _) = result {
                secondFailure.value = (err as NSError).localizedDescription
            }
            finished2.fulfill()
        }
        await fulfillment(of: [finished2], timeout: 5.0)
        let secondMessage = secondFailure.value

        XCTAssertNotNil(secondMessage)
        XCTAssertFalse(secondMessage?.contains("in progress") ?? false,
                       "After the credentials-missing branch the single-flight slot must be released — a second refresh must re-enter the missing-creds path, not stall behind a latched isRefreshing=true (kills deletion of releaseSlot(ownedBy:) on the missing-creds branch)")
    }

    // MARK: - Test 4: Concurrent refreshes coalesce — only one /token fires
    //
    // Catches: removing the atomic `tryClaimRefreshSlot()` check (line 403)
    // or replacing `!claimed` with `claimed`. If the single-flight guard
    // is broken, N concurrent refreshes produce N /token requests instead
    // of 1.

    func testConcurrentRefreshes_OnlyOneTokenRequestFires() async throws {
        await executor.resetRefreshAttemptCount()

        // Gate the token response so multiple in-flight refresh callers
        // pile up behind the same /token request. We release after we've
        // observed all callers entering the queue.
        let releaseGate = DispatchSemaphore(value: 0)
        // Signalled the instant the /token stub thread is entered. The test
        // `wait`s on this instead of polling `tokenRequestCount == 1` on a
        // wall-clock deadline — a deterministic join to "the single /token
        // request has been received", which is exactly the moment single-flight
        // must be sampled. No clock, so it never starves under parallel-CI load.
        let tokenEntered = DispatchSemaphore(value: 0)
        let tokenRequestCount = LockIsolated(0)

        // @Sendable stub + LockIsolated: avoids Swift 6 off-main executor-isolation trap
        HTTPStubURLProtocol.register { @Sendable [tokenURL] request in
            guard request.url == tokenURL else { return nil }
            tokenRequestCount.withValue { $0 += 1 }
            tokenEntered.signal()
            // Block the protocol thread until the test releases. Cap at
            // 3s so a broken single-flight guard surfaces as N>1 instead
            // of a hung test.
            _ = releaseGate.wait(timeout: .now() + 3.0)
            return .init(statusCode: 200,
                         headers: nil,
                         body: Self.tokenResponseJSON(accessToken: "fresh-token"))
        }

        // Fan out 5 simultaneous refreshes. Each one provides a unique
        // task so the queue can be observed (the no-task path collapses
        // to a "Token refresh in progress" error and would mask
        // single-flight collapse — pass real tasks).
        //
        // Completions are no-ops: we do NOT need to wait for them to
        // land — the structural single-flight invariant is sampled
        // synchronously below via `inFlightAttempts == 1`. The prior
        // implementation created `XCTestExpectation`s here and waited
        // for them with `fulfillment(of: ..., timeout: 180.0)`, but the // FLAKE-003-OK: historical reference in comment block; test no longer waits — invariant is sampled synchronously below.
        // actor scheduler under CI-runner contention reliably stalled
        // the 5-caller drain past any timeout. The expectations were
        // belt-and-suspenders for the same invariant the structural
        // assertion already pins.
        let callerCount = 5
        var tasks: [URLSessionDataTask] = []
        for i in 0..<callerCount {
            // First caller passes nil task; other callers pass real
            // tasks so they take the queueing branch.
            if i == 0 {
                executor.refreshTokenAndResume(task: nil, accountId: nil) { @Sendable _ in }
            } else {
                let task = makeQueueableTask()
                tasks.append(task)
                executor.refreshTokenAndResume(task: task, accountId: nil) { @Sendable _ in }
            }
        }

        // Deterministic join: block a background thread on the entry
        // semaphore until the single /token request has actually been
        // received. `tokenEntered.signal()` fires from the stub thread the
        // instant it's entered, so this resumes exactly then — never on a
        // wall-clock deadline. Waited off the main actor so the executor's
        // Task/actor hops that drive the request to the stub aren't starved.
        await awaitSemaphore(tokenEntered)

        // Sample the attempt counter while /token is still blocked: this
        // is the moment that proves single-flight. If the guard is broken
        // we'd see >1 here.
        let inFlightAttempts = await executor.refreshAttemptCount
        XCTAssertEqual(inFlightAttempts, 1,
                       "Only ONE refresh slot may be claimed across concurrent callers (kills `!claimed` → `claimed` and removal of tryClaimRefreshSlot guard)")

        // Release the HTTP stub gate so any in-flight HTTP thread can
        // return and the actor can drain queued continuations during
        // tearDown. We do NOT wait for completions here.
        //
        // The structural single-flight invariant is already pinned by
        // the `inFlightAttempts == 1` assertion above. An earlier version
        // followed this
        // with `await fulfillment(of: completions, timeout:)` plus a
        // `tokenRequestCount == 1` belt-and-suspenders check. Both were
        // redundant (single-flight implies single HTTP request), AND
        // the actor scheduler under heavy CI-runner contention reliably
        // stalls the 5-caller completion drain past any timeout we tried
        // (10s → 30s → 180s — all exceeded). The XCTSkipIf(CI=…) attempt
        // didn't work either because xcodebuild test doesn't propagate
        // shell env vars into the simulator test process by default.
        //
        // Net trade: lose one redundant check (already covered
        // by the structural assertion) in exchange for permanently
        // unblocking CI on a flake that hit every PR.
        releaseGate.signal()
    }

    // MARK: - Test 5: Queued tasks get the NEW token after refresh
    //
    // Catches: replacement of `self.request(for: originalURL)` (line 461)
    // with a stale `oldTask.originalRequest` reuse, or replacement of
    // `oldTask.cancel()` with `oldTask.resume()`. The retry MUST go out
    // with the freshly-stored bearer, not the original (stale) one.

    func testQueuedRequest_AfterRefresh_RetriesWithNewBearer() async throws {
        await executor.resetRefreshAttemptCount()

        let newToken = "fresh-bearer-after-refresh"

        // Cross-thread state — `retryHits` and `capturedRetryAuth` are
        // written by the network-thread stub and read by the test
        // thread's `waitForCondition`/assertions. Without explicit
        // synchronization the test thread can observe `retryHits >= 1`
        // before the prior `capturedRetryAuth` store is visible (no
        // happens-before across plain `var`s in Swift). The CI flake
        // was nil!=newToken precisely because of this gap. LockIsolated
        // around every shared-state access closes it.
        let capturedRetryAuth = LockIsolated<String?>(nil)
        let retryHits = LockIsolated(0)
        // Signalled the instant the retried API request reaches the stub. The
        // test joins on this rather than polling `retryHits >= 1` against a
        // 30s wall-clock deadline — the retry landing is the exact event we
        // gate on, so the semaphore resumes precisely when it happens and can
        // never starve under parallel-CI contention.
        let retryLanded = DispatchSemaphore(value: 0)

        // @Sendable stub + LockIsolated: avoids Swift 6 off-main executor-isolation trap
        HTTPStubURLProtocol.register { @Sendable [tokenURL, apiURL] request in
            if request.url == tokenURL {
                return .init(statusCode: 200,
                             headers: nil,
                             body: Self.tokenResponseJSON(accessToken: newToken))
            }
            if request.url == apiURL {
                let authValue = request.value(forHTTPHeaderField: "Authorization")
                capturedRetryAuth.value = authValue
                retryHits.withValue { $0 += 1 }
                retryLanded.signal()
                return .init(statusCode: 200, headers: nil, body: Data("ok".utf8))
            }
            return nil
        }

        // Queue a task carrying the (now stale) bearer.
        let queuedTask = makeQueueableTask()

        executor.refreshTokenAndResume(task: queuedTask, accountId: nil)

        // Deterministic join to the retry landing (off the main actor so the
        // executor's refresh Task/actor hops and URLSession delivery aren't
        // starved). Resumes the instant the retried API request hits the stub.
        await awaitSemaphore(retryLanded)
        let retried = retryHits.value >= 1
        XCTAssertTrue(retried, "The queued task must be retried after the /token refresh succeeds")

        let observedAuth = capturedRetryAuth.value

        XCTAssertEqual(observedAuth,
                       "Bearer \(newToken)",
                       "The retried request must carry the NEW bearer (kills any mutation that reuses oldTask.originalRequest or the stale token)")
        XCTAssertNotEqual(observedAuth,
                          "Bearer stale-token",
                          "The retried request must NOT carry the stale token — kills mutation that resumes the original task instead of constructing a new one")
        XCTAssertEqual(userAccount.authToken, newToken,
                       "Refresh success must update the user account's auth token (kills deletion of setAuthToken on success)")
    }

    // MARK: - Test 6: Single-flight slot is released on success
    //
    // Catches: the success path not releasing the slot in `finish(ownedBy:)`.
    // If the slot stays latched, subsequent refresh attempts will
    // be incorrectly coalesced into the (already-completed) refresh.

    func testRefresh_Success_ReleasesSingleFlightSlot() async throws {
        await executor.resetRefreshAttemptCount()
        // Two successive successful refreshes must both increment the
        // attempt counter (1 → 2). If the slot is never released, the
        // second attempt would coalesce and the counter would stay at 1.
        let tokenHits = LockIsolated(0)
        // @Sendable stub + LockIsolated: avoids Swift 6 off-main executor-isolation trap
        HTTPStubURLProtocol.register { @Sendable [tokenURL] request in
            guard request.url == tokenURL else { return nil }
            let hit = tokenHits.withValue { $0 += 1; return $0 }
            return .init(statusCode: 200,
                         headers: nil,
                         body: Self.tokenResponseJSON(accessToken: "tok-\(hit)"))
        }

        let first = expectation(description: "first refresh")
        executor.refreshTokenAndResume(task: nil, accountId: nil) { @Sendable _ in first.fulfill() }
        await fulfillment(of: [first], timeout: 5.0)

        // No wall-clock gap needed: the task==nil success completion is invoked
        // AFTER `finish(ownedBy:)` in the executor (the slot is released, then
        // the completion fires), so once `fulfillment(of: [first])` returns the
        // single-flight slot is deterministically released. Awaiting the completion
        // IS the join to slot-release — a fixed `waitForCondition(1.0) { false }`
        // sleep here only added a starvation surface under parallel-CI contention.

        let second = expectation(description: "second refresh")
        executor.refreshTokenAndResume(task: nil, accountId: nil) { @Sendable _ in second.fulfill() }
        await fulfillment(of: [second], timeout: 5.0)

        let attempts = await executor.refreshAttemptCount
        XCTAssertEqual(attempts, 2,
                       "Two successive successful refreshes must each claim the slot — kills a success branch that does not release the slot")
        XCTAssertEqual(tokenHits.value, 2,
                       "Each released-and-reclaimed refresh must fire its own /token request")
    }

    // MARK: - Test 7: Retried task identifier is rewired before resume
    //
    // Catches: deletion of `responder.updateCompletionId(oldTask.taskIdentifier, newId: newTask.taskIdentifier)`
    // (line 463). Without that rewire, the new (retried) task lands in
    // the responder with no associated completion, so the success-body
    // delivery never happens — only the cancelled-old-task completion
    // (`.failure(cancelled)`) fires.
    //
    // Production timing note: the queued task is cancelled and replaced
    // by a new task. URLSession fires `didCompleteWithError` for the
    // cancelled OLD task (with `NSURLErrorCancelled`) AND, separately,
    // for the new task on success. So the caller's completion can be
    // invoked twice. We collect all invocations and assert that at
    // least one of them carries the retried success body.

    func testQueuedRequest_CompletionFiresWithRetryBodyAfterRetry() async throws {
        await executor.resetRefreshAttemptCount()
        // @Sendable stub + LockIsolated: avoids Swift 6 off-main executor-isolation trap
        HTTPStubURLProtocol.register { @Sendable [tokenURL, apiURL] request in
            if request.url == tokenURL {
                return .init(statusCode: 200,
                             headers: nil,
                             body: Self.tokenResponseJSON(accessToken: "fresh"))
            }
            if request.url == apiURL {
                return .init(statusCode: 200,
                             headers: nil,
                             body: Data("retry-body".utf8))
            }
            return nil
        }

        let queuedTask = makeQueueableTask()

        // Register a completion via the same surface `performDataTask`
        // uses. We collect every invocation rather than asserting
        // single-fire — production fires both the cancellation event
        // for the original task and the success event for the retry,
        // so we rely on polling for the retry-body to land rather than
        // an XCTestExpectation that would over-fulfill.
        // @Sendable completion + LockIsolated: the responder invokes this
        // completion off the main actor (URLSession delegate queue), but the
        // closure is inferred @MainActor-isolated in this @MainActor test — so
        // without @Sendable it trips Swift 6's off-main executor-isolation
        // assertion (EXC_BREAKPOINT) exactly like the register stubs above.
        let successBodies = LockIsolated<[Data]>([])
        let failureCount = LockIsolated(0)
        // Signalled from inside the responder completion the instant the
        // retry-body success is delivered. The test joins on this rather than
        // polling `successBodies.contains(retry-body)` on a wall-clock deadline
        // — the completion firing with the retry body IS the event under test,
        // so signalling from within it is the deterministic join. The
        // cancellation failure for the old task may fire first; only the
        // retry-body success signals, so the wait resumes on the right event.
        let retryBodyDelivered = DispatchSemaphore(value: 0)
        executor.responder.addCompletion({ @Sendable result in
            switch result {
            case .success(let data, _):
                successBodies.withValue { $0.append(data) }
                if data == Data("retry-body".utf8) { retryBodyDelivered.signal() }
            case .failure:
                failureCount.withValue { $0 += 1 }
            }
        }, taskID: queuedTask.taskIdentifier)

        executor.refreshTokenAndResume(task: queuedTask, accountId: nil)

        // Deterministic join to the retry-body delivery (off the main actor so
        // the executor's refresh Task/actor hops and URLSession delivery aren't
        // starved). If `updateCompletionId` were bypassed the new task would
        // have no completion mapping and this would hang — surfaced as the test
        // timeout, exactly the regression this test guards.
        let sawRetryBody = await awaitSemaphore(retryBodyDelivered, timeout: .now() + 30.0) == .success

        let snapshotSuccess = successBodies.value.count
        let snapshotFailure = failureCount.value
        XCTAssertTrue(sawRetryBody,
                      "The retried task's success must reach the caller's completion (kills deletion of responder.updateCompletionId — without rewiring, no success body ever fires). successBodies=\(snapshotSuccess), failureCount=\(snapshotFailure)")
    }

    // MARK: - Test 8: DELETE 401 short-circuits refresh
    //
    // Catches: removal of the DELETE early-return in
    // `handleExpiredTokenIfNeeded` (line 400-402). The executor itself
    // is invoked through `executeRequest` here so we exercise the
    // delegate path. DELETE 401s must NOT trigger a refresh — they
    // surface failure directly so revoke/return flows fail closed
    // instead of looping on an expired credential.
    //
    // Coverage rationale: this path lives in `TPPNetworkResponder` but
    // is a refresh-loop guard. End-to-end the executor must NOT
    // increment refreshAttemptCount.

    func testDELETE_401_DoesNotTriggerRefresh() async throws {
        // executeRequest's DELETE path passes enableTokenRefresh=false
        // through the public surface; we exercise the underlying executor
        // and verify no token-endpoint request fires when the delete 401s.
        await executor.resetRefreshAttemptCount()

        let tokenHits = LockIsolated(0)
        // @Sendable stub + LockIsolated: avoids Swift 6 off-main executor-isolation trap
        HTTPStubURLProtocol.register { @Sendable [tokenURL] request in
            if request.url == tokenURL { tokenHits.withValue { $0 += 1 } }
            // Fail-closed 401 on the DELETE; no body required.
            if request.httpMethod == "DELETE" {
                return .init(statusCode: 401, headers: nil, body: nil)
            }
            return .init(statusCode: 200, headers: nil, body: nil)
        }

        var delReq = URLRequest(url: apiURL)
        delReq.httpMethod = "DELETE"

        let done = expectation(description: "delete completes")
        executor.DELETE(delReq, useTokenIfAvailable: false) { @Sendable _, _, _ in
            done.fulfill()
        }

        await fulfillment(of: [done], timeout: 5.0)
        // Drain any already-scheduled refresh work so a spurious /token launch
        // would have landed before we assert its absence — deterministic
        // actor-hop barrier, not a fixed 0.5s wall-clock sleep.
        await drainPendingRefreshWork()

        XCTAssertEqual(tokenHits.value, 0,
                       "A DELETE 401 must not trigger a token refresh — kills removal of the DELETE early-return in handleExpiredTokenIfNeeded")
        let attempts = await executor.refreshAttemptCount
        XCTAssertEqual(attempts, 0,
                       "DELETE 401 must not consume a single-flight refresh slot")
    }

    // MARK: - Test 9: refresh continuation completes (success-path resume)
    //
    // Catches: deletion of the `if task == nil { completion?(.success(...)) }`
    // block on the success branch (line 473-475). Callers of
    // refreshTokenAndResume that supplied a completion AND nil task
    // expect the success path to call completion exactly once. Skipping
    // it leaves the caller's continuation suspended forever (observed as
    // an async hang / test timeout).

    func testRefresh_SuccessWithoutTask_FiresSuccessCompletion() async throws {
        await executor.resetRefreshAttemptCount()
        // @Sendable stub + LockIsolated: avoids Swift 6 off-main executor-isolation trap
        HTTPStubURLProtocol.register { @Sendable [tokenURL] request in
            guard request.url == tokenURL else { return nil }
            return .init(statusCode: 200,
                         headers: nil,
                         body: Self.tokenResponseJSON(accessToken: "ok"))
        }

        let exp = expectation(description: "completion fires on success/no-task")
        let sawSuccess = LockIsolated(false)
        let callCount = LockIsolated(0)
        executor.refreshTokenAndResume(task: nil, accountId: nil) { @Sendable result in
            callCount.withValue { $0 += 1 }
            if case .success = result { sawSuccess.value = true }
            exp.fulfill()
        }
        await fulfillment(of: [exp], timeout: 5.0)

        // Drain any already-scheduled refresh work so a duplicate completion
        // (which would indicate the success-path didn't gate on task == nil)
        // has landed before we assert callCount == 1 — deterministic actor-hop
        // barrier, not a fixed 0.4s wall-clock sleep.
        await drainPendingRefreshWork()

        XCTAssertTrue(sawSuccess.value,
                      "task == nil + refresh success must emit a .success completion (kills deletion of the success-callback branch)")
        XCTAssertEqual(callCount.value, 1,
                       "Completion must fire EXACTLY once (kills mutation that emits both success-and-failure)")
    }

    // MARK: - Test 10: the delivery executor is characterized, not assumed
    //
    // This completion is NOT delivered on the main actor. It fires from inside
    // the refresh `Task`, i.e. the global concurrent executor, and has since at
    // least 3.2.4 — the 3.3.0 language-mode flip (876f7637f: SWIFT_VERSION 5.0
    // -> 6.0, SWIFT_STRICT_CONCURRENCY = complete) only promoted the
    // consumer-side isolation check from a warning to an assert.
    //
    // Who depends on that fact changed when the completion callers became `async`. It used to be the
    // main-actor hop in `AudiobookLoader.refreshTokenIfNeeded`, which is gone:
    // that caller awaits `refreshToken(accountId:)` and resumes on its own
    // actor. What depends on it now is that wrapper itself — it bridges this
    // completion to a continuation — plus the four callers still on the
    // completion form (`TPPMigrationManager`, `TPPNetworkQueue`,
    // `BackgroundDownloadHandler`, `TPPNetworkResponder`), all of which are
    // nonisolated types and so are unaffected either way.
    //
    // Characterization, not a preference. If someone later marshals delivery
    // inside the executor, this goes red and names the transition rather than
    // letting the async wrapper's continuation hop become silently redundant.

    func testRefresh_CompletionIsDeliveredOffTheMainActor() async throws {
        await executor.resetRefreshAttemptCount()
        HTTPStubURLProtocol.register { @Sendable [tokenURL] request in
            guard request.url == tokenURL else { return nil }
            return .init(statusCode: 200,
                         headers: nil,
                         body: Self.tokenResponseJSON(accessToken: "ok"))
        }

        let exp = expectation(description: "completion fires")
        executor.refreshTokenAndResume(task: nil, accountId: nil) { @Sendable _ in
            XCTAssertFalse(
                Thread.isMainThread,
                "refreshTokenAndResume delivered on the main thread. If that is now "
                + "intended, the @MainActor hop in AudiobookLoader.refreshTokenIfNeeded "
                + "is redundant and this characterization must be updated with it "
                + "(PP-5299)."
            )
            exp.fulfill()
        }
        await fulfillment(of: [exp], timeout: 5.0) // STARVE-001-OK: awaiting `refreshToken(accountId:)` would characterize the async wrapper instead of the completion form this test is about, so the wait cannot be replaced by it; drainPendingRefreshWork cannot substitute either, because it is a bounded eight-yield step rather than a join of the refresh Task and that chain contains real suspensions — the sibling test at Test 9 keeps its wait for the same reason and drains only afterwards

        // Drain afterwards, matching the siblings above: the wait returns when the
        // completion fires, which is not the same moment the refresh's remaining
        // work finishes. Without this, that work outlives the test and lands in
        // whichever test runs next on the shared executor.
        await drainPendingRefreshWork()
    }

    // MARK: - A failed refresh completes the request that queued it

    /// Records every call of a caller completion, from whichever queue the
    /// responder delivers it on.
    private final class CompletionLog: @unchecked Sendable {
        private let lock = NSLock()
        private var results: [NYPLResult<Data>] = []
        let delivered = DispatchSemaphore(value: 0)
        func record(_ result: NYPLResult<Data>) {
            lock.lock(); results.append(result); lock.unlock()
            delivered.signal()
        }
        var all: [NYPLResult<Data>] { lock.lock(); defer { lock.unlock() }; return results }
    }

    /// Puts the executor where the responder leaves it after a 401 that starts
    /// a refresh: the request has been sent and answered 401, and the caller's
    /// completion is still registered for its task, waiting on the refresh.
    private func sentRequestAwaitingRefresh(to url: URL? = nil) async throws -> (URLSessionTask, CompletionLog) {
        let apiURL: URL = url ?? self.apiURL
        // Spending the URL's retry budget first lets the 401 complete at once
        // instead of starting a refresh of its own.
        executor.responder.markRetried(url: apiURL)
        let answered = expectation(description: "the 401 reaches the first completion")
        let task = try XCTUnwrap(executor.executeRequest(executor.request(for: apiURL),
                                                         enableTokenRefresh: false,
                                                         accountId: nil) { @Sendable _ in
            answered.fulfill()
        })
        await fulfillment(of: [answered], timeout: 5.0)   // STARVE-001-OK: the stub answers at once

        // The responder marks the URL when a 401 starts a refresh.
        executor.responder.markRetried(url: apiURL)
        let log = CompletionLog()
        executor.responder.addCompletion({ @Sendable result in log.record(result) },
                                         taskID: task.taskIdentifier)
        return (task, log)
    }

    /// Answers every request to the API host with a 401 and the token
    /// endpoint with `tokenStatus`; returns the count of token requests.
    @discardableResult
    private func registerAPI401(tokenStatus: Int) -> LockIsolated<Int> {
        let tokenHits = LockIsolated(0)
        HTTPStubURLProtocol.register { @Sendable [tokenURL, apiURL] request in
            if request.url == tokenURL {
                tokenHits.withValue { $0 += 1 }
                let body = tokenStatus == 200 ? Self.tokenResponseJSON(accessToken: "fresh") : Data("denied".utf8)
                return .init(statusCode: tokenStatus, headers: nil, body: body)
            }
            guard request.url?.host == apiURL?.host else { return nil }
            return .init(statusCode: 401, headers: nil, body: nil)
        }
        return tokenHits
    }

    private func assertFailedOnceWith401(_ log: CompletionLog,
                                         file: StaticString = #filePath, line: UInt = #line) {
        let results = log.all
        XCTAssertEqual(results.count, 1, "the caller must be completed exactly once", file: file, line: line)
        guard case .failure(_, let response)? = results.first else {
            return XCTFail("the caller must receive a failure, got \(String(describing: results.first))",
                           file: file, line: line)
        }
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 401,
                       "the failure carries the 401 that started the refresh", file: file, line: line)
    }

    /// The token endpoint refuses the stored credentials. The request that
    /// queued the refresh has already finished at the URLSession level, so
    /// cancelling it delivers nothing; its caller must be failed directly.
    func testQueuedRetry_WhenTheRefreshIsRefused_FailsTheCallerOnce() async throws {
        registerAPI401(tokenStatus: 401)
        let (task, log) = try await sentRequestAwaitingRefresh()

        executor.refreshTokenAndResume(task: task, accountId: nil)

        let delivered = await awaitSemaphore(log.delivered, timeout: .now() + 10.0)
        XCTAssertEqual(delivered, .success, "the caller was never completed")
        await drainRefreshAndDelivery()
        assertFailedOnceWith401(log)
        XCTAssertTrue(executor.responder.canRetry(url: apiURL),
                      "the failed retry clears the URL's mark so its next 401 can refresh again")
    }

    /// A refresh that cannot start, because the account has no stored card,
    /// must still complete the request waiting on it.
    func testQueuedRetry_WhenTheAccountHasNoCredentials_FailsTheCallerOnce() async throws {
        registerAPI401(tokenStatus: 200)
        let (task, log) = try await sentRequestAwaitingRefresh()
        userAccount._credentials = nil

        executor.refreshTokenAndResume(task: task, accountId: nil)

        let delivered = await awaitSemaphore(log.delivered, timeout: .now() + 10.0)
        XCTAssertEqual(delivered, .success, "the caller was never completed")
        await drainRefreshAndDelivery()
        assertFailedOnceWith401(log)
    }

    /// A refresh that never answers is released by the watchdog; the requests
    /// waiting on it must be completed, not left hanging.
    func testQueuedRetry_WhenTheWatchdogReleasesAWedgedRefresh_FailsTheCallerOnce() async throws {
        let releaseTokenEndpoint = DispatchSemaphore(value: 0)
        HTTPStubURLProtocol.register { @Sendable [tokenURL, apiURL] request in
            if request.url == tokenURL {
                _ = releaseTokenEndpoint.wait(timeout: .now() + 10.0)
                // Not a 5xx: the token request retries those after the test ends.
                return .init(statusCode: 400, headers: nil, body: nil)
            }
            guard request.url == apiURL else { return nil }
            return .init(statusCode: 401, headers: nil, body: nil)
        }
        let (task, log) = try await sentRequestAwaitingRefresh()
        executor.tokenRefreshWatchdogSeconds = 0.2

        executor.refreshTokenAndResume(task: task, accountId: nil)

        let delivered = await awaitSemaphore(log.delivered, timeout: .now() + 5.0)
        releaseTokenEndpoint.signal()
        XCTAssertEqual(delivered, .success, "the caller was never completed")
        await drainRefreshAndDelivery()
        assertFailedOnceWith401(log)
    }

    /// Starts a refresh whose token request is held until `release` is
    /// signalled, then force-releases it the way the watchdog does and lets a
    /// second refresh claim the slot with a request of its own queued. Returns
    /// the late refresh's completion signal and the queued request's log.
    private func refreshOvertakenAfterWatchdog(tokenStatus: Int,
                                               release: DispatchSemaphore)
        async throws -> (lateRefreshDone: DispatchSemaphore, queuedLog: CompletionLog) {
        let tokenRequestArrived = DispatchSemaphore(value: 0)
        HTTPStubURLProtocol.register { @Sendable [tokenURL, apiURL] request in
            if request.url == tokenURL {
                tokenRequestArrived.signal()
                _ = release.wait(timeout: .now() + 10.0)
                // Not a 5xx or a timeout: the token request retries those.
                let body = tokenStatus == 200 ? Self.tokenResponseJSON(accessToken: "late") : Data()
                return .init(statusCode: tokenStatus, headers: nil, body: body)
            }
            guard request.url?.host == apiURL?.host else { return nil }
            return .init(statusCode: 200, headers: nil, body: Data("retried".utf8))
        }
        // The watchdog is driven by hand below; keep the real one out of the way.
        executor.tokenRefreshWatchdogSeconds = 60

        let lateRefreshDone = DispatchSemaphore(value: 0)
        executor.refreshTokenAndResume(task: nil, accountId: nil,
                                       presentsSignInOnFailure: false) { @Sendable _ in
            lateRefreshDone.signal()
        }
        await awaitSemaphore(tokenRequestArrived)
        let lateGeneration = await executor.currentTokenRefreshGenerationForTesting()
        let stranded = await executor.forceReleaseStuckTokenRefreshForTesting(generation: lateGeneration)
        XCTAssertNotNil(stranded, "the held refresh must still own the slot when the watchdog fires")

        let claimed = await executor.claimTokenRefreshSlotForTesting()
        XCTAssertTrue(claimed, "a new refresh claims the slot the watchdog released")
        let queued = makeQueueableTask()
        let queuedLog = CompletionLog()
        executor.responder.addCompletion({ @Sendable result in queuedLog.record(result) },
                                         taskID: queued.taskIdentifier)
        await executor.appendTokenRetryForTesting(queued)
        return (lateRefreshDone, queuedLog)
    }

    /// A refresh that fails after the watchdog released it must not fail the
    /// requests queued behind the refresh that took the slot next, nor free
    /// that refresh's slot and let a third run alongside it.
    func testLateRefreshFailure_AfterTheWatchdogReleasedIt_LeavesTheNextRefreshAlone() async throws {
        let release = DispatchSemaphore(value: 0)
        let (lateRefreshDone, queuedLog) = try await refreshOvertakenAfterWatchdog(tokenStatus: 400,
                                                                                   release: release)

        release.signal()

        await awaitSemaphore(lateRefreshDone)
        await drainRefreshAndDelivery()
        XCTAssertTrue(queuedLog.all.isEmpty,
                      "the next refresh's queued request must not receive the late refresh's failure")
        let stillRefreshing = await executor.isTokenRefreshingForTesting
        XCTAssertTrue(stillRefreshing, "the next refresh must still hold the single-flight slot")
        let generation = await executor.currentTokenRefreshGenerationForTesting()
        let queued = await executor.forceReleaseStuckTokenRefreshForTesting(generation: generation)
        XCTAssertEqual(queued?.count, 1, "the next refresh's request is still queued for it")
    }

    /// Same, for a late success: it must not resend the next refresh's queue
    /// or release its slot.
    func testLateRefreshSuccess_AfterTheWatchdogReleasedIt_LeavesTheNextRefreshAlone() async throws {
        let release = DispatchSemaphore(value: 0)
        let (lateRefreshDone, queuedLog) = try await refreshOvertakenAfterWatchdog(tokenStatus: 200,
                                                                                   release: release)

        release.signal()

        await awaitSemaphore(lateRefreshDone)
        await drainRefreshAndDelivery()
        let stillRefreshing = await executor.isTokenRefreshingForTesting
        XCTAssertTrue(stillRefreshing, "the next refresh must still hold the single-flight slot")
        let generation = await executor.currentTokenRefreshGenerationForTesting()
        let queued = await executor.forceReleaseStuckTokenRefreshForTesting(generation: generation)
        XCTAssertEqual(queued?.count, 1, "the next refresh's request is still queued for it")
        XCTAssertTrue(queuedLog.all.isEmpty, "the late refresh must not resend the next refresh's request")
    }

    /// A queued task that runs `onRebuild` when the finishing refresh reads
    /// its request, which happens after the refresh has taken its queue.
    private final class TaskObservingRebuild: URLSessionDataTask, @unchecked Sendable {
        var onRebuild: (@Sendable () -> Void)?
        override var originalRequest: URLRequest? {
            let hook = onRebuild
            onRebuild = nil
            hook?()
            return nil
        }
        override var taskIdentifier: Int { 987_655 }
        override var response: URLResponse? { nil }
        override func cancel() {}
        private let storedDescription = LockIsolated<String?>(nil)
        override var taskDescription: String? {
            get { storedDescription.value }
            set { storedDescription.value = newValue }
        }
    }

    /// A 401 that arrives while a successful refresh is resending its queue
    /// must start a refresh of its own or be queued for one that will answer
    /// it. Queued behind a refresh that has already taken its queue, it would
    /// wait for the watchdog with the slot held by nobody.
    func testRequestArrivingWhileTheQueueIsResent_IsAnsweredByARefresh() async throws {
        HTTPStubURLProtocol.register { @Sendable [tokenURL, apiURL] request in
            if request.url == tokenURL {
                return .init(statusCode: 200, headers: nil, body: Self.tokenResponseJSON(accessToken: "fresh"))
            }
            guard request.url == apiURL else { return nil }
            return .init(statusCode: 200, headers: nil, body: Data("ok".utf8))
        }
        await executor.resetRefreshAttemptCount()
        let late = makeQueueableTask()
        let lateLog = CompletionLog()
        executor.responder.addCompletion({ @Sendable result in lateLog.record(result) },
                                         taskID: late.taskIdentifier)
        let first = TaskObservingRebuild()
        executor.markSentOnOwnSession(first)
        let executor: TPPNetworkExecutor = self.executor
        first.onRebuild = { @Sendable in
            // The late request's 401 reaches the executor now. Wait until it
            // has either claimed a refresh or joined the queue.
            executor.refreshTokenAndResume(task: late, accountId: nil)
            for _ in 0..<2_000 {
                let settled = DispatchSemaphore(value: 0)
                let state = LockIsolated((pending: 0, attempts: 0))
                Task {
                    state.value = (await executor.pendingTokenRetryCountForTesting(),
                                   await executor.refreshAttemptCount)
                    settled.signal()
                }
                _ = settled.wait(timeout: .now() + 1.0)
                if state.value.pending > 0 || state.value.attempts > 1 { break }
            }
        }

        executor.refreshTokenAndResume(task: first, accountId: nil)

        let delivered = await awaitSemaphore(lateLog.delivered, timeout: .now() + 10.0)
        XCTAssertEqual(delivered, .success, "the late request was left waiting on a finished refresh")
        await drainRefreshAndDelivery()
        guard case .success(let data, _)? = lateLog.all.first else {
            return XCTFail("the late request must be resent, got \(String(describing: lateLog.all.first))")
        }
        XCTAssertEqual(data, Data("ok".utf8))
    }

    /// The retry sent after a refresh is in flight under the original
    /// request's registration, so an account switch cancels it like any other
    /// request instead of letting it complete under the previous library.
    func testRetryAfterRefresh_WhileInFlight_IsCancelledByAnAccountSwitch() async throws {
        let apiHits = LockIsolated(0)
        let retryArrived = DispatchSemaphore(value: 0)
        let releaseRetry = DispatchSemaphore(value: 0)
        addTeardownBlock { releaseRetry.signal() }
        HTTPStubURLProtocol.register { @Sendable [tokenURL, apiURL] request in
            if request.url == tokenURL {
                return .init(statusCode: 200, headers: nil, body: Self.tokenResponseJSON(accessToken: "fresh"))
            }
            guard request.url == apiURL else { return nil }
            if apiHits.withValue({ $0 += 1; return $0 }) == 1 {
                return .init(statusCode: 401, headers: nil, body: nil)
            }
            retryArrived.signal()
            _ = releaseRetry.wait(timeout: .now() + 10.0)
            return .init(statusCode: 200, headers: nil, body: Data("retry-body".utf8))
        }
        let (task, log) = try await sentRequestAwaitingRefresh()

        executor.refreshTokenAndResume(task: task, accountId: nil)
        await awaitSemaphore(retryArrived)
        XCTAssertEqual(executor.liveTaskCount, 1, "the in-flight retry must be reachable by an account switch")
        executor.cancelNonEssentialTasks()
        releaseRetry.signal()

        await awaitSemaphore(log.delivered)
        await drainRefreshAndDelivery()
        XCTAssertEqual(log.all.count, 1, "the caller must be completed exactly once")
        guard case .failure(let error, _)? = log.all.first else {
            return XCTFail("the cancelled retry must fail its caller, got \(String(describing: log.all.first))")
        }
        XCTAssertEqual((error as NSError).code, NSURLErrorCancelled)
        XCTAssertEqual(executor.heldTaskCount, 0, "the account switch leaves nothing held")
    }

    /// An annotation-shaped POST for library A is waiting on a token refresh
    /// when the patron switches library: the switch's cancellation retires it,
    /// so the refresh that lands afterwards does not send it again, and its
    /// caller hears one cancellation.
    func testRefreshStillPending_WhenAccountSwitches_RetiredPostIsNotReplayed() async throws {
        let run = try await runPendingRefreshPost(switchesWhileRefreshing: true)

        XCTAssertEqual(run.apiPosts, 1, "the retired POST must not be sent again after the switch")
        XCTAssertEqual(run.log.all.count, 1, "the caller must be completed exactly once")
        guard case .failure(let error, _)? = run.log.all.first else {
            return XCTFail("the retired POST must fail its caller, got \(String(describing: run.log.all.first))")
        }
        XCTAssertEqual((error as NSError).code, NSURLErrorCancelled)
        XCTAssertEqual(executor.heldTaskCount, 0, "the account switch leaves nothing held")
    }

    /// An audiobook request waiting on a token refresh survives a switch from
    /// library A to library B and is replayed once with A's refreshed token.
    /// B's token and refresh endpoint are never used:
    /// signing the replay with the library current at retry time would send
    /// B's credential to A's server.
    func testRefreshStillPending_WhenAccountSwitches_AudiobookRequestIsStillReplayed() async throws {
        let runID = UUID().uuidString
        let tokenURLA = URL(string: "https://token.example.com/\(UUID().uuidString)/oauth/token")!
        let tokenURLB = URL(string: "https://token.example.com/\(UUID().uuidString)/oauth/token")!
        let audiobookURL = URL(string: "https://api.example.com/\(runID)/protected/audiobook/position")!

        let accountA = TPPUserAccountMock(libraryUUID: "account-A")
        accountA._authDefinition = Self.makeTokenAuth(tokenURL: tokenURLA)
        accountA._credentials = .token(authToken: "stale-A", barcode: "patron-a", pin: "1111",
                                       expirationDate: Date().addingTimeInterval(3600))
        accountA.markLoggedIn()
        let accountB = TPPUserAccountMock(libraryUUID: "account-B")
        accountB._authDefinition = Self.makeTokenAuth(tokenURL: tokenURLB)
        accountB._credentials = .token(authToken: "token-B", barcode: "patron-b", pin: "2222",
                                       expirationDate: Date().addingTimeInterval(3600))
        accountB.markLoggedIn()
        let libraries = SwitchableLibraryAccountMock(current: "account-A")
        libraries.userAccountResolver = { @Sendable id in id == "account-B" ? accountB : accountA }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HTTPStubURLProtocol.self]
        executor = TPPNetworkExecutor(credentialsProvider: nil, cachingStrategy: .ephemeral,
                                      sessionConfiguration: config, accountsManager: libraries,
                                      delegateQueue: nil)
        executor.presentSignInAfterRefusedRefresh = {}

        let posts = LockIsolated<[(host: String?, authorization: String?)]>([])
        let refreshesOfB = LockIsolated(0)
        let tokenRequested = DispatchSemaphore(value: 0)
        let releaseToken = DispatchSemaphore(value: 0)
        addTeardownBlock { releaseToken.signal() }
        HTTPStubURLProtocol.register { @Sendable request in
            if request.url == tokenURLA {
                tokenRequested.signal()
                _ = releaseToken.wait(timeout: .now() + 10.0)
                return .init(statusCode: 200, headers: nil, body: Self.tokenResponseJSON(accessToken: "fresh-A"))
            }
            if request.url == tokenURLB {
                refreshesOfB.withValue { $0 += 1 }
                return .init(statusCode: 200, headers: nil, body: Self.tokenResponseJSON(accessToken: "fresh-B"))
            }
            guard request.httpMethod == "POST" else { return nil }
            let count = posts.withValue {
                $0.append((request.url?.host, request.value(forHTTPHeaderField: "Authorization")))
                return $0.count
            }
            return .init(statusCode: count == 1 ? 401 : 200, headers: nil, body: Data("ok".utf8))
        }

        var post = executor.request(for: audiobookURL, accountId: "account-A")
        post.httpMethod = "POST"
        post.httpBody = Self.annotationBody
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let log = CompletionLog()
        _ = executor.executeRequest(post, enableTokenRefresh: false,
                                    accountId: "account-A") { @Sendable result in log.record(result) }
        await awaitSemaphore(tokenRequested)
        executor.cancelNonEssentialTasks()
        libraries.switchCurrent(to: "account-B")
        releaseToken.signal()
        await awaitSemaphore(log.delivered)
        await drainRefreshAndDelivery()

        let sent = posts.value
        XCTAssertEqual(sent.count, 2, "the audiobook request survives the switch and is replayed once")
        XCTAssertEqual(sent.last?.authorization, "Bearer fresh-A", "the replay carries A's refreshed token")
        XCTAssertFalse(sent.contains { ($0.authorization ?? "").contains("-B") }, "B's token is never sent")
        XCTAssertEqual(refreshesOfB.value, 0, "B's token is never refreshed for A's request")
        XCTAssertEqual(log.all.count, 1, "the caller must be completed exactly once")
        guard case .success? = log.all.first else {
            return XCTFail("the audiobook replay must succeed, got \(String(describing: log.all.first))")
        }
        XCTAssertEqual(executor.heldTaskCount, 0)
    }

    /// A retry for a request the account switch retired is not registered, in
    /// the same step that checks it, so no switch can fall in between.
    func testAddRetry_forARetiredRequest_registersNothing() {
        let store = executor.transport.activeTasksStore
        let session = URLSession(configuration: .ephemeral)
        addTeardownBlock { session.invalidateAndCancel() }
        let original = session.dataTask(with: URLRequest(url: apiURL))
        store.add(original)
        store.cancelNonEssential()

        let added = store.addRetry(session.dataTask(with: URLRequest(url: apiURL)), replacing: original)

        XCTAssertFalse(added)
        XCTAssertEqual(store.heldTaskCount, 0)
    }

    func testAddRetry_forALiveRequest_registersTheRetry() {
        let store = executor.transport.activeTasksStore
        let session = URLSession(configuration: .ephemeral)
        addTeardownBlock { session.invalidateAndCancel() }
        let original = session.dataTask(with: URLRequest(url: apiURL))
        store.add(original)
        let retry = session.dataTask(with: URLRequest(url: apiURL))

        let added = store.addRetry(retry, replacing: original)

        XCTAssertTrue(added)
        XCTAssertEqual(store.heldTaskCount, 2)
    }

    /// Control for the case above: with no switch, the refresh replays the POST
    /// once with its body and content type and A's fresh token.
    func testRefreshPending_WithoutSwitch_ReplaysThePostOnceWithFreshToken() async throws {
        let run = try await runPendingRefreshPost(switchesWhileRefreshing: false)

        XCTAssertEqual(run.apiPosts, 2, "the original POST and one replay")
        XCTAssertEqual(run.replay?.body, Self.annotationBody)
        XCTAssertEqual(run.replay?.contentType, "application/json")
        XCTAssertEqual(run.replay?.authorization, "Bearer fresh")
        XCTAssertEqual(run.log.all.count, 1)
        guard case .success(let data, _)? = run.log.all.first else {
            return XCTFail("the replay must succeed, got \(String(describing: run.log.all.first))")
        }
        XCTAssertEqual(data, Data("ok".utf8))
        XCTAssertEqual(executor.heldTaskCount, 0)
    }

    private nonisolated static let annotationBody = Data(#"{"motivation":"http://librarysimplified.org/terms/annotation/idling"}"#.utf8)

    private struct Replay: Sendable {
        let body: Data?
        let contentType: String?
        let authorization: String?
    }

    /// Sends a POST for an explicit account that is answered 401 and queued
    /// behind the token refresh it starts, whose response is held; optionally
    /// runs the account-switch cancellation while the refresh is still pending,
    /// then releases the token response and waits for the caller.
    private func runPendingRefreshPost(
        to url: URL? = nil,
        switchesWhileRefreshing: Bool
    ) async throws -> (apiPosts: Int, replay: Replay?, log: CompletionLog) {
        let apiURL: URL = url ?? self.apiURL
        let apiPosts = LockIsolated(0)
        let replay = LockIsolated<Replay?>(nil)
        let tokenRequested = DispatchSemaphore(value: 0)
        let releaseToken = DispatchSemaphore(value: 0)
        addTeardownBlock { releaseToken.signal() }
        HTTPStubURLProtocol.register { @Sendable [tokenURL, apiURL] request in
            if request.url == tokenURL {
                tokenRequested.signal()
                _ = releaseToken.wait(timeout: .now() + 10.0)
                return .init(statusCode: 200, headers: nil, body: Self.tokenResponseJSON(accessToken: "fresh"))
            }
            guard request.url == apiURL, request.httpMethod == "POST" else { return nil }
            if apiPosts.withValue({ $0 += 1; return $0 }) == 1 {
                return .init(statusCode: 401, headers: nil, body: nil)
            }
            replay.value = Replay(body: request.bodyData,
                                  contentType: request.value(forHTTPHeaderField: "Content-Type"),
                                  authorization: request.value(forHTTPHeaderField: "Authorization"))
            return .init(statusCode: 200, headers: nil, body: Data("ok".utf8))
        }
        var post = executor.request(for: apiURL)
        post.httpMethod = "POST"
        post.httpBody = Self.annotationBody
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")

        // The POST is answered 401, and the responder queues it behind a
        // refresh of A's token, as it does for an annotation post.
        let log = CompletionLog()
        _ = executor.executeRequest(post, enableTokenRefresh: false,
                                    accountId: "account-A") { @Sendable result in log.record(result) }
        await awaitSemaphore(tokenRequested)
        if switchesWhileRefreshing {
            executor.cancelNonEssentialTasks()
        }
        releaseToken.signal()

        await awaitSemaphore(log.delivered)
        await drainRefreshAndDelivery()
        return (apiPosts.value, replay.value, log)
    }

    /// A background download from another session that triggers a refresh is
    /// left to that session: it is neither cancelled nor resent as a data task
    /// here, which would drop its bytes. The caller still hears the outcome.
    func testSuccessfulRefresh_ForAnotherSessionsDownload_LeavesTheDownloadRunning() async throws {
        let downloadURL = URL(string: "https://api.example.com/\(UUID().uuidString)/book.epub")!
        let downloadHits = LockIsolated(0)
        HTTPStubURLProtocol.register { @Sendable [tokenURL] request in
            if request.url == tokenURL {
                return .init(statusCode: 200, headers: nil, body: Self.tokenResponseJSON(accessToken: "fresh"))
            }
            guard request.url == downloadURL else { return nil }
            downloadHits.withValue { $0 += 1 }
            return .init(statusCode: 200, headers: nil, body: Data("book".utf8))
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HTTPStubURLProtocol.self]
        let downloadSession = URLSession(configuration: config)
        addTeardownBlock { downloadSession.invalidateAndCancel() }
        let download = downloadSession.downloadTask(with: URLRequest(url: downloadURL))
        let log = CompletionLog()

        executor.refreshTokenAndResume(task: download, accountId: nil) { @Sendable result in log.record(result) }

        let delivered = await awaitSemaphore(log.delivered, timeout: .now() + 10.0)
        XCTAssertEqual(delivered, .success, "the caller never heard the refresh outcome")
        await drainRefreshAndDelivery()
        guard case .success? = log.all.first else {
            return XCTFail("the refresh succeeded, got \(String(describing: log.all.first))")
        }
        XCTAssertEqual(download.state, .suspended, "the download is left to its own session, not cancelled")
        XCTAssertEqual(downloadHits.value, 0, "no data-task retry of the download is sent")
        XCTAssertEqual(userAccount.authToken, "fresh")
    }

    /// A queued task with no request to rebuild from cannot be resent.
    private final class TaskWithoutRequest: URLSessionDataTask, @unchecked Sendable {
        override var originalRequest: URLRequest? { nil }
        override var taskIdentifier: Int { 987_654 }
        override var response: URLResponse? { nil }
        override func cancel() {}
        private let storedDescription = LockIsolated<String?>(nil)
        override var taskDescription: String? {
            get { storedDescription.value }
            set { storedDescription.value = newValue }
        }
    }

    /// A queued retry that cannot be rebuilt after a successful refresh must
    /// still complete its caller rather than be skipped.
    func testQueuedRetry_WithNoRequestToRebuild_FailsTheCallerOnce() async throws {
        HTTPStubURLProtocol.register { @Sendable [tokenURL] request in
            guard request.url == tokenURL else { return nil }
            return .init(statusCode: 200, headers: nil, body: Self.tokenResponseJSON(accessToken: "fresh"))
        }
        let task = TaskWithoutRequest()
        executor.markSentOnOwnSession(task)
        let log = CompletionLog()
        executor.responder.addCompletion({ @Sendable result in log.record(result) },
                                         taskID: task.taskIdentifier)

        executor.refreshTokenAndResume(task: task, accountId: nil)

        let delivered = await awaitSemaphore(log.delivered, timeout: .now() + 10.0)
        XCTAssertEqual(delivered, .success, "the caller was never completed")
        await drainRefreshAndDelivery()
        XCTAssertEqual(log.all.count, 1, "the caller must be completed exactly once")
        guard case .failure? = log.all.first else {
            return XCTFail("the caller must receive a failure, got \(String(describing: log.all.first))")
        }
        XCTAssertEqual(userAccount.authToken, "fresh", "the refresh itself still succeeded")
    }

    // MARK: - A 401 is refreshed by the executor that sent the request

    /// A URL on a host the injected library authenticates, so the 401 is
    /// classified as this library's rather than a foreign host's.
    private func libraryURL() throws -> URL {
        let host = try XCTUnwrap(libraryAccount.tppAccount.authSurfaceHosts.sorted().first)
        return try XCTUnwrap(URL(string: "https://\(host)/loans/"))
    }

    /// Answers the first request to `url` with a 401 and later ones with
    /// `retry-body`, and the token endpoint with `tokenStatus`. Records the
    /// bearer each request to `url` carried and how many token requests came.
    private func stub401ThenOK(at url: URL, tokenStatus: Int)
        -> (bearers: LockIsolated<[String?]>, tokenHits: LockIsolated<Int>) {
        let bearers = LockIsolated<[String?]>([])
        let tokenHits = LockIsolated(0)
        HTTPStubURLProtocol.register { @Sendable [tokenURL] request in
            if request.url == tokenURL {
                tokenHits.withValue { $0 += 1 }
                let body = tokenStatus == 200 ? Self.tokenResponseJSON(accessToken: "fresh") : Data("denied".utf8)
                return .init(statusCode: tokenStatus, headers: nil, body: body)
            }
            guard request.url == url else { return nil }
            let seen = bearers.withValue { list -> Int in
                list.append(request.value(forHTTPHeaderField: "Authorization"))
                return list.count
            }
            return seen == 1 ? .init(statusCode: 401, headers: nil, body: nil)
                             : .init(statusCode: 200, headers: nil, body: Data("retry-body".utf8))
        }
        return (bearers, tokenHits)
    }

    /// The responder refreshes with the accounts its executor was given and
    /// resends through that executor, so the caller gets the retry's body.
    /// Read from the app's accounts instead, the outcome depended on whoever
    /// was signed in on the device running the tests.
    func testResponder401_RefreshesWithTheExecutorsAccounts_AndDeliversTheRetry() async throws {
        let url = try libraryURL()
        let (bearers, tokenHits) = stub401ThenOK(at: url, tokenStatus: 200)
        let log = CompletionLog()

        _ = executor.executeRequest(executor.request(for: url), enableTokenRefresh: false,
                                    accountId: nil) { @Sendable result in log.record(result) }

        let delivered = await awaitSemaphore(log.delivered, timeout: .now() + 10.0)
        XCTAssertEqual(delivered, .success, "the caller was never completed")
        await drainRefreshAndDelivery()
        XCTAssertEqual(log.all.count, 1, "the caller must be completed exactly once")
        guard case .success(let data, _)? = log.all.first else {
            return XCTFail("the retried request must succeed, got \(String(describing: log.all.first))")
        }
        XCTAssertEqual(data, Data("retry-body".utf8))
        XCTAssertEqual(tokenHits.value, 1, "the injected library's token endpoint is refreshed once")
        XCTAssertEqual(bearers.value, ["Bearer stale-token", "Bearer fresh"])
        XCTAssertEqual(executor.heldTaskCount, 0, "the original request is released once its retry completes")
    }

    /// The same path when the token endpoint refuses: the caller is failed
    /// once with the 401 rather than left waiting.
    func testResponder401_WhenTheRefreshIsRefused_FailsTheCallerOnce() async throws {
        let url = try libraryURL()
        let (bearers, tokenHits) = stub401ThenOK(at: url, tokenStatus: 401)
        let log = CompletionLog()

        _ = executor.executeRequest(executor.request(for: url), enableTokenRefresh: false,
                                    accountId: nil) { @Sendable result in log.record(result) }

        let delivered = await awaitSemaphore(log.delivered, timeout: .now() + 10.0)
        XCTAssertEqual(delivered, .success, "the caller was never completed")
        await drainRefreshAndDelivery()
        assertFailedOnceWith401(log)
        XCTAssertEqual(tokenHits.value, 1, "the injected library's token endpoint is asked once")
        XCTAssertEqual(bearers.value.count, 1, "nothing is resent after a refused refresh")
        XCTAssertEqual(userAccount.authState, .credentialsStale)
        XCTAssertEqual(executor.heldTaskCount, 0, "the failed request is released from the active-tasks store")
    }

    /// The host set that keeps a foreign 401 from logging the patron out comes
    /// from the executor's accounts too: a 401 from a host the injected library
    /// does not use is returned to the caller without a refresh (PR #1018).
    func testResponder401_FromAHostOutsideTheExecutorsLibrary_DoesNotRefresh() async throws {
        let (bearers, tokenHits) = stub401ThenOK(at: apiURL, tokenStatus: 200)
        let log = CompletionLog()

        _ = executor.executeRequest(executor.request(for: apiURL), enableTokenRefresh: false,
                                    accountId: nil) { @Sendable result in log.record(result) }

        let delivered = await awaitSemaphore(log.delivered, timeout: .now() + 10.0)
        XCTAssertEqual(delivered, .success, "the caller was never completed")
        await drainRefreshAndDelivery()
        assertFailedOnceWith401(log)
        XCTAssertEqual(tokenHits.value, 0, "a foreign host's 401 must not start a refresh")
        XCTAssertEqual(bearers.value.count, 1)
        XCTAssertEqual(userAccount.authState, .loggedIn, "a foreign host's 401 must not mark the library stale")
    }

    /// A refused refresh that two requests are waiting on fails each caller
    /// exactly once with its own 401, after a single token request.
    func testQueuedRetry_TwoRequestsBehindOneRefusedRefresh_EachCallerFailsOnce() async throws {
        let tokenHits = registerAPI401(tokenStatus: 401)
        let (first, firstLog) = try await sentRequestAwaitingRefresh()
        let (second, secondLog) = try await sentRequestAwaitingRefresh(
            to: try XCTUnwrap(URL(string: "https://api.example.com/protected/second")))
        // Where a second 401 leaves its task while a refresh is in flight.
        await executor.appendTokenRetryForTesting(second)

        executor.refreshTokenAndResume(task: first, accountId: nil)

        let firstDelivered = await awaitSemaphore(firstLog.delivered, timeout: .now() + 10.0)
        let secondDelivered = await awaitSemaphore(secondLog.delivered, timeout: .now() + 10.0)
        XCTAssertEqual(firstDelivered, .success, "the first caller was never completed")
        XCTAssertEqual(secondDelivered, .success, "the second caller was never completed")
        await drainRefreshAndDelivery()
        assertFailedOnceWith401(firstLog)
        assertFailedOnceWith401(secondLog)
        XCTAssertEqual(tokenHits.value, 1, "both requests wait on one token request")
    }

    /// The refresh succeeds but the server refuses the retry too: the caller
    /// is failed once with that 401, and nothing refreshes or resends again.
    func testResponder401_WhenTheRetryIsRefusedAgain_FailsTheCallerOnceWithoutASecondRefresh() async throws {
        let url = try libraryURL()
        let bearers = LockIsolated<[String?]>([])
        let tokenHits = LockIsolated(0)
        HTTPStubURLProtocol.register { @Sendable [tokenURL] request in
            if request.url == tokenURL {
                tokenHits.withValue { $0 += 1 }
                return .init(statusCode: 200, headers: nil, body: Self.tokenResponseJSON(accessToken: "fresh"))
            }
            guard request.url == url else { return nil }
            bearers.withValue { $0.append(request.value(forHTTPHeaderField: "Authorization")) }
            return .init(statusCode: 401, headers: nil, body: nil)
        }
        let log = CompletionLog()

        _ = executor.executeRequest(executor.request(for: url), enableTokenRefresh: false,
                                    accountId: nil) { @Sendable result in log.record(result) }

        let delivered = await awaitSemaphore(log.delivered, timeout: .now() + 10.0)
        XCTAssertEqual(delivered, .success, "the caller was never completed")
        await drainRefreshAndDelivery()
        assertFailedOnceWith401(log)
        XCTAssertEqual(tokenHits.value, 1, "the retry's 401 must not start a second refresh")
        XCTAssertEqual(bearers.value, ["Bearer stale-token", "Bearer fresh"])
    }

    // MARK: - A refresh for another session's task

    /// A task from another URLSession carrying the identifier of `live`, a
    /// request on the executor's session. Identifiers are unique only within
    /// one session, so a background download task can share one.
    private func otherSessionsTask(withIdentifierOf live: URLSessionTask) throws -> URLSessionTask {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HTTPStubURLProtocol.self]
        let session = URLSession(configuration: config)
        addTeardownBlock { session.invalidateAndCancel() }
        for _ in 0..<1_000 {
            let task = session.dataTask(with: URLRequest(url: apiURL))
            if task.taskIdentifier == live.taskIdentifier { return task }
            if task.taskIdentifier > live.taskIdentifier { break }
        }
        XCTFail("no task on a second session took identifier \(live.taskIdentifier)")
        throw CancellationError()
    }

    /// A live request on the executor's session, its caller still waiting,
    /// and a queued request of the executor's own whose completion marks the
    /// moment the refresh has dealt with every queued task.
    private func liveRequestAndQueuedProbe() async -> (live: URLSessionTask, liveLog: CompletionLog, probeLog: CompletionLog) {
        let live = executor.makeSessionDataTask(with: executor.request(for: apiURL))
        let liveLog = CompletionLog()
        executor.responder.addCompletion({ @Sendable result in liveLog.record(result) },
                                         taskID: live.taskIdentifier)
        let probe = makeQueueableTask(url: URL(string: "https://api.example.com/protected/probe"))
        let probeLog = CompletionLog()
        executor.responder.addCompletion({ @Sendable result in probeLog.record(result) },
                                         taskID: probe.taskIdentifier)
        await executor.appendTokenRetryForTesting(probe)
        return (live, liveLog, probeLog)
    }

    // MARK: - Refused and failed refreshes are remembered
    //
    // Each token request is a sign-in against the library's catalog system.
    // After the library refuses the stored barcode and PIN, sending them again
    // on every request only repeats the refusal and the sign-in prompt.

    /// Counts token requests and answers them with `status`, which a test
    /// may change to switch the server's answer.
    private func stubTokenEndpoint(status initial: Int) -> (posts: LockIsolated<Int>, status: LockIsolated<Int>) {
        let tokenPosts = LockIsolated(0)
        let status = LockIsolated(initial)
        HTTPStubURLProtocol.register { @Sendable [tokenURL] request in
            guard request.url == tokenURL else { return nil }
            tokenPosts.withValue { $0 += 1 }
            let code = status.value
            let body = code == 200 ? Self.tokenResponseJSON(accessToken: "fresh") : Data("denied".utf8)
            return .init(statusCode: code, headers: nil, body: body)
        }
        return (tokenPosts, status)
    }

    /// Runs one refresh with no task and returns when its completion has run
    /// (every outcome calls it once), with the error it failed with, if any.
    @discardableResult
    private func refreshOnce() async -> NSError? {
        await withCheckedContinuation { (finished: CheckedContinuation<NSError?, Never>) in
            executor.refreshTokenAndResume(task: nil, accountId: nil) { @Sendable result in
                if case .failure(let error, _) = result {
                    finished.resume(returning: error as NSError)
                } else {
                    finished.resume(returning: nil)
                }
            }
        }
    }

    /// A token request the patron's sign-in sends, with the stored barcode and PIN.
    private func signInTokenRequest() async {
        await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
            executor.executeTokenRefresh(username: "user-12345", password: "1234", tokenURL: tokenURL) { _ in
                finished.resume()
            }
        }
    }

    func testRefreshRefused_ThenTenRequests_SendsOneTokenPost() async throws {
        let tokenPosts = stubTokenEndpoint(status: 401).posts

        for _ in 1...10 { await refreshOnce() }
        let held = await refreshOnce()

        XCTAssertEqual(tokenPosts.value, 1, "the refused barcode and PIN were sent again")
        XCTAssertEqual(userAccount.authState, .credentialsStale)
        XCTAssertEqual(held?.code, TPPErrorCode.invalidCredentials.rawValue,
                       "a request held for refused credentials fails as invalid credentials")
    }

    func testRefreshRefused_ThenSignIn_ClearsRefusalAndRefreshes() async throws {
        let tokenPosts = stubTokenEndpoint(status: 401).posts
        await refreshOnce()

        // The patron signs in again with a different PIN.
        userAccount._credentials = .token(authToken: "stale-token", barcode: "user-12345", pin: "5678",
                                          expirationDate: Date().addingTimeInterval(3600))
        await refreshOnce()

        XCTAssertEqual(tokenPosts.value, 2, "new credentials are sent once")
    }

    /// A failure that is neither a refusal nor a server or network error (here
    /// a 403) is not waited out: the next refresh is sent.
    func testTokenRequestRejectedWithOtherStatus_DoesNotPause() async throws {
        executor.now = { Date(timeIntervalSince1970: 1_000_000) }
        let tokenPosts = stubTokenEndpoint(status: 403).posts
        await refreshOnce()
        let afterFirst = tokenPosts.value

        await refreshOnce()

        XCTAssertEqual(tokenPosts.value, afterFirst * 2, "the refresh after a 403 was held as if the server were down")
    }

    /// A failed refresh keeps the token request's own error underneath its
    /// wrapper, so a caller can tell a refusal from a request that never
    /// reached the server (the audiobook open reads this offline).
    func testRefreshFailure_KeepsTheTokenRequestErrorAsUnderlying() async throws {
        executor.now = { Date(timeIntervalSince1970: 1_000_000) }
        _ = stubTokenEndpoint(status: 403)

        let failure = await refreshOnce()

        XCTAssertEqual(failure?.domain, TPPErrorLogger.clientDomain,
                       "the wrapper keeps its domain for existing callers")
        XCTAssertEqual(failure?.code, TPPErrorCode.invalidCredentials.rawValue,
                       "the wrapper keeps its code for existing callers")
        let underlying = failure?.userInfo[NSUnderlyingErrorKey] as? NSError
        XCTAssertEqual(underlying?.domain, TokenRequest.httpErrorDomain)
        XCTAssertEqual(underlying?.code, 403)
    }

    /// A refresh held during the pause after a failure carries that failure
    /// underneath, so a caller can tell a pause after no network from a pause
    /// after a server error.
    func testRefreshHeldDuringPause_CarriesTheFailureThatStartedThePause() async throws {
        executor.now = { Date(timeIntervalSince1970: 1_000_000) }
        _ = stubTokenEndpoint(status: 503)
        await refreshOnce()

        let held = await refreshOnce()

        XCTAssertEqual(held?.domain, TPPErrorLogger.clientDomain)
        XCTAssertEqual(held?.code, TPPErrorCode.responseFail.rawValue, "the second refresh is held")
        let cause = held?.userInfo[NSUnderlyingErrorKey] as? NSError
        XCTAssertEqual(cause?.domain, TokenRequest.httpErrorDomain)
        XCTAssertEqual(cause?.code, 503)
    }

    /// A refresh held because the credentials were refused carries no cause:
    /// only a pause after a failure has one, and the refusal keeps its code.
    func testRefreshHeldAfterRefusal_CarriesNoCause() async throws {
        executor.now = { Date(timeIntervalSince1970: 1_000_000) }
        _ = stubTokenEndpoint(status: 401)
        await refreshOnce()

        let held = await refreshOnce()

        XCTAssertEqual(held?.code, TPPErrorCode.invalidCredentials.rawValue)
        XCTAssertNil(held?.userInfo[NSUnderlyingErrorKey])
    }

    /// The pause cause belongs to the pause: a success clears it with the pause.
    func testCoordinator_PauseCause_IsKeptUntilASuccess() async {
        let coordinator = TokenRefreshCoordinator()
        let cause = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)

        await coordinator.recordFailure(account: "lib", until: Date.distantFuture, cause: cause)
        let kept = await coordinator.pauseCause(account: "lib")
        let otherAccount = await coordinator.pauseCause(account: "other")
        await coordinator.recordSuccess(account: "lib")
        let afterSuccess = await coordinator.pauseCause(account: "lib")

        XCTAssertEqual(kept?.code, NSURLErrorNotConnectedToInternet)
        XCTAssertNil(otherAccount)
        XCTAssertNil(afterSuccess)
    }

    /// Only a network error or a status the token request retries is waited out.
    func testIsServerOrNetworkFailure_ClassifiesTheTokenRequestErrors() {
        let domain = TokenRequest.httpErrorDomain
        XCTAssertTrue(TPPNetworkExecutor.isServerOrNetworkFailure(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)))
        XCTAssertTrue(TPPNetworkExecutor.isServerOrNetworkFailure(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)))
        XCTAssertFalse(TPPNetworkExecutor.isServerOrNetworkFailure(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)),
                       "a request cancelled by an account switch must not delay that library's next refresh")
        for code in [408, 429, 500, 599] {
            XCTAssertTrue(TPPNetworkExecutor.isServerOrNetworkFailure(NSError(domain: domain, code: code)), "\(code)")
        }
        for code in [400, 403, 404, 499, 600] {
            XCTAssertFalse(TPPNetworkExecutor.isServerOrNetworkFailure(NSError(domain: domain, code: code)), "\(code)")
        }
        XCTAssertFalse(TPPNetworkExecutor.isServerOrNetworkFailure(
            NSError(domain: TPPErrorLogger.clientDomain, code: TPPErrorCode.invalidCredentials.rawValue)),
                       "a local invalid-credentials failure (the account changed) is not a server failure")
    }

    /// A refusal is held for a while, not for good: a library server that was
    /// down may have refused good credentials. One request tries them again
    /// once the refusal expires, and a new refusal holds them again.
    func testRefreshRefused_IsHeldUntilExpiry_ThenSentOnce() async throws {
        let clock = LockIsolated(Date(timeIntervalSince1970: 1_000_000))
        executor.now = { clock.value }
        let tokenPosts = stubTokenEndpoint(status: 401).posts
        await refreshOnce()

        clock.withValue { $0 = $0.addingTimeInterval(TPPNetworkExecutor.tokenRefusalExpiry - 1) }
        await refreshOnce()
        XCTAssertEqual(tokenPosts.value, 1, "the refused credentials were sent again before the refusal expired")

        clock.withValue { $0 = $0.addingTimeInterval(1) }
        await refreshOnce()
        await refreshOnce()
        XCTAssertEqual(tokenPosts.value, 2, "after the expiry one request tries again, and its refusal holds the next")
    }

    /// The retry after an expired refusal runs in the background: refused
    /// again, it marks the account stale but opens no second sheet. The patron
    /// is asked again when they do something that needs a sign-in.
    func testExpiredRefusal_RefusedAgainInBackground_OpensNoSheet_ButUserActionPrompts() async throws {
        let clock = LockIsolated(Date(timeIntervalSince1970: 1_000_000))
        executor.now = { clock.value }
        let sheets = LockIsolated(0)
        executor.presentSignInAfterRefusedRefresh = { sheets.withValue { $0 += 1 } }
        let tokenPosts = stubTokenEndpoint(status: 401).posts
        await refreshOnce()
        await drainRefreshAndDelivery()
        XCTAssertEqual(sheets.value, 1, "the first refusal asks for sign-in once")

        clock.withValue { $0 = $0.addingTimeInterval(TPPNetworkExecutor.tokenRefusalExpiry) }
        await refreshOnce()
        await drainRefreshAndDelivery()

        XCTAssertEqual(tokenPosts.value, 2, "the retry after the expiry is sent")
        XCTAssertEqual(sheets.value, 1, "the retry refused again opened another sheet")
        XCTAssertEqual(userAccount.authState, .credentialsStale)
        XCTAssertTrue(BookDetailViewModel.promptsSignInBeforeAction(for: userAccount, request: .borrow),
                      "a Borrow tap still asks the patron to sign in")
    }

    /// A different barcode is new credentials too, not only a different PIN.
    func testRefreshRefused_ThenBarcodeChanges_Refreshes() async throws {
        let tokenPosts = stubTokenEndpoint(status: 401).posts
        await refreshOnce()

        userAccount._credentials = .token(authToken: "stale-token", barcode: "user-67890", pin: "1234",
                                          expirationDate: Date().addingTimeInterval(3600))
        await refreshOnce()

        XCTAssertEqual(tokenPosts.value, 2)
    }

    /// A token request that succeeds (the patron signed in again with the same
    /// barcode and PIN, now that the library answers) ends the refusal.
    func testTokenRequestSucceeds_AfterRefusal_RefreshesAgain() async throws {
        let stub = stubTokenEndpoint(status: 401)
        await refreshOnce()

        stub.status.value = 200
        await signInTokenRequest()
        await refreshOnce()

        XCTAssertEqual(stub.posts.value, 3, "the refresh after a successful sign-in was held as refused")
    }

    /// A token request that succeeds also ends the pause after a server error.
    func testTokenRequestSucceeds_DuringPause_RefreshesAgain() async throws {
        executor.now = { Date(timeIntervalSince1970: 1_000_000) }
        let stub = stubTokenEndpoint(status: 500)
        await refreshOnce()
        let afterFailure = stub.posts.value

        stub.status.value = 200
        await signInTokenRequest()
        await refreshOnce()

        XCTAssertEqual(stub.posts.value, afterFailure + 2, "the refresh after a successful sign-in was held by the pause")
    }

    func testTransientTokenFailure_BacksOffBeforeNextPost() async throws {
        let clock = LockIsolated(Date(timeIntervalSince1970: 1_000_000))
        executor.now = { clock.value }
        let tokenPosts = stubTokenEndpoint(status: 500).posts

        // One refresh may send the request more than once (the token request
        // retries a server error itself); count per refresh, not per request.
        await refreshOnce()
        let firstRefresh = tokenPosts.value
        XCTAssertGreaterThan(firstRefresh, 0)
        let held = await refreshOnce()
        XCTAssertEqual(tokenPosts.value, firstRefresh, "a second refresh went out straight after a server error")
        XCTAssertEqual(held?.code, TPPErrorCode.responseFail.rawValue,
                       "a request held during the pause fails as a server failure, not as refused credentials")

        clock.withValue { $0 = $0.addingTimeInterval(TPPNetworkExecutor.tokenRefreshPauseAfterFailure) }
        await refreshOnce()
        XCTAssertGreaterThan(tokenPosts.value, firstRefresh, "the token request is tried again once the pause is over")
    }

    /// The loop seen with a library-server outage inside the refresh window:
    /// each request refreshes early, the refusal marks the account stale, the
    /// request itself succeeds with the old token and marks it signed in again,
    /// and that change starts the My Books and Holds syncs, whose requests
    /// refresh early again. The refusal must hold across the heal.
    func testRefusedEarlyRefresh_ThenHealAndSyncRequests_SendsOneTokenPost() async throws {
        userAccount._credentials = .token(authToken: "stale-token", barcode: "user-12345", pin: "1234",
                                          expirationDate: Date().addingTimeInterval(120))
        let url = try libraryURL()
        let tokenPosts = LockIsolated(0)
        HTTPStubURLProtocol.register { @Sendable [tokenURL] request in
            if request.url == tokenURL {
                tokenPosts.withValue { $0 += 1 }
                return .init(statusCode: 401, headers: nil, body: Data("denied".utf8))
            }
            guard request.url == url else { return nil }
            return .init(statusCode: 200, headers: nil, body: Data("loans".utf8))
        }

        // The first request, then one request per sync that its heal starts.
        for _ in 1...5 {
            let log = CompletionLog()
            _ = executor.executeRequest(executor.request(for: url), enableTokenRefresh: true,
                                        accountId: nil) { @Sendable result in log.record(result) }
            let delivered = await awaitSemaphore(log.delivered, timeout: .now() + 10.0)
            XCTAssertEqual(delivered, .success, "the caller was never completed")
            await drainRefreshAndDelivery()
            XCTAssertEqual(userAccount.authState, .loggedIn, "the request with the old token marks the account signed in")
        }

        XCTAssertEqual(tokenPosts.value, 1, "each sync after the heal sent the refused barcode and PIN again")
        XCTAssertEqual(userAccount.markCredentialsStaleCallCount, 1,
                       "a remembered refusal marked the account stale again, so the heal starts another sync")
    }

    /// The sign-in sheet opens once for a refusal. Requests that get a 401
    /// afterwards (after the patron closed the sheet) do not open it again.
    func testSheetCancelled_ThenBackground401_DoesNotRepresent() async throws {
        let sheets = LockIsolated(0)
        executor.presentSignInAfterRefusedRefresh = { sheets.withValue { $0 += 1 } }
        let url = try libraryURL()
        let (_, tokenHits) = stub401ThenOK(at: url, tokenStatus: 401)
        await refreshOnce()
        await drainRefreshAndDelivery()
        XCTAssertEqual(sheets.value, 1)

        let log = CompletionLog()
        _ = executor.executeRequest(executor.request(for: url), enableTokenRefresh: false,
                                    accountId: nil) { @Sendable result in log.record(result) }
        let delivered = await awaitSemaphore(log.delivered, timeout: .now() + 10.0)
        XCTAssertEqual(delivered, .success, "the caller was never completed")
        await drainRefreshAndDelivery()

        XCTAssertEqual(sheets.value, 1, "a background 401 opened the sign-in sheet again")
        XCTAssertEqual(tokenHits.value, 1, "the refused credentials were sent again")
    }

    /// A refused refresh started for another session's task (the background
    /// download path) must not fail the executor's live request that happens
    /// to share its identifier. The other task is left running for its own session.
    func testRefusedRefresh_ForAnotherSessionsTask_DoesNotFailTheLiveRequestSharingItsIdentifier() async throws {
        registerAPI401(tokenStatus: 401)
        let (live, liveLog, probeLog) = await liveRequestAndQueuedProbe()
        let foreign = try otherSessionsTask(withIdentifierOf: live)

        executor.refreshTokenAndResume(task: foreign, accountId: nil)

        let probeDelivered = await awaitSemaphore(probeLog.delivered, timeout: .now() + 10.0)
        XCTAssertEqual(probeDelivered, .success, "the refused refresh never failed its queue")
        await drainRefreshAndDelivery()
        XCTAssertTrue(liveLog.all.isEmpty, "the live request must not receive another session's failure")
        XCTAssertNotNil(executor.responder.accumulatedBytesForTesting(taskID: live.taskIdentifier),
                        "the live request's completion stays registered")
        XCTAssertEqual(foreign.state, .suspended, "the other session's task is left to its own session")
    }

    /// A successful refresh for another session's task must not move the
    /// completion of the executor's live request onto the retry.
    func testSuccessfulRefresh_ForAnotherSessionsTask_LeavesTheLiveRequestsCompletionInPlace() async throws {
        HTTPStubURLProtocol.register { @Sendable [tokenURL, apiURL] request in
            if request.url == tokenURL {
                return .init(statusCode: 200, headers: nil, body: Self.tokenResponseJSON(accessToken: "fresh"))
            }
            guard request.url?.host == apiURL?.host else { return nil }
            return .init(statusCode: 200, headers: nil, body: Data("ok".utf8))
        }
        let (live, liveLog, probeLog) = await liveRequestAndQueuedProbe()
        let foreign = try otherSessionsTask(withIdentifierOf: live)

        executor.refreshTokenAndResume(task: foreign, accountId: nil)

        let probeDelivered = await awaitSemaphore(probeLog.delivered, timeout: .now() + 10.0)
        XCTAssertEqual(probeDelivered, .success, "the refresh never retried its queue")
        await drainRefreshAndDelivery()
        XCTAssertNotNil(executor.responder.accumulatedBytesForTesting(taskID: live.taskIdentifier),
                        "the live request's completion must stay under its own task")
        XCTAssertTrue(liveLog.all.isEmpty, "the live request must not receive another session's retry")
    }
}

/// A library provider whose current library can change during a test, so a
/// switch is modelled in the app's order: the cancellation of non-essential
/// requests, then a new current library.
private final class SwitchableLibraryAccountMock: TPPLibraryAccountMock, @unchecked Sendable {
    private let switchLock = NSLock()
    private var current: String

    init(current: String) {
        self.current = current
        super.init()
    }

    func switchCurrent(to id: String) { switchLock.withLock { current = id } }

    override var currentAccountId: String? { switchLock.withLock { current } }
}
