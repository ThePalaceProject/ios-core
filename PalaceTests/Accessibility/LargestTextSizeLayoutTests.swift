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
@testable import PalaceUIKit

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

        XCTAssertGreaterThan(fontSizeAtLargestTextSize(of: label, in: label), 40)
    }

    /// The reader's contents rows, bookmark rows and empty-bookmarks message come from a
    /// storyboard with fixed sizes, and each grows at the largest text size.
    func testReaderPositionsLabels_AtLargestTextSize_Grow() throws {
        let vc = TPPReaderPositionsVC.newInstance()
        vc.loadViewIfNeeded()
        let tocCell = try XCTUnwrap(vc.tableView.dequeueReusableCell(withIdentifier: "contentCell") as? TPPReaderTOCCell)
        let bookmarkCell = try XCTUnwrap(vc.tableView.dequeueReusableCell(withIdentifier: "bookmarkCell") as? TPPReaderBookmarkCell)

        XCTAssertGreaterThan(fontSizeAtLargestTextSize(of: try XCTUnwrap(tocCell.titleLabel), in: tocCell), 40)
        XCTAssertGreaterThan(fontSizeAtLargestTextSize(of: try XCTUnwrap(bookmarkCell.chapterLabel), in: bookmarkCell), 40)
        XCTAssertGreaterThan(fontSizeAtLargestTextSize(of: try XCTUnwrap(vc.noBookmarksLabel), in: vc.view), 40)
    }

    // MARK: - SwiftUI Palace text styles

    /// A Palace text style without a design size starts from the default-size system size,
    /// so `relativeTo:` scales it once, not twice, when the patron's text size is large.
    func testPalaceTextStyle_WhenCurrentTextSizeIsLargest_StartsFromDefaultSize() {
        let defaultCaption = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: defaultTraits).pointSize
        var sizeWhileLargest: CGFloat = 0

        largestTraits.performAsCurrent {
            sizeWhileLargest = PalaceFontModifier.designSize(for: .caption)
        }

        XCTAssertEqual(sizeWhileLargest, defaultCaption, accuracy: 0.01)
    }

    // MARK: - Layout at the largest size

    /// The My Books and book detail button row fits the screen width at the largest text size.
    func testBookButtons_AtLargestTextSize_FitPhoneWidth() {
        let provider = StubButtonProvider(types: [.download, .return])
        let row = BookButtonsView(provider: provider, size: .medium)

        XCTAssertLessThanOrEqual(fittingWidth(of: row, at: .accessibility5), phoneContentWidth)
    }

    /// A button title shrinks to fit the narrow button column of the compact book detail header at AX5.
    func testButtonTitle_InCompactHeaderColumnAtLargestTextSize_FitsWidth() {
        let headerColumnWidth: CGFloat = 160
        let provider = StubButtonProvider(types: [.download])
        let row = BookButtonsView(provider: provider, size: .small)

        let host = UIHostingController(rootView: row.environment(\.dynamicTypeSize, .accessibility5))
        let size = host.sizeThatFits(in: CGSize(width: headerColumnWidth, height: .greatestFiniteMagnitude))
        XCTAssertLessThanOrEqual(size.width, headerColumnWidth)
    }

    /// At the default size the buttons stay side by side on one row.
    func testBookButtons_AtDefaultTextSize_StayOnOneRow() {
        let provider = StubButtonProvider(types: [.download, .return])
        let row = BookButtonsView(provider: provider, size: .medium)

        let size = fittingSize(of: row, at: .large)
        XCTAssertLessThan(size.height, 2 * ButtonSize.medium.height, "buttons stacked at the default size")
    }

    /// The My Books row puts the cover above the text only at accessibility text sizes.
    func testMyBooksRow_StacksCoverAboveText_OnlyAtAccessibilitySizes() {
        XCTAssertFalse(NormalBookCell.stacksCoverAboveText(at: .large))
        XCTAssertFalse(NormalBookCell.stacksCoverAboveText(at: .xxxLarge))
        XCTAssertTrue(NormalBookCell.stacksCoverAboveText(at: .accessibility1))
        XCTAssertTrue(NormalBookCell.stacksCoverAboveText(at: .accessibility5))
    }

    /// An INFORMATION row keeps the label beside the value at the default size and stacks them at accessibility sizes.
    func testInfoRow_AtDefaultTextSize_KeepsLabelBesideValue() {
        let row = InfoRowLayout {
            Text("FORMAT").palaceFont(.caption, weight: .bold)
        } value: {
            Text("ePub").font(.subheadline)
        }

        let besideHeight = fittingSize(of: row, at: .large).height
        let stackedHeight = fittingSize(of: row, at: .accessibility1).height
        XCTAssertLessThan(besideHeight, 30, "label and value are not on one line")
        XCTAssertGreaterThan(stackedHeight, besideHeight * 2)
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

    /// The label's font size after its window's text size changes to the largest size.
    private func fontSizeAtLargestTextSize(of label: UILabel, in view: UIView) -> CGFloat {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 400))
        defer { window.isHidden = true }
        window.addSubview(view)
        window.isHidden = false
        window.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        window.layoutIfNeeded()
        view.layoutIfNeeded()
        return label.font.pointSize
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
