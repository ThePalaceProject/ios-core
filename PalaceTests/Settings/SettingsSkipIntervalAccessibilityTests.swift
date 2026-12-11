//
//  SettingsSkipIntervalAccessibilityTests.swift
//  PalaceTests
//
//  VoiceOver must read each skip-interval picker's name once, with the chosen
//  interval as its value, so a patron hears which interval is set.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
import SwiftUI
import UIKit
import PalaceUtilities
@testable import Palace

@MainActor
final class SettingsSkipIntervalAccessibilityTests: XCTestCase {

    private var host: AccessibilityAuditHost?
    private var suiteName: String?

    override class func tearDown() {
        MainActor.assumeIsolated { AccessibilityRuntime.restore() }
        super.tearDown()
    }

    override func tearDown() async throws {
        host?.tearDown()
        host = nil
        if let suiteName { UserDefaults().removePersistentDomain(forName: suiteName) }
        suiteName = nil
        try await super.tearDown()
    }

    /// Each picker is one VoiceOver stop that says its name once and then the
    /// stored interval, so the patron hears "Skip Forward, 45 seconds".
    func testSkipPickers_withStoredIntervals_speakNameOnceThenTheInterval() throws {
        let store = try makeStore(forward: 45, back: 15)

        let elements = mountSettings(store: store)

        assertPicker(in: elements, name: Strings.Settings.skipForwardInterval,
                     value: Strings.Settings.skipIntervalSeconds(45))
        assertPicker(in: elements, name: Strings.Settings.skipBackInterval,
                     value: Strings.Settings.skipIntervalSeconds(15))
    }

    /// The value follows the stored setting, not a fixed default.
    func testSkipPickers_withOtherStoredIntervals_valueFollowsTheSetting() throws {
        let store = try makeStore(forward: 60, back: 30)

        let elements = mountSettings(store: store)

        assertPicker(in: elements, name: Strings.Settings.skipForwardInterval,
                     value: Strings.Settings.skipIntervalSeconds(60))
        assertPicker(in: elements, name: Strings.Settings.skipBackInterval,
                     value: Strings.Settings.skipIntervalSeconds(30))
    }

    // MARK: - Helpers

    private func makeStore(forward: Int, back: Int) throws -> UserDefaults {
        let name = "SettingsSkipIntervalAccessibilityTests.\(UUID().uuidString)"
        suiteName = name
        let store = try XCTUnwrap(UserDefaults(suiteName: name))
        store.set(forward, forKey: AudiobookSkipIntervalSettings.forwardKey)
        store.set(back, forKey: AudiobookSkipIntervalSettings.backKey)
        return store
    }

    private func mountSettings(store: UserDefaults) -> [AXAuditElement] {
        let root = UIHostingController(
            rootView: NavigationStack { TPPSettingsView() }
                .environment(\.appContainer, makeTestAppContainer())
                .defaultAppStorage(store)
        )
        // Tall enough that the lazy List builds the Playback section.
        let host = AccessibilityAuditHost(root, size: CGSize(width: 402, height: 3000))
        self.host = host
        return waitForPlaybackSection(in: host)
    }

    /// Waits until both pickers are in the accessibility tree, then returns it;
    /// a timeout fails the test, and the assertions report the tree they saw.
    private func waitForPlaybackSection(in host: AccessibilityAuditHost) -> [AXAuditElement] {
        let names = [Strings.Settings.skipForwardInterval, Strings.Settings.skipBackInterval]
        func pickersPresent(in elements: [AXAuditElement]) -> Bool {
            names.allSatisfy { name in elements.contains { $0.label.hasPrefix(name) } }
        }
        awaitCondition {
            host.window.layoutIfNeeded()
            return pickersPresent(in: AccessibilityTraversalAudit.traverse(host.window))
        }
        return AccessibilityTraversalAudit.traverse(host.window)
    }

    private func assertPicker(in elements: [AXAuditElement], name: String, value: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        let dump = elements.map { "\($0.displayName) value=\($0.object.accessibilityValue ?? "nil")" }
            .joined(separator: "\n")
        let mentioning = elements.filter {
            $0.label.contains(name) || ($0.object.accessibilityValue ?? "").contains(name)
        }
        XCTAssertEqual(mentioning.count, 1, "expected one VoiceOver stop for \(name); tree:\n\(dump)",
                       file: file, line: line)
        guard let element = mentioning.first else { return }
        // VoiceOver speaks the label, then the value. SwiftUI may fold the
        // selection into the label or expose it as the value; either reads the same.
        let spoken = [element.label, element.object.accessibilityValue ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
        XCTAssertEqual(spoken, "\(name), \(value)", "tree:\n\(dump)", file: file, line: line)
    }
}
