//
//  ManagedLibraryAllowlistTests.swift
//  PalaceTests
//
//  Parsing of the managed configuration's restriction setting into the set of
//  libraries the Add Library list may offer. Pure: dictionaries in, no defaults.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
@testable import Palace

final class ManagedLibraryAllowlistTests: XCTestCase {

    private let lowerId = "urn:uuid:681710a7-d1c2-4649-a29d-4fbd08e8861e"
    private let middleId = "urn:uuid:2b4f1a40-5c3e-4d8e-9f0a-1b2c3d4e5f60"
    private let otherId = "urn:uuid:9e8d7c6b-5a49-4382-a716-151413121110"
    private let restrictKey = ManagedAppConfiguration.Key.restrictToConfiguredLibraries

    private func allowlist(_ managed: [String: Any]?, enabled: Bool = true) -> ManagedLibraryAllowlist {
        ManagedAppConfiguration.libraryAllowlist(managedDictionary: managed, featureEnabled: enabled)
    }

    // MARK: - Off, not set, unmanaged

    func testAllowlist_WhenRestrictionNotSet_IsUnrestricted() {
        XCTAssertEqual(allowlist(["defaultLibraryId": lowerId]), .unrestricted)
    }

    func testAllowlist_WhenRestrictionFalse_IsUnrestricted() {
        XCTAssertEqual(allowlist(["defaultLibraryId": lowerId, restrictKey: false]), .unrestricted)
    }

    func testAllowlist_WhenUnmanaged_IsUnrestricted() {
        XCTAssertEqual(allowlist(nil), .unrestricted)
    }

    func testAllowlist_WhenFeatureFlagOff_IgnoresTheRestriction() {
        XCTAssertEqual(
            allowlist(["defaultLibraryId": lowerId, restrictKey: true], enabled: false),
            .unrestricted
        )
    }

    // MARK: - On

    func testAllowlist_WhenRestrictionTrue_HoldsSelectedAndAdditionalLibraries() {
        let result = allowlist([
            "defaultLibraryId": lowerId,
            "additionalLibraryIds": [middleId],
            restrictKey: true
        ])
        XCTAssertEqual(result, .restricted(libraryIds: [lowerId, middleId], catalogURL: nil))
    }

    func testAllowlist_WhenIdentifiersAreBareOrUppercase_CanonicalizesThem() {
        let result = allowlist([
            "defaultLibraryId": "681710A7-D1C2-4649-A29D-4FBD08E8861E",
            restrictKey: true
        ])
        XCTAssertEqual(result, .restricted(libraryIds: [lowerId], catalogURL: nil))
    }

    func testAllowlist_WhenRestrictionTrueButNothingUsableConfigured_PermitsNothing() {
        let result = allowlist(["defaultLibraryId": "north-shore", restrictKey: true])
        XCTAssertEqual(result, .restricted(libraryIds: [], catalogURL: nil))
        XCTAssertFalse(result.permits(uuid: lowerId, catalogUrl: nil))
    }

    func testAllowlist_WhenRestrictionTrueWithOnlyAdditionalLibraries_StillRestrictsToThem() {
        let result = allowlist(["additionalLibraryIds": [middleId], restrictKey: true])
        XCTAssertEqual(result, .restricted(libraryIds: [middleId], catalogURL: nil))
    }

    // MARK: - Accepted spellings of the value

    func testAllowlist_AcceptsStringAndNumberSpellingsOfTrue() {
        for value: Any in ["true", "TRUE", " yes ", "1", 1, NSNumber(value: true)] {
            XCTAssertEqual(
                allowlist(["defaultLibraryId": lowerId, restrictKey: value]),
                .restricted(libraryIds: [lowerId], catalogURL: nil),
                "value \(value)"
            )
        }
    }

    func testAllowlist_AcceptsStringAndNumberSpellingsOfFalse() {
        for value: Any in ["false", "No", "0", 0, NSNumber(value: false)] {
            XCTAssertEqual(
                allowlist(["defaultLibraryId": lowerId, restrictKey: value]),
                .unrestricted,
                "value \(value)"
            )
        }
    }

