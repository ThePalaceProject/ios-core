//
//  LaunchRequestsTests.swift
//  PalaceTests
//
//  The unit-test host launches like the app, so on a simulator with a
//  signed-in library its launch requests carry that library's credentials.
//  Pinned here: the container's launch-request switch is off only under
//  XCTest, and with it off the catalog tab sends no request.
//

import XCTest
@testable import Palace

@MainActor
final class LaunchRequestsTests: PalaceWiringTestCase {

    override func setUp() {
        super.setUp()
        TaggedRecordingURLProtocol.reset()
    }

    override func tearDown() {
        TaggedRecordingURLProtocol.reset()
        super.tearDown()
    }

    /// A container whose session records every request under tag "A", with
    /// the catalog tab's feed URL set to `feedURL`.
    private func makeContainer(sendsLaunchRequests: Bool, feedURL: URL) -> AppContainer {
        let accountsManager = makeFreshAccountsManager()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ContainerASessionProtocol.self]
        let executor = TPPNetworkExecutor(
            cachingStrategy: .ephemeral,
            sessionConfiguration: config,
            accountsManager: accountsManager
        )
        let container = makeTestAppContainer(accountsManager: accountsManager,
                                             networkExecutor: executor,
                                             sendsLaunchRequests: sendsLaunchRequests)
        container.settings.accountMainFeedURL = feedURL
        return container
    }

    private func makeFeedURL() -> URL {
        URL(string: "https://catalog.example/launch/\(UUID().uuidString)")!
    }

    // MARK: - The switch

    /// XCTest sets this variable in the host app it launches.
    func testSendsLaunchRequests_WhenXCTestHostsTheApp_IsFalse() {
        let environment = ["XCTestConfigurationFilePath": "/tmp/run.xctestconfiguration", "HOME": "/tmp"]

        XCTAssertFalse(AppContainer.sendsLaunchRequests(environment: environment))
    }

    /// A normal launch keeps every launch request.
    func testSendsLaunchRequests_InANormalLaunch_IsTrue() {
        XCTAssertTrue(AppContainer.sendsLaunchRequests(environment: [:]))
        XCTAssertTrue(AppContainer.sendsLaunchRequests(environment: ["HOME": "/tmp"]))
    }

    /// The test host's graph comes from the production builder, which must
    /// turn the switch off under XCTest.
    func testProductionGraph_InTheTestHost_SendsNoLaunchRequests() throws {
        let graph = try XCTUnwrap(AppContainer.cachedIfBuilt(), "The test host builds the app graph at launch")

        XCTAssertFalse(graph.sendsLaunchRequests)
    }

    // MARK: - The catalog tab

    /// With the switch off, the catalog tab's load sends nothing, so the test
    /// host never sends the library's credentials or a token refresh.
    func testCatalogTab_WhenLaunchRequestsAreOff_LoadSendsNoRequest() async {
        let container = makeContainer(sendsLaunchRequests: false, feedURL: makeFeedURL())
        let viewModel = AppTabHostView.makeCatalogViewModel(appContainer: container)

        await viewModel.load()
        await viewModel._awaitLoadForTesting()

        XCTAssertEqual(TaggedRecordingURLProtocol.requestedURLs(tag: "A"), [])
    }

    /// With the switch on, as in the app, the catalog tab fetches its feed.
    func testCatalogTab_WhenLaunchRequestsAreOn_LoadFetchesTheFeed() async {
        let feedURL = makeFeedURL()
        let container = makeContainer(sendsLaunchRequests: true, feedURL: feedURL)
        let viewModel = AppTabHostView.makeCatalogViewModel(appContainer: container)

        await viewModel.load()
        await viewModel._awaitLoadForTesting()

        // `contains`, not equality: on a simulator with a signed-in library a
        // near-expiry token adds a refresh request before the feed request.
        XCTAssertTrue(TaggedRecordingURLProtocol.requestedURLs(tag: "A").contains(feedURL))
    }
}
