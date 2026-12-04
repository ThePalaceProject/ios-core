//
//  TokenRefreshAfterSignOutTests.swift
//  PalaceTests
//
//  A background token refresh that is in flight when the patron signs out must
//  not write the card, PIN or token back: it writes only if the stored
//  credentials still belong to the barcode it started with. The sign-in token
//  exchange still stores its token, since no card is stored yet.
//

import Combine
import XCTest
import PalaceCatalog
@testable import Palace

final class TokenRefreshAfterSignOutTests: XCTestCase {

    private let accountID = "urn:uuid:token-refresh-after-sign-out"
    private var tokenURL: URL!
    private var account: TPPUserAccount!
    private var executor: TPPNetworkExecutor!
    private var gate: HeldTokenEndpoint!

    override func setUp() {
        super.setUp()
        HTTPStubURLProtocol.reset()
        tokenURL = URL(string: "https://token.example.com/\(UUID().uuidString)/oauth/token")!
        account = TPPUserAccountTestFactory.makeIsolated()
        account.setAuthDefinitionWithoutUpdate(authDefinition: Self.makeTokenAuth(tokenURL: tokenURL))
        account.setAuthToken("old-token", barcode: "patron-1", pin: "1234",
                             expirationDate: Date(timeIntervalSinceNow: 3600))

        let accounts = TPPLibraryAccountMock()
        let resolved: TPPUserAccount = account
        accounts.userAccountResolver = { @Sendable _ in resolved }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HTTPStubURLProtocol.self]
        executor = TPPNetworkExecutor(credentialsProvider: nil,
                                      cachingStrategy: .ephemeral,
                                      sessionConfiguration: config,
                                      accountsManager: accounts,
                                      delegateQueue: nil)
        executor.presentSignInAfterRefusedRefresh = {}

