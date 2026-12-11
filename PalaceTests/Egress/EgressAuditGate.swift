//
//  EgressAuditGate.swift
//  PalaceTests
//
//  Fails the test bundle when the runtime egress auditor saw a violation that
//  is not on the allowlist below. The auditor is installed for the
//  whole run by `PalaceTestSetup`.
//

import Foundation
import XCTest
@testable import Palace

/// Violations the test run is known to produce. Each entry names its reason;
/// remove an entry when the sub-task that fixes it lands.
enum EgressAuditAllowlist {
    struct Entry: Sendable {
        let violation: EgressViolation
        let host: String
        /// Also match any subdomain of `host`.
        let subdomains: Bool
        /// A regular expression the whole path must match; `nil` matches any path.
        let path: String?
        let reason: String

        init(_ violation: EgressViolation, host: String, subdomains: Bool = false,
             path: String? = nil, reason: String) {
            self.violation = violation
            self.host = host
            self.subdomains = subdomains
            self.path = path
            self.reason = reason
        }

        func matches(_ record: EgressAuditRecord) -> Bool {
            guard record.violation == violation else { return false }
            guard record.host == host || (subdomains && record.host.hasSuffix("." + host)) else { return false }
            guard let path else { return true }
            return record.path.range(of: "^(?:\(path))$", options: .regularExpression) != nil
        }
    }

    /// Hosts only tests use. Requests that tests build on them omit the app
    /// User-Agent; credentials sent to them are never exempt as a group.
    static let fixtureDomains = ["example.com", "example.org", "example.net", "example", "test", "invalid"]

    static let entries: [Entry] = listed + fixtureDomains.flatMap { domain in
        [EgressViolation.missingOrMalformedUserAgent, .userAgentMissingOSVersion].map {
            Entry($0, host: domain, subdomains: true,
                  reason: "Reserved test domain (RFC 2606/6761): requests built by tests without the app User-Agent")
        }
    }

    private static let uuid = "[0-9A-Fa-f-]{36}"

