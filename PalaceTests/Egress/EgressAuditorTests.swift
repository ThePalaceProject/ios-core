//
//  EgressAuditorTests.swift
//  PalaceTests
//
//  The runtime egress auditor: what it counts, keeps and logs, how it learns
//  library hosts, and the gate that reads it at the end of the run (PP-5639).
//

import XCTest
import PalaceCatalog
@testable import Palace

final class EgressAuditorTests: XCTestCase {

    private static let fullUA = "Palace/3.5.0 (iOS; 26.4)"

    // MARK: - Counting and records

    /// A request without the app User-Agent is counted and kept without its query.
    func testObserve_RequestWithoutUserAgent_CountsAndKeepsPathWithoutQuery() {
        let auditor = makeAuditor()
        var request = URLRequest(url: URL(string: "https://CDN.example.test/a/b.jpg?token=secret")!)
        request.httpMethod = "HEAD"

        let records = auditor.observe(request)

        let expected = EgressAuditRecord(method: "HEAD", host: "cdn.example.test", path: "/a/b.jpg",
                                         hostRole: .thirdParty, violation: .missingOrMalformedUserAgent)
        XCTAssertEqual(records, [expected])
        XCTAssertEqual(auditor.counts, .init(observed: 1, total: 1, allowed: 0, unlisted: 1))
        XCTAssertEqual(auditor.unlistedRecords, [expected])
        XCTAssertFalse(expected.summary.contains("secret"))
    }

    func testObserve_ConformingRequest_CountsNothing() {
        let auditor = makeAuditor()

        let records = auditor.observe(request("https://cdn.example.test/ok", ua: Self.fullUA))

        XCTAssertEqual(records, [])
        XCTAssertEqual(auditor.counts, .init(observed: 1))
        XCTAssertEqual(logged(auditor), [])
    }

    func testObserve_DefaultsMethodToGET() {
        let auditor = makeAuditor()
        var bare = URLRequest(url: URL(string: "https://cdn.example.test/x")!)
        bare.httpMethod = nil

        XCTAssertEqual(auditor.observe(bare).map(\.method), ["GET"])
    }

    /// Each rule a request breaks is its own record.
    func testObserve_TwoRulesBroken_CountsBoth() {
        let auditor = makeAuditor()

        let records = auditor.observe(request("https://cdn.example.test/x", ua: "Palace/3.5 (iOS)", auth: "Bearer t"))

        XCTAssertEqual(records.map(\.violation), [.userAgentMissingOSVersion, .authorizationToThirdPartyHost])
        XCTAssertEqual(auditor.counts, .init(observed: 1, total: 2, allowed: 0, unlisted: 2))
    }

    /// Whether an operation needs credentials is not visible on the wire, so a
    /// public catalog fetch to a library host must not report.
    func testObserve_LibraryHostWithoutAuthorization_IsNotAViolation() {
        let library = Self.account(id: "audit-lib", catalog: "https://lib.example.test/catalog")
        let auditor = makeAuditor(accounts: [library])

        let records = auditor.observe(request("https://lib.example.test/catalog", ua: Self.fullUA))

        XCTAssertEqual(records, [])
    }

    func testObserve_AuthorizationToKnownLibraryHost_IsNotAViolation() {
        let library = Self.account(id: "audit-lib", catalog: "https://lib.example.test/catalog")
        let auditor = makeAuditor(accounts: [library])

        let records = auditor.observe(request("https://lib.example.test/loans", ua: Self.fullUA, auth: "Bearer t"))

        XCTAssertEqual(records, [])
    }

    func testObserve_AuthorizationToUnknownHost_IsALeak() {
        let library = Self.account(id: "audit-lib", catalog: "https://lib.example.test/catalog")
        let auditor = makeAuditor(accounts: [library])

        let records = auditor.observe(request("https://cdn.example.test/book.epub", ua: Self.fullUA, auth: "Bearer t"))

        XCTAssertEqual(records.map(\.violation), [.authorizationToThirdPartyHost])
        XCTAssertEqual(records.map(\.hostRole), [.thirdParty])
    }

    /// Only HTTP reaches a server, so other schemes are not checked.
    func testObserve_NonHTTPScheme_IsNotChecked() {
        let auditor = makeAuditor()

        XCTAssertEqual(auditor.observe(request("file:///tmp/book.epub", ua: nil)), [])
        XCTAssertEqual(auditor.observe(request("data:text/plain,hi", ua: nil)), [])
        XCTAssertEqual(auditor.observe(request("http://cdn.example.test/x", ua: nil)).count, 1)
        XCTAssertEqual(auditor.counts.total, 1)
    }

    // MARK: - Allowlist

