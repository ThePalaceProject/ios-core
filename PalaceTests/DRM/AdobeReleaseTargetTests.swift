//
//  AdobeReleaseTargetTests.swift
//
//  Which Adobe activation sign-out and Reset Account release, and the reason
//  when they release none. An account can hold an activation with no stored
//  identifiers (one left from an earlier session); then the device's only
//  activation is released, and only when no other library can own it.

import XCTest
@testable import Palace

final class AdobeReleaseTargetTests: XCTestCase {

    private typealias Decision = AdobeDeauthorization.ReleaseDecision

    private let sole = AdobeActivationIdentifiers(userID: "urn:uuid:user-a", deviceID: "urn:uuid:device-a")

    private func decide(recordedUserID: String? = nil,
                        recordedDeviceID: String? = nil,
                        holdsLicensor: Bool = true,
                        connectorBusy: Bool = false,
                        sole: AdobeActivationIdentifiers?,
                        others: [AdobeAccountClaim] = [],
                        otherPending: [AdobePendingRelease] = []) -> Decision {
        AdobeDeauthorization.releaseDecision(recordedUserID: recordedUserID,
                                             recordedDeviceID: recordedDeviceID,
                                             accountHoldsLicensor: holdsLicensor,
                                             connectorBusy: connectorBusy,
                                             soleActivation: sole,
                                             otherAccounts: others,
                                             otherLibrariesPendingReleases: otherPending)
    }

    private var releaseSole: Decision {
        .release(.init(userID: "urn:uuid:user-a", deviceID: "urn:uuid:device-a", isRecorded: false))
    }

    private func signedIn(licensor: Bool = true, userID: String? = nil, deviceID: String? = nil) -> AdobeAccountClaim {
        AdobeAccountClaim(isSignedIn: true, holdsLicensor: licensor, userID: userID, deviceID: deviceID)
    }

    // MARK: - Release

    func testDecision_RecordedActivation_IsReleasedEvenWhenTheDeviceHoldsAnother() {
        let result = decide(recordedUserID: "recorded-user", recordedDeviceID: "recorded-device", sole: sole)

        XCTAssertEqual(result, .release(.init(userID: "recorded-user", deviceID: "recorded-device", isRecorded: true)))
    }

    func testDecision_NoRecordAndOnlyActivationOnDevice_ReleasesThatActivation() {
        XCTAssertEqual(decide(sole: sole), releaseSole)
    }

    func testDecision_AnotherLibraryRecordsADifferentActivation_ReleasesTheOnlyOne() {
        XCTAssertEqual(decide(sole: sole, others: [signedIn(userID: "urn:uuid:user-b", deviceID: "urn:uuid:device-b")]),
                       releaseSole)
    }

    func testDecision_AnotherLibraryMatchesOnlyTheUserID_ReleasesTheOnlyOne() {
        XCTAssertEqual(decide(sole: sole, others: [signedIn(userID: "urn:uuid:user-a", deviceID: "urn:uuid:device-b")]),
                       releaseSole)
    }

    func testDecision_AnotherSignedInLibraryWithoutAdobe_DoesNotBlockTheRelease() {
        XCTAssertEqual(decide(sole: sole, others: [signedIn(licensor: false)]), releaseSole)
    }

    /// Sign-out leaves the licensor in the keychain, so a signed-out Adobe
    /// library still holds one; it cannot own a live activation.
    func testDecision_SignedOutLibraryThatKeptItsLicensor_DoesNotBlockTheRelease() {
        let signedOut = AdobeAccountClaim(isSignedIn: false, holdsLicensor: true, userID: nil, deviceID: nil)

        XCTAssertEqual(decide(sole: sole, others: [signedOut]), releaseSole)
    }

    func testDecision_HalfARecord_FallsBackToTheOnlyActivation() {
        XCTAssertEqual(decide(recordedUserID: "urn:uuid:user-a", sole: sole), releaseSole)
        XCTAssertEqual(decide(recordedDeviceID: "urn:uuid:device-a", sole: nil), .declined(.noSingleActivation))
    }

    // MARK: - Declined, one reason each

    func testDecision_AccountHasNoAdobeLicensor_DeclinesNoLicensor() {
        XCTAssertEqual(decide(holdsLicensor: false, sole: sole), .declined(.noLicensor))
    }

    func testDecision_ConnectorBusy_DeclinesConnectorBusy() {
        XCTAssertEqual(decide(connectorBusy: true, sole: sole), .declined(.connectorBusy))
    }

