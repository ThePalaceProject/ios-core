//
//  MyBooksSimplifiedBearerTokenTests.swift
//  PalaceTests
//
//  Tests for MyBooksSimplifiedBearerToken: parsing, expiry, fulfill URL storage,
//  and token refresh from a CM fulfill URL.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
import PalaceCatalog
@testable import Palace

@MainActor
final class MyBooksSimplifiedBearerTokenTests: XCTestCase {

    override func setUp() {
        super.setUp()
        TaskRecordingURLProtocol.reset()
    }

    override func tearDown() {
        TaskRecordingURLProtocol.reset()
        super.tearDown()
    }

    // MARK: - Parsing

    func testParsing_validDictionary_createsToken() {
        let dict: [String: Any] = [
            "access_token": "abc123",
            "expires_in": 3600,
            "location": "https://distributor.example.com/content/book.mp3"
        ]

        let token = MyBooksSimplifiedBearerToken.simplifiedBearerToken(with: dict)

        XCTAssertNotNil(token)
        XCTAssertEqual(token?.accessToken, "abc123")
        XCTAssertEqual(token?.location.absoluteString, "https://distributor.example.com/content/book.mp3")
        XCTAssertNil(token?.fulfillURL, "fulfillURL should not be set by the parser")
    }

    func testParsing_acceptsExpirationKey() {
        let dict: [String: Any] = [
            "access_token": "tok",
            "expiration": 7200,
            "location": "https://example.com/book"
        ]

        let token = MyBooksSimplifiedBearerToken.simplifiedBearerToken(with: dict)

        XCTAssertNotNil(token, "Should accept 'expiration' as an alternative to 'expires_in'")
    }

    func testParsing_missingAccessToken_returnsNil() {
        let dict: [String: Any] = [
            "expires_in": 3600,
            "location": "https://example.com/book"
        ]

        XCTAssertNil(MyBooksSimplifiedBearerToken.simplifiedBearerToken(with: dict))
    }

    func testParsing_missingLocation_returnsNil() {
        let dict: [String: Any] = [
            "access_token": "tok",
            "expires_in": 3600
        ]

        XCTAssertNil(MyBooksSimplifiedBearerToken.simplifiedBearerToken(with: dict))
    }

    func testParsing_missingExpiration_returnsNil() {
        let dict: [String: Any] = [
            "access_token": "tok",
            "location": "https://example.com/book"
        ]

        XCTAssertNil(MyBooksSimplifiedBearerToken.simplifiedBearerToken(with: dict))
    }

    func testParsing_invalidLocationURL_returnsNil() {
        let dict: [String: Any] = [
            "access_token": "tok",
            "expires_in": 3600,
            "location": ""
        ]

        XCTAssertNil(MyBooksSimplifiedBearerToken.simplifiedBearerToken(with: dict))
    }

    func testParsing_zeroExpiration_usesDistantFuture() {
        let dict: [String: Any] = [
            "access_token": "tok",
            "expires_in": 0,
            "location": "https://example.com/book"
        ]

        let token = MyBooksSimplifiedBearerToken.simplifiedBearerToken(with: dict)

        XCTAssertNotNil(token)
        XCTAssertGreaterThan(
            token!.expiration.timeIntervalSinceNow,
            86400 * 365,
            "Zero expiration should result in distant future"
        )
    }

    func testParsing_negativeExpiration_usesDistantFuture() {
        let dict: [String: Any] = [
            "access_token": "tok",
            "expires_in": -1,
            "location": "https://example.com/book"
        ]

        let token = MyBooksSimplifiedBearerToken.simplifiedBearerToken(with: dict)

        XCTAssertNotNil(token)
        XCTAssertGreaterThan(
            token!.expiration.timeIntervalSinceNow,
            86400 * 365,
            "Negative expiration should result in distant future"
        )
    }

    // MARK: - isExpired

    func testIsExpired_futureExpiration_returnsFalse() {
        let token = MyBooksSimplifiedBearerToken(
            accessToken: "tok",
            expiration: Date(timeIntervalSinceNow: 3600),
            location: URL(string: "https://example.com")!
        )

        XCTAssertFalse(token.isExpired)
    }

