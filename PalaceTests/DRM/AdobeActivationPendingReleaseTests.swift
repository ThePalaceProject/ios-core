//  AdobeActivationPendingReleaseTests.swift
//
//  Device activation releases an activation that an earlier sign-out could not
//  release before it activates again, so the device does not hold two Adobe
//  slots; a failed release does not block the activation.

import XCTest
@testable import Palace

final class AdobeActivationPendingReleaseTests: XCTestCase {

    /// In-memory account for one library, off the keychain.
    private final class LibraryAccount: AdobeActivationAccount, @unchecked Sendable {
        private let lock = NSLock()
        let libraryUUID: String?
        private var _userID: String?
        private var _deviceID: String?
        private var _generation: Int?
        private var _licensor: [String: Any]?

        init(libraryUUID: String?, licensor: [String: Any]?,
             userID: String? = nil, deviceID: String? = nil, generation: Int? = nil) {
            self.libraryUUID = libraryUUID
            self._licensor = licensor
            self._userID = userID
            self._deviceID = deviceID
            self._generation = generation
        }

        var userID: String? { lock.withLock { _userID } }
        var deviceID: String? { lock.withLock { _deviceID } }
        var licensor: [String: Any]? { lock.withLock { _licensor } }
        var adobeActivationConnectorGeneration: Int? { lock.withLock { _generation } }
        func setAdobeActivation(userID: String, deviceID: String, generation: Int) {
            lock.withLock { _userID = userID; _deviceID = deviceID; _generation = generation }
        }
        func setLicensor(_ licensor: [String: Any]) { lock.withLock { _licensor = licensor } }
    }

    /// Records authorize and deauthorize in the order RMSDK receives them.
    private final class OrderRecordingAuthorizer: TPPDRMAuthorizingMock, @unchecked Sendable {
        private let orderLock = NSLock()
        private var _calls: [String] = []
        var calls: [String] { orderLock.withLock { _calls } }

        override func authorize(withVendorID vendorID: String!, username: String!, password: String!,
                                completion: (@Sendable (Bool, Error?, String?, String?) -> Void)!) {
            orderLock.withLock { _calls.append("authorize") }
            super.authorize(withVendorID: vendorID, username: username, password: password, completion: completion)
        }

        override func deauthorize(withUsername username: String!, password: String!, userID: String!,
                                  deviceID: String!, completion: (@Sendable (Bool, Error?) -> Void)!) {
            orderLock.withLock { _calls.append("deauthorize \(userID ?? "nil")") }
            super.deauthorize(withUsername: username, password: password, userID: userID,
                              deviceID: deviceID, completion: completion)
        }
    }

    private let library = "library-a"
    private var drm: OrderRecordingAuthorizer!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var ledger: AdobePendingReleaseLedger!
    private var service: AdobeDRMService!

    private let licensor: [String: Any] = [
        "vendor": "palace-vendor",
        "clientToken": "LIB|\(Int(Date().addingTimeInterval(3600).timeIntervalSince1970))|patron|signature"
    ]

    override func setUpWithError() throws {
        try super.setUpWithError()
        drm = OrderRecordingAuthorizer()
        suiteName = "AdobeActivationPendingReleaseTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        ledger = AdobePendingReleaseLedger(defaults: defaults)
        service = AdobeDRMService(activationCoordinator: AdobeActivationCoordinator(), pendingReleases: ledger)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        drm.reset()
        drm = nil
        service = nil
        ledger = nil
        defaults = nil
        try super.tearDownWithError()
    }

    private func activate(_ account: LibraryAccount) async throws {
        try await service.ensureDeviceActivated(authorizer: { [drm] in drm },
                                                userAccount: account,
                                                isDRMAvailable: true,
                                                refreshLicensor: { nil })
    }

    func testActivation_PendingRelease_ReleasesBeforeActivatingAndClearsIt() async throws {
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: "old-user", deviceID: "old-device")

        try await activate(LibraryAccount(libraryUUID: library, licensor: licensor))

        XCTAssertEqual(drm.calls, ["deauthorize old-user", "authorize"])
        XCTAssertEqual(drm.deauthorizeArgs.first?.password, "signature",
                       "the release uses the token this activation resolved")
        XCTAssertEqual(ledger.records, [])
    }

    func testActivation_PendingReleaseFails_StillActivatesAndKeepsTheRecord() async throws {
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: "old-user", deviceID: "old-device")
        drm.deauthorizeResult = (false, nil)

        try await activate(LibraryAccount(libraryUUID: library, licensor: licensor))

        XCTAssertEqual(drm.calls, ["deauthorize old-user", "authorize"])
        XCTAssertEqual(ledger.records.map(\.failedRetries), [1])
    }

    func testActivation_NothingPending_ActivatesWithoutARelease() async throws {
        try await activate(LibraryAccount(libraryUUID: library, licensor: licensor))

        XCTAssertEqual(drm.calls, ["authorize"])
    }

    func testActivation_PendingReleaseForAnotherLibrary_IsLeftAlone() async throws {
        ledger.recordSignOutNotReleased(libraryUUID: "library-b", userID: "old-user", deviceID: "old-device")

        try await activate(LibraryAccount(libraryUUID: library, licensor: licensor))

        XCTAssertEqual(drm.calls, ["authorize"])
        XCTAssertEqual(ledger.records.count, 1)
    }

    func testActivation_AlreadyActivated_DoesNotReleaseAnything() async throws {
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: "old-user", deviceID: "old-device")
        let account = LibraryAccount(libraryUUID: library, licensor: licensor,
                                     userID: "current-user", deviceID: "current-device",
                                     generation: AdobeConnectorGeneration.current)

        try await activate(account)

        XCTAssertEqual(drm.calls, [], "no new activation, so nothing has to be released first")
        XCTAssertEqual(ledger.records.count, 1)
    }

    func testActivation_MalformedToken_ReleasesNothing() async {
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: "old-user", deviceID: "old-device")
        let account = LibraryAccount(libraryUUID: library,
                                     licensor: ["vendor": "palace-vendor", "clientToken": "no-separator"])

        do {
            try await activate(account)
            XCTFail("a malformed token must stop the activation")
        } catch {}

        XCTAssertEqual(drm.calls, [])
        XCTAssertEqual(ledger.records.count, 1)
    }
}
