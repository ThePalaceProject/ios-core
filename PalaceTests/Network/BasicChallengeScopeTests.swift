//
//  BasicChallengeScopeTests.swift
//  PalaceTests
//
//  PP-5639. A Basic challenge declined because its host is not one of the
//  library's is reported, so a host missing from the set shows in logs.
//

import XCTest
@testable import Palace

final class BasicChallengeScopeTests: XCTestCase {

    func testWarnIfDeclined_LibraryHost_ReportsNothing() {
        let message = BasicChallengeScope.warnIfDeclined(
            challenge(host: "CM.Library.Test"), libraryServiceHosts: ["cm.library.test"], libraryId: "lib-a")

        XCTAssertNil(message)
    }

    func testWarnIfDeclined_ServerTrust_ReportsNothing() {
        let message = BasicChallengeScope.warnIfDeclined(
            challenge(host: "cdn.vendor.test", method: NSURLAuthenticationMethodServerTrust),
            libraryServiceHosts: [], libraryId: "lib-a")

        XCTAssertNil(message)
    }

    func testWarnIfDeclined_ThirdPartyHost_NamesHostLibraryAndNonEmptySet() throws {
        let message = try XCTUnwrap(BasicChallengeScope.warnIfDeclined(
            challenge(host: "cdn.vendor.test"), libraryServiceHosts: ["cm.library.test"], libraryId: "lib-a"))

        XCTAssertTrue(message.contains("cdn.vendor.test"), message)
        XCTAssertTrue(message.contains("lib-a"), message)
        XCTAssertTrue(message.contains("host set empty: false"), message)
    }

    /// An empty set means the library's hosts were not known, the case to
    /// watch for in logs.
    func testWarnIfDeclined_EmptyHostSet_SaysSoAndNamesMissingLibrary() throws {
        let message = try XCTUnwrap(BasicChallengeScope.warnIfDeclined(
            challenge(host: "cm.library.test"), libraryServiceHosts: [], libraryId: nil))

        XCTAssertTrue(message.contains("host set empty: true"), message)
        XCTAssertTrue(message.contains("<none>"), message)
    }

    private func challenge(host: String,
                           method: String = NSURLAuthenticationMethodHTTPBasic) -> URLAuthenticationChallenge {
        URLAuthenticationChallenge(
            protectionSpace: URLProtectionSpace(host: host, port: 443, protocol: "https",
                                                realm: nil, authenticationMethod: method),
            proposedCredential: nil, previousFailureCount: 0, failureResponse: nil,
            error: nil, sender: MockChallengeSender())
    }
}