    func testIsExpired_pastExpiration_returnsTrue() {
        let token = MyBooksSimplifiedBearerToken(
            accessToken: "tok",
            expiration: Date(timeIntervalSinceNow: -1),
            location: URL(string: "https://example.com")!
        )

        XCTAssertTrue(token.isExpired)
    }

    func testIsExpired_exactlyNow_returnsTrue() {
        let token = MyBooksSimplifiedBearerToken(
            accessToken: "tok",
            expiration: Date(),
            location: URL(string: "https://example.com")!
        )

        XCTAssertTrue(token.isExpired, "Token expiring at exactly now should be considered expired")
    }

    // MARK: - fulfillURL

    func testFulfillURL_defaultsToNil() {
        let token = MyBooksSimplifiedBearerToken(
            accessToken: "tok",
            expiration: Date(),
            location: URL(string: "https://example.com")!
        )

        XCTAssertNil(token.fulfillURL)
    }

    func testFulfillURL_canBeSetViaInit() {
        let url = URL(string: "https://cm.example.com/fulfill/123")!
        let token = MyBooksSimplifiedBearerToken(
            accessToken: "tok",
            expiration: Date(),
            location: URL(string: "https://example.com")!,
            fulfillURL: url
        )

        XCTAssertEqual(token.fulfillURL, url)
    }

    func testFulfillURL_canBeSetAfterInit() {
        let token = MyBooksSimplifiedBearerToken(
            accessToken: "tok",
            expiration: Date(),
            location: URL(string: "https://example.com")!
        )

        // Capture pre-assignment state to verify mutation is meaningful
        let before = token.fulfillURL
        let url = URL(string: "https://cm.example.com/fulfill/456")!
        token.fulfillURL = url
        let after = token.fulfillURL

        XCTAssertNotEqual(before, after, "fulfillURL must change after assignment")
        XCTAssertEqual(after, url, "fulfillURL must reflect the assigned URL")
    }

    // MARK: - Token Refresh (executor over a recording session)

    private static let tokenJSON: [String: Any] = [
        "access_token": "new-token-xyz",
        "expires_in": 1800,
        "location": "https://distributor.example.com/content/book.mp3"
    ]

    private static let tokenURL = URL(string: "https://token.bearer.test/token")!

    /// An executor for a library mock whose selected library resolves to
    /// `selected` and any other library to `other`.
    private func makeExecutor(selected: TPPUserAccountMock,
                              other: TPPUserAccountMock? = nil) -> (TPPNetworkExecutor, TPPLibraryAccountMock) {
        let library = TPPLibraryAccountMock()
        let currentID = library.tppAccountUUID
        let other = other ?? selected
        library.userAccountResolver = { uuid in uuid == currentID ? selected : other }
        let executor = TPPNetworkExecutor(cachingStrategy: .ephemeral,
                                          sessionConfiguration: TaskRecordingURLProtocol.configuration(),
                                          accountsManager: library,
                                          delegateQueue: nil)
        return (executor, library)
    }

    private static func signedIn(token: String,
                                 authType: String = "http://thepalaceproject.org/authtype/basic-token") throws -> TPPUserAccountMock {
        let json = #"{"type":"\#(authType)","links":[{"rel":"authenticate","href":"\#(tokenURL.absoluteString)"}]}"#
        let doc = try JSONDecoder().decode(OPDS2AuthenticationDocument.Authentication.self, from: Data(json.utf8))
        let account = TPPUserAccountMock()
        account._authDefinition = AccountDetails.Authentication(auth: doc)
        account._credentials = .token(authToken: token, barcode: "12345", pin: "1234",
                                      expirationDate: Date().addingTimeInterval(3600))
        account.markLoggedIn()
        return account
    }

    private func respond(_ url: URL, status: Int, body: Data = Data()) {
        TaskRecordingURLProtocol.respond(to: url, with: .init(status: status, body: body))
    }