    /// The shipped allowlist exempts fixture domains from the User-Agent rule
    /// only; credentials to a host are exempt only where an entry names it.
    func testShippedAllowlist_ScopesFixtureDomainsAndNamedHosts() {
        func record(_ violation: EgressViolation, _ host: String, _ path: String = "/x") -> EgressAuditRecord {
            EgressAuditRecord(method: "GET", host: host, path: path, hostRole: .thirdParty, violation: violation)
        }

        XCTAssertTrue(EgressAuditAllowlist.allows(record(.missingOrMalformedUserAgent, "api.example.com")))
        XCTAssertTrue(EgressAuditAllowlist.allows(record(.authorizationToThirdPartyHost, "cm.egress.test")))
        XCTAssertFalse(EgressAuditAllowlist.allows(record(.authorizationToThirdPartyHost, "cdn.egress.test", "/x.epub")))
        XCTAssertFalse(EgressAuditAllowlist.allows(record(.authorizationToThirdPartyHost, "new.example.com")))
        XCTAssertFalse(EgressAuditAllowlist.allows(record(.missingOrMalformedUserAgent, "foo.palaceproject.io",
                                                          "/annotations/")))
        XCTAssertFalse(EgressAuditAllowlist.allows(record(.authorizationToThirdPartyHost, "tracker.analytics.com")))
        XCTAssertFalse(EgressAuditAllowlist.allows(record(.missingOrMalformedUserAgent, "notexample.com")))
        XCTAssertTrue(EgressAuditAllowlist.allows(record(.missingOrMalformedUserAgent,
                                                         "gorgon.staging.palaceproject.io", "/a1qa-test")))
        XCTAssertFalse(EgressAuditAllowlist.allows(record(.missingOrMalformedUserAgent, "img1.od-cdn.com",
                                                          "/ImageType-100/1-1/{AB}IMG100.JPG")),
                       "host-app cover traffic is warn-only now, not listed")
        XCTAssertFalse(EgressAuditAllowlist.allows(record(.authorizationToThirdPartyHost,
                                                          "gorgon.staging.palaceproject.io", "/a1qa-test/groups")),
                       "the signed-in library is a known account, not an entry")
        XCTAssertTrue(EgressAuditAllowlist.allows(record(.authorizationToThirdPartyHost,
            "firebaseinstallations.googleapis.com",
            "/v1/projects/the-palace-project/installations/abc/authTokens:generate")))
        XCTAssertFalse(EgressAuditAllowlist.allows(record(.authorizationToThirdPartyHost,
            "firebaseremoteconfig.googleapis.com", "/v1/projects/the-palace-project/namespaces/firebase:fetch")))
        XCTAssertFalse(EgressAuditAllowlist.allows(record(.authorizationToThirdPartyHost, "img1.od-cdn.com",
                                                          "/ImageType-100/1-1/{AB}IMG100.JPG")))
        XCTAssertFalse(EgressAuditAllowlist.allows(record(.missingOrMalformedUserAgent,
                                                          "gorgon.staging.palaceproject.io", "/a1qa-test/groups")))
        XCTAssertTrue(EgressAuditAllowlist.entries.allSatisfy { !$0.reason.isEmpty })
    }

    // MARK: - Gate policy

    private func policyRecord(_ violation: EgressViolation, _ host: String,
                              _ path: String = "/x") -> EgressAuditRecord {
        EgressAuditRecord(method: "GET", host: host, path: path, hostRole: .thirdParty, violation: violation)
    }

    /// The host app's own traffic with a User-Agent gap is reported only.
    func testPolicy_UserAgentGapOnANonTestHost_IsWarnOnly() {
        XCTAssertTrue(EgressGatePolicy.isWarnOnly(policyRecord(.missingOrMalformedUserAgent, "img1.od-cdn.com")))
        XCTAssertTrue(EgressGatePolicy.isWarnOnly(policyRecord(.userAgentMissingOSVersion, "registry.palaceproject.io")))
    }

    /// Traffic a test drives fails: a fixture host or a run-ID path.
    func testPolicy_UserAgentGapOnTestTraffic_Fails() {
        XCTAssertFalse(EgressGatePolicy.isWarnOnly(policyRecord(.missingOrMalformedUserAgent, "test.library.org")))
        XCTAssertFalse(EgressGatePolicy.isWarnOnly(policyRecord(.missingOrMalformedUserAgent, "a.example.org")))
        XCTAssertFalse(EgressGatePolicy.isWarnOnly(policyRecord(.missingOrMalformedUserAgent, "cdn.real.org",
                                                                "/\(UUID().uuidString)/cover.jpg")))
    }

    func testPolicy_CredentialToAnyHost_NeverWarnOnly() {
        XCTAssertFalse(EgressGatePolicy.isWarnOnly(policyRecord(.authorizationToThirdPartyHost, "img1.od-cdn.com")))
        XCTAssertFalse(EgressGatePolicy.isWarnOnly(policyRecord(.missingAuthorization, "img1.od-cdn.com")))
    }

