//
//  Unit-testable decisions for the main `TabView` in `AppTabHostView`: the
//  brand tint, the mini-player bottom-inset math, and the minimize-behavior
//  gate, so they can be tested without a SwiftUI host.
//
//  Only the iOS 18 `Tab(value:role:)` builder and the iOS 26
//  `.tabBarMinimizeBehavior` are `@available`-gated in `AppTabHostView`.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import SwiftUI
import UIKit

// MARK: - Pure decisions

/// Namespace for the modern tab-bar's pure decisions. Not a view — a home for
/// the values `AppTabHostView` reads, so each is independently testable.
enum TabBarModern {

    /// Default `UITabBar` height (points) used before a live measurement is
    /// available, and the value the hardcoded constant historically assumed.
    static let defaultTabBarHeight: CGFloat = 49

    /// Breathing room between the minimized mini-player card and the tab bar.
    static let miniMargin: CGFloat = 8

    /// Height of the minimized mini-player card.
    static let miniBarHeight: CGFloat = 74

    /// Extra bottom room for a tab's content, so its last row scrolls clear of
    /// the minimized card drawn over it. `contentSafeAreaBottom` is the room the
    /// content already has: the tab bar on iPhone, only the home indicator on
    /// iPad, where the card floats higher than the content's own safe area.
    static func contentBottomRoom(miniPlayerBottomInset: CGFloat, contentSafeAreaBottom: CGFloat) -> CGFloat {
        max(0, miniPlayerBottomInset + miniBarHeight - contentSafeAreaBottom)
    }

    /// The bottom inset the floating audiobook mini-player must apply to sit
    /// exactly above the tab bar (and clear of the home-indicator safe area).
    ///
    /// Pure function of three measured inputs so the mini-player's vertical
    /// position tracks the ACTUAL tab bar — not a hardcoded 49pt guess. Under
    /// the iOS 26 minimize-on-scroll behavior the bar height is dynamic; feeding
    /// the *measured* `tabBarHeight` here keeps the card glued to the bar in
    /// every state. (We additionally gate minimize OFF while a session is active
    /// — see `shouldEnableTabBarMinimize` — so the height is also stable, giving
    /// belt-and-suspenders correctness.)
    ///
    /// - Parameters:
    ///   - safeAreaBottom: live bottom safe-area inset (home indicator).
    ///   - tabBarHeight: the measured tab bar height, or `defaultTabBarHeight`.
    ///   - margin: gap between the card and the bar.
    static func miniPlayerBottomInset(
        safeAreaBottom: CGFloat,
        tabBarHeight: CGFloat,
        margin: CGFloat = miniMargin
    ) -> CGFloat {
        // Clamp a spurious non-finite / negative safe area (e.g. a window torn
        // down mid-transition reporting garbage) so the card never flies off.
        let safe = safeAreaBottom.isFinite && safeAreaBottom >= 0 ? safeAreaBottom : 0
        // A LIVE `UITabBar.frame.height` already spans from the screen bottom to
        // the bar's TOP edge — it INCLUDES the home-indicator safe area (the bar
        // draws down into it). So the card's offset from the bottom is that full
        // height plus a small margin; adding `safe` on top double-counts the home
        // indicator and floats the card ~34pt too high above the bar. We treat
        // any real measurement (strictly taller than the 49pt bar-only default)
        // as the full offset and pass it straight through. When we have no such
        // measurement (the unmeasured 49 seed, or a bogus 0 / non-finite value)
        // reconstruct a plausible full height from the historical bar-only
        // default + the live safe area.
        let isFullFrameMeasurement = tabBarHeight.isFinite && tabBarHeight > defaultTabBarHeight
        let fullBarHeight = isFullFrameMeasurement ? tabBarHeight : defaultTabBarHeight + safe
        return fullBarHeight + margin
    }

    /// Whether the iOS 26 `.tabBarMinimizeBehavior(.onScrollDown)` enhancement
    /// should be ACTIVE.
    ///
    /// Minimize-on-scroll continuously changes the tab bar's height as the user
    /// scrolls. The audiobook mini-player floats above the bar and is glued to
    /// it; letting the bar minimize out from under an active mini-player would
    /// leave the card hovering over empty space (or over content) mid-scroll.
    /// So the enhancement is a *conditional* one: enabled only when there is no
    /// active audiobook session. With no session there is no mini-player to
    /// desync, so scroll-to-minimize is free to run.
    ///
    /// - Parameter miniPlayerActive: whether the mini-player overlay is mounted
    ///   (an audiobook session is active — the same predicate `AppTabHostView`
    ///   uses to mount `resizingPlayerOverlay`).
    /// - Returns: `true` to enable minimize-on-scroll, `false` to pin the bar.
    static func shouldEnableTabBarMinimize(miniPlayerActive: Bool) -> Bool {
        return !miniPlayerActive
    }
}