    func testDecision_NoActivationOrSeveral_DeclinesNoSingleActivation() {
        // The connector reports no sole activation for zero or two or more.
        XCTAssertEqual(decide(sole: nil), .declined(.noSingleActivation))
    }

    func testDecision_AnotherLibraryRecordsTheActivation_DeclinesRecordedByAnotherLibrary() {
        let other = signedIn(userID: "urn:uuid:user-a", deviceID: "urn:uuid:device-a")

        XCTAssertEqual(decide(sole: sole, others: [other]), .declined(.recordedByAnotherLibrary))
    }

    func testDecision_AnotherLibraryHasAPendingReleaseOfIt_DeclinesPendingForAnotherLibrary() {
        let pending = AdobePendingRelease(libraryUUID: "other-library", userID: "urn:uuid:user-a",
                                          deviceID: "urn:uuid:device-a", failedRetries: 0)

        XCTAssertEqual(decide(sole: sole, otherPending: [pending]), .declined(.pendingForAnotherLibrary))
    }

    func testDecision_AnotherLibrarysPendingReleaseOfADifferentActivation_DoesNotBlock() {
        let pending = AdobePendingRelease(libraryUUID: "other-library", userID: "urn:uuid:user-a",
                                          deviceID: "urn:uuid:device-b", failedRetries: 0)

        XCTAssertEqual(decide(sole: sole, otherPending: [pending]), releaseSole)
    }

    func testDecision_AnotherSignedInAdobeLibraryWithoutRecord_DeclinesAnotherAdobeLibraryWithoutRecord() {
        XCTAssertEqual(decide(sole: sole, others: [signedIn()]), .declined(.anotherAdobeLibraryWithoutRecord))
    }

    func testDecision_AnotherSignedInAdobeLibraryWithHalfARecord_DeclinesAnotherAdobeLibraryWithoutRecord() {
        XCTAssertEqual(decide(sole: sole, others: [signedIn(userID: "urn:uuid:user-b")]),
                       .declined(.anotherAdobeLibraryWithoutRecord))
        XCTAssertEqual(decide(sole: sole, others: [signedIn(deviceID: "urn:uuid:device-b")]),
                       .declined(.anotherAdobeLibraryWithoutRecord))
    }

    /// Each reason logs its own fixed line, so a device log tells them apart;
    /// none carries an identifier.
    func testDeclineReasons_EachHasADistinctLogLineWithoutIdentifiers() {
        let reasons: [AdobeDeauthorization.DeclineReason] = [
            .noLicensor, .noConnector, .connectorBusy, .noSingleActivation, .recordedByAnotherLibrary,
            .pendingForAnotherLibrary, .anotherAdobeLibraryWithoutRecord
        ]
        let lines = reasons.map(\.logLine)

        XCTAssertEqual(Set(lines).count, reasons.count)
        XCTAssertFalse(lines.contains { $0.contains("urn:") })
    }

    /// Releasing the device's only activation is logged; releasing the stored
    /// record logs nothing extra.
    func testReleaseTarget_LogsOnlyWhenItIsTheUnrecordedActivation() {
        let recorded = AdobeDeauthorization.ReleaseTarget(userID: "u", deviceID: "d", isRecorded: true)
        let unrecorded = AdobeDeauthorization.ReleaseTarget(userID: "u", deviceID: "d", isRecorded: false)

        XCTAssertNil(recorded.logLine)
        XCTAssertEqual(unrecorded.logLine?.contains("releasing the device's only activation"), true)
        XCTAssertFalse(unrecorded.logLine?.contains("urn:") ?? true)
    }

    // MARK: - Library census

    func testLibraryUUIDs_FromKeychainAccountNames_ReadsLicensorKeysOnly() {
        // Pins the stored key name: the census reads keys written by every
        // earlier version, so a rename would hide those libraries.
        XCTAssertEqual(TPPUserAccount.licensorStorageKey, "TPPAccountLicensorKey")

        let names = ["TPPAccountLicensorKey_urn:uuid:lib-a",
                     "TPPAccountCredentialsKey_urn:uuid:lib-b",
                     "TPPAccountLicensorKey_urn:uuid:lib-c",
                     "TPPAccountLicensorKey",
                     "unrelated"]

        XCTAssertEqual(AdobeDeauthorization.libraryUUIDsHoldingLicensor(keychainAccountNames: names,
                                                                        licensorKey: "TPPAccountLicensorKey",
                                                                        unsuffixedLibraryUUID: "urn:uuid:nypl"),
                       ["urn:uuid:lib-a", "urn:uuid:lib-c", "urn:uuid:nypl"])
    }
}
