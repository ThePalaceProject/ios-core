//
//  Library A's bearer token must not reach Library B's requests (PP-3702). Also
//  pins: a 401 problem document propagates via `NSError.makeFromHTTPResponse` and
//  does not corrupt the other library's token; the retry queue drains once per
//  reconnect; retried POSTs keep their idempotency key and body across an account
//  switch. All HTTP goes through HTTPStubURLProtocol.
//

import XCTest
import PalaceAuth
import PalaceCatalog
@testable import Palace

// MARK: - Two-library mock

/// A library-accounts provider that swaps between two accounts on
/// demand. Each "library" has its own `TPPUserAccountMock` instance,
/// so cross-library credential leaks are immediately observable: if
/// library A's credentials show up on library B's account (or in a
/// request the executor builds while library B is current), the
/// production isolation contract is broken.
private final class TwoLibraryAccountsProviderMock: NSObject, TPPLibraryAccountsProvider {
    func reportSignInProgress(_ progress: SignInProgress) {}
    let uuidA = "urn:uuid:library-aaa"
    let uuidB = "urn:uuid:library-bbb"

    let accountA = TPPUserAccountMock()
    let accountB = TPPUserAccountMock()

    private var _currentId: String

    init(startingAtA: Bool = true) {
        self._currentId = startingAtA ? uuidA : uuidB
        super.init()
    }

    func switchToA() { _currentId = uuidA }
    func switchToB() { _currentId = uuidB }

    // MARK: - TPPLibraryAccountsProvider

    var tppAccountUUID: String { uuidA }
    var currentAccountId: String? { _currentId }
    var currentAccount: Account? { nil }

    func account(_ uuid: String) -> Account? { nil }

    // MARK: - TPPUserAccountResolving

    func userAccount(for libraryUUID: String) -> TPPUserAccount {
        if libraryUUID == uuidA { return accountA }
        if libraryUUID == uuidB { return accountB }
        // Unknown UUID — return a brand-new mock so any leak shows up
        // as a stale auth on the wrong account.
        return TPPUserAccountMock()
    }

    var currentUserAccount: TPPUserAccount {
        userAccount(for: _currentId)
    }
}

@MainActor
final class MultiLibraryTokenIsolationTests: XCTestCase {

    // MARK: - Fixtures

    private var executor: TPPNetworkExecutor!
    private var libraryProvider: TwoLibraryAccountsProviderMock!
    /// Sign-in requests the executor made after a refused token refresh.
    private let signInPresentations = LockIsolated(0)
    /// Token requests library A's token endpoint received in this test.
    private let tokenPostsA = LockIsolated(0)

    private let tokenURL_A = URL(string: "https://token.libraryA.example.com/oauth/token")!
    private let tokenURL_B = URL(string: "https://token.libraryB.example.com/oauth/token")!
    private let apiURL_A = URL(string: "https://api.libraryA.example.com/protected")!
    private let apiURL_B = URL(string: "https://api.libraryB.example.com/protected")!

