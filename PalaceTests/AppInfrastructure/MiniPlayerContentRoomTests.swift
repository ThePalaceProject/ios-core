//
//  MiniPlayerContentRoomTests.swift
//  PalaceTests
//
//  The mini player is drawn over the tabs, so each tab's content needs bottom
//  room to let its last row scroll clear of the card.
//

import SwiftUI
import XCTest
@testable import Palace

@MainActor
final class MiniPlayerContentRoomTests: XCTestCase {

    private var presenter: SpyAudiobookSessionPresenter!
    private var container: AppContainer!
    private var window: UIWindow!
    private var previousKeyWindow: UIWindow?
    private var flagSuiteName: String!

    override func setUp() async throws {
        try await super.setUp()
        flagSuiteName = "test.miniPlayerRoom.\(UUID().uuidString)"
        let flagDefaults = try XCTUnwrap(UserDefaults(suiteName: flagSuiteName))
        flagDefaults.set(true, forKey: RemoteFeatureFlags.inAppPlaybackNavLocalOverrideKey)
        presenter = SpyAudiobookSessionPresenter()
        container = makeTestAppContainer(
            bookRegistry: TPPBookRegistryMock(),
            sendsLaunchRequests: false,
            featureFlags: RemoteFeatureFlags(defaults: flagDefaults)
        ).withAudiobookSessionPresenter(presenter)
        showTabs()
    }

    override func tearDown() async throws {
        window.isHidden = true
        window.rootViewController = nil
        previousKeyWindow?.makeKey()
        window = nil
        previousKeyWindow = nil
        container = nil
        presenter = nil
        UserDefaults().removePersistentDomain(forName: flagSuiteName)
        try await super.tearDown()
    }

    /// The last Settings row can scroll above the mini player's top edge.
    func testSettingsList_WhileMiniPlayerShows_ScrollsClearOfTheCard() throws {
        let before = try listBottomInset()

        showMiniPlayer()

        let cardTop = before + TabBarModern.miniMargin + 74
        waitForBottomInset(cardTop)
        XCTAssertEqual(try listBottomInset(), cardTop, accuracy: 1,
                       "the list's bottom inset must reach the top of the mini player")
    }

    /// Closing the player gives the room back.
    func testSettingsList_AfterMiniPlayerCloses_HasNoExtraRoom() throws {
        let before = try listBottomInset()
        showMiniPlayer()
        waitForBottomInset(before + TabBarModern.miniMargin + 74)
        XCTAssertGreaterThan(try listBottomInset(), before)

        presenter.clearActiveSession()
        waitForBottomInset(before)

        XCTAssertEqual(try listBottomInset(), before, accuracy: 0.5)
    }

    /// A reader hides the mini player, so its page keeps the full height.
    func testSettingsList_WhileReaderHidesThePlayer_HasNoExtraRoom() throws {
        let before = try listBottomInset()
        showMiniPlayer()
        waitForBottomInset(before + TabBarModern.miniMargin + 74)
        XCTAssertGreaterThan(try listBottomInset(), before)

        presenter.isReaderActive = true
        waitForBottomInset(before)

        XCTAssertEqual(try listBottomInset(), before, accuracy: 0.5)
    }

    /// The room reaches a screen pushed inside the tab, not only its first screen.
    func testPushedScreen_WhileMiniPlayerShows_HasTheRoom() throws {
        func show(cardBottomInset: CGFloat?) throws -> CGFloat {
            window.rootViewController = UIHostingController(rootView: NavigationStack(path: .constant([1])) {
                Text("First").navigationDestination(for: Int.self) { _ in List { Text("Pushed") } }
            }.modifier(MiniPlayerContentRoom(miniPlayerBottomInset: cardBottomInset)))
            settle()
            return try listBottomInset()
        }

        let safeArea = try show(cardBottomInset: nil)

        XCTAssertEqual(try show(cardBottomInset: 91), max(safeArea, 91 + 74), accuracy: 1)
    }

    // MARK: - Helpers

    private func showTabs() {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        previousKeyWindow = scenes.flatMap(\.windows).first(where: \.isKeyWindow)
        window = scenes.first.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(
            rootView: AppTabHostView(appContainer: container).environment(\.appContainer, container)
        )
        window.makeKeyAndVisible()
        settle()
        container.tabRouterHub.navigate(to: .settings)
        settle()
    }

    private func showMiniPlayer() {
        presenter.adoptBook(TPPBookMocker.mockBook(distributorType: .OpenAccessAudiobook))
        presenter.minimize()
        settle()
    }

    /// Distance from the window's bottom edge to the lowest point the list's last row can rest at.
    private func listBottomInset() throws -> CGFloat {
        let list = try XCTUnwrap(
            scrollViews(in: window).filter { $0.window != nil && $0.bounds.height > window.bounds.height / 2 }
                .first { $0 is UICollectionView },
            "no list is on screen"
        )
        let frame = list.convert(list.bounds, to: window)
        return window.bounds.maxY - frame.maxY + list.adjustedContentInset.bottom
    }

    /// Ends early once the layout has caught up; the assertion after it decides the result.
    private func waitForBottomInset(_ expected: CGFloat) {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let inset = try? listBottomInset(), abs(inset - expected) < 0.5 { return }
            settle()
        }
    }

    private func scrollViews(in view: UIView) -> [UIScrollView] {
        guard !view.isHidden else { return [] }
        return (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews(in:))
    }

    private func settle() {
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        window.layoutIfNeeded()
    }
}
