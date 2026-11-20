//
//  EgressPolicyTests.swift
//  PalaceTests
//
//  Each rule is pinned both ways: a request that meets it reports nothing for
//  that rule, and a request that breaks it reports exactly that violation.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
import PalaceCatalog
@testable import Palace

final class EgressPolicyTests: XCTestCase {

    private static let libraryHost = "cm.egress.test"
    private static let goodUA = "Palace/3.5.0 (iOS; 18.2)"

    private let classifier = EgressHostClassifier { [EgressPolicyTests.libraryHost] }

    private func request(_ urlString: String = "https://cm.egress.test/loans",
                         userAgent: String? = EgressPolicyTests.goodUA,
                         authorization: String? = "Bearer t") -> URLRequest {
        var request = URLRequest(url: URL(string: urlString)!)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        return request
    }

    private func violations(_ request: URLRequest, authenticated: Bool = true) -> [EgressViolation] {
        EgressPolicy.violations(for: request, classifier: classifier, authenticated: authenticated)
    }

    // MARK: - User-Agent

    func testUserAgent_WithAppTokenAndOSVersion_Passes() {
        XCTAssertEqual(violations(request()), [])
    }

    func testUserAgent_AppendedAfterExistingAgent_Passes() {
        let ua = "Readium/3.0 Palace/3.5 (iOS; 18)"
        XCTAssertEqual(violations(request(userAgent: ua)), [])
    }

    func testUserAgent_WhenAbsent_ReportsMissing() {
        XCTAssertEqual(violations(request(userAgent: nil)), [.missingOrMalformedUserAgent])
    }

    func testUserAgent_WhenEmpty_ReportsMissing() {
        XCTAssertEqual(violations(request(userAgent: "")), [.missingOrMalformedUserAgent])
    }

    /// The agent iOS sends for a bare request: no `(iOS; …)` product token.
    func testUserAgent_CFNetworkDefault_ReportsMalformed() {
        let ua = "Palace/20260101 CFNetwork/1568.100.1 Darwin/24.0.0"
        XCTAssertEqual(violations(request(userAgent: ua)), [.missingOrMalformedUserAgent])
    }

    func testUserAgent_TokenGluedToPrecedingText_ReportsMalformed() {
        XCTAssertEqual(violations(request(userAgent: "Readium;Palace/3.5 (iOS; 18)")), [.missingOrMalformedUserAgent])
    }

    /// PRODUCT_NAME of the open-source target.
    func testUserAgent_NoDRMProductName_Passes() {
        XCTAssertEqual(violations(request(userAgent: "Palace-noDRM/3.5.0 (iOS; 18.2)")), [])
    }

    func testUserAgent_NameStartingWithDigit_ReportsMalformed() {
        XCTAssertEqual(violations(request(userAgent: "1Palace/3.5 (iOS; 18)")), [.missingOrMalformedUserAgent])
    }

    func testUserAgent_WithoutOSVersion_ReportsMissingOSVersion() {
        XCTAssertEqual(violations(request(userAgent: "Palace/3.5.0 (iOS)")), [.userAgentMissingOSVersion])
    }

    func testUserAgent_WithoutOSVersionAfterExistingAgent_ReportsMissingOSVersion() {
        XCTAssertEqual(violations(request(userAgent: "Readium/3.0 Palace/3.5 (iOS)")), [.userAgentMissingOSVersion])
    }

    // MARK: - Authorization to a library service host

    func testLibraryHost_AuthenticatedWithBearer_Passes() {
        XCTAssertEqual(violations(request(authorization: "Bearer abc")), [])
    }

    func testLibraryHost_AuthenticatedWithoutAuthorization_ReportsMissing() {
        XCTAssertEqual(violations(request(authorization: nil)), [.missingAuthorization])
    }

    /// `bearerAuthorized` writes an empty header when it has no token.
    func testLibraryHost_AuthenticatedWithEmptyAuthorization_ReportsMissing() {
        XCTAssertEqual(violations(request(authorization: "")), [.missingAuthorization])
    }

    func testLibraryHost_UnauthenticatedWithoutAuthorization_Passes() {
        XCTAssertEqual(violations(request(authorization: nil), authenticated: false), [])
    }

    func testLibraryHost_MatchesCaseInsensitively() {
        let req = request("https://CM.Egress.Test/loans", authorization: nil)
        XCTAssertEqual(violations(req), [.missingAuthorization])
    }

    // MARK: - Authorization to a third-party host

