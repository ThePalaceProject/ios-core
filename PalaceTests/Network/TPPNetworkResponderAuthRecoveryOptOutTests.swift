//
//  TPPNetworkResponderAuthRecoveryOptOutTests.swift
//  PalaceTests
//
//  A request sent with `executeWithoutAuthRecovery` (the analytics event)
//  completes a 401 as a plain failure: no stale mark, token refresh, retry or
//  browser re-authentication. Each case has a control showing an ordinary
//  executor request still recovers, so the opt-out cannot leak to it.
//

import XCTest
import PalaceCatalog
import PalaceNetwork
@testable import Palace
import PalaceBookModel

@MainActor
final class TPPNetworkResponderAuthRecoveryOptOutTests: XCTestCase {

    /// Not the selected library, so the 401 classifier has no host list to
    /// compare against and treats the 401 as the library's own.
    private static let tokenLibraryID = "optout-token-library"

    private let runID = UUID().uuidString
    private var libraryAccounts: TPPLibraryAccountMock!

    override func setUp() async throws {
        try await super.setUp()
        EgressRecorder.install()
        libraryAccounts = TPPLibraryAccountMock()
    }

    override func tearDown() async throws {
        EgressRecorder.uninstall()
        OptOutStubURLProtocol.forget(runID: runID)
        TaskFlagsRecordingURLProtocol.forget(runID: runID)
        libraryAccounts = nil
        try await super.tearDown()
    }

    // MARK: - Token library

    /// A 401 to the event sends no token request and no retry, and leaves the
    /// patron signed in.
    func testAnalytics401_tokenLibrary_doesNotRefreshRetryOrMarkStale() async throws {
        let user = try tokenUser(expiresIn: 3600)
        let executor = makeExecutor()
        EgressRecorder.respond(to: eventURL(), with: .init(status: 401))
        let network = CompletionObservingNetwork(base: executor)
        let queue = RecordingOfflineQueue()

        let analytics = TPPCirculationAnalytics(network: network, offlineQueue: queue)
        analytics.postEvent("open_book", for: CirculationAnalyticsTests.book(analyticsURL: analyticsURL()),
                            libraryAccountID: Self.tokenLibraryID)
        await analytics._awaitPendingSendsForTesting()

        XCTAssertEqual(network.lastStatus, 401)
        XCTAssertEqual(requests(to: eventURL()), 1, "no retry")
        XCTAssertEqual(requests(to: tokenURL()), 0, "no token refresh")
        XCTAssertEqual(user.authState, .loggedIn, "credentials are not marked stale")
        XCTAssertTrue(queue.entries.isEmpty)
        withExtendedLifetime(executor) {}
    }

