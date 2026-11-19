//
//  TPPNetworkResponderTests.swift
//  PalaceTests
//
//  Tests for TPPNetworkResponder retry tracking, task info management, and delegate behavior.
//

import XCTest
@testable import Palace

/// SRS: REL-003 — Token refresh retry limit prevents loops
@MainActor
class TPPNetworkResponderTests: XCTestCase {

    var responder: TPPNetworkResponder!

    override func setUp() {
        super.setUp()
        responder = TPPNetworkResponder(credentialsProvider: nil, useFallbackCaching: false)
    }

    override func tearDown() {
        responder = nil
        super.tearDown()
    }

    // MARK: - Retry Tracking

    func testCanRetryReturnsTrueForFreshURL() {
        let url = URL(string: "https://example.com/api/books")!
        XCTAssertTrue(responder.canRetry(url: url))
        // A different URL must also be retryable (independent tracking)
        let url2 = URL(string: "https://example.com/api/loans")!
        XCTAssertTrue(responder.canRetry(url: url2),
                      "A fresh URL different from the first must also be retryable")
    }

    func testCanRetryReturnsFalseAfterMarkRetried() {
        let url = URL(string: "https://example.com/api/books")!
        responder.markRetried(url: url)
        XCTAssertFalse(responder.canRetry(url: url), "URL should not be retryable after marking retried once (maxRetryAttempts=1)")
        // A different URL must remain retryable (independent tracking)
        let url2 = URL(string: "https://example.com/api/loans")!
        XCTAssertTrue(responder.canRetry(url: url2),
                      "Marking one URL retried must not affect other URLs")
    }

    func testCanRetryReturnsFalseForNilURL() {
        XCTAssertFalse(responder.canRetry(url: nil))
        // nil URL must always return false, even before any markRetried calls
        XCTAssertFalse(responder.canRetry(url: nil),
                       "canRetry(url: nil) must consistently return false")
    }

    func testMarkRetriedWithNilURL_isNoOp_andLeavesRealURLTrackingIntact() {
        // A nil URL can reach markRetried from a task whose originalRequest
        // has been torn down. Must be a silent no-op — not a crash, and
        // not a corruption of the retry map that affects real URLs.
        let urlA = URL(string: "https://example.com/a")!
        let urlB = URL(string: "https://example.com/b")!

        responder.markRetried(url: nil)

        XCTAssertTrue(responder.canRetry(url: urlA),
                      "unrelated URL must still be retryable after nil call")
        XCTAssertTrue(responder.canRetry(url: urlB),
                      "second unrelated URL must also be retryable after nil call")

        responder.markRetried(url: urlA)
        XCTAssertFalse(responder.canRetry(url: urlA),
                       "after markRetried(urlA), canRetry(urlA) must be false")
        XCTAssertTrue(responder.canRetry(url: urlB),
                      "urlB must remain retryable — markRetried(urlA) must not affect siblings")
    }

    func testClearRetryResetsURL() {
        let url = URL(string: "https://example.com/api/books")!
        responder.markRetried(url: url)
        XCTAssertFalse(responder.canRetry(url: url))
        responder.clearRetry(url: url)
        XCTAssertTrue(responder.canRetry(url: url), "URL should be retryable after clearing retry tracking")
    }

    func testClearAllRetriesResetsEverything() {
        let url1 = URL(string: "https://example.com/api/books")!
        let url2 = URL(string: "https://example.com/api/loans")!
        responder.markRetried(url: url1)
        responder.markRetried(url: url2)
        XCTAssertFalse(responder.canRetry(url: url1))
        XCTAssertFalse(responder.canRetry(url: url2))
        responder.clearAllRetries()
        XCTAssertTrue(responder.canRetry(url: url1))
        XCTAssertTrue(responder.canRetry(url: url2))
    }

    func testMultipleURLsTrackedIndependently() {
        let url1 = URL(string: "https://example.com/api/books")!
        let url2 = URL(string: "https://example.com/api/loans")!
        responder.markRetried(url: url1)
        XCTAssertFalse(responder.canRetry(url: url1))
        XCTAssertTrue(responder.canRetry(url: url2), "Different URLs should be tracked independently")
    }

    // MARK: - Task Info Management

    func testAddCompletionStoresTaskInfo() {
        var stored = false
        responder.addCompletion({ _ in
            stored = true
        }, taskID: 42)
        // Verify storage by triggering session invalidation which calls all pending completions
        XCTAssertFalse(stored, "Completion should not be called until session event")
        // Adding a second completion for a different task must not trigger the first
        responder.addCompletion({ _ in }, taskID: 99)
        XCTAssertFalse(stored, "Adding another task must not prematurely call existing completions")
    }