    private static let listed: [Entry] = [
        // A third-party SDK's own credential to its own service. Not covered
        // by the warn-only rule, which never applies to credentials.
        Entry(.authorizationToThirdPartyHost, host: "firebaseinstallations.googleapis.com",
              path: "/v1/projects/the-palace-project/installations/[^/]+/authTokens:generate",
              reason: "PP-5639: Firebase Installations sends its own installation credential to its own service"),

        // Requests tests build themselves against fixture hosts with real names.
        Entry(.missingOrMalformedUserAgent, host: "gorgon.staging.palaceproject.io",
              path: "/a1qa-test(/loans|/annotations|/authentication_document|/works/book-123/borrow)?",
              reason: "PP-5639: MockBackendIntegrationTests builds bare requests to the mock backend's A1QA host"),
        Entry(.missingOrMalformedUserAgent, host: "circulation.librarysimplified.org", path: "/NYNYPL/loans",
              reason: "PP-5639: a loans request a test builds from the TPPFake NYPL fixture"),

        // Library hosts of fixture accounts the test host's own accounts do not
        // contain, so the production classifier reads them as third party.
        Entry(.authorizationToThirdPartyHost, host: "cm.egress.test",
              reason: "PP-5639: the conformance suite's library host"),
        Entry(.authorizationToThirdPartyHost, host: "circulation.librarysimplified.org",
              path: "/loans|/borrow/\(uuid)|/\(uuid)/(retried|groups|borrow|fulfill/book-[a-z0-9]+"
                + "|works/book-1/analytics/open_book)",
              reason: "PP-5639: executor, borrow, bearer-token and analytics tests against the TPPFake library"),
        Entry(.authorizationToThirdPartyHost, host: "circulation.librarysimplified.org", path: "/NYNYPL/patrons/me",
              reason: "PP-5639: sign-in tests send the NYPL fixture's card as Basic to its profile endpoint"),
        Entry(.authorizationToThirdPartyHost, host: "cm.example.com",
              path: "/fulfill/book-[a-z0-9]+|/\(uuid)/(loans|broken)",
              reason: "PP-5639: MyBooksSimplifiedBearerTokenTests and UnifiedOPDSServiceRequestTests' fixture library"),
        Entry(.authorizationToThirdPartyHost, host: "cm.example.invalid", path: "/LIB/oidc/logout",
              reason: "PP-5809: PendingLibraryLogoutSenderTests sends a kept logout bearer to its fixture library"),
        Entry(.authorizationToThirdPartyHost, host: "example.com", path: "/manifest|/test",
              reason: "PP-5639: ManifestFetchTests and TPPCachingTests' fixture library"),
        Entry(.authorizationToThirdPartyHost, host: "analytics.circulation.test",
              path: "/\(uuid)/works/book-[0-9]+/analytics/open_book",
              reason: "PP-5639: CirculationAnalyticsTests' fixture library"),
        Entry(.authorizationToThirdPartyHost, host: "test.library.org", path: "/annotations(/[a-z-]+)?",
              reason: "PP-5639: TPPAnnotationsTests and ReaderBookmarkSyncGateTests' fixture library"),
        Entry(.authorizationToThirdPartyHost, host: "bibliomation.lyrasistechnology.org",
              path: "/[a-z]+/annotations(/[0-9]+)?",
              reason: "PP-5639: TPPAnnotationsBookLibraryScopeTests' fixture libraries"),
        Entry(.authorizationToThirdPartyHost, host: "feed.example.test", path: "/selected/annotations",
              reason: "PP-5639: TPPAnnotationsBookLibraryScopeTests' fixture library"),
        Entry(.authorizationToThirdPartyHost, host: "a.example.org",
              path: "/annotations(/[a-z0-9-]+)?|/book-[0-9]+/gated|/works/book-1/analytics/open_book",
              reason: "PP-5639: NetworkQueueTests' fixture library"),
        Entry(.authorizationToThirdPartyHost, host: "b.example.org", path: "/annotations",
              reason: "PP-5639: NetworkQueueTests' second fixture library"),
        Entry(.authorizationToThirdPartyHost, host: "api.example.com",
              path: "/\(uuid)/(protected(/audiobook/position)?|resource|feed|annotations/42)|/protected/(probe|second)",
              reason: "PP-5639: executor, token-refresh and audiobook sync tests' fixture library"),
        Entry(.authorizationToThirdPartyHost, host: "api.librarya.example.com", path: "/protected",
              reason: "PP-5639: AccountAwareNetworkTests' first fixture library"),
        Entry(.authorizationToThirdPartyHost, host: "api.libraryb.example.com", path: "/protected",
              reason: "PP-5639: AccountAwareNetworkTests' second fixture library"),
        Entry(.authorizationToThirdPartyHost, host: "example.com", path: "/\(uuid)",
              reason: "PP-5639: executor tests' fixture library"),
        Entry(.authorizationToThirdPartyHost, host: "catalog.example", path: "/(a|b|tab|launch)/\(uuid)",
              reason: "AppContainerOwnedServicesTests and LaunchRequestsTests' catalog fetches; on a simulator "
                + "with a signed-in library they carry that library's token"),

        // Token endpoints of fixture accounts (Basic credentials by design).
        Entry(.authorizationToThirdPartyHost, host: "token.example.com", path: "/\(uuid)/oauth/token",
              reason: "PP-5639: token-refresh tests' fixture token endpoint"),
        Entry(.authorizationToThirdPartyHost, host: "token.librarya.example.com", path: "/oauth/token",
              reason: "PP-5639: token-refresh tests' fixture token endpoint"),
        Entry(.authorizationToThirdPartyHost, host: "token.a.example.org", path: "/token",
              reason: "PP-5639: NetworkQueueTokenRefreshTests' fixture token endpoint"),
        Entry(.authorizationToThirdPartyHost, host: "library.example.org", path: "/\(uuid)/token",
              reason: "PP-5639: token-refresh tests' fixture token endpoint"),
        Entry(.authorizationToThirdPartyHost, host: "example.com",
              path: "(/\(uuid))?/(patrons/me/)?token",
              reason: "PP-5639: token-request tests' fixture token endpoint"),
        Entry(.authorizationToThirdPartyHost, host: "auth.example.com", path: "/token(-ua|-no-ua)?",
              reason: "PP-5639: TokenRequestTests' fixture token endpoint"),

        // A distributor's bearer token (OPDS bearer-token fulfillment) sent to
        // the content host it was issued for; the policy has no distributor role.
        Entry(.authorizationToThirdPartyHost, host: "distributor.example.com",
              path: "/manifest\\.json|/content/manifest\\.json|/manifest/book-123\\.json",
              reason: "PP-5639: MyBooksSimplifiedBearerToken manifest fetches in their tests"),
        Entry(.authorizationToThirdPartyHost, host: "content.palace-test.invalid", path: "/pp5023-[a-z-]+\\.epub",
              reason: "PP-5639: DownloadReissuePersistenceTests' bearer-token downloads (PP-5023)"),
        Entry(.authorizationToThirdPartyHost, host: "content.example.com", path: "/book\\.epub",
              reason: "PP-5639: RightsManagementDispatcherTests' bearer-token download"),
        Entry(.authorizationToThirdPartyHost, host: "example.com", path: "/part01\\.mp3",
              reason: "PP-5639: AudiobookLoaderFinalizeBuildTests' bearer-token audio fetch"),
        Entry(.authorizationToThirdPartyHost, host: "palace-fixtures.test",
              path: "/library/works/still-water/still-water\\.m4a",
              reason: "PP-5639: MockBackendJourneyFixtureTests' bearer-token audio fetch"),
    ]

