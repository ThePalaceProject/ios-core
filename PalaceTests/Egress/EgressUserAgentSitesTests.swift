//
//  EgressUserAgentSitesTests.swift
//  PalaceTests
//
//  Requests made on sessions outside the network executor carry the app
//  User-Agent and no credentials (PP-5639): cover images, the library
//  registry crawl and the DPLA certificate fetch.
//

import XCTest
@testable import Palace

final class EgressUserAgentSitesTests: XCTestCase {

    private static let identity = ClientIdentity(appName: "Palace", marketingVersion: "9.8.7",
                                                 build: "1", osVersion: "17.4")
    private let runID = UUID().uuidString
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        TaskRecordingURLProtocol.reset()
        session = URLSession(configuration: TaskRecordingURLProtocol.configuration())
    }

    override func tearDown() {
        session.invalidateAndCancel()
        session = nil
        TaskRecordingURLProtocol.reset()
        super.tearDown()
    }

    func testCoverImageFetch_SendsAppUserAgentAndNoCredentials() async throws {
        let url = try XCTUnwrap(URL(string: "https://covers.example.test/\(runID)/cover.jpg"))
        TaskRecordingURLProtocol.respond(to: url, with: .init(status: 404))
        let registry = TPPBookCoverRegistry(imageCache: MockImageCache(), urlSession: session,
                                            clientIdentity: Self.identity)

        _ = await registry.fetchImageByURL(url, identifier: "ua-\(runID)", isCover: true)

        try assertSentOnce(to: url)
    }

    func testRegistryCrawlFetch_SendsAppUserAgentAndNoCredentials() async throws {
        let url = try XCTUnwrap(URL(string: "https://registry.example.test/\(runID)/libraries/crawlable"))
        TaskRecordingURLProtocol.respond(to: url, with: .init(status: 200, body: Data("{}".utf8)))
        let fetcher = URLSessionCrawlerFetcher(session: session, clientIdentity: Self.identity)

        _ = try await fetcher.fetchData(from: url)

        try assertSentOnce(to: url)
    }

    func testDPLACertificateFetch_SendsAppUserAgentAndNoCredentials() async throws {
        let url = try XCTUnwrap(URL(string: "https://jwks.example.test/\(runID)/jwks.json"))
        TaskRecordingURLProtocol.respond(to: url, with: .init(status: 500))
        let finished = expectation(description: "drmKey completes")

        DPLAAudiobooks.drmKey(from: url, session: session, clientIdentity: Self.identity) { _, _, _ in
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 5) // STARVE-001-OK: one stubbed request answered synchronously by the protocol

        try assertSentOnce(to: url)
    }

    /// The production default sends the shared app identity.
    func testDPLACertificateFetch_DefaultsToTheAppIdentity() async throws {
        let url = try XCTUnwrap(URL(string: "https://jwks.example.test/\(runID)/default.json"))
        TaskRecordingURLProtocol.respond(to: url, with: .init(status: 500))
        let finished = expectation(description: "drmKey completes")

        DPLAAudiobooks.drmKey(from: url, session: session) { _, _, _ in finished.fulfill() }
        await fulfillment(of: [finished], timeout: 5) // STARVE-001-OK: one stubbed request answered synchronously by the protocol

        XCTAssertEqual(TaskRecordingURLProtocol.sent(to: url).first?.request.value(forHTTPHeaderField: "User-Agent"),
                       ClientIdentity.app.userAgent)
    }

    private func assertSentOnce(to url: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let sent = TaskRecordingURLProtocol.sent(to: url)
        XCTAssertEqual(sent.count, 1, file: file, line: line)
        let request = try XCTUnwrap(sent.first?.request, file: file, line: line)
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Palace/9.8.7 (iOS; 17.4)",
                       file: file, line: line)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"), file: file, line: line)
    }
}
