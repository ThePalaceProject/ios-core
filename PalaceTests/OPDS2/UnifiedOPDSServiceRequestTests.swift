//
//  UnifiedOPDSServiceRequestTests.swift
//  PalaceTests
//
//  What `UnifiedOPDSService` puts on the wire: the app identity on every
//  request, and the library's bearer only when the caller asks for it.
//

import XCTest
import PalaceCatalog
@testable import Palace

@MainActor
final class UnifiedOPDSServiceRequestTests: XCTestCase {

    private var library: TPPLibraryAccountMock!
    private var executor: TPPNetworkExecutor!

    override func setUp() {
        super.setUp()
        HTTPStubURLProtocol.reset()
        library = TPPLibraryAccountMock()
        let account = TPPUserAccountMock()
        account._credentials = .token(authToken: "opds-token", barcode: "12345", pin: "1234",
                                      expirationDate: Date().addingTimeInterval(3600))
        account.markLoggedIn()
        library.userAccountResolver = { _ in account }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TaskFlagsRecordingURLProtocol.self, HTTPStubURLProtocol.self]
        executor = TPPNetworkExecutor(cachingStrategy: .ephemeral,
                                      sessionConfiguration: config,
                                      accountsManager: library,
                                      delegateQueue: nil)
    }

    override func tearDown() {
        HTTPStubURLProtocol.reset()
        executor = nil
        library = nil
        super.tearDown()
    }

    private static let feedBody = Data(#"{"metadata":{"title":"Root"},"links":[],"publications":[]}"#.utf8)

    /// Answers `url` with an OPDS2 feed and records each request it sees.
    private func stubFeed(_ url: URL, status: Int = 200) -> LockIsolated<[URLRequest]> {
        let seen = LockIsolated<[URLRequest]>([])
        HTTPStubURLProtocol.register { request in
            guard request.url == url else { return nil }
            seen.withValue { $0.append(request) }
            return .init(statusCode: status, headers: ["Content-Type": "application/opds+json"],
                         body: status == 200 ? Self.feedBody : nil)
        }
        return seen
    }

    private func makeService() -> UnifiedOPDSService {
        let executor = self.executor!
        let memoryOnly = OPDS2FeedCache.Configuration(staleTTL: 300, maxAge: 3600,
                                                      maxMemoryEntries: 10, persistToDisk: false)
        return UnifiedOPDSService(opds2Cache: OPDS2FeedCache(configuration: memoryOnly),
                                  opds1Cache: OPDS1FeedCache(),
                                  executorProvider: { executor },
                                  opds1FeedService: OPDSFeedService(executorProvider: { executor }))
    }

    /// The catalog preload fetch: app User-Agent, no credentials.
    func testFetchFeed_WithoutToken_SendsAppIdentityAndNoAuthorization() async throws {
        let url = URL(string: "https://cm.example.com/\(UUID().uuidString)/groups")!
        let seen = stubFeed(url)

        let feed = try await makeService().fetchFeed(from: url, preferOPDS2: true, useToken: false, forceRefresh: true)

        XCTAssertEqual(feed.format, .opds2)
        let request = try XCTUnwrap(seen.value.first)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/opds+json")
        XCTAssertTrue(EgressPolicy.violations(for: request, hostRole: .libraryService, authenticated: false).isEmpty,
                      "User-Agent: \(request.value(forHTTPHeaderField: "User-Agent") ?? "<none>")")
    }

    /// The preload skips 401 recovery but keeps the response cache.
    func testFetchFeed_WithoutToken_SkipsAuthRecoveryButNotCaching() async throws {
        let runID = UUID().uuidString
        let url = URL(string: "https://cm.example.com/\(runID)/groups")!
        _ = stubFeed(url)
        defer { TaskFlagsRecordingURLProtocol.forget(runID: runID) }

        _ = try await makeService().fetchFeed(from: url, preferOPDS2: true, useToken: false, forceRefresh: true)

        let flags = try XCTUnwrap(TaskFlagsRecordingURLProtocol.flags(for: url))
        XCTAssertTrue(flags.skipsAuthRecovery)
        XCTAssertFalse(flags.skipsResponseCaching)
    }

    /// An authenticated fetch carries the library's bearer from the executor.
    func testFetchFeed_WithToken_SendsTheLibraryBearer() async throws {
        let url = URL(string: "https://cm.example.com/\(UUID().uuidString)/loans")!
        let seen = stubFeed(url)

        _ = try await makeService().fetchFeed(from: url, preferOPDS2: true, useToken: true, forceRefresh: true)

        let request = try XCTUnwrap(seen.value.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer opds-token")
        XCTAssertTrue(EgressPolicy.violations(for: request, hostRole: .libraryService, authenticated: true).isEmpty)
    }

    /// A 304 reaches the service as a status rather than an error, so the
    /// revalidated feed is served from the service's cache.
    func testFetchFeed_NotModified_ServesTheCachedFeed() async throws {
        let url = URL(string: "https://cm.example.com/\(UUID().uuidString)/groups")!
        let seen = LockIsolated<[URLRequest]>([])
        HTTPStubURLProtocol.register { request in
            guard request.url == url else { return nil }
            seen.withValue { $0.append(request) }
            if request.value(forHTTPHeaderField: "If-None-Match") == "\"v1\"" {
                return .init(statusCode: 304, headers: ["ETag": "\"v1\""], body: nil)
            }
            return .init(statusCode: 200,
                         headers: ["Content-Type": "application/opds+json", "ETag": "\"v1\""],
                         body: Self.feedBody)
        }
        let service = makeService()
        _ = try await service.fetchFeed(from: url, preferOPDS2: true, useToken: false, forceRefresh: true)

        let revalidated = try await service.fetchFeed(from: url, preferOPDS2: true, useToken: false, forceRefresh: true)

        XCTAssertEqual(revalidated.format, .opds2)
        XCTAssertEqual(revalidated.title, "Root")
        XCTAssertEqual(seen.value.last?.value(forHTTPHeaderField: "If-None-Match"), "\"v1\"")
    }

    /// A 500 is not parsed as a feed: the OPDS2 fetch fails, the OPDS1
    /// fallback fails too, and the fallback's invalid-feed error is thrown.
    func testFetchFeed_ServerError_FallsBackAndThrowsInvalidFeed() async {
        let url = URL(string: "https://cm.example.com/\(UUID().uuidString)/broken")!
        let seen = stubFeed(url, status: 500)

        do {
            _ = try await makeService().fetchFeed(from: url, preferOPDS2: true, useToken: false, forceRefresh: true)
            XCTFail("a 500 must not produce a feed")
        } catch {
            guard case PalaceError.parsing(.opdsFeedInvalid)? = error as? PalaceError else {
                return XCTFail("expected PalaceError.parsing(.opdsFeedInvalid), got \(error)")
            }
        }
        let accepts = seen.value.map { $0.value(forHTTPHeaderField: "Accept") }
        XCTAssertTrue(accepts.contains("application/opds+json"), "the OPDS2 fetch ran before the fallback")
        XCTAssertEqual(seen.value.count, 2, "one OPDS2 attempt and one OPDS1 fallback")
    }

    /// An unauthenticated fetch (the catalog preload) that gets a 401 does
    /// not refresh the patron's token or mark the credentials stale.
    func testFetchFeed_WithoutTokenUnauthorized_StartsNoAuthRecovery() async throws {
        let tokenURL = URL(string: "https://token.opds.test/token")!
        let json = #"{"type":"http://thepalaceproject.org/authtype/basic-token","links":[{"rel":"authenticate","href":"\#(tokenURL.absoluteString)"}]}"#
        let doc = try JSONDecoder().decode(OPDS2AuthenticationDocument.Authentication.self, from: Data(json.utf8))
        let account = TPPUserAccountMock()
        account._authDefinition = AccountDetails.Authentication(auth: doc)
        account._credentials = .token(authToken: "opds-token", barcode: "12345", pin: "1234",
                                      expirationDate: Date().addingTimeInterval(3600))
        account.markLoggedIn()
        library.userAccountResolver = { _ in account }
        // A host of the library, so the responder would treat the 401 as its own.
        let host = try XCTUnwrap(library.tppAccount.authSurfaceHosts.sorted().first)
        let url = URL(string: "https://\(host)/\(UUID().uuidString)/groups")!
        let tokenRequests = LockIsolated(0)
        HTTPStubURLProtocol.register { request in
            if request.url == tokenURL {
                tokenRequests.withValue { $0 += 1 }
                return .init(statusCode: 200, headers: nil,
                             body: Data(#"{"access_token":"fresh","token_type":"Bearer","expires_in":3600}"#.utf8))
            }
            guard request.url == url else { return nil }
            // Only the OPDS2 request (this service's own send) gets the 401;
            // the OPDS1 fallback goes through OPDSFeedService and is not under test.
            let isOPDS2 = request.value(forHTTPHeaderField: "Accept") == "application/opds+json"
            return .init(statusCode: isOPDS2 ? 401 : 500, headers: nil, body: nil)
        }

        _ = try? await makeService().fetchFeed(from: url, preferOPDS2: true, useToken: false, forceRefresh: true)

        XCTAssertEqual(tokenRequests.value, 0, "a 401 on an unauthenticated fetch must not refresh the token")
        XCTAssertNotEqual(account.authState, .credentialsStale)
    }
}
