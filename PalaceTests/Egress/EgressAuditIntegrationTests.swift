//
//  EgressAuditIntegrationTests.swift
//  PalaceTests
//
//  The runtime auditor on real sessions: it sees requests another protocol
//  answers, without changing the answer, and sees each redirect hop (PP-5639).
//  Each test swaps in its own auditor so planted violations stay out of the
//  bundle's count.
//

import XCTest
@testable import Palace

@MainActor
final class EgressAuditIntegrationTests: XCTestCase {

    private let runID = UUID().uuidString
    private var auditor: EgressAuditor!

    override func setUp() async throws {
        try await super.setUp()
        let library = EgressAuditorTests.account(id: "audit-cm", catalog: "https://cm.egress.test/catalog")
        auditor = EgressAuditor(knownAccounts: { [library] }, log: { _ in })
        EgressAuditURLProtocol.auditor = auditor
        EgressRecorder.install()
    }

    override func tearDown() async throws {
        EgressRecorder.uninstall()
        EgressAuditURLProtocol.auditor = PalaceTestSetup.egressAuditor
        auditor = nil
        try await super.tearDown()
    }

    /// The recorder still answers, once, with its own response; the auditor
    /// counts the bare request's missing User-Agent once.
    func testRequestAnsweredByAnotherProtocol_IsSeenOnceAndAnsweredUnchanged() async throws {
        let target = url("cm.egress.test", "plain")
        EgressRecorder.respond(to: target, with: .init(status: 201, body: Data("canned".utf8)))
        let session = URLSession(configuration: .ephemeral)

        let (data, response) = try await session.data(from: target)

        XCTAssertEqual(data, Data("canned".utf8))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 201)
        XCTAssertEqual(EgressRecorder.recorded.filter { $0.url == target }.count, 1)
        XCTAssertEqual(ownRecords(), [
            EgressAuditRecord(method: "GET", host: "cm.egress.test", path: target.path,
                              hostRole: .libraryService, violation: .missingOrMalformedUserAgent)
        ])
    }

    /// A conforming request on the same path reports nothing, so the case
    /// above reports because of the request, not the route.
    func testConformingRequest_IsNotCounted() async throws {
        let target = url("cm.egress.test", "conforming")
        var request = URLRequest(url: target)
        request.setValue("Palace/3.5.0 (iOS; 26.4)", forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer token", forHTTPHeaderField: "Authorization")

        _ = try await URLSession(configuration: .ephemeral).data(for: request)

        XCTAssertEqual(EgressRecorder.recorded.filter { $0.url == target }.count, 1)
        XCTAssertGreaterThanOrEqual(auditor.counts.observed, 1)
        XCTAssertEqual(ownRecords(), [])
    }

    /// The hop to the CDN is a new request on the same task; it carries the
    /// library bearer, which the auditor reports for the CDN host.
    func testRedirectToThirdPartyHost_ReportsTheLeakOnTheSecondHop() async throws {
        let start = url("cm.egress.test", "fulfill")
        let content = url("cdn.egress.test", "content.epub")
        EgressRecorder.respond(to: start, with: .init(status: 302, redirectTo: content))
        var request = URLRequest(url: start)
        request.setValue("Palace/3.5.0 (iOS; 26.4)", forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer token", forHTTPHeaderField: "Authorization")

        _ = try await URLSession(configuration: .ephemeral).data(for: request)

        XCTAssertEqual(EgressRecorder.recorded.filter { $0.url == content }.count, 1, "Precondition: the hop was made")
        XCTAssertEqual(ownRecords(), [
            EgressAuditRecord(method: "GET", host: "cdn.egress.test", path: content.path,
                              hostRole: .thirdParty, violation: .authorizationToThirdPartyHost)
        ])
    }

    /// A configuration stored back with a protocol ahead of the auditor, as
    /// `AppContainer` builds the shared executor's, still puts the auditor first.
    func testStoredConfigurationWithAProtocolAhead_IsStillObserved() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NoNetworkURLProtocol.self] + (config.protocolClasses ?? [])
        let target = url("blocked.egress-audit.test", "x")

        _ = try? await URLSession(configuration: config).data(from: target)

        XCTAssertEqual(ownRecords().map(\.host), ["blocked.egress-audit.test"])
    }

    /// With no auditor installed the protocol is still first in the list and
    /// the request still reaches the protocol that answers it.
    func testNoAuditorInstalled_RequestStillAnswered() async throws {
        EgressAuditURLProtocol.auditor = nil
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EgressAuditURLProtocol.self] + (config.protocolClasses ?? [])
        let target = url("cm.egress.test", "unaudited")
        EgressRecorder.respond(to: target, with: .init(status: 202, body: Data("ok".utf8)))

        let (data, response) = try await URLSession(configuration: config).data(from: target)

        XCTAssertEqual(data, Data("ok".utf8))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 202)
        XCTAssertEqual(EgressRecorder.recorded.filter { $0.url == target }.count, 1)
    }

    /// The host app keeps sending its own requests while a test runs, so
    /// assertions look only at this test's paths.
    private func ownRecords() -> [EgressAuditRecord] {
        auditor.unlistedRecords.filter { $0.path.hasPrefix("/\(runID)/") }
    }

    private func url(_ host: String, _ path: String) -> URL {
        URL(string: "https://\(host)/\(runID)/\(path)")!
    }
}
