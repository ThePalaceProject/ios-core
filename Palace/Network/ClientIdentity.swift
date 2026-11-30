//
//  ClientIdentity.swift
//  Palace
//
//  The app's identity on every outgoing request (PP-5639). Read from the
//  bundle and ProcessInfo, which any thread may use, instead of UIDevice,
//  which is main-thread only.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import Foundation

/// On a Mac running the iPad app ("Designed for iPad"), ProcessInfo reports
/// the macOS version; what UIDevice reported there was not checked.
struct ClientIdentity: Equatable, Sendable {
    let appName: String
    let marketingVersion: String
    let build: String
    let osVersion: String

    init(appName: String, marketingVersion: String, build: String, osVersion: String) {
        self.appName = appName
        self.marketingVersion = marketingVersion
        self.build = build
        self.osVersion = osVersion
    }

    init(infoDictionary: [String: Any]?, operatingSystemVersion: OperatingSystemVersion) {
        self.init(appName: infoDictionary?["CFBundleName"] as? String ?? "App",
                  marketingVersion: infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0",
                  build: infoDictionary?["CFBundleVersion"] as? String ?? "",
                  osVersion: Self.render(operatingSystemVersion))
    }

    /// Built once: neither the bundle nor the OS version changes while the app runs.
    static let app = ClientIdentity(infoDictionary: Bundle.main.infoDictionary,
                                    operatingSystemVersion: ProcessInfo.processInfo.operatingSystemVersion)

    /// `Palace/3.5.0 (iOS; 26.4)`.
    var userAgent: String {
        "\(appName)/\(marketingVersion) (iOS; \(osVersion))"
    }

    /// The form `UIDevice.systemVersion` uses: the patch number only when it is not zero.
    static func render(_ version: OperatingSystemVersion) -> String {
        let majorMinor = "\(version.majorVersion).\(version.minorVersion)"
        return version.patchVersion == 0 ? majorMinor : "\(majorMinor).\(version.patchVersion)"
    }

    /// The User-Agent to send given the one a request already has: the app
    /// token after a caller's own, and no second copy when it is already there.
    func userAgentHeader(appendingTo existing: String?) -> String {
        guard let existing, !existing.isEmpty else { return userAgent }
        if existing.contains(userAgent) { return existing }
        return "\(existing) \(userAgent)"
    }
}