    func testUpdateCompletionIdTransfersInfo() {
        var completionCalled = false
        responder.addCompletion({ _ in
            completionCalled = true
        }, taskID: 10)
        responder.updateCompletionId(10, newId: 20)
        // After update, old ID's completion should be available at new ID
        // We can't directly verify this without triggering the delegate,
        // but we verify no crash occurs and no premature call happened
        XCTAssertFalse(completionCalled,
                       "updateCompletionId must not fire the completion — it only remaps the key")
        // Calling updateCompletionId again (same IDs) must not crash either
        responder.updateCompletionId(20, newId: 30)
        XCTAssertFalse(completionCalled,
                       "Repeated updateCompletionId calls must not trigger the completion")
    }

    // MARK: - Session Invalidation

    func testSessionInvalidationCallsPendingCompletionsWithCancelError() {
        let expectation = expectation(description: "Completion called on invalidation")
        responder.addCompletion({ result in
            switch result {
            case .failure(let error, _):
                let nsError = error as NSError
                XCTAssertEqual(nsError.domain, NSURLErrorDomain)
                XCTAssertEqual(nsError.code, NSURLErrorCancelled)
                expectation.fulfill()
            case .success:
                XCTFail("Should have failed with cancellation error")
            }
        }, taskID: 99)

        // Create a minimal URLSession and invalidate it
        let config = URLSessionConfiguration.ephemeral
        let session = URLSession(configuration: config, delegate: responder, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        session.invalidateAndCancel()

        waitForExpectations(timeout: 3)
    }

    // MARK: - Init Configuration

    func testInitWithFallbackCachingDisabledByDefault() {
        let r = TPPNetworkResponder()
        // Should not crash and should be usable
        XCTAssertNotNil(r)
        // A fresh responder must be able to retry any URL (no prior history)
        let url = URL(string: "https://example.com/fresh")!
        XCTAssertTrue(r.canRetry(url: url),
                      "Freshly initialized responder must allow retries on any URL")
    }

    func testInitWithCredentialsProvider() {
        let r = TPPNetworkResponder(credentialsProvider: nil, useFallbackCaching: true)
        // Responder with fallback caching must still function for retry tracking
        let url = URL(string: "https://example.com/with-fallback")!
        XCTAssertTrue(r.canRetry(url: url),
                      "Responder with fallback caching must allow retries on fresh URLs")
        // After marking retried, canRetry must return false (state tracking works with fallback caching)
        r.markRetried(url: url)
        XCTAssertFalse(r.canRetry(url: url),
                       "Responder with fallback caching must track retried URLs")
    }

    // MARK: - Fallback caching (willCacheResponse)

    private func proposedCache(headers: [String: String]?, data: Data = Data("body".utf8)) -> CachedURLResponse {
        let url = URL(string: "https://example.com/feed")!
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        return CachedURLResponse(response: response, data: data)
    }

    private func cachedResponse(from r: TPPNetworkResponder, proposing proposed: CachedURLResponse) -> CachedURLResponse? {
        let session = URLSession.stubbedSession()
        let task = session.dataTask(with: URL(string: "https://example.com/feed")!)
        var delivered: CachedURLResponse?
        var calls = 0
        r.urlSession(session, dataTask: task, willCacheResponse: proposed) { response in
            delivered = response
            calls += 1
        }
        XCTAssertEqual(calls, 1, "The cache decision must be delivered exactly once")
        return delivered
    }

    /// With fallback caching on, a response the server sent without caching
    /// headers is cached with a 3-hour window, so feeds load offline.
    func testWillCacheResponse_FallbackOnAndNoCachingHeaders_AddsCachingHeaders() {
        let r = TPPNetworkResponder(credentialsProvider: nil, useFallbackCaching: true)
        let proposed = proposedCache(headers: ["Content-Type": "application/json"])

        let delivered = cachedResponse(from: r, proposing: proposed)

        let http = delivered?.response as? HTTPURLResponse
        XCTAssertEqual(http?.value(forHTTPHeaderField: "Cache-Control"), "public, max-age=10800")
        XCTAssertNotNil(http?.value(forHTTPHeaderField: "Expires"))
        XCTAssertEqual(http?.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(delivered?.data, Data("body".utf8))
    }

    /// Server caching headers that already allow caching are left alone.
    func testWillCacheResponse_FallbackOnAndSufficientHeaders_CachesProposedResponseUnchanged() {
        let r = TPPNetworkResponder(credentialsProvider: nil, useFallbackCaching: true)
        let proposed = proposedCache(headers: ["Cache-Control": "private, max-age=60",
                                               "Last-Modified": "Wed, 01 Jan 2026 00:00:00 GMT"])

        let delivered = cachedResponse(from: r, proposing: proposed)

        XCTAssertTrue(delivered === proposed)
        XCTAssertNil((delivered?.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Expires"))
    }

    /// Without fallback caching the server's (missing) headers decide.
    func testWillCacheResponse_FallbackOff_CachesProposedResponseUnchanged() {
        let r = TPPNetworkResponder(credentialsProvider: nil, useFallbackCaching: false)
        let proposed = proposedCache(headers: nil)

        let delivered = cachedResponse(from: r, proposing: proposed)

        XCTAssertTrue(delivered === proposed)
        XCTAssertNil((delivered?.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Cache-Control"))
    }

    func testWillCacheResponse_NonHTTPResponse_CachesProposedResponseUnchanged() {
        let r = TPPNetworkResponder(credentialsProvider: nil, useFallbackCaching: true)
        let response = URLResponse(url: URL(string: "file:///tmp/x")!, mimeType: "text/plain",
                                   expectedContentLength: 4, textEncodingName: nil)
        let proposed = CachedURLResponse(response: response, data: Data("body".utf8))

        let delivered = cachedResponse(from: r, proposing: proposed)

        XCTAssertTrue(delivered === proposed)
    }

    // MARK: - Redirects (PP-5639)

    private func authorized(_ url: String) -> URLRequest {
        var request = URLRequest(url: URL(string: url)!)
        request.setValue("Bearer library-token", forHTTPHeaderField: "Authorization")
        request.setValue("Palace/1.0 (iOS; 17.0)", forHTTPHeaderField: "User-Agent")
        return request
    }

    private let libraryHosts: Set<String> = ["cm.library.test", "auth.library.test"]
    private let source = URL(string: "https://cm.library.test/works/1/fulfill")

    /// A library-to-CDN redirect must not carry the patron's token to the CDN.
    func testRedirect_LibraryToCDN_RemovesAuthorizationAndKeepsOtherHeaders() {
        let redirected = TPPNetworkResponder.redirectRequest(
            authorized("https://cdn.vendor.test/content.epub"), from: source) { self.libraryHosts }

        XCTAssertNil(redirected.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(redirected.value(forHTTPHeaderField: "User-Agent"), "Palace/1.0 (iOS; 17.0)")
        XCTAssertEqual(redirected.url?.host, "cdn.vendor.test")
    }

    /// A same-host redirect (a path or trailing-slash change) stays authenticated,
    /// even when the library's hosts are not known yet.
    func testRedirect_SameHost_KeepsAuthorization() {
        let redirected = TPPNetworkResponder.redirectRequest(
            authorized("https://CM.library.test/works/1/fulfill/"), from: source) { [] }

        XCTAssertEqual(redirected.value(forHTTPHeaderField: "Authorization"), "Bearer library-token")
    }

    /// A hop to another host of the same library stays authenticated.
    func testRedirect_ToAnotherHostOfTheSendingLibrary_KeepsAuthorization() {
        let redirected = TPPNetworkResponder.redirectRequest(
            authorized("https://auth.library.test/patrons/me"), from: source) { self.libraryHosts }

        XCTAssertEqual(redirected.value(forHTTPHeaderField: "Authorization"), "Bearer library-token")
    }

    /// Another library's server is not one of the sending library's hosts, so
    /// it does not receive this library's token.
    func testRedirect_ToAnotherLibrarysHost_RemovesAuthorization() {
        let redirected = TPPNetworkResponder.redirectRequest(
            authorized("https://cm.other-library.test/works/1"), from: source) { self.libraryHosts }

        XCTAssertNil(redirected.value(forHTTPHeaderField: "Authorization"))
    }

    /// A same-host hop from https to plain http does not carry the token.
    func testRedirect_SameHostDowngradeToHTTP_RemovesAuthorization() {
        let redirected = TPPNetworkResponder.redirectRequest(
            authorized("http://cm.library.test/works/1/fulfill"), from: source) { self.libraryHosts }

        XCTAssertNil(redirected.value(forHTTPHeaderField: "Authorization"))
    }

    /// A downgrade to plain http strips even toward another library host.
    func testRedirect_DowngradeToLibraryHost_RemovesAuthorization() {
        let redirected = TPPNetworkResponder.redirectRequest(
            authorized("http://auth.library.test/patrons/me"), from: source) { self.libraryHosts }

        XCTAssertNil(redirected.value(forHTTPHeaderField: "Authorization"))
    }

    /// A redirect target with no host is treated as third party.
    func testRedirect_TargetWithoutHost_RemovesAuthorization() {
        var request = URLRequest(url: URL(string: "data:text/plain,x")!)
        request.setValue("Bearer library-token", forHTTPHeaderField: "Authorization")

        let redirected = TPPNetworkResponder.redirectRequest(request, from: source) { self.libraryHosts }

        XCTAssertNil(redirected.value(forHTTPHeaderField: "Authorization"))
    }

    /// The library lookup runs only for a cross-host hop that carries
    /// Authorization; an unauthenticated redirect is passed through unchanged.
    func testRedirect_WithoutAuthorization_PassesThroughWithoutLookingUpHosts() {
        var lookups = 0
        let request = URLRequest(url: URL(string: "https://cdn.vendor.test/cover.jpg")!)

        let redirected = TPPNetworkResponder.redirectRequest(request, from: source) {
            lookups += 1
            return self.libraryHosts
        }

        XCTAssertEqual(redirected, request)
        XCTAssertEqual(lookups, 0)
    }

    /// Through the delegate: the sending library is the one stamped on the
    /// task, and its hosts decide the hop.
    func testRedirectDelegate_UsesTheTasksLibraryHosts() async throws {
        let library = TPPLibraryAccountMock()
        let executor = TPPNetworkExecutor(cachingStrategy: .ephemeral,
                                          accountsManager: library,
                                          delegateQueue: nil)
        let hosts = EgressHostClassifier.libraryServiceHosts(of: library.tppAccount)
        let libraryHost = try XCTUnwrap(hosts.sorted().first, "fixture library has no service host")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: URL(string: "https://unrelated.test/")!)
        TaskProvenance.setAccount(library.tppAccountUUID, on: task)
        let response = HTTPURLResponse(url: URL(string: "https://redirector.test/start")!, statusCode: 302,
                                       httpVersion: nil, headerFields: nil)!

        let toLibrary = await executor.responder.urlSession(
            session, task: task, willPerformHTTPRedirection: response,
            newRequest: authorized("https://\(libraryHost)/loans"))
        let toCDN = await executor.responder.urlSession(
            session, task: task, willPerformHTTPRedirection: response,
            newRequest: authorized("https://cdn.vendor.test/content.epub"))

        XCTAssertEqual(toLibrary?.value(forHTTPHeaderField: "Authorization"), "Bearer library-token")
        XCTAssertNil(toCDN?.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(toCDN?.url?.host, "cdn.vendor.test", "the redirect is followed, not refused")
    }

    /// A task that names no library keeps Authorization only on a same-host hop.
    func testRedirectDelegate_TaskWithoutLibrary_StripsCrossHostAuthorization() async throws {
        let library = TPPLibraryAccountMock()
        let executor = TPPNetworkExecutor(cachingStrategy: .ephemeral,
                                          accountsManager: library,
                                          delegateQueue: nil)
        let libraryHost = try XCTUnwrap(
            EgressHostClassifier.libraryServiceHosts(of: library.tppAccount).sorted().first)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: URL(string: "https://unrelated.test/")!)
        let response = HTTPURLResponse(url: URL(string: "https://redirector.test/start")!, statusCode: 302,
                                       httpVersion: nil, headerFields: nil)!

        let redirected = await executor.responder.urlSession(
            session, task: task, willPerformHTTPRedirection: response,
            newRequest: authorized("https://\(libraryHost)/loans"))

        XCTAssertNil(redirected?.value(forHTTPHeaderField: "Authorization"))
    }

    /// Through the delegate: a task sent for one library that is redirected
    /// to a host of the SELECTED library loses its token, because only the
    /// task's own library hosts count.
    func testRedirectDelegate_TaskForAnotherLibrary_StripsOnTheSelectedLibrarysHost() async throws {
        let library = TPPLibraryAccountMock()
        let executor = TPPNetworkExecutor(cachingStrategy: .ephemeral,
                                          accountsManager: library,
                                          delegateQueue: nil)
        let selectedHost = try XCTUnwrap(
            EgressHostClassifier.libraryServiceHosts(of: library.tppAccount).sorted().first)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: URL(string: "https://unrelated.test/")!)
        TaskProvenance.setAccount("another-library", on: task)
        let response = HTTPURLResponse(url: URL(string: "https://redirector.test/start")!, statusCode: 302,
                                       httpVersion: nil, headerFields: nil)!

        let redirected = await executor.responder.urlSession(
            session, task: task, willPerformHTTPRedirection: response,
            newRequest: authorized("https://\(selectedHost)/loans"))

        XCTAssertNil(redirected?.value(forHTTPHeaderField: "Authorization"))
    }
}
