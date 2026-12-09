//
//  IdentifierEgressTests.swift
//  PalaceTests
//
//  What Palace sends to Crashlytics and Analytics: no person or device
//  identifier outside the enhanced-logging path a support person enrolls.
//

import XCTest
import os
import PalaceLogging
@testable import Palace

final class DeviceIDCreationLoggingTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "DeviceIDCreationLoggingTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    /// The first-launch line reaches Crashlytics on release devices, so it records the event, not the ID.
    func testLoadOrCreateDeviceID_OnFirstLaunch_LogsCreationWithoutTheID() {
        var lines: [String] = []

        let deviceID = FirebaseManager.loadOrCreateDeviceID(defaults: defaults) { lines.append($0) }

        XCTAssertEqual(lines.count, 1, "first launch records that an ID was created")
        for line in lines {
            XCTAssertFalse(line.contains(deviceID), "the log line carries the device ID")
            XCTAssertFalse(line.contains(deviceID.replacingOccurrences(of: "-", with: "")),
                           "the log line carries the device ID without hyphens")
        }
        XCTAssertEqual(defaults.string(forKey: "TPPDeviceIdentifier"), deviceID)
    }

    /// A stored ID is reused as is, and nothing is logged.
    func testLoadOrCreateDeviceID_WithStoredID_ReturnsItAndLogsNothing() {
        defaults.set("11111111-2222-3333-4444-555555555555", forKey: "TPPDeviceIdentifier")
        var lines: [String] = []

        let deviceID = FirebaseManager.loadOrCreateDeviceID(defaults: defaults) { lines.append($0) }

        XCTAssertEqual(deviceID, "11111111-2222-3333-4444-555555555555")
        XCTAssertEqual(lines, [])
    }
}

final class AdobeIdentifierLoggingTests: XCTestCase {

    private let adobeUserID = "urn:uuid:0f1e2d3c-adobe-user-4b5a69788796"
    private let adobeDeviceID = "urn:uuid:a1b2c3d4-adobe-device-e5f60718293a"

    /// The ACSM fulfilment breadcrumb says whether an Adobe user ID exists, never which one.
    func testACSMFulfilmentLogMessage_WithUserID_ReportsPresenceNotTheID() {
        let message = RightsManagementDispatcher.acsmFulfilmentLogMessage(bookTitle: "Moby Dick", userID: adobeUserID)

        XCTAssertFalse(message.contains(adobeUserID))
        XCTAssertFalse(message.contains("adobe-user"))
        XCTAssertTrue(message.contains("Adobe user ID: present"), message)
        XCTAssertTrue(message.contains("Moby Dick"), "the book title is still reported")
    }

    func testACSMFulfilmentLogMessage_WithoutUserID_ReportsMissing() {
        let message = RightsManagementDispatcher.acsmFulfilmentLogMessage(bookTitle: "Moby Dick", userID: nil)

        XCTAssertTrue(message.contains("Adobe user ID: missing"), message)
    }

    /// The activation breadcrumb keeps the outcome and error, and drops both Adobe IDs.
    func testDRMActivationCompletionLogMessage_WithBothIDs_ReportsPresenceNotTheIDs() {
        let message = TPPSignInBusinessLogic.drmActivationCompletionLogMessage(
            success: true, errorDescription: nil, deviceID: adobeDeviceID, userID: adobeUserID)

        XCTAssertFalse(message.contains(adobeUserID))
        XCTAssertFalse(message.contains(adobeDeviceID))
        XCTAssertTrue(message.contains("Activation success: true"), message)
        XCTAssertTrue(message.contains("Adobe device ID: present"), message)
        XCTAssertTrue(message.contains("Adobe user ID: present"), message)
    }

    func testDRMActivationCompletionLogMessage_OnFailureWithoutIDs_KeepsErrorAndReportsMissing() {
        let message = TPPSignInBusinessLogic.drmActivationCompletionLogMessage(
            success: false, errorDescription: "E_ACT_TOO_MANY_ACTIVATIONS", deviceID: nil, userID: nil)

        XCTAssertTrue(message.contains("Activation success: false"), message)
        XCTAssertTrue(message.contains("E_ACT_TOO_MANY_ACTIVATIONS"), message)
        XCTAssertTrue(message.contains("Adobe device ID: missing"), message)
        XCTAssertTrue(message.contains("Adobe user ID: missing"), message)
    }