    /// The gate with the shipped allowlist and policy, end to end.
    func testGate_ShippedPolicy_WarnsOnHostAppGapsAndFailsOnTheRest() {
        let library = Self.account(id: "signed-in", catalog: "https://signedin.library.org/catalog")
        let auditor = makeAuditor(accounts: [library])
        auditor.setAllowance({ EgressAuditAllowlist.allows($0) }, isWarnOnly: { EgressGatePolicy.isWarnOnly($0) })

        auditor.observe(request("https://img1.od-cdn.com/cover.jpg", ua: nil))
        XCTAssertEqual(EgressAuditBundleObserver.failures(auditor: auditor), [], "a host-app UA gap passes")
        XCTAssertEqual(auditor.warnedRecords.map(\.host), ["img1.od-cdn.com"])
        XCTAssertTrue(EgressAuditBundleObserver.warnings(auditor: auditor).contains {
            $0.contains("host app traffic") && $0.contains("img1.od-cdn.com")
        })

        auditor.observe(request("https://signedin.library.org/groups", ua: Self.fullUA, auth: "Bearer t"))
        XCTAssertEqual(EgressAuditBundleObserver.failures(auditor: auditor), [],
                       "a credential to the signed-in library's host passes")

        auditor.observe(request("https://test.library.org/feed", ua: nil))
        XCTAssertEqual(auditor.unlistedRecords.map(\.host), ["test.library.org"], "a UA gap on a fixture host fails")

        auditor.observe(request("https://tracker.analytics.com/x", ua: Self.fullUA, auth: "Bearer t"))
        XCTAssertEqual(auditor.unlistedRecords.map(\.host), ["test.library.org", "tracker.analytics.com"],
                       "a credential to a non-library host fails")
        XCTAssertFalse(EgressAuditBundleObserver.failures(auditor: auditor).isEmpty)
    }

    func testWarned_IsCountedButKeptOnceAndCapped() {
        let auditor = makeAuditor(maxRecords: 1)
        auditor.setAllowance({ _ in false }, isWarnOnly: { _ in true })

        auditor.observe(request("https://a.host.org/x", ua: nil))
        auditor.observe(request("https://a.host.org/x", ua: nil))
        auditor.observe(request("https://b.host.org/x", ua: nil))

        XCTAssertEqual(auditor.counts.warned, 3)
        XCTAssertEqual(auditor.counts.unlisted, 0)
        XCTAssertEqual(auditor.warnedRecords.map(\.host), ["a.host.org"])
    }

    // MARK: - Known accounts

    /// The current library and credentialed added libraries count as known,
    /// once each, even when the catalog does not list them.
    func testKnownAccounts_AddsCurrentAndCredentialedLibraries() {
        let listed = Self.account(id: "listed", catalog: "https://listed.example.test/catalog")
        let current = Self.account(id: "current", catalog: "https://current.example.test/catalog")
        let signedIn = Self.account(id: "signed-in", catalog: "https://signedin.example.test/catalog")
        let signedOut = Self.account(id: "signed-out", catalog: "https://signedout.example.test/catalog")
        let byID = [listed, current, signedIn, signedOut].reduce(into: [String: Account]()) { $0[$1.uuid] = $1 }

        let known = EgressAuditing.knownAccounts(
            catalog: [listed],
            current: current,
            addedLibraryIDs: [listed.uuid, signedIn.uuid, signedOut.uuid, current.uuid, "missing"],
            account: { byID[$0] },
            hasCredentials: { $0 != signedOut.uuid })

        XCTAssertEqual(known.map(\.uuid), [listed.uuid, current.uuid, signedIn.uuid])
    }

    func testKnownAccounts_NoCurrentNoCredentials_IsTheCatalog() {
        let listed = Self.account(id: "listed", catalog: "https://listed.example.test/catalog")

        let known = EgressAuditing.knownAccounts(catalog: [listed], current: nil, addedLibraryIDs: ["x"],
                                                 account: { _ in listed }, hasCredentials: { _ in false })

        XCTAssertEqual(known.map(\.uuid), [listed.uuid])
    }

    func testObserve_AllowedRecord_IsCountedButNotKept() {
        let auditor = makeAuditor(isAllowed: { $0.host == "cdn.example.test" })

        auditor.observe(request("https://cdn.example.test/x", ua: nil))
        auditor.observe(request("https://other.example.test/y", ua: nil))

        XCTAssertEqual(auditor.counts, .init(observed: 2, total: 2, allowed: 1, unlisted: 1))
        XCTAssertEqual(auditor.unlistedRecords.map(\.host), ["other.example.test"])
    }

    // MARK: - Bounds and logging

    /// Repeats of one record are counted every time but kept and logged once.
    func testObserve_RepeatedRequest_CountsEachKeepsAndLogsOnce() {
        let auditor = makeAuditor()

        auditor.observe(request("https://cdn.example.test/x", ua: nil))
        auditor.observe(request("https://cdn.example.test/x", ua: nil))

        XCTAssertEqual(auditor.counts.unlisted, 2)
        XCTAssertEqual(auditor.unlistedRecords.count, 1)
        XCTAssertEqual(logged(auditor), ["Egress policy violation: missingOrMalformedUserAgent GET thirdParty cdn.example.test/x"])
    }

    /// Allowed violations are logged too, so a developer still sees them.
    func testObserve_AllowedRecord_IsLogged() {
        let auditor = makeAuditor(isAllowed: { _ in true })

        auditor.observe(request("https://cdn.example.test/x", ua: nil))

        XCTAssertEqual(logged(auditor).count, 1)
    }

    func testObserve_BeyondRecordCap_StillCounts() {
        let auditor = makeAuditor(maxRecords: 2)

        for index in 0..<3 {
            auditor.observe(request("https://cdn.example.test/\(index)", ua: nil))
        }

        XCTAssertEqual(auditor.counts.unlisted, 3)
        XCTAssertEqual(auditor.unlistedRecords.map(\.path), ["/0", "/1"])
    }