    /// Control: the same 401 on an ordinary request refreshes the token and
    /// retries the request.
    func testOrdinary401_tokenLibrary_refreshesAndRetries() async throws {
        _ = try tokenUser(expiresIn: 3600)
        let executor = makeExecutor()
        EgressRecorder.respond(to: eventURL(), with: .init(status: 401))
        EgressRecorder.respond(to: tokenURL(), with: .init(
            body: Data(#"{"access_token":"fresh","token_type":"Bearer","expires_in":3600}"#.utf8)))
        let request = executor.request(for: eventURL(), accountId: Self.tokenLibraryID)

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            _ = executor.executeRequest(request, enableTokenRefresh: false,
                                        accountId: Self.tokenLibraryID) { _ in done.resume() }
        }

        XCTAssertEqual(requests(to: tokenURL()), 1, "the 401 refreshed the token")
        XCTAssertEqual(requests(to: eventURL()), 2, "and retried the request")
    }

    /// A token about to expire is not refreshed before the event is sent.
    func testAnalytics_nearExpiryToken_sendsTheEventWithoutATokenRequest() async throws {
        _ = try tokenUser(expiresIn: 30)
        let executor = makeExecutor()
        let network = CompletionObservingNetwork(base: executor)

        let analytics = TPPCirculationAnalytics(network: network, offlineQueue: RecordingOfflineQueue())
        analytics.postEvent("open_book", for: CirculationAnalyticsTests.book(analyticsURL: analyticsURL()),
                            libraryAccountID: Self.tokenLibraryID)
        await analytics._awaitPendingSendsForTesting()

        XCTAssertEqual(network.lastStatus, 200)
        XCTAssertEqual(EgressRecorder.recorded.compactMap { $0.url?.path }
                        .filter { $0.contains(runID) },
                       [eventURL().path], "the event is the only request; no token request precedes it")
        withExtendedLifetime(executor) {}
    }

    // MARK: - Browser-auth (SAML) library

    /// A 401 to the event starts no browser re-authentication, so no sign-in
    /// sheet appears over the book being opened.
    func testAnalytics401_samlLibrary_doesNotStartBrowserReauth() async throws {
        let user = samlUser()
        let reauths = LockIsolated(0)
        let executor = makeExecutor()
        executor.responder.dispatchBrowserReauth = { _ in reauths.withValue { $0 += 1 } }
        let base = try samlLibraryURL()
        OptOutStubURLProtocol.answer(base.appendingPathComponent("open_book"), status: 401)
        let network = CompletionObservingNetwork(base: executor)

        let analytics = TPPCirculationAnalytics(network: network, offlineQueue: RecordingOfflineQueue())
        analytics.postEvent("open_book", for: CirculationAnalyticsTests.book(analyticsURL: base),
                            libraryAccountID: libraryAccounts.tppAccountUUID)
        await analytics._awaitPendingSendsForTesting()

        XCTAssertEqual(network.lastStatus, 401)
        XCTAssertEqual(reauths.value, 0)
        XCTAssertEqual(user.authState, .loggedIn)
        withExtendedLifetime(executor) {}
    }

    /// Control: the same 401 on an ordinary request starts browser
    /// re-authentication once.
    func testOrdinary401_samlLibrary_startsBrowserReauth() async throws {
        _ = samlUser()
        let reauths = LockIsolated(0)
        let executor = makeExecutor()
        executor.responder.dispatchBrowserReauth = { _ in reauths.withValue { $0 += 1 } }
        let target = try samlLibraryURL().appendingPathComponent("open_book")
        OptOutStubURLProtocol.answer(target, status: 401)
        let request = executor.request(for: target, accountId: libraryAccounts.tppAccountUUID)

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            _ = executor.executeRequest(request, enableTokenRefresh: false,
                                        accountId: libraryAccounts.tppAccountUUID) { _ in done.resume() }
        }

        XCTAssertEqual(reauths.value, 1)
    }

    // MARK: - Credential state on success

    /// A 2xx to the event does not clear a stale mark: an analytics task never
    /// changes credential state in either direction.
    func testAnalytics2xx_doesNotClearAStaleMark() async throws {
        let user = try tokenUser(expiresIn: 3600)
        user.setAuthState(.credentialsStale)
        let executor = makeExecutor()
        let network = CompletionObservingNetwork(base: executor)

        let analytics = TPPCirculationAnalytics(network: network, offlineQueue: RecordingOfflineQueue())
        analytics.postEvent("open_book", for: CirculationAnalyticsTests.book(analyticsURL: analyticsURL()),
                            libraryAccountID: Self.tokenLibraryID)
        await analytics._awaitPendingSendsForTesting()

        XCTAssertEqual(network.lastStatus, 200)
        XCTAssertEqual(user.authState, .credentialsStale)
        withExtendedLifetime(executor) {}
    }

    /// Control: an ordinary authenticated 2xx clears the stale mark.
    func testOrdinary2xx_clearsAStaleMark() async throws {
        let user = try tokenUser(expiresIn: 3600)
        user.setAuthState(.credentialsStale)
        let executor = makeExecutor()
        let request = executor.request(for: eventURL(), accountId: Self.tokenLibraryID)
        XCTAssertNotNil(request.value(forHTTPHeaderField: "Authorization"), "precondition: authenticated request")

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            _ = executor.executeRequest(request, enableTokenRefresh: false,
                                        accountId: Self.tokenLibraryID) { _ in done.resume() }
        }

        XCTAssertEqual(user.authState, .loggedIn)
    }

    // MARK: - Response cache

