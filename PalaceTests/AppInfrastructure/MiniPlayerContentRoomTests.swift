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
        showMiniPlayer()

        waitForBottomInset(cardTop)
        XCTAssertEqual(try listBottomInset(), cardTop, accuracy: 1,
                       "the list's bottom inset must reach the top of the mini player")
    }

    /// Closing the player gives the room back.
    func testSettingsList_AfterMiniPlayerCloses_HasNoExtraRoom() throws {
        let before = try listBottomInset()
        showMiniPlayer()
        waitForBottomInset(cardTop)
        XCTAssertGreaterThan(try listBottomInset(), before)

        presenter.clearActiveSession()
        waitForBottomInset(before)

        XCTAssertEqual(try listBottomInset(), before, accuracy: 0.5)
    }

    /// A reader hides the mini player, so its page keeps the full height.
    func testSettingsList_WhileReaderHidesThePlayer_HasNoExtraRoom() throws {
        let before = try listBottomInset()
        showMiniPlayer()
        waitForBottomInset(cardTop)
        XCTAssertGreaterThan(try listBottomInset(), before)

        presenter.isReaderActive = true
        waitForBottomInset(before)

        XCTAssertEqual(try listBottomInset(), before, accuracy: 0.5)
    }

    /// The room reaches a screen pushed inside the tab, not only its first screen.
    func testPushedScreen_WhileMiniPlayerShows_HasTheRoom() throws {
        window.rootViewController = UIHostingController(rootView: pushedList(cardBottomInset: 91))

        waitForBottomInset(91 + 74)

        XCTAssertEqual(try listBottomInset(), 91 + 74, accuracy: 1)
    }

    /// The tab style used before iOS 18 gives its content the same room.
    func testTabItemStyleTabs_WhileMiniPlayerShows_HaveTheRoom() throws {
        window.rootViewController = UIHostingController(rootView: TabView {
            pushedList(cardBottomInset: 91).tabItem { Text("Tab") }
        })

        waitForBottomInset(91 + 74)

        XCTAssertEqual(try listBottomInset(), 91 + 74, accuracy: 1)
    }

    // MARK: - Helpers

    private func pushedList(cardBottomInset: CGFloat) -> some View {
        NavigationStack(path: .constant([1])) {
            Text("First").navigationDestination(for: Int.self) { _ in List { Text("Pushed") } }
        }.modifier(MiniPlayerContentRoom(miniPlayerBottomInset: cardBottomInset))
    }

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

    /// Distance from the window's bottom edge to the card's top. The card floats above the
    /// tab bar, or above 49 points on iPad, where the tabs are at the top of the screen.
    private var cardTop: CGFloat {
        max(window.safeAreaInsets.bottom + 49, bottomTabBarHeight(in: window)) + TabBarModern.miniMargin + 74
    }

    /// Taller than 49 points on a phone without a home indicator when the app is built with the iOS 27 SDK.
    private func bottomTabBarHeight(in view: UIView) -> CGFloat {
        if let bar = view as? UITabBar {
            let frame = bar.convert(bar.bounds, to: window)
            return abs(frame.maxY - window.bounds.maxY) < 1 ? frame.height : 0
        }
        return view.subviews.map(bottomTabBarHeight(in:)).max() ?? 0
    }

    private func showMiniPlayer() {
        presenter.adoptBook(TPPBookMocker.mockBook(distributorType: .OpenAccessAudiobook))
        presenter.minimize()
        settle()
    }

    /// Distance from the window's bottom edge to the lowest point the list's last row can rest at.
    private func listBottomInset() throws -> CGFloat {
        try XCTUnwrap(shownListBottomInset, "no list is on screen")
    }

    private var shownListBottomInset: CGFloat? {
        let list = scrollViews(in: window)
            .filter { $0.window != nil && $0.bounds.height > window.bounds.height / 2 }
            .first { $0 is UICollectionView }
        guard let list else { return nil }
        let frame = list.convert(list.bounds, to: window)
        return window.bounds.maxY - frame.maxY + list.adjustedContentInset.bottom
    }

    /// Ends early once the layout has caught up; the assertion after it decides the result.
    private func waitForBottomInset(_ expected: CGFloat) {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let inset = shownListBottomInset, abs(inset - expected) < 0.5 { return }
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
