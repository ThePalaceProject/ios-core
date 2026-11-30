//
//  TPPNetworkExecutorUserAgentTests.swift
//  PalaceTests
//
//  Every request the executor sends carries the app User-Agent with the OS
//  version, whichever thread built it and whichever entry point sent it.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
import UIKit
import PalaceAuth
import PalaceCatalog
@testable import Palace

@MainActor
final class TPPNetworkExecutorUserAgentTests: XCTestCase {

    private var executor: TPPNetworkExecutor!
    private var userAccount: TPPUserAccountMock!
    private var libraryAccount: TPPLibraryAccountMock!

    /// Stub handlers are process-wide; a per-test path keeps late requests
    /// from another test out of this one.
    private let runID = UUID().uuidString
    /// Every User-Agent seen per last path component, in arrival order.
    private let captured = LockIsolated<[String: [String?]]>([:])

    override func setUp() async throws {
        try await super.setUp()
        HTTPStubURLProtocol.reset()
        TPPUserAccountMock.resetShared()

        userAccount = TPPUserAccountMock()
        libraryAccount = TPPLibraryAccountMock()
        let resolved: TPPUserAccountMock = userAccount
        libraryAccount.userAccountResolver = { _ in resolved }
        executor = makeExecutor()

        let prefix = "/\(runID)/"
        let captured = self.captured
        HTTPStubURLProtocol.register { request in
            guard let url = request.url, url.path.contains(prefix) else { return nil }
            let name = url.lastPathComponent
            let hits = captured.withValue { seen -> Int in
                seen[name, default: []].append(request.value(forHTTPHeaderField: "User-Agent"))
                return seen[name]?.count ?? 0
            }
            // `retried` answers its first request with a 401 so the executor refreshes and resends.
            if name == "retried", hits == 1 {
                return .init(statusCode: 401, headers: nil, body: nil)
            }
            let body = name == "token"
                ? Data(#"{"access_token":"fresh","token_type":"Bearer","expires_in":3600}"#.utf8)
                : Data("{}".utf8)
            return .init(statusCode: 200, headers: ["Content-Type": "application/json"], body: body)
        }
    }

    override func tearDown() {
        HTTPStubURLProtocol.reset()
        executor = nil
        userAccount = nil
        libraryAccount = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeExecutor(clientIdentity: ClientIdentity = .app) -> TPPNetworkExecutor {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HTTPStubURLProtocol.self]
        return TPPNetworkExecutor(credentialsProvider: nil,
                                  cachingStrategy: .ephemeral,
                                  sessionConfiguration: config,
                                  accountsManager: libraryAccount,
                                  delegateQueue: nil,
                                  clientIdentity: clientIdentity)
    }

    private static let injected = ClientIdentity(appName: "Palace-noDRM", marketingVersion: "9.8.7",
                                                 build: "1", osVersion: "1.2")

    private func url(_ name: String) -> URL {
        URL(string: "https://library.example.org/\(runID)/\(name)")!
    }

    /// A URL on a host the mock library authenticates, so its 401 is treated
    /// as this library's and refreshed.
    private func libraryURL(_ name: String) throws -> URL {
        let host = try XCTUnwrap(libraryAccount.tppAccount.authSurfaceHosts.sorted().first)
        return try XCTUnwrap(URL(string: "https://\(host)/\(runID)/\(name)"))
    }

    private static func tokenAuth(tokenURL: URL) throws -> AccountDetails.Authentication {
        let json = """
        {"type":"http://thepalaceproject.org/authtype/basic-token",
         "links":[{"rel":"authenticate","href":"\(tokenURL.absoluteString)"}]}
        """
        let docAuth = try JSONDecoder().decode(OPDS2AuthenticationDocument.Authentication.self,
                                                from: Data(json.utf8))
        return AccountDetails.Authentication(auth: docAuth)
    }

    /// The token the main-thread format has always ended with.
    private var osSuffix: String { "(iOS; \(UIDevice.current.systemVersion))" }

    private func sentUserAgent(_ name: String) -> String? {
        captured.value[name]?.last ?? nil
    }

    private func send(_ request: URLRequest) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            _ = executor.executeRequest(request, enableTokenRefresh: false) { _ in done.resume() }
        }
    }

    // MARK: - request(for:)

    /// Borrow and loans build their request on a background actor.
    func testRequestFor_BuiltOffMainThread_CarriesOSVersion() async {
        let executor = self.executor!
        let target = url("off-main")

        let userAgent: String? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: executor.request(for: target).value(forHTTPHeaderField: "User-Agent"))
            }
        }

        XCTAssertEqual(userAgent.map { $0.hasSuffix(osSuffix) }, true, "User-Agent: \(userAgent ?? "<none>")")
    }

    /// The identity comes from the executor's injection, not a global read.
    func testRequestFor_UsesInjectedIdentity() {
        executor = makeExecutor(clientIdentity: Self.injected)

        let request = executor.request(for: url("injected"))

        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Palace-noDRM/9.8.7 (iOS; 1.2)")
    }

    // MARK: - Dispatch

    func testExecuteRequest_BareRequest_SendsInjectedIdentity() async {
        executor = makeExecutor(clientIdentity: Self.injected)

        await send(URLRequest(url: url("bare-injected")))

        XCTAssertEqual(sentUserAgent("bare-injected"), "Palace-noDRM/9.8.7 (iOS; 1.2)")
    }

    /// Renew hands the executor a bare `URLRequest(url:)`.
    func testExecuteRequest_BareRequest_SendsAppUserAgent() async {
        await send(URLRequest(url: url("bare")))

        let sent = sentUserAgent("bare")
        XCTAssertEqual(sent.map { $0.hasSuffix(osSuffix) }, true, "User-Agent: \(sent ?? "<none>")")
    }

    /// A request already built through `request(for:)` is sent as built.
    func testExecuteRequest_RequestAlreadyStamped_IsNotStampedTwice() async {
        let request = executor.request(for: url("stamped"))
        let built = request.value(forHTTPHeaderField: "User-Agent")

        await send(request)

        XCTAssertNotNil(built)
        XCTAssertEqual(sentUserAgent("stamped"), built)
    }

    /// A caller's own product token stays first, with the app token after it.
    func testExecuteRequest_RequestWithForeignUserAgent_AppendsAppToken() async {
        var request = URLRequest(url: url("foreign"))
        request.setValue("Readium/3.0", forHTTPHeaderField: "User-Agent")

        await send(request)

        let sent = sentUserAgent("foreign")
        XCTAssertEqual(sent.map { $0.hasPrefix("Readium/3.0 ") && $0.hasSuffix(osSuffix) }, true,
                       "User-Agent: \(sent ?? "<none>")")
    }

    /// POST is the renew path; it ends in the same dispatch.
    func testPOST_BareRequest_SendsAppUserAgent() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            executor.POST(URLRequest(url: url("post")), useTokenIfAvailable: false) { _, _, _ in done.resume() }
        }

        let sent = sentUserAgent("post")
        XCTAssertEqual(sent.map { $0.hasSuffix(osSuffix) }, true, "User-Agent: \(sent ?? "<none>")")
    }

    // MARK: - Token refresh

    /// The token POST is built inside PalaceAuth, which cannot see the app target.
    func testExecuteTokenRefresh_SendsAppUserAgent() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            executor.executeTokenRefresh(username: "user-12345", password: "1234",
                                         tokenURL: url("token")) { _ in done.resume() }
        }

        let sent = sentUserAgent("token")
        XCTAssertEqual(sent.map { $0.hasSuffix(osSuffix) }, true, "User-Agent: \(sent ?? "<none>")")
    }

    func testExecuteTokenRefresh_SendsInjectedIdentity() async {
        executor = makeExecutor(clientIdentity: Self.injected)

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            executor.executeTokenRefresh(username: "user-12345", password: "1234",
                                         tokenURL: url("token")) { _ in done.resume() }
        }

        XCTAssertEqual(sentUserAgent("token"), "Palace-noDRM/9.8.7 (iOS; 1.2)")
    }

    /// The request resent after a 401 and a token refresh is rebuilt from the
    /// sent task, and still carries exactly the executor's identity.
    func testRetryAfterRefresh_ResentRequestCarriesInjectedIdentity() async throws {
        userAccount._authDefinition = try Self.tokenAuth(tokenURL: url("token"))
        userAccount._credentials = .token(authToken: "stale-token", barcode: "user-12345", pin: "1234",
                                          expirationDate: Date().addingTimeInterval(3600))
        userAccount.markLoggedIn()
        executor = makeExecutor(clientIdentity: Self.injected)
        let target = try libraryURL("retried")

        await send(executor.request(for: target))

        XCTAssertEqual(captured.value["retried"]?.count, 2, "the 401 must be refreshed and resent once")
        XCTAssertEqual(captured.value["retried"] ?? [], [Self.injected.userAgent, Self.injected.userAgent])
        XCTAssertEqual(sentUserAgent("token"), Self.injected.userAgent)
    }
}