    /// The event's response is not stored, even with the fallback caching that
    /// stores 2xx responses without cache headers.
    func testWillCacheResponse_noCachingTask_storesNothing() throws {
        let (responder, flagged, ordinary, proposed) = try cacheFixture()
        TaskProvenance.disableResponseCaching(on: flagged)

        var stored: CachedURLResponse?? = .none
        responder.urlSession(URLSession.shared, dataTask: flagged, willCacheResponse: proposed) { stored = .some($0) }
        XCTAssertEqual(stored.map { $0 == nil }, true, "a no-caching task's response is not cached")

        var control: CachedURLResponse?? = .none
        responder.urlSession(URLSession.shared, dataTask: ordinary, willCacheResponse: proposed) { control = .some($0) }
        XCTAssertEqual(control.map { $0 != nil }, true, "control: an ordinary response is cached")
    }

    /// Skipping auth recovery alone (the catalog preload, bearer refresh) keeps
    /// the response cache.
    func testWillCacheResponse_noAuthRecoveryOnly_isStillCached() throws {
        let (responder, flagged, _, proposed) = try cacheFixture()
        TaskProvenance.disableAuthRecovery(on: flagged)

        var stored: CachedURLResponse?? = .none
        responder.urlSession(URLSession.shared, dataTask: flagged, willCacheResponse: proposed) { stored = .some($0) }

        XCTAssertEqual(stored.map { $0 != nil }, true)
    }

    /// The analytics send sets both flags on the task it dispatches.
    func testAnalyticsSend_taskSkipsAuthRecoveryAndResponseCaching() async throws {
        _ = try tokenUser(expiresIn: 3600)
        EgressRecorder.respond(to: eventURL(), with: .init(status: 200))
        // Ahead of the recorder, which answers every request it sees.
        URLSessionConfiguration.injectedProtocolClasses.insert(TaskFlagsRecordingURLProtocol.self, at: 0)
        let executor = makeExecutor()
        let request = executor.authorizedRequest(for: eventURL(), accountId: Self.tokenLibraryID)

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            executor.send(request, accountId: Self.tokenLibraryID) { _, _ in done.resume() }
        }

