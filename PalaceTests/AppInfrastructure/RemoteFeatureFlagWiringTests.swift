//
//  RemoteFeatureFlagWiringTests.swift
//  PalaceTests
//
//  Every feature flag reaches its Remote Config value, unless it is listed
//  below with a reason. A flag added without the link fails here.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
import PalaceFeatureFlags
@testable import Palace

final class RemoteFeatureFlagWiringTests: XCTestCase {

    /// Flags with no Remote Config value of their own.
    private let localOnly: [PalaceFeatureFlag: String] = [
        .enhancedErrorLoggingDeviceSpecific: "a key prefix, read per device by isEnhancedLoggingEnabled",
        .advancedTypographyEnabled: "no Remote Config parameter; resolves from its in-app default",
    ]

    /// Flags whose Remote Config key exists but is deliberately not read yet.
    private let knownUnlinked: [PalaceFeatureFlag: String] = [
        // Known: PP-5507 Remote Config cannot turn per-book storage on; linking it is a rollout decision.
        .perBookRegistryStorageEnabled: "linking lets Remote Config switch the shelf storage format",
    ]

    /// A flag whose Remote Config key shares its name must read that key.
    func testEveryFlagWithARemoteConfigKey_ReadsThatKey() {
        for flag in PalaceFeatureFlag.allCases where localOnly[flag] == nil && knownUnlinked[flag] == nil {
            guard let key = FirebaseManager.RemoteConfigKey(rawValue: flag.rawValue) else {
                XCTFail("\(flag) has no Remote Config key; add one or list it in localOnly with a reason")
                continue
            }
            XCTAssertEqual(flag.managerKey, key, "\(flag) does not read Remote Config key \(key.rawValue)")
        }
    }

    /// The lists stay true: a local-only flag has no key of its own, and a
    /// known-unlinked flag is still unlinked, so linking it removes it here.
    func testExceptionLists_StillDescribeTheCode() {
        for flag in localOnly.keys {
            XCTAssertNil(flag.managerKey, "\(flag) is listed as local-only but reads Remote Config")
        }
        for flag in knownUnlinked.keys {
            XCTAssertNotNil(FirebaseManager.RemoteConfigKey(rawValue: flag.rawValue),
                            "\(flag) is listed as unlinked but has no Remote Config key")
            XCTAssertNil(flag.managerKey, "\(flag) is now linked; remove it from knownUnlinked")
        }
    }
}