    func testObserve_BeyondLogCap_StopsLogging() {
        let auditor = makeAuditor(maxLoggedKeys: 2)

        for index in 0..<3 {
            auditor.observe(request("https://cdn.example.test/\(index)", ua: nil))
        }

        XCTAssertEqual(logged(auditor).count, 2)
        XCTAssertEqual(auditor.counts.unlisted, 3)
    }

    // MARK: - Known accounts

    /// A library added after launch is learned once the accounts are stale,
    /// on the refresh queue rather than the request's thread.
    func testObserve_AfterRefreshInterval_LearnsNewLibrary() {
        let accounts = LockIsolated<[Account]>([])
        let clock = LockIsolated(Date(timeIntervalSince1970: 1_000))
        let auditor = EgressAuditor(knownAccounts: { accounts.value }, refreshInterval: 30,
                                    now: { clock.value }, log: { _ in })
        let leak = request("https://late.example.test/loans", ua: Self.fullUA, auth: "Bearer t")
        XCTAssertEqual(auditor.observe(leak).count, 1, "Precondition: the host is unknown")

        accounts.value = [Self.account(id: "late", catalog: "https://late.example.test/catalog")]
        clock.value = clock.value.addingTimeInterval(30)
        auditor.observe(leak)
        auditor.waitForScheduledRefresh()

        XCTAssertEqual(auditor.observe(leak), [], "the refreshed accounts make it a library host")
    }

    /// Within the interval the cached roles stand, so a request does not read
    /// the accounts.
    func testObserve_WithinRefreshInterval_KeepsCachedRoles() {
        let reads = LockIsolated(0)
        let other = Self.account(id: "other", catalog: "https://other.example.test/catalog")
        let accounts = LockIsolated<[Account]>([other])
        let clock = LockIsolated(Date(timeIntervalSince1970: 1_000))
        let auditor = EgressAuditor(knownAccounts: { reads.withValue { $0 += 1 }; return accounts.value },
                                    refreshInterval: 30, now: { clock.value }, log: { _ in })
        let leak = request("https://late.example.test/loans", ua: Self.fullUA, auth: "Bearer t")
        auditor.observe(leak)

        accounts.value = [Self.account(id: "late", catalog: "https://late.example.test/catalog")]
        clock.value = clock.value.addingTimeInterval(29)
        auditor.observe(leak)
        auditor.waitForScheduledRefresh()

        XCTAssertEqual(auditor.observe(leak).count, 1)
        XCTAssertEqual(reads.value, 1, "only the initial read")
    }

    /// One refresh at a time: a burst of requests after the interval reads the
    /// accounts once.
    func testObserve_BurstAfterInterval_RefreshesOnce() {
        let reads = LockIsolated(0)
        let clock = LockIsolated(Date(timeIntervalSince1970: 1_000))
        let gate = DispatchSemaphore(value: 0)
        let auditor = EgressAuditor(knownAccounts: {
            let count = reads.withValue { $0 += 1; return $0 }
            if count == 2 { gate.wait() }
            return []
        }, refreshInterval: 30, now: { clock.value }, log: { _ in })
        clock.value = clock.value.addingTimeInterval(31)

        for _ in 0..<5 {
            auditor.observe(request("https://cdn.example.test/x", ua: Self.fullUA))
        }
        gate.signal()
        auditor.waitForScheduledRefresh()

        XCTAssertEqual(reads.value, 2, "the initial read plus one refresh")
    }

    /// A refresh drops cached roles, so a library removed from the accounts is
    /// third party again.
    func testRefreshKnownAccounts_DropsCachedRoles() {
        let library = Self.account(id: "gone", catalog: "https://gone.example.test/catalog")
        let accounts = LockIsolated<[Account]>([library])
        let auditor = EgressAuditor(knownAccounts: { accounts.value }, log: { _ in })
        let authed = request("https://gone.example.test/loans", ua: Self.fullUA, auth: "Bearer t")
        XCTAssertEqual(auditor.observe(authed), [])

        accounts.value = []
        auditor.refreshKnownAccounts()

        XCTAssertEqual(auditor.observe(authed).map(\.violation), [.authorizationToThirdPartyHost])
    }

    /// A full host cache is emptied rather than grown, and roles stay right.
    func testObserve_HostCacheFull_KeepsClassifyingCorrectly() {
        let library = Self.account(id: "lib", catalog: "https://lib.example.test/catalog")
        let reads = LockIsolated(0)
        let auditor = EgressAuditor(knownAccounts: { reads.withValue { $0 += 1 }; return [library] },
                                    maxCachedHosts: 1, log: { _ in })

        auditor.observe(request("https://a.example.test/x", ua: Self.fullUA, auth: "Bearer t"))
        auditor.observe(request("https://b.example.test/x", ua: Self.fullUA, auth: "Bearer t"))

        XCTAssertEqual(auditor.observe(request("https://lib.example.test/x", ua: Self.fullUA, auth: "Bearer t")), [])
        XCTAssertEqual(auditor.counts.unlisted, 2)
        XCTAssertEqual(reads.value, 1, "a cache miss uses the accounts already read")
    }

