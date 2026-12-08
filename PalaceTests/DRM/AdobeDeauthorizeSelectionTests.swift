//
//  AdobeDeauthorizeSelectionTests.swift
//  PalaceTests
//
//  Which activation the connector releases on deauthorize. A device signed in
//  to two Adobe libraries holds two activations; sign-out of one must release
//  that library's activation and leave the other in place.
//

import XCTest
@testable import Palace

#if FEATURE_DRM_CONNECTOR
final class AdobeDeauthorizeSelectionTests: XCTestCase {

    private let userIDs = ["urn:uuid:library-a-user", "urn:uuid:library-b-user"]
    private let deviceIDs = ["urn:uuid:library-a-device", "urn:uuid:library-b-device"]

    private func index(userID: String, deviceID: String,
                       userIDs: [String]? = nil, deviceIDs: [String]? = nil) -> Int {
        NYPLADEPT.indexOfActivation(userID: userID,
                                    deviceID: deviceID,
                                    userIDs: userIDs ?? self.userIDs,
                                    deviceIDs: deviceIDs ?? self.deviceIDs)
    }

    func testDeauthorize_WhenMatchIsFirstOfTwo_SelectsTheFirst() {
        let selected = index(userID: userIDs[0], deviceID: deviceIDs[0])

        XCTAssertEqual(selected, 0, "signing out of library A must not release library B's activation")
    }

    func testDeauthorize_WhenMatchIsLastOfTwo_SelectsTheLast() {
        let selected = index(userID: userIDs[1], deviceID: deviceIDs[1])

        XCTAssertEqual(selected, 1)
    }

    func testDeauthorize_WhenNoActivationMatches_SelectsNone() {
        let selected = index(userID: "urn:uuid:other-user", deviceID: "urn:uuid:other-device")

        XCTAssertEqual(selected, NSNotFound, "with no match nothing may be released")
    }

    func testDeauthorize_WhenOnlyTheUserMatches_SelectsNone() {
        // The same patron activated again keeps the user ID and gets a new device ID.
        let selected = index(userID: userIDs[0], deviceID: deviceIDs[1])

        XCTAssertEqual(selected, NSNotFound)
    }

    func testDeauthorize_WhenOnlyTheDeviceMatches_SelectsNone() {
        let selected = index(userID: userIDs[1], deviceID: deviceIDs[0])

        XCTAssertEqual(selected, NSNotFound)
    }

    func testDeauthorize_WhenDeviceHasNoActivations_SelectsNone() {
        let selected = index(userID: userIDs[0], deviceID: deviceIDs[0], userIDs: [], deviceIDs: [])

        XCTAssertEqual(selected, NSNotFound)
    }

    func testDeauthorize_WhenTheSamePairIsListedTwice_SelectsTheFirst() {
        let selected = index(userID: "u", deviceID: "d",
                             userIDs: ["x", "u", "u"], deviceIDs: ["y", "d", "d"])

        XCTAssertEqual(selected, 1)
    }
}
#endif
