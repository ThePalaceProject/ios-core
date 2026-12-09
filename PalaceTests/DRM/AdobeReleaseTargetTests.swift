//
//  AdobeReleaseTargetTests.swift
//
//  Which Adobe activation sign-out and Reset Account release. An account that
//  holds an activation with no stored identifiers (seen after an update from
//  3.4.2) releases the device's only activation, and only when no other
//  library account on the device can own it.

import XCTest
@testable import Palace

final class AdobeReleaseTargetTests: XCTestCase {

    private let sole = AdobeActivationIdentifiers(userID: "urn:uuid:user-a", deviceID: "urn:uuid:device-a")

    private func target(recordedUserID: String? = nil,
                        recordedDeviceID: String? = nil,
                        holdsLicensor: Bool = true,
                        sole: AdobeActivationIdentifiers?,
                        others: [AdobeAccountClaim] = []) -> AdobeDeauthorization.ReleaseTarget? {
        AdobeDeauthorization.releaseTarget(recordedUserID: recordedUserID,
                                           recordedDeviceID: recordedDeviceID,
                                           accountHoldsLicensor: holdsLicensor,
                                           soleActivation: sole,
                                           otherAccounts: others)
    }

    private var soleTarget: AdobeDeauthorization.ReleaseTarget {
        .init(userID: "urn:uuid:user-a", deviceID: "urn:uuid:device-a", isRecorded: false)
    }

    func testReleaseTarget_RecordedActivation_IsReleasedEvenWhenTheDeviceHoldsAnother() {
        let result = target(recordedUserID: "recorded-user", recordedDeviceID: "recorded-device", sole: sole)

        XCTAssertEqual(result, .init(userID: "recorded-user", deviceID: "recorded-device", isRecorded: true))
    }

    func testReleaseTarget_NoRecordAndOnlyActivationOnDevice_ReleasesThatActivation() {
        XCTAssertEqual(target(sole: sole), soleTarget)
    }

    func testReleaseTarget_NoRecordAndNoActivationOrSeveral_ReleasesNothing() {
        // The connector reports no sole activation for zero or two or more.
        XCTAssertNil(target(sole: nil))
    }

    func testReleaseTarget_AccountHasNoAdobeLicensor_ReleasesNothing() {
        // An account that never received Adobe credentials cannot own an activation.
        XCTAssertNil(target(holdsLicensor: false, sole: sole))
    }

    func testReleaseTarget_AnotherLibraryRecordsTheActivation_ReleasesNothing() {
        let other = AdobeAccountClaim(holdsLicensor: true, userID: "urn:uuid:user-a", deviceID: "urn:uuid:device-a")

        XCTAssertNil(target(sole: sole, others: [other]))
    }

    func testReleaseTarget_AnotherAdobeLibraryHasNoRecord_ReleasesNothing() {
        // That library could own the activation too, so the owner is not known.
        let other = AdobeAccountClaim(holdsLicensor: true, userID: nil, deviceID: nil)

        XCTAssertNil(target(sole: sole, others: [other]))
    }

    func testReleaseTarget_AnotherAdobeLibraryHasHalfARecord_ReleasesNothing() {
        let userOnly = AdobeAccountClaim(holdsLicensor: true, userID: "urn:uuid:user-b", deviceID: nil)
        let deviceOnly = AdobeAccountClaim(holdsLicensor: true, userID: nil, deviceID: "urn:uuid:device-b")

        XCTAssertNil(target(sole: sole, others: [userOnly]))
        XCTAssertNil(target(sole: sole, others: [deviceOnly]))
    }

    func testReleaseTarget_AnotherLibraryRecordsADifferentActivation_ReleasesTheOnlyOne() {
        let other = AdobeAccountClaim(holdsLicensor: true, userID: "urn:uuid:user-b", deviceID: "urn:uuid:device-b")

        XCTAssertEqual(target(sole: sole, others: [other]), soleTarget)
    }

    func testReleaseTarget_AnotherLibraryMatchesOnlyTheUserID_ReleasesTheOnlyOne() {
        let other = AdobeAccountClaim(holdsLicensor: true, userID: "urn:uuid:user-a", deviceID: "urn:uuid:device-b")

        XCTAssertEqual(target(sole: sole, others: [other]), soleTarget)
    }

    func testReleaseTarget_AnotherLibraryWithoutAdobe_DoesNotBlockTheRelease() {
        let other = AdobeAccountClaim(holdsLicensor: false, userID: nil, deviceID: nil)

        XCTAssertEqual(target(sole: sole, others: [other]), soleTarget)
    }

    func testReleaseTarget_HalfARecord_FallsBackToTheOnlyActivation() {
        XCTAssertEqual(target(recordedUserID: "urn:uuid:user-a", sole: sole), soleTarget)
        XCTAssertNil(target(recordedDeviceID: "urn:uuid:device-a", sole: nil))
    }
}
