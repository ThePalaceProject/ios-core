import XCTest
import SwiftUI
import PalaceUtilities
import PalaceAccounts
@testable import Palace

/// The Add Library sheet has a visible Close button, so a patron can leave it
/// without adding a library; before, only a swipe closed it.
@MainActor
final class AddLibrarySheetTests: PalaceWiringTestCase {

    private func makeSheet(
        onClose: @escaping () -> Void,
        onSelect: @escaping (Account) -> Void
    ) -> UINavigationController {
        TPPAccountList.makeAddLibrarySheet(
            addedAccountUUIDs: [],
            accountsManager: makeFreshAccountsManager(defaults: Self.testUserDefaults()),
            featureFlags: MockFeatureFlagProvider(),
            onClose: onClose,
            onSelect: onSelect
        )
    }

    private func closeButton(in sheet: UINavigationController) -> UIBarButtonItem? {
        sheet.viewControllers.first?.navigationItem.leftBarButtonItem
    }

    func testAddLibrarySheet_hasCloseButtonNamedForVoiceOver() {
        let sheet = makeSheet(onClose: {}, onSelect: { _ in })

        let button = closeButton(in: sheet)

        XCTAssertEqual(button?.title, Strings.Generic.close)
        XCTAssertEqual(button?.accessibilityLabel, Strings.Generic.close)
        XCTAssertEqual(button?.accessibilityIdentifier, AccessibilityID.Libraries.addLibraryCloseButton)
    }

    func testAddLibrarySheet_tapClose_closesWithoutAddingALibrary() throws {
        var closeCount = 0
        var selected: [Account] = []
        let sheet = makeSheet(onClose: { closeCount += 1 }, onSelect: { selected.append($0) })
        let button = try XCTUnwrap(closeButton(in: sheet))
        let action = try XCTUnwrap(button.action)

        let handled = UIApplication.shared.sendAction(action, to: button.target, from: button, for: nil)

        XCTAssertTrue(handled)
        XCTAssertEqual(closeCount, 1)
        XCTAssertTrue(selected.isEmpty)
    }
}

/// The library list takes touches as soon as it is presented, from the SwiftUI
/// Add Library sheet and from a UIKit presentation. Its view can load inside the
/// sheet's presentation transition; an animation started then held the whole
/// sheet unresponsive until the app went to the background.
@MainActor
final class AccountListPresentationTouchTests: PalaceWiringTestCase {

    private var window: UIWindow?

    override func tearDown() {
        if let window {
            window.rootViewController?.dismiss(animated: false, completion: nil)
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            window.isHidden = true
            window.rootViewController = nil
            self.window = nil
        }
        super.tearDown()
    }

    // MARK: - Helpers

    /// A registry fetch that does not finish while the test runs, so no
    /// load-failure alert covers the list.
    private final class PendingAccountNetworking: AccountNetworking, @unchecked Sendable {
        func cancelNonEssentialTasks() {}
        func clearCache() {}
        func GET(_ reqURL: URL, useTokenIfAvailable: Bool) async throws -> (Data, URLResponse?) {
            try await Task.sleep(nanoseconds: 60_000_000_000)
            throw URLError(.notConnectedToInternet)
        }
    }

    private final class NoopBorrowReauthResetter: BorrowReauthResetting, @unchecked Sendable {
        func clearAllBorrowReauthState() {}
    }

    private func accountsManagerForTest() -> AccountsManager {
        let network = PendingAccountNetworking()
        let deps = AccountSwitchDependencies(
            imageCache: MockImageCache(),
            accountStateStore: AccountStateStore(),
            resetCoverCircuitBreaker: {},
            networkExecutorProvider: { network },
            popToRootForAccountSwitch: {}
        )
        return makeFreshAccountsManager(
            defaults: Self.testUserDefaults(),
            borrowReauthResetter: NoopBorrowReauthResetter(),
            switchDependencies: deps
        )
    }