    /// A URL on one of the library's own hosts, so the responder would treat
    /// a 401 from it as the library's own.
    private func libraryURL(_ library: TPPLibraryAccountMock, path: String) throws -> URL {
        let host = try XCTUnwrap(library.tppAccount.authSurfaceHosts.sorted().first)
        return URL(string: "https://\(host)/\(UUID().uuidString)/\(path)")!
    }

    private final class CallCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var _count = 0
        func hit() { lock.withLock { _count += 1 } }
        var count: Int { lock.withLock { _count } }
    }

    func testRefreshToken_success_returnsNewToken() async throws {
        let fulfillURL = URL(string: "https://cm.example.com/fulfill/book-123")!
        respond(fulfillURL, status: 200, body: try JSONSerialization.data(withJSONObject: Self.tokenJSON))
        let (executor, _) = makeExecutor(selected: try Self.signedIn(token: "selected-token"))

        let token = await MyBooksSimplifiedBearerToken.refreshToken(from: fulfillURL, executor: executor, accountId: nil)

        XCTAssertEqual(token?.accessToken, "new-token-xyz")
        XCTAssertEqual(token?.fulfillURL, fulfillURL, "Refreshed token should retain the fulfill URL")
        XCTAssertEqual(token?.location.absoluteString, "https://distributor.example.com/content/book.mp3")
        XCTAssertFalse(token?.isExpired ?? true)
    }

    /// The fulfill call is authorized and dispatched as the library the book
    /// was opened from, not whichever library is selected when it runs.
    func testRefreshToken_namedLibrary_sendsThatLibrarysBearerAndAppIdentity() async throws {
        let fulfillURL = URL(string: "https://cm.example.com/fulfill/book-named")!
        respond(fulfillURL, status: 200, body: try JSONSerialization.data(withJSONObject: Self.tokenJSON))
        let (executor, _) = makeExecutor(selected: try Self.signedIn(token: "selected-token"),
                                         other: try Self.signedIn(token: "book-library-token"))

        _ = await MyBooksSimplifiedBearerToken.refreshToken(from: fulfillURL, executor: executor,
                                                            accountId: "book-library")

        let sent = try XCTUnwrap(TaskRecordingURLProtocol.sent(to: fulfillURL).first)
        XCTAssertEqual(sent.accountId, "book-library")
        XCTAssertEqual(sent.request.value(forHTTPHeaderField: "Authorization"), "Bearer book-library-token")
        let userAgent = sent.request.value(forHTTPHeaderField: "User-Agent") ?? "<none>"
        XCTAssertTrue(EgressPolicy.violations(for: sent.request, hostRole: .libraryService, authenticated: true).isEmpty,
                      "fulfill request breaks the egress policy; User-Agent: \(userAgent)")
    }

    /// A cached fulfill response would hand back an already-expired token.
    func testRefreshToken_ignoresTheLocalCache() async throws {
        let fulfillURL = URL(string: "https://cm.example.com/fulfill/book-cache")!
        respond(fulfillURL, status: 200, body: try JSONSerialization.data(withJSONObject: Self.tokenJSON))
        let (executor, _) = makeExecutor(selected: try Self.signedIn(token: "selected-token"))

        _ = await MyBooksSimplifiedBearerToken.refreshToken(from: fulfillURL, executor: executor, accountId: nil)

        XCTAssertEqual(TaskRecordingURLProtocol.sent(to: fulfillURL).first?.request.cachePolicy,
                       .reloadIgnoringLocalCacheData)
    }

    /// A 401 during playback returns nil without refreshing the patron's
    /// token or marking the credentials stale.
    func testRefreshToken_unauthorized_returnsNilWithoutTokenRefreshOrStaleMark() async throws {
        let account = try Self.signedIn(token: "selected-token")
        let (executor, library) = makeExecutor(selected: account)
        let fulfillURL = try libraryURL(library, path: "fulfill/book-401")
        respond(fulfillURL, status: 401)
        respond(Self.tokenURL, status: 200, body: Data(#"{"access_token":"fresh","token_type":"Bearer","expires_in":3600}"#.utf8))

        let token = await MyBooksSimplifiedBearerToken.refreshToken(from: fulfillURL, executor: executor, accountId: nil)

        XCTAssertNil(token)
        XCTAssertTrue(TaskRecordingURLProtocol.sent(to: Self.tokenURL).isEmpty, "a 401 must not start a token refresh")
        XCTAssertNotEqual(account.authState, .credentialsStale)
    }

    /// For a browser sign-in library a 401 does not start browser re-auth.
    func testRefreshToken_unauthorizedSAMLLibrary_doesNotDispatchBrowserReauth() async throws {
        let account = try Self.signedIn(token: "saml-token", authType: "http://librarysimplified.org/authtype/SAML-2.0")
        let (executor, library) = makeExecutor(selected: account)
        let fulfillURL = try libraryURL(library, path: "fulfill/book-saml")
        respond(fulfillURL, status: 401)
        let reauth = CallCounter()
        executor.responder.dispatchBrowserReauth = { _ in reauth.hit() }

        let token = await MyBooksSimplifiedBearerToken.refreshToken(from: fulfillURL, executor: executor, accountId: nil)

        XCTAssertNil(token)
        XCTAssertEqual(reauth.count, 0)
        XCTAssertNotEqual(account.authState, .credentialsStale)
    }

    func testRefreshToken_serverError_returnsNil() async throws {
        let fulfillURL = URL(string: "https://cm.example.com/fulfill/book-456")!
        respond(fulfillURL, status: 500)
        let (executor, _) = makeExecutor(selected: try Self.signedIn(token: "selected-token"))

        let token = await MyBooksSimplifiedBearerToken.refreshToken(from: fulfillURL, executor: executor, accountId: nil)

        XCTAssertNil(token)
    }

    /// A 2xx other than 200 is not a token response.
    func testRefreshToken_non200Success_returnsNil() async throws {
        let fulfillURL = URL(string: "https://cm.example.com/fulfill/book-201")!
        respond(fulfillURL, status: 201, body: try JSONSerialization.data(withJSONObject: Self.tokenJSON))
        let (executor, _) = makeExecutor(selected: try Self.signedIn(token: "selected-token"))

        let token = await MyBooksSimplifiedBearerToken.refreshToken(from: fulfillURL, executor: executor, accountId: nil)

        XCTAssertNil(token)
    }

    func testRefreshToken_invalidJSON_returnsNil() async throws {
        let fulfillURL = URL(string: "https://cm.example.com/fulfill/book-789")!
        respond(fulfillURL, status: 200, body: Data("not json".utf8))
        let (executor, _) = makeExecutor(selected: try Self.signedIn(token: "selected-token"))

        let token = await MyBooksSimplifiedBearerToken.refreshToken(from: fulfillURL, executor: executor, accountId: nil)

        XCTAssertNil(token)
    }

    // MARK: - Production refresher wiring

    /// The refresher sends as the library it was built for.
    func testProductionRefresher_sendsAsItsLibrary() async throws {
        let fulfillURL = URL(string: "https://cm.example.com/fulfill/book-wired")!
        respond(fulfillURL, status: 200, body: try JSONSerialization.data(withJSONObject: Self.tokenJSON))
        let (executor, _) = makeExecutor(selected: try Self.signedIn(token: "selected-token"),
                                         other: try Self.signedIn(token: "opened-library-token"))
        let refresher = ProductionBearerTokenRefresher(executor: executor, accountId: "opened-library")

        let token = await refresher.refreshToken(from: fulfillURL)

        XCTAssertEqual(token?.accessToken, "new-token-xyz")
        XCTAssertEqual(TaskRecordingURLProtocol.sent(to: fulfillURL).first?.accountId, "opened-library")
    }

    /// The loader builds its refresher for the library selected when the
    /// audiobook is opened.
    func testAudiobookLoaderRefresher_capturesTheLibrarySelectedAtOpen() throws {
        let (executor, library) = makeExecutor(selected: try Self.signedIn(token: "selected-token"))

        let refresher = AudiobookLoader.makeBearerTokenRefresher(executor: executor, accountsManager: library)

        XCTAssertEqual(refresher.accountId, library.tppAccountUUID)
    }
}
