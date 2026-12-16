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

    /// Sheet content taller than the sheet scrolls at every text size. A small phone's
    /// medium sheet is shorter than the content even at the default size.
    func testSheetContent_TallerThanSheet_ScrollsAtEveryTextSize() {
        let content = Color.clear.frame(height: 2000).scrollsWhenTallerThanSheet()
        let offered = CGSize(width: phoneContentWidth, height: 600)

        for size in [DynamicTypeSize.large, .xxxLarge, .accessibility5] {
            let fitted = UIHostingController(rootView: content.environment(\.dynamicTypeSize, size)).sizeThatFits(in: offered)
            XCTAssertLessThanOrEqual(fitted.height, offered.height, "content does not scroll at \(size)")
        }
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

    /// The borrow sheet opens at full height at accessibility sizes and keeps its usual heights
    /// otherwise; below accessibility sizes its content scrolls when it is taller than the sheet.
    func testBorrowSheetDetents_AtAccessibilitySizes_AreFullHeight() {
        typealias Sheet = HalfSheetView<BookCellModel>
        XCTAssertEqual(Sheet.detents(isManagingHold: false, isIpad: false, dynamicTypeSize: .accessibility5), [.large])
        XCTAssertEqual(Sheet.detents(isManagingHold: true, isIpad: false, dynamicTypeSize: .accessibility1), [.large])
        XCTAssertEqual(Sheet.detents(isManagingHold: false, isIpad: false, dynamicTypeSize: .large), [.medium])
        XCTAssertEqual(Sheet.detents(isManagingHold: false, isIpad: true, dynamicTypeSize: .xxxLarge), [.height(540)])
        XCTAssertEqual(Sheet.detents(isManagingHold: true, isIpad: false, dynamicTypeSize: .large), [.medium, .large])
    }

    /// Content that its usual sheet would cut off sets the sheet's height below accessibility
    /// sizes; a hold's sheet can still be pulled up to full height.
    func testBorrowSheetDetents_WhenContentIsTallerThanTheSheet_FitTheContent() {
        typealias Sheet = HalfSheetView<BookCellModel>
        XCTAssertEqual(Sheet.detents(isManagingHold: false, isIpad: false, dynamicTypeSize: .large, tallContentHeight: 442), [.height(442)])
        XCTAssertEqual(Sheet.detents(isManagingHold: false, isIpad: true, dynamicTypeSize: .xxxLarge, tallContentHeight: 600), [.height(600)])
        XCTAssertEqual(Sheet.detents(isManagingHold: true, isIpad: false, dynamicTypeSize: .large, tallContentHeight: 442), [.height(442), .large])
        XCTAssertEqual(Sheet.detents(isManagingHold: false, isIpad: false, dynamicTypeSize: .accessibility1, tallContentHeight: 900), [.large])
    }

    // MARK: - Book detail headings and collapsed header

    /// At the largest size a heading word wider than its column, English or a longer
    /// German one, wraps onto a second line instead of ending in an ellipsis.
    func testSectionHeading_AtLargestTextSize_WrapsAWordWiderThanItsColumn() {
        let font = UIFont.preferredFont(forTextStyle: .headline, compatibleWith: largestTraits)
        for title in ["Information", "Beschreibung"] {
            let wordWidth = (title.uppercased() as NSString).size(withAttributes: [.font: font]).width
            for column: CGFloat in [342, 250, 210] {
                XCTAssertGreaterThan(wordWidth, column, "\(title) fits a \(column)-point column, so this proves nothing")
                let host = UIHostingController(rootView: BookDetailSectionHeading(title: title)
                    .environment(\.dynamicTypeSize, .accessibility5))

                let size = host.sizeThatFits(in: CGSize(width: column, height: .greatestFiniteMagnitude))

                XCTAssertGreaterThanOrEqual(size.height, font.lineHeight * 1.8, "\(title) keeps one line in a \(column)-point column")
                XCTAssertLessThanOrEqual(size.width, column, "\(title) is wider than a \(column)-point column")
            }
        }
    }

    /// At the largest size the heading keeps the full headline size in wide and narrow
    /// columns rather than shrinking to fit.
    func testSectionHeading_AtLargestTextSize_KeepsFullSize() throws {
        let capHeight = UIFont.preferredFont(forTextStyle: .headline, compatibleWith: largestTraits).capHeight
        let defaultInk = try headingInk(at: .large)
        for column: CGFloat in [342, 250, 210] {
            let ink = try headingInk(at: .accessibility5, columnWidth: column)

            XCTAssertGreaterThanOrEqual(ink.height, capHeight - 2, "the heading is smaller than the largest headline in a \(column)-point column")
            XCTAssertGreaterThan(ink.height, defaultInk.height * 1.5)
            XCTAssertLessThanOrEqual(ink.width, column, "the heading is wider than its \(column)-point column")
        }
    }

    /// With Bold Text on, the heading draws in a heavier weight, as SwiftUI text does.
    func testSectionHeading_WithBoldText_IsWider() {
        func width(_ weight: LegibilityWeight) -> CGFloat {
            let host = UIHostingController(rootView: BookDetailSectionHeading(title: "Information")
                .environment(\.legibilityWeight, weight))
            return host.sizeThatFits(in: CGSize(width: CGFloat(1000), height: CGFloat.greatestFiniteMagnitude)).width
        }

        XCTAssertGreaterThan(width(.bold), width(.regular), "Bold Text does not reach the heading")
    }

    /// At the default size the heading keeps the full headline size.
    func testSectionHeading_AtDefaultTextSize_KeepsHeadlineSize() throws {
        let ink = try headingInk(at: .large)
        let capHeight = UIFont.preferredFont(forTextStyle: .headline, compatibleWith: defaultTraits).capHeight

        XCTAssertEqual(ink.height, capHeight, accuracy: 2)
        XCTAssertGreaterThan(ink.lastColumnHeight, ink.height * 0.6)
    }

    /// The collapsed header is as tall as its title, author and buttons at the largest
    /// size, so its background covers them.
    func testCollapsedHeader_AtLargestTextSize_TakesTheHeightOfItsContent() {
        let buttons = BookButtonsView(provider: StubButtonProvider(types: [.return]), size: .small)
        let buttonsBottomPadding: CGFloat = 16, topPadding: CGFloat = 20

        let height = collapsedHeaderHeight(of: collapsedHeader(), at: .accessibility5)

        XCTAssertGreaterThanOrEqual(height, topPadding + collapsedHeaderHeight(of: buttons, at: .accessibility5) - buttonsBottomPadding,
                                    "the Return button runs past the header")
    }

    /// The title and author both count toward the header height at the largest size,
    /// even when the screen offers the header less height than it needs.
    func testCollapsedHeader_AtLargestTextSize_CoversTitleAndAuthor() {
        let titleLine = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: largestTraits).lineHeight
        let authorLine = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: largestTraits).lineHeight
        let verticalPadding: CGFloat = 30

        let oneLineTitle = CollapsedBookHeaderLayout(title: "Emma", authors: "An Author", foreground: .black) { EmptyView() }

        let height = collapsedHeaderHeight(of: oneLineTitle, at: .accessibility5, offeredHeight: 1)

        XCTAssertGreaterThanOrEqual(height, titleLine + authorLine + verticalPadding, "the text is taller than the header")
    }

    /// A long title keeps one line in the collapsed header at accessibility sizes and two at
    /// the default size, so the header does not fill the screen.
    func testCollapsedHeader_WithLongTitle_KeepsOneLineAtAccessibilitySizesAndTwoAtDefault() {
        let longTitle = "Advanced Accessibility Tests: Extended Descriptions"
        let long = CollapsedBookHeaderLayout(title: longTitle, authors: "The DAISY Consortium and Friends", foreground: .black) { EmptyView() }
        let short = CollapsedBookHeaderLayout(title: "Emma", authors: "Jane Austen", foreground: .black) { EmptyView() }
        let column: CGFloat = 200
        let titleLine = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: defaultTraits).lineHeight
        let authorLine = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: defaultTraits).lineHeight
        let paddingAndSpacing: CGFloat = 30 + 10

        XCTAssertEqual(collapsedHeaderHeight(of: long, at: .accessibility5, width: column),
                       collapsedHeaderHeight(of: short, at: .accessibility5, width: column), accuracy: 0.5)
        let defaultHeight = collapsedHeaderHeight(of: long, at: .large, width: column)
        XCTAssertGreaterThan(defaultHeight, 30 + 2 * titleLine + authorLine, "a long title keeps fewer than two lines")
        XCTAssertLessThan(defaultHeight, 2 * titleLine + authorLine + paddingAndSpacing, "a long title or author takes more lines")
    }

    /// A missing or empty author takes no line in the collapsed header at the largest size.
    func testCollapsedHeader_AtLargestTextSize_WithoutAuthor_TakesOnlyTheTitleLine() {
        func header(_ authors: String?) -> some View {
            CollapsedBookHeaderLayout(title: "Emma", authors: authors, foreground: .black) { EmptyView() }
        }
        let withAuthor = collapsedHeaderHeight(of: header("Jane Austen"), at: .accessibility5)

        XCTAssertLessThan(collapsedHeaderHeight(of: header(nil), at: .accessibility5), withAuthor)
        XCTAssertEqual(collapsedHeaderHeight(of: header(""), at: .accessibility5),
                       collapsedHeaderHeight(of: header(nil), at: .accessibility5), accuracy: 0.5)
    }

    /// At the default size the collapsed header keeps its 80-point design height,
    /// with or without buttons beside the text.
    func testCollapsedHeader_AtDefaultTextSize_Keeps80PointHeight() {
        XCTAssertEqual(collapsedHeaderHeight(of: collapsedHeader(), at: .large), 80, accuracy: 0.5)
        XCTAssertEqual(collapsedHeaderHeight(of: collapsedHeader(withButtons: false), at: .large), 80, accuracy: 0.5)
    }

    /// The buttons keep clear space above the collapsed header's bottom edge on small and large
    /// phones, with one or two buttons, short and long titles, at the default and largest sizes.
    func testCollapsedHeader_LeavesSpaceBelowItsButtons() throws {
        for width: CGFloat in [375, 440] {
            for size in [DynamicTypeSize.large, .accessibility5] {
                for types in [[BookButtonType.return], [.listen, .return]] {
                    for title in ["Emma", "Advanced Accessibility Tests: Extended Descriptions"] {
                        let header = CollapsedBookHeaderLayout(title: title, authors: "An Author", foreground: .clear) {
                            BookButtonsView(provider: StubButtonProvider(types: types), backgroundColor: .white, size: .small)
                        }
                        let space = try spaceBelowInk(of: header, width: width, at: size)

                        XCTAssertGreaterThanOrEqual(space, 9, "\(types.count) button(s), \(title), \(width) wide, \(size)")
                        XCTAssertLessThanOrEqual(space, 12, "a gap shows below \(types.count) button(s), \(title), \(width) wide, \(size)")
                    }
                }
            }
        }
    }

    /// The header background grows to the collapsed header's height only while that header shows.
    func testHeaderBackgroundHeight_CoversTheCollapsedHeaderOnlyWhileItShows() {
        XCTAssertEqual(BookDetailView.headerBackgroundHeight(headerHeight: 80, collapsedHeaderHeight: 190, isCollapsed: true, keepsTitleInPlace: false), 190)
        XCTAssertEqual(BookDetailView.headerBackgroundHeight(headerHeight: 110, collapsedHeaderHeight: 80, isCollapsed: true, keepsTitleInPlace: false), 110)
        XCTAssertEqual(BookDetailView.headerBackgroundHeight(headerHeight: 225, collapsedHeaderHeight: 190, isCollapsed: false, keepsTitleInPlace: false), 225)
        XCTAssertEqual(BookDetailView.headerBackgroundHeight(headerHeight: 80, collapsedHeaderHeight: 190, isCollapsed: false, keepsTitleInPlace: false), 80)
        // VoiceOver keeps the title block in the page: open as before, closed once collapsed.
        XCTAssertEqual(BookDetailView.headerBackgroundHeight(headerHeight: 225, collapsedHeaderHeight: 190, isCollapsed: false, keepsTitleInPlace: true), 225)
        XCTAssertEqual(BookDetailView.headerBackgroundHeight(headerHeight: 80, collapsedHeaderHeight: 190, isCollapsed: true, keepsTitleInPlace: true), 0)
    }

    // MARK: - Helpers

    /// Width of an iPhone 16 Pro screen, which the collapsed header spans.
    private let phoneScreenWidth: CGFloat = 402

    private func collapsedHeader(withButtons: Bool = true) -> some View {
        CollapsedBookHeaderLayout(title: "The Long Book Title", authors: "An Author", foreground: .black) {
            if withButtons {
                BookButtonsView(provider: StubButtonProvider(types: [.return]), size: .small)
            }
        }
    }

    private func collapsedHeaderHeight(
        of view: some View, at size: DynamicTypeSize, width: CGFloat? = nil, offeredHeight: CGFloat = .greatestFiniteMagnitude
    ) -> CGFloat {
        let host = UIHostingController(rootView: view.environment(\.dynamicTypeSize, size))
        return host.sizeThatFits(in: CGSize(width: width ?? phoneScreenWidth, height: offeredHeight)).height
    }

    /// The book detail's text column on a 402-point phone, after its 30-point margins.
    private let headingColumnWidth: CGFloat = 342

    /// Ink of the INFORMATION heading drawn black on white above its divider, laid out as on
    /// the book detail screen (a stack in a scroll view on a 402-point window, by default
    /// with 30-point margins): its overall height and width, and the height of its last ink column.
    private func headingInk(
        at size: DynamicTypeSize, columnWidth: CGFloat? = nil
    ) throws -> (height: CGFloat, width: CGFloat, lastColumnHeight: CGFloat) {
        let column = columnWidth ?? headingColumnWidth
        let screen = ScrollView {
            VStack {
                VStack(spacing: 20) {
                    VStack(alignment: .leading, spacing: 5) {
                        BookDetailSectionHeading(title: "Information")
                        Divider()
                    }
                }
            }
            .padding(.horizontal, (phoneScreenWidth - column) / 2)
        }
        .foregroundStyle(Color.black)
        .background(Color.white)
        .environment(\.dynamicTypeSize, size)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: phoneScreenWidth, height: 300))
        defer { window.isHidden = true }
        let host = UIHostingController(rootView: screen)
        window.rootViewController = host
        window.isHidden = false
        host.view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let rendered = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { context in
            UIColor.white.setFill()
            context.fill(window.bounds)
            host.view.layer.render(in: context.cgContext)
        }
        let (width, height, isInk) = try inkMap(of: rendered)
        func inkRows(inColumns columns: ClosedRange<Int>) -> (Int, Int)? {
            var top = Int.max, bottom = Int.min
            for x in columns { for y in 0..<height where isInk(x, y) { top = min(top, y); bottom = max(bottom, y) } }
            return top <= bottom ? (top, bottom) : nil
        }
        let inkColumns = (0..<width).filter { x in (0..<height).contains { isInk(x, $0) } }
        let lastColumn = try XCTUnwrap(inkColumns.last, "the heading drew no ink")
        let all = try XCTUnwrap(inkRows(inColumns: 0...(width - 1)))
        let last = try XCTUnwrap(inkRows(inColumns: max(0, lastColumn - 2)...lastColumn))
        let firstColumn = try XCTUnwrap(inkColumns.first)
        return (CGFloat(all.1 - all.0 + 1), CGFloat(lastColumn - firstColumn + 1), CGFloat(last.1 - last.0 + 1))
    }

    /// The size of a black-on-white drawing at one pixel per point, and whether a pixel is dark.
    private func inkMap(of drawing: UIImage) throws -> (width: Int, height: Int, isInk: (_ x: Int, _ y: Int) -> Bool) {
        let image = try XCTUnwrap(drawing.cgImage)
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = try XCTUnwrap(CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let drawn = pixels
        return (width, height, { x, y in drawn[(y * width + x) * 4] < 128 })
    }

    /// The space between the lowest dark pixel `view` draws and its own bottom edge, for a
    /// view that takes the height of its content.
    private func spaceBelowInk(of view: some View, width: CGFloat, at size: DynamicTypeSize) throws -> CGFloat {
        let host = UIHostingController(rootView: view.environment(\.dynamicTypeSize, size))
        host.safeAreaRegions = []
        let viewHeight = host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: viewHeight.rounded(.up)))
        defer { window.isHidden = true }
        host.view.backgroundColor = .white
        window.rootViewController = host
        window.isHidden = false
        host.view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let drawing = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { host.view.layer.render(in: $0.cgContext) }
        let (columns, rows, isInk) = try inkMap(of: drawing)
        let lowest = try XCTUnwrap((0..<rows).last { y in (0..<columns).contains { isInk($0, y) } }, "the view drew no ink")
        return CGFloat(rows - 1 - lowest)
    }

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
