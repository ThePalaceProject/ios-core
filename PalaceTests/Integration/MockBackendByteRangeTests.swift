//
//  MockBackendByteRangeTests.swift
//  PalaceTests
//
//  AVFoundation streams media with byte-range requests and stops with
//  AVFoundationErrorDomain -11850 when the server answers a range with the
//  whole file. The mock backend serves ranges, so a fixture track can play.
//

import XCTest
@testable import Palace

final class MockBackendByteRangeTests: XCTestCase {

    private var session: URLSession!
    private var fixture: Data!

    override func setUp() {
        super.setUp()
        fixture = EmbeddedFixtures.data(for: "auth_document")
        MockBackendURLProtocol.activeScenario = MockScenario(
            id: "ranges", displayName: "Ranges", description: "Byte-range routes",
            routes: [
                MockRoute(pathPattern: "^https://ranges\\.mock-backend\\.test/track$", fixtureName: "auth_document"),
                MockRoute(pathPattern: "^https://ranges\\.mock-backend\\.test/gone$", fixtureName: "auth_document",
                          statusCode: 410)
            ])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockBackendURLProtocol.self]
        session = URLSession(configuration: config)
    }

    override func tearDown() {
        session.invalidateAndCancel()
        session = nil
        MockBackendURLProtocol.activeScenario = nil
        super.tearDown()
    }

    /// AVFoundation's first probe asks for two bytes and needs 206 with the total length.
    func testRangeRequest_ReturnsPartialContentWithThoseBytes() async throws {
        let (data, response) = try await fetch("track", range: "bytes=0-1")

        XCTAssertEqual(response.statusCode, 206)
        XCTAssertEqual(data, fixture.prefix(2))
        XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Range"), "bytes 0-1/\(fixture.count)")
        XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Length"), "2")
    }

    func testOpenEndedRange_ReturnsTheRestOfTheFixture() async throws {
        let (data, response) = try await fetch("track", range: "bytes=10-")

        XCTAssertEqual(response.statusCode, 206)
        XCTAssertEqual(data, fixture.subdata(in: 10..<fixture.count))
        XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Range"),
                       "bytes 10-\(fixture.count - 1)/\(fixture.count)")
    }

    /// An end past the fixture is clamped to its last byte.
    func testRangeEndingPastTheFixture_IsClampedToTheLastByte() async throws {
        let (data, response) = try await fetch("track", range: "bytes=5-\(fixture.count + 100)")

        XCTAssertEqual(response.statusCode, 206)
        XCTAssertEqual(data, fixture.subdata(in: 5..<fixture.count))
    }

    func testSuffixRange_ReturnsTheLastBytes() async throws {
        let (data, response) = try await fetch("track", range: "bytes=-4")

        XCTAssertEqual(response.statusCode, 206)
        XCTAssertEqual(data, fixture.suffix(4))
        XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Range"),
                       "bytes \(fixture.count - 4)-\(fixture.count - 1)/\(fixture.count)")
    }

    func testRangeStartingPastTheFixture_Returns416() async throws {
        let (data, response) = try await fetch("track", range: "bytes=\(fixture.count)-")

        XCTAssertEqual(response.statusCode, 416)
        XCTAssertEqual(data, Data())
        XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Range"), "bytes */\(fixture.count)")
    }

    /// Without a Range header every route keeps its whole-fixture answer.
    func testNoRangeHeader_ReturnsTheWholeFixture() async throws {
        let (data, response) = try await fetch("track", range: nil)

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(data, fixture)
        XCTAssertNil(response.value(forHTTPHeaderField: "Content-Range"))
    }

    /// A route that answers an error keeps its status and body for a range too.
    func testRangeOnAnErrorRoute_KeepsTheRouteStatus() async throws {
        let (data, response) = try await fetch("gone", range: "bytes=0-1")

        XCTAssertEqual(response.statusCode, 410)
        XCTAssertEqual(data, fixture)
    }

    /// The range unit is matched without regard to case, as HTTP requires.
    func testRangeUnitInAnotherCase_IsStillRanged() async throws {
        let (data, response) = try await fetch("track", range: "Bytes=0-1")

        XCTAssertEqual(response.statusCode, 206)
        XCTAssertEqual(data, fixture.prefix(2))
    }

    /// A header that is not one `bytes=` range is ignored, as HTTP allows.
    func testUnreadableRange_ReturnsTheWholeFixture() async throws {
        for header in ["items=0-1", "bytes=0-1,4-5", "bytes=abc", "bytes=5-2", "bytes=--5", "bytes=+1-2", "bytes=1--2"] {
            let (data, response) = try await fetch("track", range: header)

            XCTAssertEqual(response.statusCode, 200, header)
            XCTAssertEqual(data, fixture, header)
        }
    }

    private func fetch(_ path: String, range: String?) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "https://ranges.mock-backend.test/\(path)")))
        if let range { request.setValue(range, forHTTPHeaderField: "Range") }
        let (data, response) = try await session.data(for: request)
        return (data, try XCTUnwrap(response as? HTTPURLResponse))
    }
}