    /// Each presence flag follows its own ID, so a device ID without a user ID reads that way.
    func testDRMActivationCompletionLogMessage_WithOnlyDeviceID_ReportsEachIDSeparately() {
        let message = TPPSignInBusinessLogic.drmActivationCompletionLogMessage(
            success: false, errorDescription: nil, deviceID: adobeDeviceID, userID: nil)

        XCTAssertTrue(message.contains("Adobe device ID: present"), message)
        XCTAssertTrue(message.contains("Adobe user ID: missing"), message)
    }

    /// The sign-out licensor breadcrumb drops the Adobe user ID; the client token stays redacted.
    func testSignOutLicensorRefreshLogMessage_WithUserID_ReportsPresenceNotTheID() {
        let token = "NYNYPL|1700000000|patron-23333012345678|c2lnbmF0dXJl"

        let message = TPPSignInBusinessLogic.signOutLicensorRefreshLogMessage(clientToken: token, userID: adobeUserID)

        XCTAssertFalse(message.contains(adobeUserID))
        XCTAssertFalse(message.contains("23333012345678"), "the client token is not logged raw")
        XCTAssertTrue(message.contains("Adobe user ID: present"), message)
    }

    func testSignOutLicensorRefreshLogMessage_WithoutUserID_ReportsMissing() {
        let message = TPPSignInBusinessLogic.signOutLicensorRefreshLogMessage(clientToken: "A|1|B|C", userID: nil)

        XCTAssertTrue(message.contains("Adobe user ID: missing"), message)
    }
}

final class LoginErrorResponseMetadataTests: XCTestCase {

    private func response(headers: [String: String]) throws -> HTTPURLResponse {
        try XCTUnwrap(HTTPURLResponse(
            url: try XCTUnwrap(URL(string: "https://library.example.org/patrons/me/")),
            statusCode: 401, httpVersion: "HTTP/1.1", headerFields: headers))
    }

    /// A login-error report keeps only diagnostic headers; cookies and credentials stay on the device.
    func testLoginErrorResponseMetadata_DropsCookiesAndCredentials() throws {
        let response = try response(headers: [
            "Set-Cookie": "session=secret-session-value; HttpOnly",
            "Authorization": "Bearer secret-token-value",
            "Cookie": "patron=23333012345678",
            "X-Patron-Barcode": "23333012345678",
            "Content-Type": "application/api-problem+json",
            "WWW-Authenticate": "Basic realm=\"Library card\"",
            "X-Request-ID": "req-42"
        ])

        let metadata = TPPErrorLogger.loginErrorResponseMetadata(response)

        let headers = try XCTUnwrap(metadata["responseHeaders"] as? [String: String])
        XCTAssertEqual(Set(headers.keys.map { $0.lowercased() }),
                       ["content-type", "www-authenticate", "x-request-id"])
        let text = "\(metadata)"
        for needle in ["secret-session-value", "secret-token-value", "23333012345678"] {
            XCTAssertFalse(text.contains(needle), "login-error metadata carries \(needle)")
        }
    }

    /// Status and MIME type are still reported for triage.
    func testLoginErrorResponseMetadata_KeepsStatusAndMime() throws {
        let response = try response(headers: ["Content-Type": "application/api-problem+json"])

        let metadata = TPPErrorLogger.loginErrorResponseMetadata(response)

        XCTAssertEqual(metadata["responseStatusCode"] as? Int, 401)
        XCTAssertEqual(metadata["responseMime"] as? String, "application/api-problem+json")
        XCTAssertEqual(metadata["responseHeaders"] as? [String: String],
                       ["Content-Type": "application/api-problem+json"])
    }

