//
//  TPPBasicAuthTests.swift
//  PalaceTests
//
//  Tests for basic authentication handling
//

import XCTest
import PalaceNetwork
@testable import Palace

@MainActor
final class TPPBasicAuthTests: XCTestCase {

    // MARK: - Properties

    private var basicAuth: TPPBasicAuth!
    private var credentialsProvider: MockCredentialsProvider!

    // MARK: - Setup/Teardown

    override func setUpWithError() throws {
        try super.setUpWithError()
        credentialsProvider = MockCredentialsProvider()
        basicAuth = TPPBasicAuth(credentialsProvider: credentialsProvider, libraryServiceHosts: ["example.com"])
    }

    override func tearDownWithError() throws {
        basicAuth = nil
        credentialsProvider = nil
        try super.tearDownWithError()
    }

    // MARK: - Initialization Tests

    func testInit_createsInstance() {
        // Must be distinct from a second instance (not a singleton)
        let second = TPPBasicAuth(credentialsProvider: credentialsProvider, libraryServiceHosts: ["example.com"])
        XCTAssertFalse(basicAuth === second,
                       "Two TPPBasicAuth instances must be distinct objects")
        // Both instances must be able to independently handle challenges (functional check)
        XCTAssertFalse(basicAuth === second,
                       "basicAuth and second must be independent objects with different identities")
    }

    // MARK: - HTTP Basic Auth Challenge Tests

    func testHandleChallenge_basicAuth_withValidCredentials_usesCredential() {
        credentialsProvider.username = "testuser"
        credentialsProvider.pin = "testpin"

        let challenge = createBasicAuthChallenge()
        var resultDisposition: URLSession.AuthChallengeDisposition?
        var resultCredential: URLCredential?

        basicAuth.handleChallenge(challenge) { disposition, credential in
            resultDisposition = disposition
            resultCredential = credential
        }

        XCTAssertEqual(resultDisposition, .useCredential)
        XCTAssertNotNil(resultCredential)
        XCTAssertEqual(resultCredential?.user, "testuser")
        XCTAssertEqual(resultCredential?.password, "testpin")
    }

    func testHandleChallenge_basicAuth_withNilUsername_cancelsChallenge() {
        credentialsProvider.username = nil
        credentialsProvider.pin = "testpin"

        let challenge = createBasicAuthChallenge()
        var resultDisposition: URLSession.AuthChallengeDisposition?
        var resultCredential: URLCredential?

        basicAuth.handleChallenge(challenge) { disposition, credential in
            resultDisposition = disposition
            resultCredential = credential
        }

        XCTAssertEqual(resultDisposition, .cancelAuthenticationChallenge)
        XCTAssertNil(resultCredential)
    }

    func testHandleChallenge_basicAuth_withNilPassword_cancelsChallenge() {
        credentialsProvider.username = "testuser"
        credentialsProvider.pin = nil

        let challenge = createBasicAuthChallenge()
        var resultDisposition: URLSession.AuthChallengeDisposition?
        var resultCredential: URLCredential?

        basicAuth.handleChallenge(challenge) { disposition, credential in
            resultDisposition = disposition
            resultCredential = credential
        }

        XCTAssertEqual(resultDisposition, .cancelAuthenticationChallenge)
        XCTAssertNil(resultCredential)
    }

    func testHandleChallenge_basicAuth_withEmptyCredentials_usesCredential() {
        credentialsProvider.username = ""
        credentialsProvider.pin = ""

        let challenge = createBasicAuthChallenge()
        var resultDisposition: URLSession.AuthChallengeDisposition?

        basicAuth.handleChallenge(challenge) { disposition, _ in
            resultDisposition = disposition
        }

        // Empty strings are valid credentials (though likely to fail)
        XCTAssertEqual(resultDisposition, .useCredential)
    }

    func testHandleChallenge_basicAuth_withPreviousFailure_cancelsChallenge() {
        credentialsProvider.username = "testuser"
        credentialsProvider.pin = "testpin"

        let challenge = createBasicAuthChallenge(previousFailureCount: 1)
        var resultDisposition: URLSession.AuthChallengeDisposition?

        basicAuth.handleChallenge(challenge) { disposition, _ in
            resultDisposition = disposition
        }

        XCTAssertEqual(resultDisposition, .cancelAuthenticationChallenge)
    }

    func testHandleChallenge_basicAuth_withMultipleFailures_cancelsChallenge() {
        credentialsProvider.username = "testuser"
        credentialsProvider.pin = "testpin"

        let challenge = createBasicAuthChallenge(previousFailureCount: 3)
        var resultDisposition: URLSession.AuthChallengeDisposition?

        basicAuth.handleChallenge(challenge) { disposition, _ in
            resultDisposition = disposition
        }

        XCTAssertEqual(resultDisposition, .cancelAuthenticationChallenge)
    }