// MARK: - Environment: measured tab-bar inset for the mini-player

/// The measured bottom inset (safe area + live tab-bar height + margin) the
/// floating audiobook mini-player should apply. Injected by `AppTabHostView`
/// from a live measurement so the mini-player tracks the ACTUAL bar position
/// instead of a hardcoded 49pt constant. `nil` means "not measured yet" — the
/// mini-player then falls back to its own window-based default, which is exactly
/// the historical behavior, so there is never a worse position than before.
private struct MiniPlayerTabBarInsetKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    /// See `MiniPlayerTabBarInsetKey`.
    var miniPlayerTabBarInset: CGFloat? {
        get { self[MiniPlayerTabBarInsetKey.self] }
        set { self[MiniPlayerTabBarInsetKey.self] = newValue }
    }
}

// MARK: - Live tab-bar height measurement

/// Publishes the live height of the app's `UITabBar` so the floating mini-player
/// can track the bar's ACTUAL position instead of a hardcoded 49pt constant.
///
/// The main `TabView` is backed by a `UITabBarController`; we read the real
/// `UITabBar.frame.height` from the key window. This is correct across device
/// classes and — critically — under the iOS 26 minimize-on-scroll behavior,
/// where the height is no longer a fixed 49.
///
/// Reading is best-effort: if no tab bar is found (early launch, torn-down
/// window) the published value stays at `TabBarModern.defaultTabBarHeight`,
/// which is exactly the value the old hardcoded path used — so there is never a
/// worse position than before.
@MainActor
final class TabBarHeightObserver: ObservableObject {

    /// Live tab-bar height; seeded with the historical default.
    @Published private(set) var tabBarHeight: CGFloat = TabBarModern.defaultTabBarHeight

    /// Re-measure the tab bar from the key window and publish if it changed.
    /// Cheap enough to call from `onAppear` and on layout/selection changes.
    func measure() {
        guard let measured = Self.currentTabBarHeight() else { return }
        // Ignore obviously-bogus measurements (0 or non-finite): keep the last
        // good value rather than collapsing the mini-player onto the tab bar.
        guard measured.isFinite, measured > 1 else { return }
        if abs(measured - tabBarHeight) > 0.5 {
            tabBarHeight = measured
        }
    }

    /// Finds the frontmost `UITabBar` in the key window's view hierarchy and
    /// returns its height, or `nil` if none is mounted yet.
    static func currentTabBarHeight() -> CGFloat? {
        let keyWindow = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
        guard let root = keyWindow?.rootViewController else { return nil }
        guard let tabBar = firstTabBar(in: root.view) else { return nil }
        return tabBar.frame.height
    }

    /// Depth-first search for the first `UITabBar` in a view subtree.
    private static func firstTabBar(in view: UIView) -> UITabBar? {
        if let tabBar = view as? UITabBar { return tabBar }
        for subview in view.subviews {
            if let found = firstTabBar(in: subview) { return found }
        }
        return nil
    }
}

// MARK: - Room for the mini player

/// Gives a tab's content bottom room while the mini player is drawn over it.
/// Applied per tab: an inset on the `TabView` itself takes the tab bar's taps
/// before iOS 18.
struct MiniPlayerContentRoom: ViewModifier {
    /// The card's distance from the bottom of the window; `nil` while no card shows.
    let miniPlayerBottomInset: CGFloat?
    @State private var contentSafeAreaBottom: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .background(NavigationBottomRoom(height: miniPlayerBottomInset.map {
                TabBarModern.contentBottomRoom(miniPlayerBottomInset: $0, contentSafeAreaBottom: contentSafeAreaBottom)
            } ?? 0))
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { contentSafeAreaBottom = $0 }
    }
}

/// Adds bottom safe area to the navigation controller behind a `NavigationStack`,
/// which reaches its root and every pushed screen. SwiftUI's `safeAreaPadding` and
/// `safeAreaInset` around a `NavigationStack` do not reach the screens inside it.
private struct NavigationBottomRoom: UIViewControllerRepresentable {
    let height: CGFloat

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.view.isUserInteractionEnabled = false
        return controller
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.height = height
    }

    // a11y-check: screen-title: an empty helper behind the tab's content, never shown as a screen
    final class Controller: UIViewController {
        var height: CGFloat = 0 {
            didSet { apply() }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            apply()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            apply()
        }

        private func apply() {
            guard let navigation = parent.flatMap(Self.navigationController(in:)),
                  navigation.additionalSafeAreaInsets.bottom != height else { return }
            navigation.additionalSafeAreaInsets.bottom = height
        }

        private static func navigationController(in controller: UIViewController) -> UINavigationController? {
            (controller as? UINavigationController)
                ?? controller.children.lazy.compactMap(navigationController(in:)).first
        }
    }
}