    /// Header names match in any case, as HTTP/2 servers send them lower case.
    func testLoginErrorResponseMetadata_MatchesHeaderNamesInAnyCase() throws {
        let response = try response(headers: ["set-cookie": "s=secret-session-value", "x-request-id": "req-7"])

        let metadata = TPPErrorLogger.loginErrorResponseMetadata(response)

        let headers = try XCTUnwrap(metadata["responseHeaders"] as? [String: String])
        XCTAssertEqual(headers.values.sorted(), ["req-7"])
    }
}

/// The push-token exists check sends the FCM token in the URL query. Error
/// reports for that request must not carry it in any request, response or
/// error they include.
final class TokenQueryReportRedactionTests: XCTestCase {

    private let secret = "fcm-secret-4b1d"
    private var observer: UUID?
    private let reports = LockIsolated<[NSError]>([])

    override func setUp() {
        super.setUp()
        let reports = self.reports
        observer = TPPErrorLogger.addReportObserver { report in reports.withValue { $0.append(report) } }
    }

    override func tearDown() {
        if let observer { TPPErrorLogger.removeReportObserver(observer) }
        TokenExistsStubProtocol.received.value = []
        super.tearDown()
    }

    private var tokenURL: URL {
        URL(string: "https://token-redaction.example.org/patrons/me/devices?device_token=\(secret)")!
    }

    /// Reports from this test's request: reports from other tests in the process
    /// name other hosts.
    private var reportsForThisRequest: [String] {
        reports.value.map { String(describing: $0) + String(describing: $0.userInfo) }
            .filter { $0.contains("token-redaction.example.org") }
    }

    private func runTokenExistsCheck() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TokenExistsStubProtocol.self]
        let executor = TPPNetworkExecutor(cachingStrategy: .ephemeral,
                                          sessionConfiguration: config,
                                          accountsManager: TPPLibraryAccountMock())
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            _ = executor.addBearerAndExecute(URLRequest(url: tokenURL)) { _, _, _ in done.resume() }
        }
    }

    func testTokenExistsCheck_WhenProxyReturnsHTML502_ReportOmitsToken() async {
        await runTokenExistsCheck()

        XCTAssertEqual(TokenExistsStubProtocol.received.value.map { $0.query }, ["device_token=\(secret)"],
                       "the library still receives the real token")
        XCTAssertFalse(reportsForThisRequest.isEmpty, "the failed request files a report")
        for report in reportsForThisRequest {
            XCTAssertFalse(report.contains(secret), report)
        }
    }

    /// The responder's "2xx with a transport error" branch, with the arguments
    /// it passes: a stubbed URLProtocol cannot keep the 200 on a failed task.
    func testNetworkErrorReport_With200AndFailingURLError_OmitsToken() {
        let urlError = URLError(.networkConnectionLost, userInfo: [
            NSURLErrorFailingURLErrorKey: tokenURL,
            NSURLErrorFailingURLStringErrorKey: tokenURL.absoluteString
        ])
        let response = HTTPURLResponse(url: tokenURL, statusCode: 200, httpVersion: nil, headerFields: nil)

        TPPErrorLogger.logNetworkError(urlError,
                                       summary: "Network task completed with error",
                                       request: URLRequest(url: tokenURL),
                                       response: response,
                                       metadata: ["urlSessionError": urlError])

        XCTAssertFalse(reportsForThisRequest.isEmpty, "the failed request files a report")
        for report in reportsForThisRequest {
            XCTAssertFalse(report.contains(secret), report)
        }
    }

    func testRemoveReportObserver_StopsDelivery() {
        let seen = LockIsolated(0)
        let id = TPPErrorLogger.addReportObserver { _ in seen.withValue { $0 += 1 } }
        TPPErrorLogger.removeReportObserver(id)

        TPPErrorLogger.logError(withCode: .ignore, summary: "observer removal check")

        XCTAssertEqual(seen.value, 0)
    }

    /// A Swift error keeps its cause: bridging keeps only domain and code, so
    /// the redacted description travels with it.
    func testRedact_SwiftLocalizedErrorUnderlying_KeepsRedactedCause() throws {
        let error = NSError(domain: "outer", code: 1, userInfo: [
            NSUnderlyingErrorKey: SignedURLError.forbidden(tokenURL.absoluteString)
        ])

        let underlying = try XCTUnwrap(LogRedaction.redact(error).userInfo[NSUnderlyingErrorKey] as? NSError)

        XCTAssertEqual(underlying.localizedDescription,
                       "Forbidden: https://token-redaction.example.org/patrons/me/devices?device_token=REDACTED")
        let cause = try XCTUnwrap(underlying.userInfo["errorDescription"] as? String)
        XCTAssertTrue(cause.contains("forbidden"), cause)
        XCTAssertFalse(String(describing: underlying.userInfo).contains(secret))
    }

    func testRedact_KeepsQueryNamesAndErrorIdentity() {
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost, userInfo: [
            NSURLErrorFailingURLErrorKey: tokenURL,
            NSURLErrorFailingURLStringErrorKey: tokenURL.absoluteString + "&kind=ios",
            NSUnderlyingErrorKey: NSError(domain: "inner", code: 7, userInfo: [NSURLErrorFailingURLErrorKey: tokenURL])
        ])

        let redacted = LogRedaction.redact(error)

        XCTAssertEqual(redacted.domain, NSURLErrorDomain)
        XCTAssertEqual(redacted.code, NSURLErrorNetworkConnectionLost)
        XCTAssertFalse(String(describing: redacted.userInfo).contains(secret))
        XCTAssertEqual(redacted.userInfo[NSURLErrorFailingURLStringErrorKey] as? String,
                       "https://token-redaction.example.org/patrons/me/devices?device_token=REDACTED&kind=REDACTED")
    }
}