    /// The host cache never holds more than its cap: reaching it empties the
    /// cache before the next host is added.
    func testObserve_HostCacheReachesCap_EmptiesBeforeAdding() {
        let library = Self.account(id: "lib", catalog: "https://lib.example.test/catalog")
        let auditor = EgressAuditor(knownAccounts: { [library] }, maxCachedHosts: 2, log: { _ in })
        var sizes: [Int] = []

        for host in ["a", "b", "c", "c"] {
            auditor.observe(request("https://\(host).example.test/x", ua: Self.fullUA))
            sizes.append(auditor.cachedHostCount)
        }

        XCTAssertEqual(sizes, [1, 2, 1, 1], "a repeat host is served from the cache")
    }

    func testRefreshKnownAccounts_EmptiesHostCache() {
        let auditor = EgressAuditor(knownAccounts: { [] }, log: { _ in })
        auditor.observe(request("https://a.example.test/x", ua: Self.fullUA))

        auditor.refreshKnownAccounts()

        XCTAssertEqual(auditor.cachedHostCount, 0)
    }

    // MARK: - URL protocol

    /// The protocol must never take a request, or it would answer it.
    func testCanInit_ShowsTheTaskRequestAndNeverAcceptsIt() {
        let local = makeAuditor()
        EgressAuditURLProtocol.auditor = local
        defer { EgressAuditURLProtocol.auditor = PalaceTestSetup.egressAuditor }
        let task = URLSession(configuration: .ephemeral).dataTask(with: URL(string: "https://cdn.example.test/x")!)

        XCTAssertFalse(EgressAuditURLProtocol.canInit(with: task))
        XCTAssertEqual(local.unlistedRecords.filter { $0.host == "cdn.example.test" }.count, 1,
                       "canInit shows the request to the auditor")
        XCTAssertFalse(EgressAuditURLProtocol.canInit(with: URLRequest(url: URL(string: "https://cdn.example.test/x")!)))
    }

    func testIsFirstSighting_SameURLOnSameTask_IsSeenOnce() {
        let url = URL(string: "https://cdn.example.test/x")!
        let task = URLSession(configuration: .ephemeral).dataTask(with: url)
        let request = URLRequest(url: url)

        XCTAssertTrue(EgressAuditURLProtocol.isFirstSighting(of: request, on: task))
        XCTAssertFalse(EgressAuditURLProtocol.isFirstSighting(of: request, on: task))
        XCTAssertTrue(EgressAuditURLProtocol.isFirstSighting(of: URLRequest(url: URL(string: "https://cdn.example.test/next")!), on: task),
                      "a redirect brings a new URL on the same task")
    }

    // MARK: - Enabling

    func testIsRequested_ByLaunchArgumentOrUnderXCTest() {
        XCTAssertTrue(EgressAuditing.isRequested(by: ["Palace", "-PalaceEgressAudit"], environment: [:]))
        XCTAssertTrue(EgressAuditing.isRequested(by: ["Palace"], environment: ["XCTestConfigurationFilePath": "/x"]))
        XCTAssertFalse(EgressAuditing.isRequested(by: ["Palace", "-PalaceEgressAuditX", "PalaceEgressAudit"],
                                                  environment: ["OTHER": "1"]))
    }

    /// The test host's allowlist arrives after launch; launch violations it
    /// allows move to allowed with every occurrence, others stay unlisted.
    func testSetAllowance_ReclassifiesKeptRecords() {
        let auditor = makeAuditor()
        auditor.observe(request("https://listed.example.test/a", ua: nil))
        auditor.observe(request("https://listed.example.test/a", ua: nil))
        auditor.observe(request("https://other.example.test/b", ua: nil))

        auditor.setAllowance { $0.host == "listed.example.test" }
        auditor.observe(request("https://listed.example.test/c", ua: nil))

        XCTAssertEqual(auditor.counts, .init(observed: 4, total: 4, allowed: 3, unlisted: 1))
        XCTAssertEqual(auditor.unlistedRecords.map(\.host), ["other.example.test"])
    }

    /// Occurrences past the record cap were never kept, so a later allowlist
    /// cannot clear them and the gate still fails.
    func testSetAllowance_UnkeptOccurrencesStayUnlisted() {
        let auditor = makeAuditor(maxRecords: 1)
        auditor.observe(request("https://kept.example.test/a", ua: nil))
        auditor.observe(request("https://dropped.example.test/b", ua: nil))

        auditor.setAllowance { _ in true }

        XCTAssertEqual(auditor.counts, .init(observed: 2, total: 2, allowed: 1, unlisted: 1))
        XCTAssertEqual(auditor.unlistedRecords, [])
    }

    /// The whole test run is audited: the bundle's auditor sits in front of
    /// every session configuration.
    func testTestHost_InstallsTheBundleAuditorFirstInEverySession() {
        XCTAssertTrue(EgressAuditURLProtocol.auditor === PalaceTestSetup.egressAuditor)

        let classes = Self.servedProtocolClasses(storing: [NoNetworkURLProtocol.self, EgressAuditURLProtocol.self])

        XCTAssertTrue(classes.first == EgressAuditURLProtocol.self)
        XCTAssertEqual(classes.filter { $0 == EgressAuditURLProtocol.self }.count, 1)
    }