    func testThirdPartyHost_WithoutAuthorization_Passes() {
        let req = request("https://cdn.thirdparty.test/cover.jpg", authorization: nil)
        XCTAssertEqual(violations(req, authenticated: false), [])
    }

    func testThirdPartyHost_WithBearer_ReportsLeak() {
        let req = request("https://cdn.thirdparty.test/cover.jpg", authorization: "Bearer abc")
        XCTAssertEqual(violations(req, authenticated: false), [.authorizationToThirdPartyHost])
    }

    /// An authenticated operation aimed at a third party still must not carry
    /// credentials, and is not asked to.
    func testThirdPartyHost_AuthenticatedWithoutAuthorization_Passes() {
        let req = request("https://cdn.thirdparty.test/cover.jpg", authorization: nil)
        XCTAssertEqual(violations(req, authenticated: true), [])
    }

    func testSubdomainOfLibraryHost_IsThirdParty() {
        let req = request("https://evil.cm.egress.test/x", authorization: "Bearer abc")
        XCTAssertEqual(violations(req, authenticated: false), [.authorizationToThirdPartyHost])
    }

    func testRequestWithBothKindsOfViolation_ReportsEachInDeclaredOrder() {
        let req = request("https://cdn.thirdparty.test/x", userAgent: nil, authorization: "Bearer abc")
        XCTAssertEqual(violations(req, authenticated: false),
                       [.missingOrMalformedUserAgent, .authorizationToThirdPartyHost])
    }

    // MARK: - Host classification

    func testClassifier_HostlessURL_IsThirdParty() {
        XCTAssertEqual(classifier.role(for: URL(string: "file:///tmp/x")), .thirdParty)
        XCTAssertEqual(classifier.role(for: nil), .thirdParty)
    }

    func testClassifier_ReadsHostSetOnEveryCall() {
        let hosts = LockIsolated<Set<String>>([])
        let live = EgressHostClassifier { hosts.value }
        let url = URL(string: "https://late.egress.test/")!
        XCTAssertEqual(live.role(for: url), .thirdParty)

        hosts.value = ["late.egress.test"]

        XCTAssertEqual(live.role(for: url), .libraryService)
    }

    func testLibraryServiceHosts_AddsTokenEndpointHostsLowercased() {
        let hosts = EgressHostClassifier.libraryServiceHosts(
            authSurfaceHosts: ["cm.egress.test"],
            endpointURLs: [URL(string: "https://Token.Egress.Test/token"), nil, URL(string: "file:///x")])
        XCTAssertEqual(hosts, ["cm.egress.test", "token.egress.test"])
    }

    /// Sign-in sends the card to the profile endpoint the library's
    /// authentication document names, which may sit on its own host.
    func testLibraryServiceHosts_IncludesTheProfileEndpointHost() throws {
        let account = Self.account(id: "egress-profile", catalog: "https://cm.egress.test/catalog")
        let json = """
        {"id":"egress-profile","title":"Egress Profile","authentication":[],
         "links":[{"rel":"http://librarysimplified.org/terms/rel/user-profile",
                   "href":"https://Profile.Egress.Test/patrons/me/"}]}
        """
        account.authenticationDocument = try OPDS2AuthenticationDocument.fromData(Data(json.utf8))

        let hosts = EgressHostClassifier.libraryServiceHosts(of: account)

        XCTAssertEqual(hosts, ["cm.egress.test", "profile.egress.test"])
    }

    func testProductionClassifier_UsesEveryKnownAccountsHosts() {
        let first = Self.account(id: "egress-a", catalog: "https://a.egress.test/catalog")
        let second = Self.account(id: "egress-b", catalog: "https://b.egress.test/catalog")
        let classifier = EgressHostClassifier.production(knownAccounts: { [first, second] })

        XCTAssertEqual(classifier.role(for: URL(string: "https://a.egress.test/loans")), .libraryService)
        XCTAssertEqual(classifier.role(for: URL(string: "https://b.egress.test/loans")), .libraryService)
        XCTAssertEqual(classifier.role(for: URL(string: "https://c.egress.test/loans")), .thirdParty)
    }

    private static func account(id: String, catalog: String) -> Account {
        let publication = OPDS2Publication(
            links: [OPDS2Link(href: catalog, rel: "http://opds-spec.org/catalog")],
            metadata: OPDS2Publication.Metadata(id: id, title: id),
            images: nil)
        return Account(publication: publication, imageCache: MockImageCache())
    }
}