        let flags = try XCTUnwrap(TaskFlagsRecordingURLProtocol.flags(for: eventURL()))
        XCTAssertTrue(flags.skipsAuthRecovery)
        XCTAssertTrue(flags.skipsResponseCaching)
    }

    /// The bearer-token refresh skips auth recovery but keeps caching.
    func testBearerTokenRefresh_taskSkipsAuthRecoveryOnly() async throws {
        _ = try tokenUser(expiresIn: 3600)
        EgressRecorder.respond(to: eventURL(), with: .init(status: 401))
        URLSessionConfiguration.injectedProtocolClasses.insert(TaskFlagsRecordingURLProtocol.self, at: 0)
        let executor = makeExecutor()

        _ = await MyBooksSimplifiedBearerToken.refreshToken(from: eventURL(), executor: executor,
                                                            accountId: Self.tokenLibraryID)

        let flags = try XCTUnwrap(TaskFlagsRecordingURLProtocol.flags(for: eventURL()))
        XCTAssertTrue(flags.skipsAuthRecovery)
        XCTAssertFalse(flags.skipsResponseCaching)
    }

    private func cacheFixture() throws -> (TPPNetworkResponder, URLSessionDataTask, URLSessionDataTask, CachedURLResponse) {
        let responder = TPPNetworkResponder(credentialsProvider: nil, useFallbackCaching: true)
        let session = URLSession(configuration: .ephemeral)
        let flagged = session.dataTask(with: eventURL())
        let ordinary = session.dataTask(with: eventURL())
        let response = try XCTUnwrap(HTTPURLResponse(url: eventURL(), statusCode: 200,
                                                     httpVersion: "HTTP/1.1", headerFields: nil))
        session.invalidateAndCancel()
        return (responder, flagged, ordinary, CachedURLResponse(response: response, data: Data("ok".utf8)))
    }

    // MARK: - Fixtures

    private func analyticsURL() -> URL {
        URL(string: "https://cm.egress.test/\(runID)/works/book-1/analytics")!
    }

    private func eventURL() -> URL { analyticsURL().appendingPathComponent("open_book") }

    private func tokenURL() -> URL { URL(string: "https://cm.egress.test/\(runID)/oauth/token")! }

    /// On the selected library's own host, which browser re-authentication requires.
    private func samlLibraryURL() throws -> URL {
        let catalog = try XCTUnwrap(libraryAccounts.tppAccount.catalogUrl.flatMap(URL.init(string:)))
        let host = try XCTUnwrap(catalog.host)
        return URL(string: "https://\(host)/\(runID)/works/book-1/analytics")!
    }

    private func requests(to url: URL) -> Int {
        EgressRecorder.recorded.filter { EgressRecorder.key(for: $0.url) == EgressRecorder.key(for: url) }.count
    }

    private func tokenUser(expiresIn seconds: TimeInterval) throws -> TPPUserAccountMock {
        let json = """
        {"type":"http://thepalaceproject.org/authtype/basic-token",
         "links":[{"rel":"authenticate","href":"\(tokenURL().absoluteString)"}]}
        """
        let docAuth = try JSONDecoder().decode(OPDS2AuthenticationDocument.Authentication.self,
                                                from: Data(json.utf8))
        let user = TPPUserAccountMock()
        user._authDefinition = AccountDetails.Authentication(auth: docAuth)
        user._credentials = .token(authToken: "stale-token", barcode: "user-12345", pin: "1234",
                                   expirationDate: Date().addingTimeInterval(seconds))
        user.markLoggedIn()
        libraryAccounts.userAccountResolver = { _ in user }
        return user
    }

    private func samlUser() -> TPPUserAccountMock {
        let user = TPPUserAccountMock()
        user._authDefinition = libraryAccounts.samlAuthentication
        user._credentials = .token(authToken: "saml-token", barcode: nil, pin: nil,
                                   expirationDate: Date().addingTimeInterval(3600))
        user.markLoggedIn()
        libraryAccounts.userAccountResolver = { _ in user }
        return user
    }

    private func makeExecutor() -> TPPNetworkExecutor {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OptOutStubURLProtocol.self, NoNetworkURLProtocol.self]
        return TPPNetworkExecutor(cachingStrategy: .ephemeral,
                                  sessionConfiguration: config,
                                  accountsManager: libraryAccounts,
                                  delegateQueue: nil)
    }
}

/// Answers requests whose path carries a registered run ID; the SAML cases
/// need the selected library's real host, which `EgressRecorder` does not serve.
private final class OptOutStubURLProtocol: URLProtocol {
    private static let answers = LockIsolated<[String: Int]>([:])

    static func answer(_ url: URL, status: Int) {
        answers.withValue { $0[url.path] = status }
    }

    static func forget(runID: String) {
        answers.withValue { $0 = $0.filter { !$0.key.contains(runID) } }
    }

    override static func canInit(with request: URLRequest) -> Bool {
        guard let path = request.url?.path else { return false }
        return answers.value[path] != nil
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let status = Self.answers.value[url.path] else { return }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Records the provenance flags of each task the session starts, then declines
/// it so the next protocol class answers. Keyed by URL path.
final class TaskFlagsRecordingURLProtocol: URLProtocol {
    struct Flags {
        let skipsAuthRecovery: Bool
        let skipsResponseCaching: Bool
    }

    private static let seen = LockIsolated<[String: Flags]>([:])

    static func flags(for url: URL) -> Flags? { seen.value[url.path] }

    static func forget(runID: String) {
        seen.withValue { $0 = $0.filter { !$0.key.contains(runID) } }
    }

    override static func canInit(with task: URLSessionTask) -> Bool {
        if let path = (task.currentRequest ?? task.originalRequest)?.url?.path {
            let flags = Flags(skipsAuthRecovery: TaskProvenance.skipsAuthRecovery(task),
                              skipsResponseCaching: TaskProvenance.skipsResponseCaching(task))
            seen.withValue { $0[path] = flags }
        }
        return false
    }

    override static func canInit(with request: URLRequest) -> Bool { false }
}
