//
//  ClientIdentityTests.swift
//  PalaceTests
//
//  The User-Agent rendering libraries and their logs see (PP-5639).
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
import UIKit
@testable import Palace

@MainActor
final class ClientIdentityTests: XCTestCase {

    private let identity = ClientIdentity(appName: "Palace", marketingVersion: "3.5.0",
                                          build: "412", osVersion: "26.4")

    // MARK: - Rendering

    func testUserAgent_RendersNameVersionAndOS() {
        XCTAssertEqual(identity.userAgent, "Palace/3.5.0 (iOS; 26.4)")
    }

    /// The open-source target's bundle name has a hyphen.
    func testUserAgent_NoDRMName_KeepsHyphen() {
        let noDRM = ClientIdentity(appName: "Palace-noDRM", marketingVersion: "3.5.0",
                                   build: "412", osVersion: "18.2.1")

        XCTAssertEqual(noDRM.userAgent, "Palace-noDRM/3.5.0 (iOS; 18.2.1)")
        XCTAssertEqual(EgressPolicy.violations(for: request(userAgent: noDRM.userAgent),
                                               hostRole: .thirdParty, authenticated: false), [])
    }

    func testRender_ZeroPatch_OmitsPatch() {
        let version = OperatingSystemVersion(majorVersion: 17, minorVersion: 0, patchVersion: 0)
        XCTAssertEqual(ClientIdentity.render(version), "17.0")
    }

    func testRender_NonZeroPatch_IncludesPatch() {
        let version = OperatingSystemVersion(majorVersion: 18, minorVersion: 2, patchVersion: 1)
        XCTAssertEqual(ClientIdentity.render(version), "18.2.1")
    }

    func testInitFromInfoDictionary_ReadsBundleKeys() {
        let info: [String: Any] = ["CFBundleName": "Palace",
                                   "CFBundleShortVersionString": "3.5.0",
                                   "CFBundleVersion": "412"]
        let version = OperatingSystemVersion(majorVersion: 26, minorVersion: 4, patchVersion: 0)

        XCTAssertEqual(ClientIdentity(infoDictionary: info, operatingSystemVersion: version), identity)
    }

    func testInitFromInfoDictionary_MissingKeys_UsesFallbacks() {
        let version = OperatingSystemVersion(majorVersion: 26, minorVersion: 4, patchVersion: 0)

        let built = ClientIdentity(infoDictionary: nil, operatingSystemVersion: version)

        XCTAssertEqual(built.userAgent, "App/1.0 (iOS; 26.4)")
        XCTAssertEqual(built.build, "")
    }

    /// The process identity matches what the main thread read from UIDevice
    /// before this type existed, so library logs see no format change.
    func testApp_MatchesTheMainThreadUIDeviceFormat() {
        let info = Bundle.main.infoDictionary
        let expected = "\(info?["CFBundleName"] as? String ?? "")/\(info?["CFBundleShortVersionString"] as? String ?? "")"
            + " (iOS; \(UIDevice.current.systemVersion))"

        XCTAssertEqual(ClientIdentity.app.userAgent, expected)
    }

    // MARK: - Header composition

    func testUserAgentHeader_NoExisting_IsTheIdentity() {
        XCTAssertEqual(identity.userAgentHeader(appendingTo: nil), "Palace/3.5.0 (iOS; 26.4)")
    }

    func testUserAgentHeader_EmptyExisting_IsTheIdentity() {
        XCTAssertEqual(identity.userAgentHeader(appendingTo: ""), "Palace/3.5.0 (iOS; 26.4)")
    }

    func testUserAgentHeader_ForeignExisting_AppendsIdentity() {
        XCTAssertEqual(identity.userAgentHeader(appendingTo: "Readium/3.0"),
                       "Readium/3.0 Palace/3.5.0 (iOS; 26.4)")
    }

    /// Stamping at both the request builder and the dispatch must not repeat the token.
    func testUserAgentHeader_AlreadyPresent_IsUnchanged() {
        let once = identity.userAgentHeader(appendingTo: "Readium/3.0")

        XCTAssertEqual(identity.userAgentHeader(appendingTo: once), once)
    }

    func testApplyCustomUserAgent_Twice_StampsOnce() {
        var request = URLRequest(url: URL(string: "https://example.com")!)

        request.applyCustomUserAgent(identity)
        request.applyCustomUserAgent(identity)

        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Palace/3.5.0 (iOS; 26.4)")
    }

    // MARK: - Helpers

    private func request(userAgent: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://cdn.example.com/a")!)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }
}
