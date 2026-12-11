//
//  MockBackendTransportErrorTests.swift
//  PalaceTests
//
//  A mock backend route can fail a request with a URL error instead of a
//  response, which is how the "No Network (library)" debug scenario makes
//  the library unreachable while the device still reports a connection.
//

import XCTest
@testable import Palace

final class MockBackendTransportErrorTests: XCTestCase {

    override func setUp() {
        super.setUp()
        MockBackendURLProtocol.activeScenario = MockScenario(
            id: "transport-error",
            displayName: "Transport error",
            description: "One route that fails as offline",
            routes: [
                MockRoute(pathPattern: "^https://transport\\.mock-backend\\.test/offline$",
                          fixtureName: "auth_document", urlErrorCode: NSURLErrorNotConnectedToInternet)
            ]
        )
    }

    override func tearDown() {
        MockBackendURLProtocol.activeScenario = nil
        super.tearDown()
    }

    /// The request fails with the route's URL error and no response, even
    /// though the route names a fixture that exists.
    func testURLErrorRoute_FailsWithThatErrorAndNoResponse() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockBackendURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "https://transport.mock-backend.test/offline"))

        do {
            _ = try await session.data(from: url)
            XCTFail("expected the request to fail")
        } catch {
            let nsError = error as NSError
            XCTAssertEqual(nsError.domain, NSURLErrorDomain)
            XCTAssertEqual(nsError.code, NSURLErrorNotConnectedToInternet)
        }
    }

    /// The "No Network (library)" scenario fails any request to the library
    /// as offline, and its JSON copy decodes to the same route.
    func testNoNetworkScenario_FailsAnyRequestAsOffline() throws {
        let request = URLRequest(url: URL(string: "https://library.test/patrons/me/token/")!)
        let route = try XCTUnwrap(MockScenario.noNetwork.routes.first { $0.matches(request) })
        XCTAssertEqual(route.urlErrorCode, NSURLErrorNotConnectedToInternet)
        XCTAssertTrue(MockScenario.embeddedScenarios.contains { $0.id == "no_network" })

        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/API/Scenarios/no_network.json")
        let decoded = try JSONDecoder().decode(MockScenario.self, from: Data(contentsOf: url))
        XCTAssertEqual(decoded.routes.first?.urlErrorCode, NSURLErrorNotConnectedToInternet)
    }
}