    func testAllowlist_WhenValueIsUnreadable_IsUnrestrictedAndWarns() {
        let managed: [String: Any] = ["defaultLibraryId": lowerId, restrictKey: "maybe"]
        XCTAssertEqual(allowlist(managed), .unrestricted)
        XCTAssertEqual(
            ManagedAppConfiguration.parse(managedDictionary: managed).warnings,
            ["'\(restrictKey)' must be true or false: maybe"]
        )
    }

    func testParse_WhenValueIsANumberOtherThanZeroOrOne_Warns() {
        let managed: [String: Any] = ["defaultLibraryId": lowerId, restrictKey: 2]
        XCTAssertEqual(allowlist(managed), .unrestricted)
        XCTAssertEqual(
            ManagedAppConfiguration.parse(managedDictionary: managed).warnings,
            ["'\(restrictKey)' must be true or false: 2"]
        )
    }

    func testParse_WhenValueIsNegative_IsUnrestrictedAndWarns() {
        let managed: [String: Any] = ["defaultLibraryId": lowerId, restrictKey: -1]
        XCTAssertEqual(allowlist(managed), .unrestricted)
        XCTAssertEqual(
            ManagedAppConfiguration.parse(managedDictionary: managed).warnings,
            ["'\(restrictKey)' must be true or false: -1"]
        )
    }

    func testParse_WhenValueIsValid_DoesNotWarn() {
        let managed: [String: Any] = ["defaultLibraryId": lowerId, restrictKey: true]
        XCTAssertEqual(ManagedAppConfiguration.parse(managedDictionary: managed).warnings, [])
    }

    /// Turning the restriction on or off must not re-apply the selection: that
    /// would put back a library the student removed.
    func testFingerprint_DoesNotChangeWhenOnlyTheRestrictionChanges() {
        let plain = ManagedAppConfiguration.libraryPreconfiguration(
            managedDictionary: ["defaultLibraryId": lowerId]
        )
        let restricted = ManagedAppConfiguration.libraryPreconfiguration(
            managedDictionary: ["defaultLibraryId": lowerId, restrictKey: true]
        )
        XCTAssertNotNil(plain)
        XCTAssertEqual(plain?.fingerprint, restricted?.fingerprint)
    }

    // MARK: - permits

    func testPermits_WhenUnrestricted_AllowsAnyLibrary() {
        XCTAssertTrue(ManagedLibraryAllowlist.unrestricted.permits(uuid: otherId, catalogUrl: nil))
    }

    func testPermits_WhenRestricted_AllowsOnlyConfiguredIdentifiers() {
        let list = ManagedLibraryAllowlist.restricted(libraryIds: [lowerId, middleId], catalogURL: nil)
        XCTAssertTrue(list.permits(uuid: lowerId, catalogUrl: nil))
        XCTAssertTrue(list.permits(uuid: middleId, catalogUrl: nil))
        XCTAssertFalse(list.permits(uuid: otherId, catalogUrl: nil))
    }

    func testPermits_ComparesRegistryIdentifiersWithoutRegardToCase() {
        let list = ManagedLibraryAllowlist.restricted(libraryIds: [lowerId], catalogURL: nil)
        XCTAssertTrue(list.permits(uuid: lowerId.uppercased(), catalogUrl: nil))
    }

    func testPermits_WhenConfiguredByCatalogURL_AllowsTheMatchingLibraryOnly() {
        let list = allowlist([
            "defaultLibraryCatalogUrl": "https://il.thepalaceproject.org/00351977/",
            restrictKey: true
        ])
        XCTAssertTrue(list.permits(uuid: otherId, catalogUrl: "https://IL.thepalaceproject.org/00351977"))
        XCTAssertFalse(list.permits(uuid: otherId, catalogUrl: "https://il.thepalaceproject.org/99999999/"))
        XCTAssertFalse(list.permits(uuid: otherId, catalogUrl: nil))
    }
}
