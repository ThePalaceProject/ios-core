//
//  AdobeAuthorizeSelectionTests.swift
//  PalaceTests
//
//  Which activation the connector reports after an authorization. The app
//  stores its user ID and device ID and later releases exactly that pair, so
//  reporting another library's activation makes sign-out release the wrong one.
//  RMSDK does not document the order of its activation list.
//

import XCTest
@testable import Palace

#if FEATURE_DRM_CONNECTOR
final class AdobeAuthorizeSelectionTests: XCTestCase {

    private typealias Pair = (userID: String, deviceID: String)

    private let libraryA: Pair = ("urn:uuid:library-a-user", "urn:uuid:library-a-device")
    private let libraryB: Pair = ("urn:uuid:library-b-user", "urn:uuid:library-b-device")
    private let libraryC: Pair = ("urn:uuid:library-c-user", "urn:uuid:library-c-device")

    private func index(before: [Pair], after: [Pair]) -> Int {
        NYPLADEPT.indexOfAuthorizedActivation(userIDsBefore: before.map(\.userID),
                                              deviceIDsBefore: before.map(\.deviceID),
                                              userIDsAfter: after.map(\.userID),
                                              deviceIDsAfter: after.map(\.deviceID))
    }

    func testAuthorize_WhenTheNewActivationIsListedLast_SelectsIt() {
        let selected = index(before: [libraryA], after: [libraryA, libraryB])

        XCTAssertEqual(selected, 1)
    }

    func testAuthorize_WhenTheNewActivationIsListedFirst_SelectsIt() {
        let selected = index(before: [libraryA], after: [libraryB, libraryA])

        XCTAssertEqual(selected, 0, "library A's activation must not be stored for library B")
    }

    func testAuthorize_WhenTheNewActivationIsInTheMiddle_SelectsIt() {
        let selected = index(before: [libraryA, libraryC], after: [libraryA, libraryB, libraryC])

        XCTAssertEqual(selected, 1)
    }

    func testAuthorize_WhenTheSamePatronGetsANewDeviceID_SelectsTheNewPair() {
        let again: Pair = (libraryA.userID, "urn:uuid:library-a-device-2")

        let selected = index(before: [libraryA, libraryB], after: [again, libraryA, libraryB])

        XCTAssertEqual(selected, 0)
    }

    func testAuthorize_WhenNothingIsNewAndTheDeviceHoldsOneActivation_SelectsIt() {
        let selected = index(before: [libraryA], after: [libraryA])

        XCTAssertEqual(selected, 0, "the only activation is unambiguous")
    }

    func testAuthorize_WhenNothingIsNewAndTheDeviceHoldsTwo_KeepsTheLastSoSignInStillSucceeds() {
        let selected = index(before: [libraryA, libraryB], after: [libraryA, libraryB])

        // Known: PP-5742 either activation may be this sign-in's; the last is kept so sign-in does not fail every time.
        XCTAssertEqual(selected, 1)
    }

    func testAuthorize_WhenTwoActivationsAreNew_KeepsTheLast() {
        let selected = index(before: [], after: [libraryA, libraryB])

        XCTAssertEqual(selected, 1)
    }

    func testAuthorize_WhenLibrariesShareTheDeviceID_SelectsTheNewUser() {
        let shared = "urn:uuid:shared-device"
        let selected = index(before: [(libraryB.userID, shared)],
                             after: [(libraryA.userID, shared), (libraryB.userID, shared)])

        XCTAssertEqual(selected, 0)
    }

    func testAuthorize_WhenTheNewPairIsListedTwice_KeepsTheLast() {
        let selected = index(before: [libraryA], after: [libraryB, libraryA, libraryB])

        XCTAssertEqual(selected, 2)
    }

    func testAuthorize_WhenTheDeviceHoldsNoActivation_SelectsNone() {
        let selected = index(before: [], after: [])

        XCTAssertEqual(selected, NSNotFound)
    }

    func testAuthorize_WhenTheOnlyActivationWasJustCreated_SelectsIt() {
        let selected = index(before: [], after: [libraryA])

        XCTAssertEqual(selected, 0)
    }
}
#endif