        gate = HeldTokenEndpoint(tokenURL: tokenURL)
        let gate = self.gate!
        HTTPStubURLProtocol.register { request in gate.respond(to: request) }
    }

    override func tearDown() {
        gate?.release()
        HTTPStubURLProtocol.reset()
        executor = nil
        account?.removeAll()
        account = nil
        gate = nil
        super.tearDown()
    }

    // MARK: - A refresh that crosses sign-out

    /// The refresh the executor starts on its own (a 401, a near-expiry token)
    /// must not sign the patron back in after sign-out cleared the account.
    func testRefreshAndResume_WhenSignedOutDuringRefresh_LeavesNoCredentials() async {
        let refresh = startRefresh()
        await gate.waitUntilRequested()

        account.removeAll()
        gate.release()
        let succeeded = await refresh.value

        XCTAssertFalse(succeeded, "a refresh whose token was not stored must not report success")
        XCTAssertNil(account.credentials, "the refresh must not write the card and PIN back after sign-out")
        XCTAssertNil(account.barcode)
        XCTAssertFalse(account.hasCredentials())
        XCTAssertEqual(account.authState, .loggedOut)
    }

    /// A different patron who signs in during the refresh keeps their own card.
    func testRefreshAndResume_WhenAnotherPatronSignsInDuringRefresh_KeepsTheirCredentials() async {
        let refresh = startRefresh()
        await gate.waitUntilRequested()

        account.removeAll()
        account.setBarcode("patron-2", PIN: "9999")
        gate.release()
        _ = await refresh.value

        XCTAssertEqual(account.barcode, "patron-2")
        XCTAssertNil(account.authToken, "the first patron's token must not land on the second patron's account")
    }

    // MARK: - Refreshes that do not cross sign-out

    /// The normal case still stores the new token and marks the account signed in.
    func testRefreshAndResume_WhenStillSignedIn_StoresTheNewToken() async {
        account.markCredentialsStale()
        let refresh = startRefresh()
        await gate.waitUntilRequested()
        gate.release()
        let succeeded = await refresh.value

        XCTAssertTrue(succeeded)
        XCTAssertEqual(account.authToken, "new-token")
        XCTAssertEqual(account.barcode, "patron-1")
        XCTAssertEqual(account.authState, .loggedIn)
    }

    /// The sign-in token exchange runs before any card is stored, so it must
    /// still store the token.
    func testExecuteTokenRefresh_AtFirstSignIn_StoresTheToken() async {
        account.removeAll()
        let exchange = Task { [executor, tokenURL, accountID] () -> Bool in
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                executor!.executeTokenRefresh(username: "patron-1", password: "1234",
                                              tokenURL: tokenURL!, accountId: accountID) { result in
                    if case .success = result { continuation.resume(returning: true) }
                    else { continuation.resume(returning: false) }
                }
            }
        }
        await gate.waitUntilRequested()
        gate.release()
        let succeeded = await exchange.value

        XCTAssertTrue(succeeded)
        XCTAssertEqual(account.authToken, "new-token")
        XCTAssertEqual(account.barcode, "patron-1")
    }

    // MARK: - The conditional write itself

    /// A matching card stores the token, marks the account signed in, rotates
    /// the session and publishes the change.
    func testSetRefreshedAuthToken_WhenCardMatches_StoresAndPublishes() {
        account.markCredentialsStale()
        let sessionBefore = account.sessionIdentifier
        var changes = 0
        let subscription = account.changes.sink { changes += 1 }
        defer { subscription.cancel() }

        let stored = account.setRefreshedAuthToken("fresh", barcode: "patron-1", pin: "1234",
                                                   expirationDate: Date(timeIntervalSinceNow: 3600))

        XCTAssertTrue(stored)
        XCTAssertEqual(account.authToken, "fresh")
        XCTAssertEqual(account.authState, .loggedIn)
        XCTAssertEqual(changes, 1, "observers of the account must hear about the new token")
        XCTAssertNotEqual(account.sessionIdentifier, sessionBefore)
    }

    /// An already-expired refreshed token is stored but does not clear the
    /// stale flag, the same rule as `setAuthToken`.
    func testSetRefreshedAuthToken_WithAnExpiredToken_LeavesCredentialsStale() {
        account.markCredentialsStale()

        let stored = account.setRefreshedAuthToken("expired", barcode: "patron-1", pin: "1234",
                                                   expirationDate: Date(timeIntervalSinceNow: -3600))

        XCTAssertTrue(stored)
        XCTAssertEqual(account.authToken, "expired")
        XCTAssertEqual(account.authState, .credentialsStale)
    }

    /// A card that no longer matches stores nothing and publishes nothing.
    func testSetRefreshedAuthToken_WhenCardDiffers_StoresNothing() {
        var changes = 0
        let subscription = account.changes.sink { changes += 1 }
        defer { subscription.cancel() }

        let stored = account.setRefreshedAuthToken("fresh", barcode: "patron-2", pin: "9999",
                                                   expirationDate: Date(timeIntervalSinceNow: 3600))

        XCTAssertFalse(stored)
        XCTAssertEqual(account.authToken, "old-token")
        XCTAssertEqual(account.barcode, "patron-1")
        XCTAssertEqual(changes, 0)
    }

    // MARK: - Helpers

    /// Starts a background refresh and reports whether it succeeded.
    private func startRefresh() -> Task<Bool, Never> {
        Task { [executor, accountID] () -> Bool in
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                executor!.refreshTokenAndResume(task: nil, accountId: accountID) { result in
                    if case .success = result { continuation.resume(returning: true) }
                    else { continuation.resume(returning: false) }
                }
            }
        }
    }

    // MARK: - Fixtures

    private static func makeTokenAuth(tokenURL: URL) -> AccountDetails.Authentication {
        let json = """
        {
          "type": "http://thepalaceproject.org/authtype/basic-token",
          "links": [
            {"rel": "authenticate", "href": "\(tokenURL.absoluteString)"}
          ]
        }
        """
        let docAuth = try! JSONDecoder().decode(OPDS2AuthenticationDocument.Authentication.self,
                                                from: Data(json.utf8))
        return AccountDetails.Authentication(auth: docAuth)
    }
}

/// Holds the token endpoint's answer until the test releases it, so the test
/// can sign out while the refresh is in flight.
private final class HeldTokenEndpoint: @unchecked Sendable {
    private let tokenURL: URL
    private let lock = NSLock()
    private let released = DispatchSemaphore(value: 0)
    private var requested = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(tokenURL: URL) { self.tokenURL = tokenURL }

    func respond(to request: URLRequest) -> HTTPStubURLProtocol.StubbedResponse? {
        guard request.url == tokenURL else { return nil }
        let toResume = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            requested = true
            defer { waiters = [] }
            return waiters
        }
        toResume.forEach { $0.resume() }
        // Bounded so a test that never releases cannot wedge the stub queue.
        _ = released.wait(timeout: .now() + 30)
        let body = #"{"access_token":"new-token","token_type":"Bearer","expires_in":3600}"#
        return .init(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data(body.utf8))
    }

    /// Returns once the token request reached the endpoint.
    func waitUntilRequested() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let already = lock.withLock { () -> Bool in
                if requested { return true }
                waiters.append(continuation)
                return false
            }
            if already { continuation.resume() }
        }
    }

    func release() { released.signal() }
}
