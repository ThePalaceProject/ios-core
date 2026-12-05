//
//  LargestTextSizeLayoutTests.swift
//  PalaceTests
//
//  Text grows with the patron's text-size setting, and the main rows still fit
//  a phone screen at the largest accessibility size.
//

import SwiftUI
import XCTest
import PalaceUtilities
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

    // MARK: - Loan lines

    private var dueDate: Date {
        DateComponents(calendar: Calendar(identifier: .gregorian), year: 2026, month: 12, day: 5, hour: 12).date ?? Date()
    }

    /// The My Books due date keeps every wrapped line at the largest size, even
    /// when its container offers less height than the text needs.
    func testMyBooksDueDate_AtLargestTextSize_KeepsFullWrappedHeight() throws {
        let label = "Due \(dueDate.monthDayYearString)"
        let font = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: largestTraits)
        let labelWidth = phoneContentWidth - 16  // the row's trailing padding
        let needed = wrappedHeight(label, font: font, width: labelWidth)
        XCTAssertGreaterThan(needed, font.lineHeight * 1.5, "the due date must need more than one line at this width")

        let squeezed = squeezedHeight(of: NormalBookCell.loanTermsRow(dueDate: dueDate), at: .accessibility5)

        XCTAssertGreaterThanOrEqual(squeezed, needed * 0.9, "the due date is cut to fewer lines than it needs")
    }

    /// At accessibility sizes the time left sits under the due date; at the default size the
    /// row keeps its one-line layout beside the cover, as before the accessibility change.
    func testMyBooksLoanLine_StacksOnlyAtAccessibilitySizes() {
        let row = NormalBookCell.loanTermsRow(dueDate: dueDate)
        let wide = CGSize(width: 4000, height: CGFloat.greatestFiniteMagnitude)
        let labelLine = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: largestTraits).lineHeight

        let stackedHeight = UIHostingController(rootView: row.environment(\.dynamicTypeSize, .accessibility5)).sizeThatFits(in: wide).height
        // The text column beside the cover on a 402-point phone is about 200 points wide.
        let column = CGSize(width: 200, height: 1)
        let defaultHeight = UIHostingController(rootView: row.environment(\.dynamicTypeSize, .large)).sizeThatFits(in: column).height
        let defaultLine = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: defaultTraits).lineHeight

        XCTAssertGreaterThan(stackedHeight, labelLine * 1.8, "time left is not under the due date at the largest size")
        XCTAssertLessThan(defaultHeight, defaultLine * 1.8, "the loan line takes more than one line at the default size")
    }

    /// At the default size the time left is pushed to the trailing edge, so the row spans the full width.
    func testMyBooksLoanLine_AtDefaultTextSize_PutsTimeLeftAtTrailingEdge() {
        let row = NormalBookCell.loanTermsRow(dueDate: dueDate)

        XCTAssertEqual(fittingWidth(of: row, at: .large), phoneContentWidth, accuracy: 0.5)
    }

    /// The borrow sheet's "Borrowed until" line keeps the full label and the full date at the largest size.
    func testBorrowSheetLoanLine_AtLargestTextSize_KeepsFullWrappedHeight() {
        let label = Strings.BookDetailView.borrowedUntil
        let value = dueDate.monthDayYearString
        let row = LoanStatusRow(label: label, value: value)
        let needed = wrappedHeight(label, font: .preferredFont(forTextStyle: .subheadline, compatibleWith: largestTraits), width: phoneContentWidth)
            + wrappedHeight(value, font: .preferredFont(forTextStyle: .body, compatibleWith: largestTraits), width: phoneContentWidth)

        let squeezed = squeezedHeight(of: row, at: .accessibility5)

        XCTAssertGreaterThanOrEqual(squeezed, needed * 0.9, "the loan line is cut to fewer lines than it needs")
    }

    /// Sheet content taller than the screen scrolls at accessibility sizes and keeps its height otherwise.
    func testSheetContent_TallerThanScreen_ScrollsOnlyAtAccessibilitySizes() {
        let content = Color.clear.frame(height: 2000).scrollsAtAccessibilitySizes()
        let offered = CGSize(width: phoneContentWidth, height: 600)

        let largest = UIHostingController(rootView: content.environment(\.dynamicTypeSize, .accessibility5)).sizeThatFits(in: offered)
        let standard = UIHostingController(rootView: content.environment(\.dynamicTypeSize, .large)).sizeThatFits(in: offered)

        XCTAssertLessThanOrEqual(largest.height, offered.height, "content does not scroll at the largest size")
        XCTAssertEqual(standard.height, 2000, accuracy: 0.5, "content scrolls at the default size")
    }

    /// The borrow sheet's "Borrowing…" line takes the height of its text at the largest size,
    /// so it does not draw over the next row.
    func testBorrowingProgressRow_AtLargestTextSize_TakesTheHeightOfItsText() {
        let font = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: largestTraits)
        let needed = wrappedHeight(Strings.BookDetailView.borrowingInProgress, font: font, width: phoneContentWidth)

        let squeezed = squeezedHeight(of: BorrowingProgressRow(), at: .accessibility5)

        XCTAssertGreaterThanOrEqual(squeezed, needed * 0.9, "the Borrowing line is shorter than its text")
    }

    /// At the default size the "Borrowing…" line keeps the 6-point slot shared with the other progress cues.
    func testBorrowingProgressRow_AtDefaultTextSize_KeepsTheProgressSlotHeight() {
        XCTAssertEqual(fittingSize(of: BorrowingProgressRow(), at: .large).height, 6, accuracy: 0.5)
    }

    /// The borrow sheet opens at full height at accessibility sizes and keeps its usual heights otherwise.
    func testBorrowSheetDetents_AtAccessibilitySizes_AreFullHeight() {
        typealias Sheet = HalfSheetView<BookCellModel>
        XCTAssertEqual(Sheet.detents(isManagingHold: false, isIpad: false, dynamicTypeSize: .accessibility5), [.large])
        XCTAssertEqual(Sheet.detents(isManagingHold: true, isIpad: false, dynamicTypeSize: .accessibility1), [.large])
        XCTAssertEqual(Sheet.detents(isManagingHold: false, isIpad: false, dynamicTypeSize: .large), [.medium])
        XCTAssertEqual(Sheet.detents(isManagingHold: false, isIpad: true, dynamicTypeSize: .xxxLarge), [.height(540)])
        XCTAssertEqual(Sheet.detents(isManagingHold: true, isIpad: false, dynamicTypeSize: .large), [.medium, .large])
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

    /// The height the view takes when its container offers only one point of height.
    private func squeezedHeight(of view: some View, at size: DynamicTypeSize) -> CGFloat {
        let host = UIHostingController(rootView: view.environment(\.dynamicTypeSize, size))
        return host.sizeThatFits(in: CGSize(width: phoneContentWidth, height: 1)).height
    }

    private func wrappedHeight(_ text: String, font: UIFont, width: CGFloat) -> CGFloat {
        let bounds = (text as NSString).boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font],
            context: nil
        )
        return ceil(bounds.height)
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
