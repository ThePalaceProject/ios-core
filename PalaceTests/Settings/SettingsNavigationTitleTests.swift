//
//  SettingsNavigationTitleTests.swift
//  PalaceTests
//
//  The Settings tab must show its title as soon as it opens. Built with the
//  iOS 27 SDK, a large title on this screen stays blank until the list
//  scrolls, so the patron sees an empty bar.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
import SwiftUI
import UIKit
@testable import Palace

@MainActor
final class SettingsNavigationTitleTests: XCTestCase {

    private var host: AccessibilityAuditHost?

    override class func tearDown() {
        MainActor.assumeIsolated { AccessibilityRuntime.restore() }
        super.tearDown()
    }

    override func tearDown() async throws {
        host?.tearDown()
        host = nil
        try await super.tearDown()
    }

    /// Mounts Settings in the same tab navigation host the app uses and reads
    /// the bar before any scroll: the title text must be on screen.
    func testSettingsTab_onFirstAppearance_showsTitleInNavigationBarWithoutScrolling() {
        let container = makeTestAppContainer()
        let root = UIHostingController(
            rootView: NavigationHostView(rootView: TPPSettingsView(), tab: nil)
                .environment(\.appContainer, container)
        )
        let host = AccessibilityAuditHost(root)
        self.host = host
        host.settle(0.6)

        let visible = Self.visibleNavigationBarTexts(in: host.window)

        XCTAssertTrue(visible.contains(Strings.Settings.settings),
                      "visible navigation bar texts were \(visible)")
    }

    /// Texts of labels inside a navigation bar that a patron can see: every
    /// view up the chain is shown and opaque, and the label lies in the window.
    private static func visibleNavigationBarTexts(in window: UIWindow) -> [String] {
        navigationBars(in: window).flatMap { bar in
            labels(in: bar).compactMap { label -> String? in
                guard let text = label.text, !text.isEmpty, isOnScreen(label, in: window) else { return nil }
                return text
            }
        }
    }

    private static func navigationBars(in view: UIView) -> [UINavigationBar] {
        let own = (view as? UINavigationBar).map { [$0] } ?? []
        return own + view.subviews.flatMap { navigationBars(in: $0) }
    }

    private static func labels(in view: UIView) -> [UILabel] {
        let own = (view as? UILabel).map { [$0] } ?? []
        return own + view.subviews.flatMap { labels(in: $0) }
    }

    private static func isOnScreen(_ view: UIView, in window: UIWindow) -> Bool {
        var current: UIView? = view
        while let v = current {
            if v.isHidden || v.alpha < 0.01 || (v.layer.presentation()?.opacity ?? v.layer.opacity) < 0.01 {
                return false
            }
            current = v.superview
        }
        let frame = view.convert(view.bounds, to: window)
        return !frame.isEmpty && window.bounds.intersects(frame)
    }
}