    override func setUp() async throws {
        try await super.setUp()
        HTTPStubURLProtocol.reset()
        TPPUserAccountMock.resetShared()
        libraryProvider = TwoLibraryAccountsProviderMock(startingAtA: true)

        // Library A: token "bearerA", barcode "userA". Use the high-level
        // setAuthToken so BOTH the mock's `_authToken` (read by the
        // `authToken` accessor) and `_credentials` (read by snapshot /
        // request-builder) end up in sync — directly assigning
        // `_credentials` only updates one storage and leaves the
        // `authToken` accessor returning nil.
        libraryProvider.accountA._authDefinition = Self.makeTokenAuth(tokenURL: tokenURL_A)
        libraryProvider.accountA.setAuthToken("bearerA",
                                              barcode: "userA",
                                              pin: "pinA",
                                              expirationDate: Date().addingTimeInterval(3600))
        libraryProvider.accountA.markLoggedIn()

        // Library B: token "bearerB", barcode "userB".
        libraryProvider.accountB._authDefinition = Self.makeTokenAuth(tokenURL: tokenURL_B)
        libraryProvider.accountB.setAuthToken("bearerB",
                                              barcode: "userB",
                                              pin: "pinB",
                                              expirationDate: Date().addingTimeInterval(3600))
        libraryProvider.accountB.markLoggedIn()

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HTTPStubURLProtocol.self]
        executor = TPPNetworkExecutor(
            credentialsProvider: nil,
            cachingStrategy: .ephemeral,
            sessionConfiguration: config,
            accountsManager: libraryProvider,
            delegateQueue: nil
        )
        // The production defaults present the real sign-in modal or start the
        // real re-auth coordinator on the test host's window. A presentation
        // still mid-transition when the next test runs crashes it inside
        // UIAlertController. Tests that check dispatch install their own.
        let signInPresentations = self.signInPresentations
        signInPresentations.value = 0
        executor.presentSignInAfterRefusedRefresh = { signInPresentations.withValue { $0 += 1 } }
        executor.responder.dispatchBrowserReauth = { _ in }
    }

    override func tearDown() {
        HTTPStubURLProtocol.reset()
        executor = nil
        libraryProvider = nil
        super.tearDown()
    }

    // MARK: - Helpers

    // nonisolated: pure fixture/helper (no isolated state); called from
    // inherited-nonisolated setUp/tearDown overrides or nonisolated
    // contexts (Swift 6 sending error otherwise).
    private nonisolated static func makeTokenAuth(tokenURL: URL) -> AccountDetails.Authentication {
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

    private nonisolated static func tokenResponseJSON(accessToken: String,
                                          expiresIn: Int = 3600) -> Data {
        return """
        {"access_token":"\(accessToken)","token_type":"Bearer","expires_in":\(expiresIn)}
        """.data(using: .utf8)!
    }

    // NOTE: the former `waitForCondition` RunLoop wall-clock poll was removed —
    // the one site that used it (Test `test_RefreshA_401_MarksOnlyAStale_NotB`)
    // now drains the main actor deterministically after the awaited refresh
    // completion instead of polling `authState` on a deadline. All other waits
    // in this file already JOIN real completion handlers via `fulfillment(of:)`.

    // MARK: - Test 1: Request built while A is current carries A's bearer
    //
    // Catches: deletion of the `accountsManager.userAccount(for: resolvedId)`
    // call in `request(for:)` (replaced with a global / stale account
    // reference). If the executor reads a globally-shared user account
    // instead of the resolved one, B's request could carry A's bearer
    // when both are present.

    func test_RequestForA_CarriesABearer() {
        libraryProvider.switchToA()
        let req = executor.request(for: apiURL_A)
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"),
                       "Bearer bearerA",
                       "Request built while A is current must carry bearerA — kills mutation that ignores resolved account in request(for:)")
    }

    func test_RequestForB_CarriesBBearer_NotA() {
        libraryProvider.switchToB()
        let req = executor.request(for: apiURL_B)
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"),
                       "Bearer bearerB",
                       "Request built while B is current must carry bearerB — kills cross-library bearer leak")
        XCTAssertNotEqual(req.value(forHTTPHeaderField: "Authorization"),
                          "Bearer bearerA",
                          "B's request must NOT carry A's token under any circumstance — kills any mutation that resolves currentUserAccount to a stale instance")
    }

    // MARK: - Test 2: GET hits library B's API with library B's bearer (end-to-end)
    //
    // Catches a regression that breaks the wire-level authorization on B's
    // outbound request (e.g. resolving via `AppContainer.production().accountsManager`
    // instead of the injected provider). Inspect via stub responder.

    func test_GET_ForLibraryB_SendsBBearerOverWire() async throws {
        libraryProvider.switchToB()

        let capturedAuth = LockIsolated<String?>(nil)
        let capturedHost = LockIsolated<String?>(nil)
        HTTPStubURLProtocol.register { @Sendable [apiURL_B] request in
            guard request.url == apiURL_B else { return nil }
            capturedAuth.value = request.value(forHTTPHeaderField: "Authorization")
            capturedHost.value = request.url?.host
            return .init(statusCode: 200, headers: nil, body: Data("ok".utf8))
        }

        let done = expectation(description: "GET completes")
        executor.GET(apiURL_B) { @Sendable _ in done.fulfill() }
        await fulfillment(of: [done], timeout: 5.0)

        XCTAssertEqual(capturedHost.value, "api.libraryB.example.com")
        XCTAssertEqual(capturedAuth.value, "Bearer bearerB",
                       "Wire-level: B's API must see B's bearer — kills any mutation that bypasses the injected accountsManager")
    }

    // MARK: - Test 3: Refresh for A's account does NOT touch B's token
    //
    // Catches a regression that writes the refreshed bearer back onto the
    // wrong account (e.g. always writes via
    // `accountsManager.currentUserAccount.setAuthToken` instead of the
    // resolved-by-accountId account). Crucial when refresh runs in
    // the background and the user has since switched libraries.

    func test_RefreshForA_DoesNotMutateBToken() async throws {
        libraryProvider.switchToA()
        await executor.resetRefreshAttemptCount()

        HTTPStubURLProtocol.register { @Sendable [tokenURL_A] request in
            guard request.url == tokenURL_A else { return nil }
            return .init(statusCode: 200,
                         headers: nil,
                         body: Self.tokenResponseJSON(accessToken: "freshA"))
        }

        // Snapshot B before refresh: must not change.
        let bBefore = libraryProvider.accountB.authToken

        // `@Sendable`: the executor calls this from its refresh Task. Formed
        // here without it, the closure is main-actor isolated and traps.
        let done = expectation(description: "refresh A done")
        executor.refreshTokenAndResume(task: nil,
                                       accountId: libraryProvider.uuidA) { @Sendable _ in
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5.0)

        XCTAssertEqual(libraryProvider.accountA.authToken, "freshA",
                       "A's bearer must be refreshed to freshA — kills deletion of setAuthToken on success")
        XCTAssertEqual(libraryProvider.accountB.authToken, bBefore,
                       "B's bearer must be UNCHANGED by A's refresh — kills mutation that writes to the wrong account on refresh success (PP-3702 regression class)")
        XCTAssertEqual(libraryProvider.accountB.authToken, "bearerB",
                       "Defensive: B still carries the original bearer literally")
    }

    // MARK: - Test 4: Refresh for A hits A's tokenURL, never B's
    //
    // Catches a regression that resolves tokenURL from
    // `currentUserAccount` instead of the explicitly-passed
    // `capturedAccountId`. If A's refresh runs while we've already
    // switched currency to B, the tokenURL must still be A's.

    func test_RefreshForA_AfterSwitchToB_StillHitsAsTokenURL() async throws {
        await executor.resetRefreshAttemptCount()

        let seenA = LockIsolated(0)
        let seenB = LockIsolated(0)
        HTTPStubURLProtocol.register { @Sendable [tokenURL_A, tokenURL_B] request in
            if request.url == tokenURL_A {
                seenA.withValue { $0 += 1 }
                return .init(statusCode: 200,
                             headers: nil,
                             body: Self.tokenResponseJSON(accessToken: "freshA"))
            }
            if request.url == tokenURL_B {
                seenB.withValue { $0 += 1 }
                return .init(statusCode: 200,
                             headers: nil,
                             body: Self.tokenResponseJSON(accessToken: "freshB-WRONG"))
            }
            return nil
        }

        // Currently A. Capture A's accountId then switch to B BEFORE
        // refresh fires — production passes the captured id through.
        libraryProvider.switchToA()
        let aId = libraryProvider.uuidA
        libraryProvider.switchToB()

        let done = expectation(description: "refresh A done")
        executor.refreshTokenAndResume(task: nil, accountId: aId) { @Sendable _ in
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5.0)

        XCTAssertEqual(seenA.value, 1,
                       "Refresh for A must hit A's tokenURL — kills mutation that resolves tokenURL via currentUserAccount instead of accountId")
        XCTAssertEqual(seenB.value, 0,
                       "Refresh for A must NOT hit B's tokenURL even after switching currency — kills cross-library tokenURL leak (kills `accountId ?? currentAccountId` mutation that drops the accountId arg)")
        XCTAssertEqual(libraryProvider.accountB.authToken, "bearerB",
                       "B's bearer untouched by A's refresh even with B as current")
    }

    // MARK: - PP-4986: a queued retry must carry the credentials of the
    // library its request was DISPATCHED for, not whichever library is
    // selected when the 401 arrives or when the queue drains.
    //
    // Review of the first attempt at this fix caught that recording the
    // account at refresh-start only NARROWS the window: every production
    // enqueue site resolves `currentAccountId` (TPPNetworkResponder:655 at
    // 401-receipt; BackgroundDownloadHandler:207 passes nil), so a patron who
    // switched libraries BEFORE the 401 still leaked. The account is now
    // stamped onto the task in `performDataTask` at dispatch and read back at
    // rebuild.
    //
    // This test is deliberately shaped like production: it passes library B as
    // the refresh-start account — exactly what the responder computes after a
    // switch — and asserts A wins anyway, because the TASK knows. A test that
    // hand-injected A through the seam would pass on the narrowing fix too, and
    // that is the version review rejected.

    /// Thread-safe collector: the stub runs on URLProtocol's thread while the
    /// assertions read. A bare Array here is a data race.
    private final class LockedHeaders: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        func append(_ v: String) { lock.lock(); values.append(v); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return values }
        var count: Int { all.count }
        var first: String? { all.first }
        var isEmpty: Bool { all.isEmpty }
    }

    func test_QueuedRetry_UsesTheDispatchAccount_NotTheOneCurrentAt401() async throws {
        await executor.resetRefreshAttemptCount()

        let observed = LockedHeaders()
        // Signalled by the RETRY arriving, so the test waits on the event rather
        // than on a clock. A fixed-deadline poll here starves under parallel sim
        // clones — recurrence class `parallel-clone-starvation`, which has
        // reddened this board repeatedly (STARVE-001).
        let sawRetry = expectation(description: "retried request reached the stub")
        HTTPStubURLProtocol.register { @Sendable [tokenURL_A, apiURL_A] request in
            if request.url == tokenURL_A {
                return .init(statusCode: 200,
                             headers: nil,
                             body: Self.tokenResponseJSON(accessToken: "freshA"))
            }
            if request.url == apiURL_A {
                observed.append(
                    request.value(forHTTPHeaderField: "Authorization") ?? "<none>")
                if observed.count == 2 { sawRetry.fulfill() }   // the retry, not the original
                return .init(statusCode: 200, headers: nil, body: Data())
            }
            return nil
        }

        // Dispatch a REAL request while A is current, so production's own
        // stamping runs. Hand-building a task would bypass the thing under test.
        libraryProvider.switchToA()
        let sent = expectation(description: "original request completes")
        let originalTask = executor.GET(request: URLRequest(url: apiURL_A),
                                        useTokenIfAvailable: true) { @Sendable _, _, _ in
            sent.fulfill()
        }
        await fulfillment(of: [sent], timeout: 5.0)   // STARVE-001-OK: HTTPStubURLProtocol always answers; no real network is reachable
        let dispatched = try XCTUnwrap(originalTask,
                                       "the executor must return the dispatched task")

        // The patron switches libraries. THEN the 401 arrives, so the account
        // the responder resolves is B — the wrong one.
        libraryProvider.switchToB()
        await executor.appendTokenRetryForTesting(
            dispatched, accountIdAtRefreshStart: libraryProvider.uuidB)

        let done = expectation(description: "refresh completes")
        executor.refreshTokenAndResume(task: nil, accountId: libraryProvider.uuidA) { @Sendable _ in
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5.0)   // STARVE-001-OK: HTTPStubURLProtocol always answers; no real network is reachable

        await fulfillment(of: [sawRetry], timeout: 5.0)   // STARVE-001-OK: fulfilled by the stub on the retry itself, not polled

        XCTAssertEqual(observed.count, 2,
                       "expected the original dispatch plus one retry — if this is 1 the assertion below is vacuous")
        XCTAssertEqual(observed.all.last, "Bearer freshA",
                       "PP-4986: the retry must carry the library the request was DISPATCHED for. 'Bearer bearerB' is the leak — the rebuild resolved the account current at 401 instead of the task's own provenance.")
        XCTAssertEqual(libraryProvider.accountB.authToken, "bearerB",
                       "B's stored bearer must be untouched by A's refresh-and-retry")
    }

    /// PP-4986: a retry for a library that signed out after dispatch carries no
    /// bearer. Keeping the original header would resend B's token; A's is the leak.
    func test_QueuedRetry_DispatchAccountSignedOut_SendsNoAuthorization() async throws {
        await executor.resetRefreshAttemptCount()

        let observed = LockedHeaders()
        let sawRetry = expectation(description: "retried request reached the stub")
        HTTPStubURLProtocol.register { [tokenURL_A, apiURL_B] request in
            if request.url == tokenURL_A {
                return .init(statusCode: 200,
                             headers: nil,
                             body: Self.tokenResponseJSON(accessToken: "freshA"))
            }
            if request.url == apiURL_B {
                observed.append(
                    request.value(forHTTPHeaderField: "Authorization") ?? "<none>")
                if observed.count == 2 { sawRetry.fulfill() }   // the retry, not the original
                return .init(statusCode: 200, headers: nil, body: Data())
            }
            return nil
        }

        libraryProvider.switchToB()
        let sent = expectation(description: "original request completes")
        let originalTask = executor.GET(request: executor.request(for: apiURL_B, accountId: libraryProvider.uuidB),
                                        useTokenIfAvailable: true) { _, _, _ in
            sent.fulfill()
        }
        await fulfillment(of: [sent], timeout: 5.0)   // STARVE-001-OK: the stub answers at once
        let dispatched = try XCTUnwrap(originalTask, "the executor must return the dispatched task")

        // B signs out before the retry is rebuilt.
        libraryProvider.accountB._credentials = nil
        await executor.appendTokenRetryForTesting(
            dispatched, accountIdAtRefreshStart: libraryProvider.uuidA)

        let done = expectation(description: "refresh completes")
        executor.refreshTokenAndResume(task: nil, accountId: libraryProvider.uuidA) { _ in
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5.0)   // STARVE-001-OK: the stub answers at once
        await fulfillment(of: [sawRetry], timeout: 5.0)   // STARVE-001-OK: fulfilled by the stub on the retry itself

        XCTAssertEqual(observed.all, ["Bearer bearerB", "<none>"],
                       "the original carries B's bearer; the retry must carry neither B's old bearer nor A's fresh one")
    }

    // MARK: - PP-4986 gap 2: a request BUILT for another library

    /// Review found that `executeRequest` resolves `currentAccountId` and
    /// discards whatever account the caller built the request for, so a 401
    /// retry authenticated as the wrong library.
    ///
    /// Asserted on the STAMP, deliberately, and an earlier version of this test
    /// got that wrong: it asserted the Authorization header on the wire, which
    /// `request(for:accountId:)` had already set when the request was BUILT. It
    /// passed with the overload's account ignored — a second vacuous test, in the
    /// fix for a vacuous test. The stamp is what the overload actually decides,
    /// and it is what the retry rebuild reads.
    func test_executeRequest_forANonCurrentLibrary_stampsThatLibraryOnTheTask() async throws {
        HTTPStubURLProtocol.register { @Sendable [apiURL_A] request in
            guard request.url == apiURL_A else { return nil }
            return .init(statusCode: 200, headers: nil, body: Data())
        }

        // B is selected; the request is built and dispatched FOR A.
        libraryProvider.switchToB()

        let done = expectation(description: "request completes")
        let task = executor.executeRequest(executor.request(for: apiURL_A,
                                                            accountId: libraryProvider.uuidA),
                                           enableTokenRefresh: false,
                                           accountId: libraryProvider.uuidA) { @Sendable _ in
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5.0)   // STARVE-001-OK: HTTPStubURLProtocol always answers; no real network is reachable

        let dispatched = try XCTUnwrap(task, "the executor must return the dispatched task")
        XCTAssertEqual(TaskProvenance.account(of: dispatched), libraryProvider.uuidA,
                       "PP-4986 gap 2: a request dispatched FOR library A must be stamped A even while B is selected — the stamp is what a 401 retry rebuilds from, so stamping B sends B's bearer to A's server")
    }

    /// The nil path must keep resolving the current library, or every existing
    /// caller changes behaviour silently. Without this, a fix that always used
    /// some other account would pass the test above.
    func test_executeRequest_withNoAccountNamed_stampsTheCurrentLibrary() async throws {
        HTTPStubURLProtocol.register { @Sendable [apiURL_B] request in
            guard request.url == apiURL_B else { return nil }
            return .init(statusCode: 200, headers: nil, body: Data())
        }

        libraryProvider.switchToB()

        let done = expectation(description: "request completes")
        let task = executor.executeRequest(executor.request(for: apiURL_B),
                                           enableTokenRefresh: false) { @Sendable _ in
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5.0)   // STARVE-001-OK: HTTPStubURLProtocol always answers; no real network is reachable

        let dispatched = try XCTUnwrap(task)
        XCTAssertEqual(TaskProvenance.account(of: dispatched), libraryProvider.uuidB,
                       "the two-argument form must be unchanged — nil means 'current', which is what every existing caller meant")
    }

    // MARK: - Test 5: Switching currency does not corrupt either token
    //
    // Catches a regression that mutates account state on a switch-currency
    // operation (e.g. clearing tokens). The two stored bearers must
    // survive any number of switch operations.

    func test_SwitchCurrency_PreservesBothBearers() {
        for _ in 0..<5 {
            libraryProvider.switchToA()
            XCTAssertEqual(executor.request(for: apiURL_A).value(forHTTPHeaderField: "Authorization"),
                           "Bearer bearerA")
            libraryProvider.switchToB()
            XCTAssertEqual(executor.request(for: apiURL_B).value(forHTTPHeaderField: "Authorization"),
                           "Bearer bearerB")
        }
        XCTAssertEqual(libraryProvider.accountA.authToken, "bearerA",
                       "Switching currency must not mutate A's stored token")
        XCTAssertEqual(libraryProvider.accountB.authToken, "bearerB",
                       "Switching currency must not mutate B's stored token")
    }

    // MARK: - Test 6: 401 from A's token endpoint marks ONLY A stale
    //
    // Catches a regression that broadens the markCredentialsStale call from
    // the resolved account to `currentUserAccount` or shared. A
    // wrong-account stale mark would force the user to re-sign-in on
    // a library they didn't even fail on.

    func test_RefreshA_401_MarksOnlyAStale_NotB() async throws {
        libraryProvider.switchToA()
        await executor.resetRefreshAttemptCount()

        XCTAssertEqual(libraryProvider.accountA.authState, .loggedIn)
        XCTAssertEqual(libraryProvider.accountB.authState, .loggedIn)

        HTTPStubURLProtocol.register { @Sendable [tokenURL_A] request in
            guard request.url == tokenURL_A else { return nil }
            return .init(statusCode: 401, headers: nil, body: Data("denied".utf8))
        }

        let done = expectation(description: "refresh fails")
        executor.refreshTokenAndResume(task: nil,
                                       accountId: libraryProvider.uuidA) { @Sendable _ in
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5.0)

        // `markCredentialsStale` runs on a @MainActor hop enqueued by the (now
        // completed) refresh. Drain the main actor once (FIFO) to settle it
        // deterministically instead of RunLoop-polling `authState` on a 2s
        // wall-clock ceiling that starves under parallel-sim-clone load.
        await MainActor.run {}

        XCTAssertEqual(libraryProvider.accountA.authState, .credentialsStale,
                       "A's auth state must be stale after A's 401")
        XCTAssertEqual(libraryProvider.accountB.authState, .loggedIn,
                       "B's auth state must remain logged-in after A's 401 — kills mutation that marks the wrong account stale (PP-3702 class)")
    }

    // MARK: - Test 7: 401 with problem document populates NSError.problemDocument
    //
    // Catches: deletion of the problem-document embedding branch in
    // `refreshTokenAndResume` (lines 532-544): when /token returns a
    // problem doc, the failure NSError must carry it under the
    // `problemDocument` userInfo key so downstream UI (sign-in modal)
    // can show "Expired Card" / "Account suspended" instead of the
    // generic "Invalid Credentials" fallback.

    func test_Refresh401WithProblemDocument_EmbedsDocumentInError() async throws {
        libraryProvider.switchToA()
        await executor.resetRefreshAttemptCount()

        let problemJson = """
        {
          "type": "http://librarysimplified.org/terms/problem/credentials-invalid",
          "title": "Expired Card",
          "status": 401,
          "detail": "Your library card has expired. Please renew it at any branch."
        }
        """
        HTTPStubURLProtocol.register { @Sendable [tokenURL_A] request in
            guard request.url == tokenURL_A else { return nil }
            return .init(
                statusCode: 401,
                headers: ["Content-Type": "application/api-problem+json"],
                body: Data(problemJson.utf8)
            )
        }

        let done = expectation(description: "refresh failure")
        let observed = LockIsolated<NSError?>(nil)
        executor.refreshTokenAndResume(task: nil,
                                       accountId: libraryProvider.uuidA) { @Sendable result in
            if case .failure(let err, _) = result {
                observed.value = err as NSError
            }
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5.0)
        let observedError = observed.value

        XCTAssertNotNil(observedError, "401 must surface as a failure")
        XCTAssertNotNil(observedError?.problemDocument,
                        "401 problem-doc body must embed the document into NSError.problemDocument — kills mutation that drops the problemDocument userInfo key in the failure branch")
        XCTAssertEqual(observedError?.problemDocument?.title, "Expired Card",
                       "Problem-doc title must round-trip — kills mutation that swaps in a fallback title")
        XCTAssertEqual(observedError?.problemDocument?.detail,
                       "Your library card has expired. Please renew it at any branch.",
                       "Problem-doc detail must round-trip — kills mutation that swaps in a fallback message")
        XCTAssertEqual(observedError?.userFriendlyTitle, "Expired Card",
                       "userFriendlyTitle must source from the embedded problem doc — kills mutation that hardcodes a generic title")
    }

    // MARK: - Test 8: 401 without a problem doc body falls back to plain NSError
    //
    // Catches a regression that ALWAYS embeds a (nil/empty) problem doc on
    // 401 — would mask real generic-401 errors with an empty problem
    // doc and degrade error messaging.

    func test_Refresh401_NoProblemDoc_HasNilProblemDocument() async throws {
        libraryProvider.switchToA()
        await executor.resetRefreshAttemptCount()

        HTTPStubURLProtocol.register { @Sendable [tokenURL_A] request in
            guard request.url == tokenURL_A else { return nil }
            // Plain text body — not a problem document.
            return .init(statusCode: 401,
                         headers: ["Content-Type": "text/plain"],
                         body: Data("unauthorized".utf8))
        }

        let done = expectation(description: "refresh failure")
        let observed = LockIsolated<NSError?>(nil)
        executor.refreshTokenAndResume(task: nil,
                                       accountId: libraryProvider.uuidA) { @Sendable result in
            if case .failure(let err, _) = result {
                observed.value = err as NSError
            }
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5.0)
        let observedError = observed.value

        XCTAssertNotNil(observedError)
        await drainMainQueueAsync()
        XCTAssertEqual(signInPresentations.value, 1,
                       "the refused refresh for the selected library asks for sign-in once, through the test's presenter")
        XCTAssertNil(observedError?.problemDocument,
                     "401 with non-problem-doc body must NOT carry a fabricated problemDocument — kills mutation that wraps every 401 in an empty problem doc")
    }

    // MARK: - Early refresh refused while the token is still valid
    //
    // A token inside the refresh window is refreshed before the request. When
    // the token endpoint refuses (a library-server outage answers 401
    // credentials/invalid), the request still goes out with the current token,
    // which the server accepts; a sign-in sheet then is for nothing.

    /// Sends a GET for library A through the completion entry and returns when
    /// its completion has run (the executor calls it exactly once).
    private func getA() async {
        await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
            executor.GET(apiURL_A) { @Sendable _ in finished.resume() }
        }
    }

    /// Signs library A in with a token that expires `in` seconds from now.
    private func setTokenA(expiringIn seconds: TimeInterval) {
        libraryProvider.switchToA()
        libraryProvider.accountA.setAuthToken("bearerA", barcode: "userA", pin: "pinA",
                                              expirationDate: Date().addingTimeInterval(seconds))
        libraryProvider.accountA.markLoggedIn()
    }

    /// The token endpoint refuses as during a library-server outage; the API
    /// accepts the current token. Returns the Authorization headers the API saw.
    private func stubRefusedRefreshAndAcceptingAPI() -> LockIsolated<[String?]> {
        let apiAuth = LockIsolated<[String?]>([])
        HTTPStubURLProtocol.register { @Sendable [tokenURL_A, apiURL_A, tokenPostsA] request in
            if request.url == tokenURL_A {
                tokenPostsA.withValue { $0 += 1 }
                let body = Data(#"{"type":"http://palaceproject.io/terms/problem/auth/unrecoverable/credentials/invalid","title":"Invalid credentials","status":401,"detail":"Error contacting authentication server"}"#.utf8)
                return .init(statusCode: 401, headers: ["Content-Type": "application/api-problem+json"], body: body)
            }
            if request.url == apiURL_A {
                apiAuth.withValue { $0.append(request.value(forHTTPHeaderField: "Authorization")) }
                return .init(statusCode: 200, headers: nil, body: Data("ok".utf8))
            }
            return nil
        }
        return apiAuth
    }

    /// A second request after the first refusal does not ask the token endpoint
    /// again (the refusal is remembered) and stays quiet too.
    func test_EarlyRefreshRefused_WithValidToken_CompletionRequest_OpensNoSignIn() async throws {
        setTokenA(expiringIn: 120)
        await executor.resetRefreshAttemptCount()
        let apiAuth = stubRefusedRefreshAndAcceptingAPI()

        for _ in 1...2 {
            await getA()
            await drainMainQueueAsync()
        }

        XCTAssertEqual(signInPresentations.value, 0, "a refused early refresh of a valid token opened the sign-in sheet")
        XCTAssertEqual(apiAuth.value, ["Bearer bearerA", "Bearer bearerA"],
                       "each request still goes out once, with the current token")
        XCTAssertEqual(tokenPostsA.value, 1, "the second early refresh sent the refused credentials again")
        XCTAssertEqual(libraryProvider.accountA.authState, .loggedIn,
                       "after a quiet refusal the account is signed in: its requests still succeed")
    }

    /// Same through the async entry.
    func test_EarlyRefreshRefused_WithValidToken_AsyncRequest_OpensNoSignIn() async throws {
        setTokenA(expiringIn: 120)
        await executor.resetRefreshAttemptCount()
        let apiAuth = stubRefusedRefreshAndAcceptingAPI()

        for _ in 1...2 {
            _ = await executor.execute(executor.request(for: apiURL_A), enableTokenRefresh: true, accountId: nil)
            await drainMainQueueAsync()
        }

        XCTAssertEqual(signInPresentations.value, 0, "a refused early refresh of a valid token opened the sign-in sheet")
        XCTAssertEqual(apiAuth.value, ["Bearer bearerA", "Bearer bearerA"],
                       "each request still goes out once, with the current token")
        XCTAssertEqual(tokenPostsA.value, 1, "the second early refresh sent the refused credentials again")
        XCTAssertEqual(libraryProvider.accountA.authState, .loggedIn,
                       "after a quiet refusal the account is signed in: its requests still succeed")
    }

    /// An expired token that the token endpoint refuses still asks for sign-in:
    /// only a refusal while the token is valid is quiet.
    func test_EarlyRefreshRefused_WithExpiredToken_OpensSignInOnce() async throws {
        setTokenA(expiringIn: -60)
        await executor.resetRefreshAttemptCount()
        _ = stubRefusedRefreshAndAcceptingAPI()

        await getA()
        await drainMainQueueAsync()

        XCTAssertEqual(signInPresentations.value, 1)
    }

    /// Same through the async entry.
    func test_EarlyRefreshRefused_WithExpiredToken_AsyncRequest_OpensSignInOnce() async throws {
        setTokenA(expiringIn: -60)
        await executor.resetRefreshAttemptCount()
        _ = stubRefusedRefreshAndAcceptingAPI()

        _ = await executor.execute(executor.request(for: apiURL_A), enableTokenRefresh: true, accountId: nil)
        await drainMainQueueAsync()

        XCTAssertEqual(signInPresentations.value, 1)
    }

    // MARK: - Test 9: TPPProblemDocument.isRecoverableAuthError detection
    //
    // Catches a regression in the recoverable-auth path-check in
    // TPPProblemDocument (e.g. inverting `contains`). Used by the
    // post-401 path to decide whether to re-auth or surface failure
    // to the user.

    func test_ProblemDocument_RecoverableVsUnrecoverableAuthError() throws {
        let recoverableJson = """
        {"type":"http://palaceproject.io/terms/problem/auth/recoverable/expired-token","title":"Expired Token","status":401,"detail":""}
        """
        let unrecoverableJson = """
        {"type":"http://palaceproject.io/terms/problem/auth/unrecoverable/invalid-credentials","title":"Bad Creds","status":401,"detail":""}
        """
        let unrelatedJson = """
        {"type":"http://librarysimplified.org/terms/problem/no-active-loan","title":"No Loan","status":404,"detail":""}
        """

        let recoverable = try TPPProblemDocument.fromData(Data(recoverableJson.utf8))
        let unrecoverable = try TPPProblemDocument.fromData(Data(unrecoverableJson.utf8))
        let unrelated = try TPPProblemDocument.fromData(Data(unrelatedJson.utf8))

        XCTAssertTrue(recoverable.isRecoverableAuthError,
                      "auth/recoverable/* must be flagged recoverable — kills mutation that inverts the `contains` check")
        XCTAssertFalse(recoverable.isUnrecoverableAuthError,
                       "recoverable error must NOT also be flagged unrecoverable — kills mutation that swaps the two predicates")

        XCTAssertTrue(unrecoverable.isUnrecoverableAuthError,
                      "auth/unrecoverable/* must be flagged unrecoverable")
        XCTAssertFalse(unrecoverable.isRecoverableAuthError,
                       "unrecoverable error must NOT also be flagged recoverable")

        XCTAssertFalse(unrelated.isRecoverableAuthError,
                       "Unrelated problem-doc types must NOT be flagged as auth errors")
        XCTAssertFalse(unrelated.isUnrecoverableAuthError,
                       "Unrelated problem-doc types must NOT be flagged as auth errors")
    }

    // MARK: - Test 10: Cross-library POST: body and Authorization isolated
    //
    // Catches a regression that lets a queued / retried POST land on the
    // wrong library's API endpoint with the other library's bearer.
    // POST body bytes are also pinned (idempotency for retried POSTs).

    func test_POST_ToLibraryB_CarriesBBearerAndBody() async throws {
        libraryProvider.switchToB()

        let postBody = Data(#"{"book_id":"B-42","idempotency_key":"k-B-42"}"#.utf8)

        let capturedAuth = LockIsolated<String?>(nil)
        let capturedBody = LockIsolated<Data?>(nil)
        let capturedHost = LockIsolated<String?>(nil)
        HTTPStubURLProtocol.register { @Sendable [apiURL_B] request in
            guard request.url == apiURL_B else { return nil }
            capturedAuth.value = request.value(forHTTPHeaderField: "Authorization")
            capturedHost.value = request.url?.host
            if let direct = request.httpBody {
                capturedBody.value = direct
            } else if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                var collected = Data()
                while stream.hasBytesAvailable {
                    let n = stream.read(&buffer, maxLength: buffer.count)
                    if n <= 0 { break }
                    collected.append(buffer, count: n)
                }
                capturedBody.value = collected
            }
            return .init(statusCode: 201, headers: nil, body: Data("created".utf8))
        }

        var req = executor.request(for: apiURL_B)
        req.httpMethod = "POST"
        req.httpBody = postBody
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let done = expectation(description: "POST completes")
        executor.POST(req, useTokenIfAvailable: true) { @Sendable _, _, _ in done.fulfill() }
        await fulfillment(of: [done], timeout: 5.0)

        XCTAssertEqual(capturedHost.value, "api.libraryB.example.com")
        XCTAssertEqual(capturedAuth.value, "Bearer bearerB",
                       "POST must carry B's bearer — kills cross-library leak on writes")
        XCTAssertEqual(capturedBody.value, postBody,
                       "POST body bytes must round-trip exactly — kills mutation that re-encodes / drops the body on the active-tasks path")
    }

    // MARK: - Test 11: Reachability surface returns a stable bool
    //
    // Documents (pins) the production contract that the reachability
    // surface is stable across two adjacent reads. The retry-queue
    // flush logic relies on this consistency — a flaky reachability
    // bool would re-flush forever.

    func test_Reachability_IsStableAcrossAdjacentReads() {
        // Read the live probe (`isConnectedToNetwork()`) on both sides to avoid
        // racing SCNetworkReachability's async path-monitor callback. The
        // earlier formulation compared `isConnected` (cached bool, updated by
        // the NWPathMonitor pathUpdateHandler) against `isConnectedToNetwork()`
        // (synchronous SCNetworkReachability probe) — those two surfaces can
        // legitimately disagree during the warm-up window before NWPathMonitor
        // delivers its first path update, which produced flakes under the
        // _resetForTesting() hook that rebuilt the container mid-suite.
        //
        // What we DO want to pin (the actual contract the retry-queue flush
        // depends on): the live probe is stable across adjacent reads — it
        // does not flip its return value between two synchronous calls.
        let reach = AppContainer.production().reachability
        let a = reach.isConnectedToNetwork()
        let b = reach.isConnectedToNetwork()
        let c = reach.isConnectedToNetwork()
        XCTAssertEqual(a, b,
                       "Reachability live probe must be stable for adjacent reads — kills mutation that flips internal state on read")
        XCTAssertEqual(b, c,
                       "Reachability live probe must be stable across three adjacent reads — kills mutation that toggles state on every call")
    }

    // MARK: - Test 12: Account switch does NOT cancel audiobook-related tasks
    //
    // The cancellation-on-switch contract: outbound non-audiobook
    // tasks must be cancellable when switching libraries (so they
    // don't complete against the wrong credentials), but audiobook
    // tasks are preserved. We pin both directions of
    // `ActiveTasksStore.cancelNonEssential`.

    func test_CancelNonEssential_PreservesAudiobookTasks() {
        // Drive the executor's transport. Build two task-like requests
        // and add them to the active-tasks store; observe which get
        // cancelled by `cancelNonEssentialTasks`.
        let audiobookURL = URL(string: "https://api.libraryA.example.com/audiobook/track-1.mp3")!
        let normalURL = apiURL_A

        let audioReq = URLRequest(url: audiobookURL)
        let normalReq = URLRequest(url: normalURL)
        let audioTask = executor.transport.urlSession.dataTask(with: audioReq)
        let normalTask = executor.transport.urlSession.dataTask(with: normalReq)
        executor.transport.activeTasksStore.add(audioTask)
        executor.transport.activeTasksStore.add(normalTask)

        executor.cancelNonEssentialTasks()

        // Both tasks were created and never resumed, so an untouched task
        // stays `.suspended`. `cancel()` moves a task to `.canceling` at once
        // and later to `.completed`, so a cancelled task can never read
        // `.suspended` here.
        XCTAssertEqual(audioTask.state, .suspended,
                       "Audiobook tasks must survive account-switch cancellation")
        XCTAssertTrue([URLSessionTask.State.canceling, .completed].contains(normalTask.state),
                      "Non-audiobook tasks must be cancelled on account switch; got \(normalTask.state.rawValue)")
    }

    // MARK: - Test 13: cancelNonEssential returns count and clears registry
    //
    // Catches a regression that drops the `tasks.removeAll` cleanup in
    // ActiveTasksStore.cancelNonEssential — a stale registry would
    // grow unbounded and the next cancel pass would re-cancel
    // already-cancelled tasks.

    func test_CancelNonEssential_ClearsTheRegistry() {
        let url1 = URL(string: "https://api.libraryA.example.com/x")!
        let url2 = URL(string: "https://api.libraryA.example.com/y")!
        let t1 = executor.transport.urlSession.dataTask(with: URLRequest(url: url1))
        let t2 = executor.transport.urlSession.dataTask(with: URLRequest(url: url2))
        executor.transport.activeTasksStore.add(t1)
        executor.transport.activeTasksStore.add(t2)

        let cancelledCount = executor.transport.activeTasksStore.cancelNonEssential()
        XCTAssertEqual(cancelledCount, 2,
                       "cancelNonEssential must return the count of cancelled tasks — kills off-by-one mutation in the loop")

        // A second pass must report 0 because the registry was cleared.
        let secondCount = executor.transport.activeTasksStore.cancelNonEssential()
        XCTAssertEqual(secondCount, 0,
                       "Re-running cancelNonEssential must report zero (registry was emptied) — kills mutation that omits the tasks.removeAll cleanup")
    }

    // MARK: - A library switch during a proactive refresh

    /// Waits for `sem` on a Dispatch thread so the cooperative pool stays free.
    private func signalled(_ sem: DispatchSemaphore) async -> DispatchTimeoutResult {
        await withCheckedContinuation { (c: CheckedContinuation<DispatchTimeoutResult, Never>) in
            DispatchQueue.global().async { c.resume(returning: sem.wait(timeout: .now() + 10.0)) }
        }
    }

    /// A request for A whose token is near expiry refreshes A's token first.
    /// Switching to B while that refresh is in flight must not change the
    /// bearer the request is sent with: it carries A's refreshed token.
    func test_ProactiveRefresh_SwitchToBMidRefresh_SendsAsRefreshedBearer() async {
        libraryProvider.switchToA()
        libraryProvider.accountA.setAuthToken("bearerA", barcode: "userA", pin: "pinA",
                                              expirationDate: Date().addingTimeInterval(60))
        let tokenRequested = DispatchSemaphore(value: 0)
        let releaseToken = DispatchSemaphore(value: 0)
        let sentBearers = LockIsolated<[String?]>([])
        HTTPStubURLProtocol.register { @Sendable [tokenURL_A, tokenURL_B, apiURL_A] request in
            if request.url == tokenURL_A {
                tokenRequested.signal()
                _ = releaseToken.wait(timeout: .now() + 10.0)
                return .init(statusCode: 200, headers: nil, body: Self.tokenResponseJSON(accessToken: "freshA"))
            }
            if request.url == tokenURL_B {
                return .init(statusCode: 200, headers: nil, body: Self.tokenResponseJSON(accessToken: "freshB-WRONG"))
            }
            guard request.url == apiURL_A else { return nil }
            sentBearers.withValue { $0.append(request.value(forHTTPHeaderField: "Authorization")) }
            return .init(statusCode: 200, headers: nil, body: Data("ok".utf8))
        }
        let request = executor.request(for: apiURL_A)
        let executor: TPPNetworkExecutor = self.executor

        async let sent = executor.execute(request, enableTokenRefresh: true, accountId: nil)
        let requested = await signalled(tokenRequested)
        libraryProvider.switchToB()
        releaseToken.signal()
        _ = await sent

        XCTAssertEqual(requested, .success, "the proactive refresh never reached A's token endpoint")
        XCTAssertEqual(sentBearers.value, ["Bearer freshA"],
                       "the request is sent once, with A's refreshed bearer")
        XCTAssertEqual(libraryProvider.accountB.authToken, "bearerB", "B's token is untouched")
    }

    // MARK: - A 401 or 2xx is attributed to the library the request was sent for

    /// A 401 for A that arrives after the patron switched to B refreshes A's
    /// token and leaves B alone; resolving B here marked B stale and retried with A's old token.
    func test_401ForA_ArrivingAfterSwitchToB_RefreshesA_AndLeavesBUntouched() async throws {
        libraryProvider.switchToA()
        await executor.resetRefreshAttemptCount()
        let firstRequestArrived = DispatchSemaphore(value: 0)
        let releaseFirstResponse = DispatchSemaphore(value: 0)
        let apiHits = LockIsolated(0)
        let retryAuth = LockIsolated<String?>(nil)
        let tokenHitsA = LockIsolated(0)
        let tokenHitsB = LockIsolated(0)
        HTTPStubURLProtocol.register { @Sendable [tokenURL_A, tokenURL_B, apiURL_A] request in
            if request.url == tokenURL_A {
                tokenHitsA.withValue { $0 += 1 }
                return .init(statusCode: 200, headers: nil, body: Self.tokenResponseJSON(accessToken: "freshA"))
            }
            if request.url == tokenURL_B {
                tokenHitsB.withValue { $0 += 1 }
                return .init(statusCode: 200, headers: nil, body: Self.tokenResponseJSON(accessToken: "freshB"))
            }
            guard request.url == apiURL_A else { return nil }
            let hit = apiHits.withValue { $0 += 1; return $0 }
            if hit == 1 {
                firstRequestArrived.signal()
                _ = releaseFirstResponse.wait(timeout: .now() + 10.0)
                return .init(statusCode: 401, headers: nil, body: nil)
            }
            retryAuth.value = request.value(forHTTPHeaderField: "Authorization")
            return .init(statusCode: 200, headers: nil, body: Data("ok".utf8))
        }
        let request = executor.request(for: apiURL_A)
        let executor: TPPNetworkExecutor = self.executor

        async let sent = executor.execute(request, enableTokenRefresh: false, accountId: nil)
        let arrived = await signalled(firstRequestArrived)
        libraryProvider.switchToB()
        releaseFirstResponse.signal()
        let result = await sent

        XCTAssertEqual(arrived, .success, "the request for A never reached the server")
        guard case .success = result else {
            return XCTFail("the retry for A should succeed with A's refreshed token; got \(result)")
        }
        XCTAssertEqual(tokenHitsB.value, 0, "B's token endpoint must not be requested for A's 401")
        XCTAssertEqual(tokenHitsA.value, 1, "A's token is the one refreshed")
        XCTAssertEqual(retryAuth.value, "Bearer freshA", "the retry carries A's refreshed bearer")
        XCTAssertEqual(libraryProvider.accountB.authState, .loggedIn, "B must not be marked stale by A's 401")
        XCTAssertEqual(libraryProvider.accountB.authToken, "bearerB", "B's token is untouched")
    }

    /// Settings sign-in for a second library with a wrong PIN: the 401 belongs
    /// to that library, which has no stored credentials, so the selected library is neither marked stale nor refreshed.
    func test_SignInForNonCurrentLibrary_WrongPIN401_LeavesCurrentLibrarySignedIn() async throws {
        libraryProvider.switchToB()
        libraryProvider.accountA._credentials = nil
        let tokenHitsB = LockIsolated(0)
        HTTPStubURLProtocol.register { @Sendable [tokenURL_B, apiURL_A] request in
            if request.url == tokenURL_B {
                tokenHitsB.withValue { $0 += 1 }
                return .init(statusCode: 200, headers: nil, body: Self.tokenResponseJSON(accessToken: "freshB"))
            }
            guard request.url == apiURL_A else { return nil }
            return .init(statusCode: 401, headers: nil, body: nil)
        }
        var request = URLRequest(url: apiURL_A)
        request.setValue("Basic d3Jvbmc6cGlu", forHTTPHeaderField: "Authorization")

        let result = await executor.execute(request, enableTokenRefresh: false, accountId: libraryProvider.uuidA)

        guard case .failure(_, let response) = result else {
            return XCTFail("a wrong PIN must fail sign-in; got \(result)")
        }
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 401, "the caller sees the server's 401")
        XCTAssertEqual(libraryProvider.accountB.authState, .loggedIn,
                       "a wrong PIN for another library must not mark the selected library stale")
        XCTAssertEqual(tokenHitsB.value, 0, "the selected library's token must not be refreshed")
    }

    /// A 2xx for A while both libraries are stale heals A, not the selected B.
    func test_2xxForNonCurrentLibrary_HealsThatLibrary_NotTheSelectedOne() async throws {
        libraryProvider.switchToB()
        libraryProvider.accountA.markCredentialsStale()
        libraryProvider.accountB.markCredentialsStale()
        HTTPStubURLProtocol.register { @Sendable [apiURL_A] request in
            guard request.url == apiURL_A else { return nil }
            return .init(statusCode: 200, headers: nil, body: Data("ok".utf8))
        }

        let result = await executor.execute(executor.request(for: apiURL_A, accountId: libraryProvider.uuidA),
                                            enableTokenRefresh: false,
                                            accountId: libraryProvider.uuidA)

        guard case .success = result else { return XCTFail("expected success; got \(result)") }
        XCTAssertEqual(libraryProvider.accountA.authState, .loggedIn,
                       "the server accepted A's credentials, so A is reconciled")
        XCTAssertEqual(libraryProvider.accountB.authState, .credentialsStale,
                       "B's credentials were not exercised and stay stale")
    }

    /// When the executor that sent a request is released before its 401
    /// arrives, the caller receives that 401 and no token is refreshed.
    func test_401AfterOwningExecutorReleased_CompletesWith401_WithoutRefreshing() async throws {
        libraryProvider.switchToA()
        let requestArrived = DispatchSemaphore(value: 0)
        let releaseResponse = DispatchSemaphore(value: 0)
        let tokenHits = LockIsolated(0)
        HTTPStubURLProtocol.register { @Sendable [tokenURL_A, tokenURL_B, apiURL_A] request in
            if request.url == tokenURL_A || request.url == tokenURL_B {
                tokenHits.withValue { $0 += 1 }
                return .init(statusCode: 200, headers: nil, body: Self.tokenResponseJSON(accessToken: "fresh"))
            }
            guard request.url == apiURL_A else { return nil }
            requestArrived.signal()
            _ = releaseResponse.wait(timeout: .now() + 10.0)
            return .init(statusCode: 401, headers: nil, body: nil)
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HTTPStubURLProtocol.self]
        var shortLived: TPPNetworkExecutor? = TPPNetworkExecutor(credentialsProvider: nil,
                                                                 cachingStrategy: .ephemeral,
                                                                 sessionConfiguration: config,
                                                                 accountsManager: libraryProvider,
                                                                 delegateQueue: nil)
        weak var released = shortLived
        let status = LockIsolated<Int?>(nil)
        let errorCode = LockIsolated<Int?>(nil)
        let done = expectation(description: "caller completion")
        // No local strong reference: the executor must be releasable below.
        _ = shortLived?.executeRequest(URLRequest(url: apiURL_A), enableTokenRefresh: false) { @Sendable result in
            if case .failure(let error, let response) = result {
                status.value = (response as? HTTPURLResponse)?.statusCode
                errorCode.value = (error as NSError).code
            }
            done.fulfill()
        }

        let arrived = await signalled(requestArrived)
        shortLived = nil
        XCTAssertNil(released, "precondition: the executor must be released while its request is in flight")
        releaseResponse.signal()
        await fulfillment(of: [done], timeout: 10.0)   // STARVE-001-OK: the stub answers as soon as it is released

        XCTAssertEqual(arrived, .success, "the request never reached the server")
        XCTAssertEqual(status.value, 401, "the caller receives the server's 401")
        XCTAssertNotEqual(errorCode.value, NSURLErrorCancelled, "the caller must not see a cancel in place of its 401")
        XCTAssertEqual(tokenHits.value, 0, "no token refresh runs once the sending executor is gone")
    }

    // MARK: - Browser re-authentication is for the selected library only

    private nonisolated static func makeSamlAuth() -> AccountDetails.Authentication {
        let json = """
        {
          "type": "http://librarysimplified.org/authtype/SAML-2.0",
          "links": [{"rel": "authenticate", "href": "https://idp.example.com/sso"}]
        }
        """
        let docAuth = try! JSONDecoder().decode(
            OPDS2AuthenticationDocument.Authentication.self, from: Data(json.utf8))
        return AccountDetails.Authentication(auth: docAuth)
    }

    private nonisolated static let samlExpiredProblem = Data(#"{"type":"http://librarysimplified.org/terms/problem/credentials-invalid","title":"SAML session expired","status":401}"#.utf8)

    /// A SAML library's 401 that lands after the patron switched to a token
    /// library must not start re-authentication, which acts on the selected library.
    func test_SamlLibrary401_ArrivingAfterSwitchToTokenLibrary_DoesNotDispatchReauth() async {
        libraryProvider.accountA._authDefinition = Self.makeSamlAuth()
        libraryProvider.switchToA()
        let dispatched = LockIsolated<[String]>([])
        executor.responder.dispatchBrowserReauth = { reason in
            dispatched.withValue { $0.append(String(describing: reason)) }
        }
        let requestArrived = DispatchSemaphore(value: 0)
        let releaseResponse = DispatchSemaphore(value: 0)
        let tokenHitsB = LockIsolated(0)
        HTTPStubURLProtocol.register { @Sendable [tokenURL_B, apiURL_A] request in
            if request.url == tokenURL_B {
                tokenHitsB.withValue { $0 += 1 }
                return .init(statusCode: 200, headers: nil, body: Self.tokenResponseJSON(accessToken: "freshB"))
            }
            guard request.url == apiURL_A else { return nil }
            requestArrived.signal()
            _ = releaseResponse.wait(timeout: .now() + 10.0)
            return .init(statusCode: 401, headers: ["Content-Type": "application/problem+json"],
                         body: Self.samlExpiredProblem)
        }
        let request = executor.request(for: apiURL_A)
        let executor: TPPNetworkExecutor = self.executor

        async let sent = executor.execute(request, enableTokenRefresh: false, accountId: nil)
        let arrived = await signalled(requestArrived)
        libraryProvider.switchToB()
        releaseResponse.signal()
        let result = await sent

        XCTAssertEqual(arrived, .success, "the request for A never reached the server")
        guard case .failure(_, let response) = result else {
            return XCTFail("the caller should receive the 401; got \(result)")
        }
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 401, "the caller sees the server's 401")
        XCTAssertEqual(dispatched.value, [], "re-authentication must not start for a library that is no longer selected")
        XCTAssertEqual(libraryProvider.accountB.authState, .loggedIn, "B is not marked stale by A's 401")
        XCTAssertEqual(tokenHitsB.value, 0, "B's token is not refreshed by A's 401")
    }

    /// The selected SAML library's own 401 still starts re-authentication.
    func test_SamlLibrary401_ForSelectedLibrary_DispatchesSamlReauth() async {
        libraryProvider.accountA._authDefinition = Self.makeSamlAuth()
        libraryProvider.switchToA()
        let dispatched = LockIsolated<[String]>([])
        executor.responder.dispatchBrowserReauth = { reason in
            dispatched.withValue { $0.append(String(describing: reason)) }
        }
        HTTPStubURLProtocol.register { @Sendable [apiURL_A] request in
            guard request.url == apiURL_A else { return nil }
            return .init(statusCode: 401, headers: ["Content-Type": "application/problem+json"],
                         body: Self.samlExpiredProblem)
        }

        let result = await executor.execute(executor.request(for: apiURL_A), enableTokenRefresh: false, accountId: nil)

        guard case .failure(_, let response) = result else {
            return XCTFail("the caller should receive the 401; got \(result)")
        }
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 401)
        XCTAssertEqual(dispatched.value, [String(describing: ReauthReason.samlSessionExpired)],
                       "the selected library's SAML 401 starts SAML re-authentication once")
    }
}