    static func allows(_ record: EgressAuditRecord, in entries: [Entry] = entries) -> Bool {
        entries.contains { $0.matches(record) }
    }
}

/// Which unlisted violations fail the run and which are only reported.
/// Traffic a test drives always fails: a request to a fixture host
/// or on a path carrying a run ID. So does a credential sent to any host that
/// is not a library service of a known account. A User-Agent gap on a host no
/// test configured is the host app's own background traffic (covers, Firebase,
/// the registry), which depends on the simulator, so it is reported only.
enum EgressGatePolicy {
    /// Real-looking hosts that test fixtures use.
    static let testConfiguredHosts = ["circulation.librarysimplified.org", "lyrasistechnology.org",
                                      "test.library.org", "cm.example.com"]

    private static let runID = "[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"

    static func isTestTraffic(_ record: EgressAuditRecord) -> Bool {
        let hosts = EgressAuditAllowlist.fixtureDomains + testConfiguredHosts
        if hosts.contains(where: { record.host == $0 || record.host.hasSuffix("." + $0) }) { return true }
        return record.path.range(of: runID, options: .regularExpression) != nil
    }

    static func isWarnOnly(_ record: EgressAuditRecord) -> Bool {
        switch record.violation {
        case .missingOrMalformedUserAgent, .userAgentMissingOSVersion:
            return !isTestTraffic(record)
        case .missingAuthorization, .authorizationToThirdPartyHost:
            return false
        }
    }
}

/// Adds `EgressAuditGateCase` to the end of the bundle's suite, so the run
/// reports unlisted violations as an ordinary test failure once every other
/// test has run. An issue recorded on a finished suite run is an assertion
/// crash in XCTest, not a failure.
final class EgressAuditBundleObserver: NSObject, XCTestObservation, Sendable {

