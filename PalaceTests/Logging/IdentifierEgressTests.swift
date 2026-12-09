//
//  IdentifierEgressTests.swift
//  PalaceTests
//
//  What Palace sends to Crashlytics and Analytics: no person or device
//  identifier outside the enhanced-logging path a support person enrolls.
//

import XCTest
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