    /// What the swizzled getter serves for a configuration that stored `stored`,
    /// as `AppContainer` stores the shared executor's list.
    private static func servedProtocolClasses(storing stored: [AnyClass]) -> [AnyClass] {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = stored
        return config.protocolClasses ?? []
    }

    /// The mock backend turning off must not remove the auditor's swizzle.
    @MainActor
    func testUnswizzle_WhileAuditorHoldsTheSwizzle_KeepsIt() {
        XCTAssertTrue(URLSessionConfiguration.mockBackend_isSwizzled, "Precondition: the test host holds it")

        URLSessionConfiguration.mockBackend_unswizzleProtocolClasses()

        XCTAssertTrue(URLSessionConfiguration.mockBackend_isSwizzled)
        XCTAssertTrue(URLSessionConfiguration.ephemeral.protocolClasses?.first == EgressAuditURLProtocol.self)
    }

    // MARK: - Run boundary

    /// Launch violations depend on the device; `beginRun` sets them apart
    /// from the run's own, with their counts.
    func testBeginRun_SetsEarlierRecordsApart() {
        let auditor = makeAuditor()
        auditor.observe(request("https://launch.example.test/a", ua: nil))
        auditor.observe(request("https://launch.example.test/a", ua: nil))

        auditor.beginRun()
        auditor.observe(request("https://run.example.test/b", ua: nil))

        XCTAssertEqual(auditor.counts.unlistedBeforeRun, 2)
        XCTAssertEqual(auditor.counts.unlisted, 1)
        XCTAssertEqual(auditor.beforeRunRecords.map(\.host), ["launch.example.test"])
        XCTAssertEqual(auditor.unlistedRecords.map(\.host), ["run.example.test"])
    }

    /// After `beginRun`, a repeat of a launch record is a new run record.
    func testBeginRun_RepeatOfLaunchRecordIsKeptForTheRun() {
        let auditor = makeAuditor()
        auditor.observe(request("https://same.example.test/a", ua: nil))
        auditor.beginRun()

        auditor.observe(request("https://same.example.test/a", ua: nil))

        XCTAssertEqual(auditor.unlistedRecords.map(\.host), ["same.example.test"])
    }

    /// Every HTTP request counts as observed, violation or not.
    func testObserve_CountsEveryHTTPRequest() {
        let auditor = makeAuditor()

        auditor.observe(request("https://cdn.example.test/ok", ua: Self.fullUA))
        auditor.observe(request("https://cdn.example.test/bad", ua: nil))
        auditor.observe(request("file:///tmp/x", ua: nil))

        XCTAssertEqual(auditor.counts.observed, 2)
    }

    /// No accounts at install (the app has not loaded them) makes the first
    /// request refresh them instead of waiting a full interval.
    func testInit_WithNoAccounts_FirstRequestRefreshes() {
        let accounts = LockIsolated<[Account]>([])
        let auditor = EgressAuditor(knownAccounts: { accounts.value }, refreshInterval: 3600,
                                    now: { Date(timeIntervalSince1970: 1_000) }, log: { _ in })
        accounts.value = [Self.account(id: "loaded", catalog: "https://loaded.example.test/catalog")]
        let authed = request("https://loaded.example.test/loans", ua: Self.fullUA, auth: "Bearer t")

        auditor.observe(authed)
        auditor.waitForScheduledRefresh()

        XCTAssertEqual(auditor.observe(authed), [])
    }

    func testInit_WithAccounts_WaitsForTheInterval() {
        let reads = LockIsolated(0)
        let library = Self.account(id: "lib", catalog: "https://lib.example.test/catalog")
        let auditor = EgressAuditor(knownAccounts: { reads.withValue { $0 += 1 }; return [library] },
                                    refreshInterval: 3600, now: { Date(timeIntervalSince1970: 1_000) },
                                    log: { _ in })

        auditor.observe(request("https://lib.example.test/x", ua: Self.fullUA))
        auditor.waitForScheduledRefresh()

        XCTAssertEqual(reads.value, 1)
    }

    /// The app's auditor reads the current container's accounts, so a
    /// container rebuilt after launch is the one it classifies against.
    @MainActor
    func testCurrentKnownAccounts_ReadsTheCurrentContainer() {
        guard let container = AppContainer.cachedIfBuilt() else {
            return XCTFail("Precondition: the test host builds the container at bootstrap")
        }
        let seeded = Self.account(id: "egress-current", catalog: "https://current.example.test/catalog")
        let unseed = container.accountsManager._seedAccountForTesting(seeded)
        defer { unseed() }

        XCTAssertTrue(EgressAuditing.currentKnownAccounts().contains { $0.uuid == seeded.uuid })
        XCTAssertTrue(AppContainer.cachedIfBuilt()?.accountsManager === container.accountsManager)
    }

    /// If `canInit` ever accepts a request, loading fails at once instead of
    /// leaving the request waiting.
    func testStartLoading_FailsTheRequestAtOnce() {
        let client = RecordingProtocolClient()
        let proto = EgressAuditURLProtocol(request: URLRequest(url: URL(string: "https://x.example.test/")!),
                                           cachedResponse: nil, client: client)

        proto.startLoading()

        XCTAssertEqual((client.error as? URLError)?.code, .unsupportedURL)
    }