    /// One message per problem; empty when the run is clean. A run with no
    /// auditor, or one whose auditor saw no request at all, fails, so the gate
    /// cannot pass without looking.
    static func failures(auditor: EgressAuditor?) -> [String] {
        guard let auditor else {
            return ["Egress audit: no auditor was installed, so this run's requests were not checked"]
        }
        let counts = auditor.counts
        var messages: [String] = []
        if counts.observed == 0 {
            messages.append("Egress audit: the auditor saw no request, so it is not in the sessions' protocol classes")
        }
        guard counts.unlisted > 0 else { return messages }
        let records = auditor.unlistedRecords
        messages.append("Egress audit: \(counts.unlisted) request violation(s) not on EgressAuditAllowlist "
                        + "(\(records.count) distinct shown). Fix the request or add an allowlist entry with a reason.")
        messages += records.map { "Egress audit: \($0.summary)" }
        return messages
    }

    /// Violations from before the run, such as the host app's launch
    /// requests, and warn-only violations (`EgressGatePolicy`). They depend
    /// on the device, so they are reported but do not fail the run.
    static func warnings(auditor: EgressAuditor?) -> [String] {
        guard let auditor else { return [] }
        let counts = auditor.counts
        var messages: [String] = []
        if counts.unlistedBeforeRun > 0 {
            messages.append("Egress audit (before the run, not failing): \(counts.unlistedBeforeRun) violation(s)")
            messages += auditor.beforeRunRecords.map { "Egress audit (before the run): \($0.summary)" }
        }
        if counts.warned > 0 {
            messages.append("Egress audit (host app traffic, not failing): \(counts.warned) User-Agent gap(s)")
            messages += auditor.warnedRecords.map { "Egress audit (host app traffic): \($0.summary)" }
        }
        return messages
    }

    /// The gate's own probe request must reach the auditor; earlier counts
    /// cannot show that the hook is still in place at the end of the run.
    static func probeFailure(before: Int, after: Int) -> String? {
        after > before ? nil : "Egress audit: the gate's probe request did not reach the auditor"
    }

    static func isBundleSuite(_ suite: XCTestSuite) -> Bool {
        suite.name.hasSuffix(".xctest")
    }

    func testSuiteWillStart(_ testSuite: XCTestSuite) {
        // MISSING-001-OK: XCTestObservation callback, not a test method.
        guard Self.isBundleSuite(testSuite) else { return }
        // In a suite of its own, so results list it under its class name, the
        // name scripts/ci-test-shards.py exempts from the shard plan.
        let gate = XCTestSuite(name: "EgressAuditGateCase")
        gate.addTest(EgressAuditGateCase(selector: #selector(EgressAuditGateCase.verifyNoUnlistedEgressViolations)))
        testSuite.addTest(gate)
    }
}

/// The bundle's last test. Its method has no `test` prefix, so XCTest does
/// not also discover and run it in the middle of the run. It reads the
/// installed auditor, which every test boundary restores to the bundle's.
final class EgressAuditGateCase: XCTestCase {
    @objc func verifyNoUnlistedEgressViolations() {
        let auditor = EgressAuditURLProtocol.auditor
        let before = auditor?.counts.observed ?? 0
        Self.sendProbe()
        if let message = EgressAuditBundleObserver.probeFailure(before: before, after: auditor?.counts.observed ?? 0) {
            XCTFail(message)
        }
        for message in EgressAuditBundleObserver.warnings(auditor: auditor) {
            NSLog("%@", message)
        }
        for message in EgressAuditBundleObserver.failures(auditor: auditor) {
            XCTFail(message)
        }
    }

    /// One conforming request on a fresh session, so a run that made no
    /// request still shows whether the auditor is in the session's protocol
    /// classes. `NoNetworkURLProtocol` answers it.
    static func sendProbe() {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NoNetworkURLProtocol.self]
        guard let probeURL = URL(string: "https://egress-gate-probe.invalid/") else { return }
        var request = URLRequest(url: probeURL)
        request.setValue("Palace/1.0 (iOS; 17.0)", forHTTPHeaderField: "User-Agent")
        let done = DispatchSemaphore(value: 0)
        URLSession(configuration: config).dataTask(with: request) { _, _, _ in done.signal() }.resume()
        _ = done.wait(timeout: .now() + 5)
    }
}