    private func showInWindow(_ root: UIViewController) -> UIWindow {
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow(frame: UIScreen.main.bounds)
        }
        window.rootViewController = root
        window.makeKeyAndVisible()
        self.window = window
        return window
    }

    /// Spins the main run loop until `condition` holds or `timeout` passes.
    @discardableResult
    private func spin(until condition: () -> Bool, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private func navigationController(in controller: UIViewController?) -> UINavigationController? {
        guard let controller else { return nil }
        if let nav = controller as? UINavigationController { return nav }
        for child in controller.children {
            if let nav = navigationController(in: child) { return nav }
        }
        return nil
    }

    /// Waits until `presenter` has finished presenting a navigation controller
    /// that is in the window, and returns it.
    private func awaitPresentedNavigation(from presenter: UIViewController) throws -> UINavigationController {
        var found: UINavigationController?
        let presented = spin(until: {
            guard let shown = presenter.presentedViewController,
                  !shown.isBeingPresented,
                  shown.transitionCoordinator == nil,
                  let nav = navigationController(in: shown),
                  nav.view.window != nil,
                  nav.topViewController?.isViewLoaded == true
            else { return false }
            found = nav
            return true
        }, timeout: 10)
        XCTAssertTrue(presented, "the list was not presented")
        return try XCTUnwrap(found)
    }

    /// True when a touch at `point` (in `view`'s coordinates) reaches `view`
    /// or one of its subviews.
    private func touchReaches(_ view: UIView, at point: CGPoint, in window: UIWindow) -> Bool {
        let windowPoint = view.convert(point, to: window)
        return window.hitTest(windowPoint, with: nil)?.isDescendant(of: view) == true
    }

    // MARK: - Tests

    func testAddLibrarySheet_whenPresented_closeButtonAndListReceiveTouches() throws {
        let accountsManager = accountsManagerForTest()
        let featureFlags = MockFeatureFlagProvider()
        let host = UIHostingController(rootView: Color.clear.sheet(isPresented: .constant(true)) {
            AddLibrarySheet(
                addedAccountUUIDs: [],
                accountsManager: accountsManager,
                featureFlags: featureFlags,
                onClose: {},
                onSelect: { _ in }
            )
        })
        let window = showInWindow(host)

        let nav = try awaitPresentedNavigation(from: host)
        let bar = nav.navigationBar
        let closePoint = CGPoint(x: 40, y: bar.bounds.midY)
        let listPoint = CGPoint(x: nav.view.bounds.midX, y: nav.view.bounds.midY)

        XCTAssertTrue(
            spin(until: { touchReaches(bar, at: closePoint, in: window) }, timeout: 3),
            "a tap on Close must reach the navigation bar, not the sheet's dimming view"
        )
        XCTAssertTrue(touchReaches(nav.view, at: listPoint, in: window), "a tap on the list must reach the list")
    }

    func testFirstRunPicker_whenPresentedByUIKit_requiresAChoiceAndReceivesTouches() throws {
        let presenter = UIViewController()
        let window = showInWindow(presenter)
        let list = TPPAccountList(completion: { _ in }, accountsManager: accountsManagerForTest())
        list.requiresSelectionBeforeDismiss = true
        presenter.present(UINavigationController(rootViewController: list), animated: true)

        let nav = try awaitPresentedNavigation(from: presenter)
        let listPoint = CGPoint(x: list.view.bounds.midX, y: list.view.bounds.midY)

        XCTAssertTrue(
            spin(until: { touchReaches(list.view, at: listPoint, in: window) }, timeout: 3),
            "a tap on the first-run list must reach the list"
        )
        XCTAssertTrue(nav.isModalInPresentation || list.isModalInPresentation, "the first-run picker must not close by swipe")
        XCTAssertNil(list.navigationItem.leftBarButtonItem, "the first-run picker has no Close button")
    }

    func testAccountList_afterAppearing_hasPullToRefreshOnce() throws {
        let presenter = UIViewController()
        _ = showInWindow(presenter)
        let list = TPPAccountList(completion: { _ in }, accountsManager: accountsManagerForTest())
        presenter.present(UINavigationController(rootViewController: list), animated: true)
        _ = try awaitPresentedNavigation(from: presenter)

        let control = try XCTUnwrap(list.tableView.refreshControl, "pull to refresh must be attached once the list appears")
        let actions = control.actions(forTarget: list, forControlEvent: .valueChanged) ?? []
        list.viewDidAppear(false)

        XCTAssertEqual(actions, ["pullToRefresh"])
        XCTAssertTrue(list.tableView.refreshControl === control, "a second appearance must keep the same control")
    }
}