    // MARK: - Gate

    func testGateFailures_UnlistedViolation_ReportsIt() {
        let auditor = makeAuditor(isAllowed: { EgressAuditAllowlist.allows($0, in: Self.allowlist) })
        auditor.observe(request("https://unlisted.example.test/x", ua: nil))

        let failures = EgressAuditBundleObserver.failures(auditor: auditor)

        XCTAssertEqual(failures.count, 2)
        XCTAssertTrue(failures[0].contains("1 request violation(s)"), failures[0])
        XCTAssertEqual(failures[1], "Egress audit: missingOrMalformedUserAgent GET thirdParty unlisted.example.test/x")
    }

    func testGateFailures_OnlyAllowlistedViolations_IsClean() {
        let auditor = makeAuditor(isAllowed: { EgressAuditAllowlist.allows($0, in: Self.allowlist) })
        auditor.observe(request("https://cdn.listed.test/covers/a.jpg", ua: nil))

        XCTAssertEqual(auditor.counts.allowed, 1, "Precondition: the violation was seen")
        XCTAssertEqual(EgressAuditBundleObserver.failures(auditor: auditor), [])
    }

    /// Counted but not kept (past the record cap) still fails the run.
    func testGateFailures_UnlistedBeyondRecordCap_StillFails() {
        let auditor = makeAuditor(maxRecords: 0)
        auditor.observe(request("https://unlisted.example.test/x", ua: nil))

        XCTAssertEqual(EgressAuditBundleObserver.failures(auditor: auditor).count, 1)
    }

    func testGateFailures_NoAuditor_Fails() {
        XCTAssertEqual(EgressAuditBundleObserver.failures(auditor: nil).count, 1)
    }

    /// An installed auditor that saw nothing means the hook is gone.
    func testGateFailures_NothingObserved_Fails() {
        let failures = EgressAuditBundleObserver.failures(auditor: makeAuditor())

        XCTAssertEqual(failures.count, 1)
        XCTAssertTrue(failures[0].contains("saw no request"), failures[0])
    }

    func testGateFailures_ConformingTrafficOnly_IsClean() {
        let auditor = makeAuditor()
        auditor.observe(request("https://cdn.example.test/ok", ua: Self.fullUA))

        XCTAssertEqual(EgressAuditBundleObserver.failures(auditor: auditor), [])
    }

    /// Launch records are warnings, not failures.
    func testGate_RecordsBeforeTheRun_WarnButDoNotFail() {
        let auditor = makeAuditor()
        auditor.observe(request("https://launch.example.test/a", ua: nil))
        auditor.beginRun()
        auditor.observe(request("https://cdn.example.test/ok", ua: Self.fullUA))

        XCTAssertEqual(EgressAuditBundleObserver.failures(auditor: auditor), [])
        XCTAssertEqual(EgressAuditBundleObserver.warnings(auditor: auditor), [
            "Egress audit (before the run, not failing): 1 violation(s)",
            "Egress audit (before the run): missingOrMalformedUserAgent GET thirdParty launch.example.test/a"
        ])
    }

    func testGateWarnings_NoneBeforeTheRun_IsEmpty() {
        let auditor = makeAuditor()
        auditor.beginRun()
        auditor.observe(request("https://run.example.test/a", ua: nil))

        XCTAssertEqual(EgressAuditBundleObserver.warnings(auditor: auditor), [])
        XCTAssertEqual(EgressAuditBundleObserver.warnings(auditor: nil), [])
    }

    func testProbeFailure_OnlyWhenTheProbeWasNotSeen() {
        XCTAssertNil(EgressAuditBundleObserver.probeFailure(before: 3, after: 4))
        XCTAssertNotNil(EgressAuditBundleObserver.probeFailure(before: 3, after: 3))
    }

    /// The gate's probe goes through a fresh session and reaches the
    /// installed auditor as a conforming request.
    func testSendProbe_IsObservedWithoutAViolation() {
        let local = makeAuditor()
        EgressAuditURLProtocol.auditor = local
        defer { EgressAuditURLProtocol.auditor = PalaceTestSetup.egressAuditor }

        EgressAuditGateCase.sendProbe()

        XCTAssertGreaterThanOrEqual(local.counts.observed, 1)
        XCTAssertEqual(local.unlistedRecords.filter { $0.host == "egress-gate-probe.invalid" }, [])
    }

