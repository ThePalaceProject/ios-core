//
//  EgressPolicy.swift
//  Palace
//
//  Rules every outgoing request must meet to identify the app and carry the
//  patron's credentials only where they belong (PP-5639). Pure, so the test
//  suite and a DEBUG runtime check can share it.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import Foundation

/// One way an outgoing request breaks the egress rules.
enum EgressViolation: String, CaseIterable, Sendable {
    /// No User-Agent, or one without a `Name/x.y (iOS…)` product token.
    case missingOrMalformedUserAgent
    /// The app token is present but has no OS version, e.g. `Palace/3.5 (iOS)`.
    case userAgentMissingOSVersion
    /// An authenticated call to a library service host without credentials.
    case missingAuthorization
    /// Credentials sent to a host that is not a library service host.
    case authorizationToThirdPartyHost
}

/// Who a request is addressed to, for the credential rules.
enum EgressHostRole: String, Sendable {
    /// A circulation manager or one of its authentication endpoints.
    case libraryService
    /// Anything else: CDNs, DRM vendors, analytics providers.
    case thirdParty
}

/// Decides the role of a request's host from an injected set of library
/// service hosts.
struct EgressHostClassifier: Sendable {
    private let libraryServiceHosts: @Sendable () -> Set<String>

    init(libraryServiceHosts: @escaping @Sendable () -> Set<String>) {
        self.libraryServiceHosts = libraryServiceHosts
    }

    /// A request with no host cannot be shown to be a library service, so it
    /// is treated as third party; a leaked header then still reports.
    func role(for url: URL?) -> EgressHostRole {
        guard let host = url?.host?.lowercased(), !host.isEmpty else { return .thirdParty }
        let known = libraryServiceHosts()
        return known.contains { $0.lowercased() == host } ? .libraryService : .thirdParty
    }

    /// The hosts one library serves its patron surface, profile and tokens
    /// from. `authSurfaceHosts` omits the token and profile endpoints, which
    /// may live elsewhere; sign-in sends the card to the profile endpoint.
    static func libraryServiceHosts(of account: Account) -> Set<String> {
        let profileURL = account.details?.userProfileUrl.flatMap(URL.init(string:))
        return libraryServiceHosts(authSurfaceHosts: account.authSurfaceHosts,
                                   endpointURLs: (account.details?.auths.map(\.tokenURL) ?? []) + [profileURL])
    }

    static func libraryServiceHosts(authSurfaceHosts: Set<String>, endpointURLs: [URL?]) -> Set<String> {
        var hosts = Set(authSurfaceHosts.map { $0.lowercased() })
        for url in endpointURLs {
            if let host = url?.host?.lowercased(), !host.isEmpty {
                hosts.insert(host)
            }
        }
        return hosts
    }

    /// Classifies against every library the app knows about, not only the
    /// current one: a sync for a non-current library is still a library call.
    static func production(knownAccounts: @escaping @Sendable () -> [Account]) -> EgressHostClassifier {
        EgressHostClassifier {
            knownAccounts().reduce(into: Set<String>()) { hosts, account in
                hosts.formUnion(libraryServiceHosts(of: account))
            }
        }
    }
}

enum EgressPolicy {
    /// The app's product token with an OS version, anywhere in the header:
    /// `applyCustomUserAgent()` appends it to a User-Agent already present.
    /// The name allows the noDRM target's `Palace-noDRM`.
    private static let fullToken = #"(^|\s)[A-Za-z][A-Za-z0-9._-]*/\d+\.\d+(\.\d+)? \(iOS; \d+(\.\d+)*\)"#
    /// The same token without the OS version.
    private static let tokenWithoutOS = #"(^|\s)[A-Za-z][A-Za-z0-9._-]*/\d+\.\d+(\.\d+)? \(iOS\)"#

    /// Every rule `request` breaks, in `EgressViolation.allCases` order.
    /// `authenticated` is whether the operation acts for a signed-in patron.
    static func violations(for request: URLRequest,
                           hostRole: EgressHostRole,
                           authenticated: Bool) -> [EgressViolation] {
        var found: [EgressViolation] = []
        if let ua = userAgentViolation(request.value(forHTTPHeaderField: "User-Agent")) {
            found.append(ua)
        }
        // `bearerAuthorized` writes an empty Authorization when it has no
        // token, so an empty value counts as absent.
        let authorization = request.value(forHTTPHeaderField: "Authorization") ?? ""
        let hasAuthorization = !authorization.trimmingCharacters(in: .whitespaces).isEmpty
        switch hostRole {
        case .libraryService:
            if authenticated && !hasAuthorization {
                found.append(.missingAuthorization)
            }
        case .thirdParty:
            if hasAuthorization {
                found.append(.authorizationToThirdPartyHost)
            }
        }
        return found
    }

    static func violations(for request: URLRequest,
                           classifier: EgressHostClassifier,
                           authenticated: Bool) -> [EgressViolation] {
        violations(for: request, hostRole: classifier.role(for: request.url), authenticated: authenticated)
    }

    private static func userAgentViolation(_ userAgent: String?) -> EgressViolation? {
        guard let userAgent, !userAgent.isEmpty else { return .missingOrMalformedUserAgent }
        if userAgent.range(of: fullToken, options: .regularExpression) != nil { return nil }
        if userAgent.range(of: tokenWithoutOS, options: .regularExpression) != nil {
            return .userAgentMissingOSVersion
        }
        return .missingOrMalformedUserAgent
    }
}