/// Answers the token-exists GET with a proxy's HTML 502 and records each URL
/// it receives.
private final class TokenExistsStubProtocol: URLProtocol {
    static let received = LockIsolated<[URL]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        Self.received.withValue { $0.append(url) }
        let response = HTTPURLResponse(url: url, statusCode: 502, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "text/html"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("<html><body>Bad Gateway</body></html>".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private enum SignedURLError: LocalizedError {
    case forbidden(String)

    var errorDescription: String? {
        switch self {
        case .forbidden(let url): return "Forbidden: \(url)"
        }
    }
}

/// Every `Log` line goes to the device log, Crashlytics on release devices and
/// the persisted log a patron exports, so the line itself is redacted.
final class LogLineRedactionTests: XCTestCase {

    private var original: (any PersistentLogging & Sendable)?

    override func tearDown() {
        if let original { Log.persistentSink = original }
        super.tearDown()
    }

    func testLogError_URLWithQuery_PersistsNamesWithoutValues() async {
        original = Log.persistentSink
        let spy = PersistedLineSpy()
        Log.persistentSink = spy
        let tag = "LogLineRedactionTests-\(UUID().uuidString)"

        Log.error(tag, "Full URL: https://od.example.com/t.mp3?Expires=1765&Signature=sig-secret")

        let line = await spy.firstMessage(taggedWith: tag)
        XCTAssertEqual(line, "Full URL: https://od.example.com/t.mp3?Expires=REDACTED&Signature=REDACTED")
    }

    func testLogRecord_URLWithQuery_PersistsNamesWithoutValues() async {
        original = Log.persistentSink
        let spy = PersistedLineSpy()
        Log.persistentSink = spy
        let tag = "LogLineRedactionTests-\(UUID().uuidString)"

        Log.record(tag, "fetched https://cm.example.org/feed?patron=42&page=2")

        let line = await spy.firstMessage(taggedWith: tag)
        XCTAssertEqual(line, "fetched https://cm.example.org/feed?patron=REDACTED&page=REDACTED")
    }
}

private actor PersistedLineSpy: PersistentLogging {
    private var lines: [(tag: String, message: String)] = []

    func log(level: OSLogType, tag: String, message: String) {
        lines.append((tag, message))
    }

    func retrieveAllLogs() -> String { lines.map(\.message).joined(separator: "\n") }
    func clearLogs() { lines.removeAll() }

    /// Waits for the line `Log` hands over from its own task.
    func firstMessage(taggedWith tag: String) async -> String? {
        for _ in 0..<1_000 {
            if let line = lines.first(where: { $0.tag.contains(tag) }) { return line.message }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return nil
    }
}