    func testAllowlistEntry_MatchesRuleHostSubdomainsAndPath() {
        func record(_ violation: EgressViolation, _ host: String, _ path: String) -> EgressAuditRecord {
            EgressAuditRecord(method: "GET", host: host, path: path, hostRole: .thirdParty, violation: violation)
        }
        let scoped = EgressAuditAllowlist.Entry(.missingOrMalformedUserAgent, host: "listed.test",
                                                path: "/covers/[a-z]+\\.jpg", reason: "test")
        let wide = EgressAuditAllowlist.Entry(.missingOrMalformedUserAgent, host: "listed.test",
                                              subdomains: true, reason: "test")

        XCTAssertTrue(scoped.matches(record(.missingOrMalformedUserAgent, "listed.test", "/covers/a.jpg")))
        XCTAssertFalse(scoped.matches(record(.missingOrMalformedUserAgent, "cdn.listed.test", "/covers/a.jpg")))
        XCTAssertFalse(scoped.matches(record(.missingOrMalformedUserAgent, "listed.test", "/x/covers/a.jpg")))
        XCTAssertFalse(scoped.matches(record(.missingOrMalformedUserAgent, "listed.test", "/covers/a.jpg.png")))
        XCTAssertFalse(scoped.matches(record(.authorizationToThirdPartyHost, "listed.test", "/covers/a.jpg")))
        XCTAssertTrue(wide.matches(record(.missingOrMalformedUserAgent, "cdn.listed.test", "/anything")))
        XCTAssertFalse(wide.matches(record(.missingOrMalformedUserAgent, "notlisted.test", "/anything")))
    }

    /// The gate runs as the bundle suite's last test, and only there.
    func testBundleSuiteWillStart_AppendsTheGateCaseLast() {
        let bundle = XCTestSuite(name: "PalaceTests.xctest")
        bundle.addTest(XCTestSuite(name: "SomeTests"))
        let classSuite = XCTestSuite(name: "SomeTests")

        EgressAuditBundleObserver().testSuiteWillStart(bundle)
        EgressAuditBundleObserver().testSuiteWillStart(classSuite)

        XCTAssertEqual(bundle.tests.count, 2)
        let gate = bundle.tests.last as? XCTestSuite
        XCTAssertEqual(gate?.name, "EgressAuditGateCase", "the shard checks exempt this suite name")
        XCTAssertEqual(gate?.tests.count, 1)
        XCTAssertTrue(gate?.tests.first?.name.hasSuffix("EgressAuditGateCase verifyNoUnlistedEgressViolations]") == true,
                      gate?.tests.first?.name ?? "none")
        XCTAssertEqual(classSuite.tests.count, 0)
    }

    func testIsBundleSuite_OnlyTheBundleLevelSuite() {
        XCTAssertTrue(EgressAuditBundleObserver.isBundleSuite(XCTestSuite(name: "PalaceTests.xctest")))
        XCTAssertFalse(EgressAuditBundleObserver.isBundleSuite(XCTestSuite(name: "EgressAuditorTests")))
        XCTAssertFalse(EgressAuditBundleObserver.isBundleSuite(XCTestSuite(name: "All tests")))
    }

    // MARK: - Fixtures

    private static let allowlist = [
        EgressAuditAllowlist.Entry(.missingOrMalformedUserAgent, host: "listed.test", subdomains: true,
                                   path: ".*\\.jpg", reason: "test")
    ]

    private let logs = LockIsolated<[String]>([])

    private func logged(_ auditor: EgressAuditor) -> [String] { logs.value }

    private func makeAuditor(accounts: [Account] = [],
                             isAllowed: @escaping @Sendable (EgressAuditRecord) -> Bool = { _ in false },
                             maxRecords: Int = 200,
                             maxLoggedKeys: Int = 500) -> EgressAuditor {
        let logs = self.logs
        return EgressAuditor(knownAccounts: { accounts }, isAllowed: isAllowed,
                             maxRecords: maxRecords, maxLoggedKeys: maxLoggedKeys,
                             log: { message in logs.withValue { $0.append(message) } })
    }

    private func request(_ string: String, ua: String?, auth: String? = nil) -> URLRequest {
        var request = URLRequest(url: URL(string: string)!)
        request.setValue(ua, forHTTPHeaderField: "User-Agent")
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        return request
    }

    static func account(id: String, catalog: String) -> Account {
        let publication = OPDS2Publication(
            links: [OPDS2Link(href: catalog, rel: "http://opds-spec.org/catalog")],
            metadata: OPDS2Publication.Metadata(id: id, title: id),
            images: nil)
        return Account(publication: publication, imageCache: MockImageCache())
    }
}

/// Records what `EgressAuditURLProtocol` reports to its client.
private final class RecordingProtocolClient: NSObject, URLProtocolClient, @unchecked Sendable {
    private(set) var error: Error?

    func urlProtocol(_ protocol: URLProtocol, didFailWithError error: Error) { self.error = error }
    func urlProtocol(_ protocol: URLProtocol, wasRedirectedTo request: URLRequest, redirectResponse: URLResponse) {}
    func urlProtocol(_ protocol: URLProtocol, cachedResponseIsValid cachedResponse: CachedURLResponse) {}
    func urlProtocol(_ protocol: URLProtocol, didReceive response: URLResponse,
                     cacheStoragePolicy policy: URLCache.StoragePolicy) {}
    func urlProtocol(_ protocol: URLProtocol, didLoad data: Data) {}
    func urlProtocolDidFinishLoading(_ protocol: URLProtocol) {}
    func urlProtocol(_ protocol: URLProtocol, didReceive challenge: URLAuthenticationChallenge) {}
    func urlProtocol(_ protocol: URLProtocol, didCancel challenge: URLAuthenticationChallenge) {}
}
