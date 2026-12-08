//
//  PerBookStorageRemoteFlagTests.swift
//  PalaceTests
//
//  The per-book shelf storage flag follows its Remote Config value, through
//  the same RemoteFeatureFlags and registry wiring the app builds at launch.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
@testable import Palace
@testable import PalaceBookRegistry
import PalaceFeatureFlags

final class PerBookStorageRemoteFlagTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "PerBookStorageRemoteFlagTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private func registryStorageEnabled(remoteValues: [FirebaseManager.RemoteConfigKey: Bool]) -> Bool {
        let flags = RemoteFeatureFlags(defaults: defaults, remoteConfig: PerBookFlagRemoteConfigStub(values: remoteValues))
        return RegistryExternalDependencies.production(featureFlags: flags).perBookStorageEnabled()
    }

    /// A Remote Config value of true turns per-book storage on for the registry.
    func testRemoteValueTrue_TurnsPerBookStorageOn() {
        XCTAssertTrue(registryStorageEnabled(remoteValues: [.perBookRegistryStorageEnabled: true]))
    }

    /// A Remote Config value of false keeps the single-file shelf.
    func testRemoteValueFalse_KeepsPerBookStorageOff() {
        XCTAssertFalse(registryStorageEnabled(remoteValues: [.perBookRegistryStorageEnabled: false]))
    }

    /// Another flag's value being on must not turn this one on. The stub reads an
    /// unset key as false; the registered default itself is set in FirebaseManager.
    func testRemoteValueAbsent_KeepsPerBookStorageOff() {
        XCTAssertFalse(registryStorageEnabled(remoteValues: [.managedLibraryConfigurationEnabled: true]))
    }
}

/// Remote Config holding only the given values; any other key reads as its
/// registered default, false.
private struct PerBookFlagRemoteConfigStub: RemoteConfigProviding {
    let values: [FirebaseManager.RemoteConfigKey: Bool]

    func fetchAndActivateRemoteConfig() async -> Bool { true }
    func getBoolValue(forKey key: FirebaseManager.RemoteConfigKey, checkingDeviceSpecific: Bool) -> Bool {
        values[key] ?? false
    }
    func getDoubleValue(forKey key: FirebaseManager.RemoteConfigKey) -> Double { 0 }
    func remoteStringValue(forKey key: FirebaseManager.RemoteConfigKey) -> String? {
        values[key].map { String($0) }
    }
    func isEnhancedLoggingEnabled() -> Bool { false }
    func getDeviceInfo() -> [String: String] { [:] }
    func setUserPropertiesForTargeting() {}
}
