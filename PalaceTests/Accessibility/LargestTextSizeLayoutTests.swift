//
//  LargestTextSizeLayoutTests.swift
//  PalaceTests
//
//  Text grows with the patron's text-size setting, and the main rows still fit
//  a phone screen at the largest accessibility size.
//

import SwiftUI
import XCTest
@testable import Palace

@MainActor
final class LargestTextSizeLayoutTests: XCTestCase {

    /// Content width of a 375-point phone screen after 16-point margins.
    private let phoneContentWidth: CGFloat = 343

    private let defaultTraits = UITraitCollection(preferredContentSizeCategory: .large)
    private let largestTraits = UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)

    // MARK: - UIKit Palace fonts

    /// UIKit text in the Palace typeface grows at the largest size and keeps its design size at the default.
    func testPalaceFonts_AtLargestTextSize_GrowPastDesignSize() {
        let fonts: [(String, (UITraitCollection) -> UIFont)] = [
            ("regular", { UIFont.palaceFont(ofSize: 17, compatibleWith: $0) }),
            ("semibold", { UIFont.semiBoldPalaceFont(ofSize: 17, compatibleWith: $0) }),
            ("bold", { UIFont.boldPalaceFont(ofSize: 17, compatibleWith: $0) })
        ]
        for (name, make) in fonts {
            XCTAssertEqual(make(defaultTraits).pointSize, 17, accuracy: 0.5, "\(name) at the default size")
            XCTAssertGreaterThan(make(largestTraits).pointSize, 40, "\(name) at the largest size")
        }
    }

    // MARK: - Book description

    /// The parsed description carries no UIKit font, so the view's scalable font applies to every run.
    func testDescriptionHTML_HasNoFixedUIKitFont() {
        let result = HTMLTextView.makeAttributedString(from: "<p><b>Bold</b> and <i>plain</i> text.</p>")

        XCTAssertTrue(String(result.characters).contains("Bold"))
        for run in result.runs {
            XCTAssertNil(run.uiKit.font, "run \"\(String(result[run.range].characters))\" has a fixed font")
        }
    }

    // MARK: - Reader settings popover

    /// The reader settings popover is 320 by 240 at the default size and taller at the largest size.
    func testReaderSettingsPopover_AtLargestTextSize_IsTaller() {
        let standard = TPPReaderSettingsView.preferredContentSize(compatibleWith: defaultTraits)
        let largest = TPPReaderSettingsView.preferredContentSize(compatibleWith: largestTraits)

        XCTAssertEqual(standard, CGSize(width: 320, height: 240))
        XCTAssertEqual(largest.width, 320)
        XCTAssertGreaterThan(largest.height, 480)
    }

    // MARK: - Storyboard labels

    /// A label with a storyboard point size grows when the text size changes to the largest size.
    func testStoryboardLabel_WhenTextSizeBecomesLargest_FontGrows() {
        let label = UILabel()
        label.font = UIFont(name: "AvenirNext-Medium", size: 17)
        label.scaleFontWithTextSize()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 200))
        window.addSubview(label)
        window.isHidden = false

        window.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertGreaterThan(label.font.pointSize, 40)
        window.isHidden = true
    }

    // MARK: - Layout at the largest size

    /// The My Books and book detail button row fits the screen width at the largest text size.
    func testBookButtons_AtLargestTextSize_FitPhoneWidth() {
        let provider = StubButtonProvider(types: [.download, .return])
        let row = BookButtonsView(provider: provider, size: .medium)

        XCTAssertLessThanOrEqual(fittingWidth(of: row, at: .accessibility5), phoneContentWidth)
    }

    /// A long button title fits a small phone's width at the largest text size instead of running off the screen.
    func testLongButtonTitle_OnSmallPhoneAtLargestTextSize_FitsWidth() {
        let smallPhoneContentWidth: CGFloat = 288
        let provider = StubButtonProvider(types: [.manageHold])
        let row = BookButtonsView(provider: provider, size: .large)

        let host = UIHostingController(rootView: row.environment(\.dynamicTypeSize, .accessibility5))
        let size = host.sizeThatFits(in: CGSize(width: smallPhoneContentWidth, height: .greatestFiniteMagnitude))
        XCTAssertLessThanOrEqual(size.width, smallPhoneContentWidth)
    }

    /// At the default size the buttons stay side by side on one row.
    func testBookButtons_AtDefaultTextSize_StayOnOneRow() {
        let provider = StubButtonProvider(types: [.download, .return])
        let row = BookButtonsView(provider: provider, size: .medium)

        let size = fittingSize(of: row, at: .large)
        XCTAssertLessThan(size.height, 2 * ButtonSize.medium.height, "buttons stacked at the default size")
    }

    /// A book detail INFORMATION row fits the screen width at the largest text size.
    func testInfoRow_AtLargestTextSize_FitsPhoneWidth() {
        let row = InfoRowLayout {
            Text("DISTRIBUTOR").palaceFont(.caption, weight: .bold)
        } value: {
            Text("Penguin Random House Audio Publishing Group")
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
        }

        XCTAssertLessThanOrEqual(fittingWidth(of: row, at: .accessibility5), phoneContentWidth)
    }

    // MARK: - Helpers

    private func fittingSize(of view: some View, at size: DynamicTypeSize) -> CGSize {
        let host = UIHostingController(rootView: view.environment(\.dynamicTypeSize, size))
        return host.sizeThatFits(in: CGSize(width: phoneContentWidth, height: .greatestFiniteMagnitude))
    }

    private func fittingWidth(of view: some View, at size: DynamicTypeSize) -> CGFloat {
        fittingSize(of: view, at: size).width
    }
}

@MainActor
private final class StubButtonProvider: BookButtonProvider {
    let book = TPPBookMocker.mockBook(title: "A Book", authors: "An Author")
    let buttonTypes: [BookButtonType]

    init(types: [BookButtonType]) {
        buttonTypes = types
    }

    func handleAction(for type: BookButtonType) {}
    func isProcessing(for type: BookButtonType) -> Bool { false }
}