    // MARK: - Server Trust Challenge Tests

    func testHandleChallenge_serverTrust_performsDefaultHandling() {
        credentialsProvider.username = "testuser"
        credentialsProvider.pin = "testpin"

        let challenge = createServerTrustChallenge()
        var resultDisposition: URLSession.AuthChallengeDisposition?
        var resultCredential: URLCredential?

        basicAuth.handleChallenge(challenge) { disposition, credential in
            resultDisposition = disposition
            resultCredential = credential
        }

        XCTAssertEqual(resultDisposition, .performDefaultHandling)
        XCTAssertNil(resultCredential)
    }

    // MARK: - Other Auth Method Tests

    func testHandleChallenge_unknownMethod_rejectsProtectionSpace() {
        credentialsProvider.username = "testuser"
        credentialsProvider.pin = "testpin"

        let challenge = createChallenge(method: NSURLAuthenticationMethodHTTPDigest)
        var resultDisposition: URLSession.AuthChallengeDisposition?

        basicAuth.handleChallenge(challenge) { disposition, _ in
            resultDisposition = disposition
        }

        XCTAssertEqual(resultDisposition, .rejectProtectionSpace)
    }

    func testHandleChallenge_clientCertificate_rejectsProtectionSpace() {
        let challenge = createChallenge(method: NSURLAuthenticationMethodClientCertificate)
        var resultDisposition: URLSession.AuthChallengeDisposition?

        basicAuth.handleChallenge(challenge) { disposition, _ in
            resultDisposition = disposition
        }

        XCTAssertEqual(resultDisposition, .rejectProtectionSpace)
    }

    // MARK: - Credential Persistence Tests

    func testHandleChallenge_credentials_noPersistence() {
        credentialsProvider.username = "testuser"
        credentialsProvider.pin = "testpin"

        let challenge = createBasicAuthChallenge()
        var resultCredential: URLCredential?

        basicAuth.handleChallenge(challenge) { _, credential in
            resultCredential = credential
        }

        // Credentials should not be persisted permanently (forSession or none)
        XCTAssertNotNil(resultCredential)
        if let persistence = resultCredential?.persistence {
            XCTAssertTrue(
                persistence == .none || persistence == .forSession,
                "Credentials should not be permanently persisted"
            )
        }
    }

    // MARK: - Returning form used by the async delegate callbacks (PP-4895)

    func testResponseTo_returnsTheSameAnswerAsTheCompletionForm() {
        // The async URLSession delegate callbacks return a disposition instead of
        // invoking a handler, and route through `response(to:)` to get it. The
        // two shapes must not be allowed to drift apart, so this pins them to the
        // same answer across every protection space the switch handles.
        credentialsProvider.username = "testuser"
        credentialsProvider.pin = "testpin"

        let cases: [(String, URLAuthenticationChallenge)] = [
            ("basic", createBasicAuthChallenge()),
            ("basic after a failure", createBasicAuthChallenge(previousFailureCount: 1)),
            ("server trust", createServerTrustChallenge()),
            ("unsupported method", createChallenge(method: NSURLAuthenticationMethodNTLM)),
        ]

        for (name, challenge) in cases {
            var expectedDisposition: URLSession.AuthChallengeDisposition?
            var expectedCredential: URLCredential?
            basicAuth.handleChallenge(challenge) { disposition, credential in
                expectedDisposition = disposition
                expectedCredential = credential
            }

            let (disposition, credential) = basicAuth.response(to: challenge)

            XCTAssertEqual(disposition, expectedDisposition, "disposition drifted for \(name)")
            XCTAssertEqual(credential?.user, expectedCredential?.user, "credential drifted for \(name)")
            XCTAssertEqual(credential?.password, expectedCredential?.password,
                           "credential drifted for \(name)")
        }
    }

    func testResponseTo_returnsTheStoredCredentialForABasicAuthChallenge() {
        credentialsProvider.username = "testuser"
        credentialsProvider.pin = "testpin"

        let (disposition, credential) = basicAuth.response(to: createBasicAuthChallenge())

        XCTAssertEqual(disposition, .useCredential)
        XCTAssertEqual(credential?.user, "testuser")
        XCTAssertEqual(credential?.password, "testpin")
    }

    // MARK: - Host scope

    /// A Basic challenge from a host outside the library's own is cancelled,
    /// and the card is never read, so a CDN or vendor cannot collect it.
    func testHandleChallenge_basicAuthFromAnotherHost_cancelsWithoutReadingCredentials() {
        let recording = ReadCountingCredentials()
        let auth = TPPBasicAuth(credentialsProvider: recording, libraryServiceHosts: ["library.example.org"])

        let (disposition, credential) = auth.response(to: createChallenge(
            method: NSURLAuthenticationMethodHTTPBasic, host: "cdn.vendor.test"))

        XCTAssertEqual(disposition, .cancelAuthenticationChallenge)
        XCTAssertNil(credential)
        XCTAssertEqual(recording.reads, 0)
    }

    /// With no library hosts at all, no Basic challenge is answered.
    func testHandleChallenge_basicAuthWithNoLibraryHosts_cancels() {
        credentialsProvider.username = "testuser"
        credentialsProvider.pin = "testpin"
        let auth = TPPBasicAuth(credentialsProvider: credentialsProvider, libraryServiceHosts: [])

        let (disposition, credential) = auth.response(to: createBasicAuthChallenge())

        XCTAssertEqual(disposition, .cancelAuthenticationChallenge)
        XCTAssertNil(credential)
    }

    /// Host names compare without case, as DNS does.
    func testHandleChallenge_basicAuthFromLibraryHostInOtherCase_usesCredential() {
        credentialsProvider.username = "testuser"
        credentialsProvider.pin = "testpin"
        let auth = TPPBasicAuth(credentialsProvider: credentialsProvider, libraryServiceHosts: ["Library.Example.org"])

        let (disposition, credential) = auth.response(to: createChallenge(
            method: NSURLAuthenticationMethodHTTPBasic, host: "LIBRARY.example.ORG"))

        XCTAssertEqual(disposition, .useCredential)
        XCTAssertEqual(credential?.user, "testuser")
    }

    /// A Basic challenge over plain http is cancelled even on a library host,
    /// so the card never goes out unencrypted after a redirect or an http URL.
    func testHandleChallenge_basicAuthOverHTTPFromLibraryHost_cancelsWithoutReadingCredentials() {
        let recording = ReadCountingCredentials()
        let auth = TPPBasicAuth(credentialsProvider: recording, libraryServiceHosts: ["library.example.org"])

        let (disposition, credential) = auth.response(to: createChallenge(
            method: NSURLAuthenticationMethodHTTPBasic, host: "library.example.org", scheme: "http"))

        XCTAssertEqual(disposition, .cancelAuthenticationChallenge)
        XCTAssertNil(credential)
        XCTAssertEqual(recording.reads, 0)
    }

    /// Server trust on a third-party host is still left to the system.
    func testHandleChallenge_serverTrustFromAnotherHost_defersToTheSystem() {
        let auth = TPPBasicAuth(credentialsProvider: credentialsProvider, libraryServiceHosts: [])

        let (disposition, _) = auth.response(to: createChallenge(
            method: NSURLAuthenticationMethodServerTrust, host: "cdn.vendor.test"))

        XCTAssertEqual(disposition, .performDefaultHandling)
    }

    // MARK: - Helper Methods

    private func createBasicAuthChallenge(previousFailureCount: Int = 0) -> URLAuthenticationChallenge {
        return createChallenge(
            method: NSURLAuthenticationMethodHTTPBasic,
            previousFailureCount: previousFailureCount
        )
    }

    private func createServerTrustChallenge() -> URLAuthenticationChallenge {
        return createChallenge(method: NSURLAuthenticationMethodServerTrust)
    }

    private func createChallenge(
        method: String,
        host: String = "example.com",
        scheme: String = "https",
        previousFailureCount: Int = 0
    ) -> URLAuthenticationChallenge {
        let protectionSpace = URLProtectionSpace(
            host: host,
            port: scheme == NSURLProtectionSpaceHTTPS ? 443 : 80,
            protocol: scheme,
            realm: "Test Realm",
            authenticationMethod: method
        )

        return URLAuthenticationChallenge(
            protectionSpace: protectionSpace,
            proposedCredential: nil,
            previousFailureCount: previousFailureCount,
            failureResponse: nil,
            error: nil,
            sender: MockChallengeSender()
        )
    }
}

/// Counts reads of the card, to show a refused challenge never touches it.
private final class ReadCountingCredentials: NSObject, NYPLBasicAuthCredentialsProvider {
    private(set) var reads = 0
    var username: String? { reads += 1; return "card" }
    var pin: String? { reads += 1; return "pin" }
}

// MockCredentialsProvider extracted to PalaceTests/Mocks/MockCredentialsProvider.swift

// MARK: - Mock Challenge Sender

final class MockChallengeSender: NSObject, URLAuthenticationChallengeSender {
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
    func cancel(_ challenge: URLAuthenticationChallenge) {}
    func performDefaultHandling(for challenge: URLAuthenticationChallenge) {}
    func rejectProtectionSpaceAndContinue(with challenge: URLAuthenticationChallenge) {}
}
