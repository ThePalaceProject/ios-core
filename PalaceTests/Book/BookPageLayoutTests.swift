//
//  BookPageLayoutTests.swift
//  PalaceTests
//
//  The rule that picks the layout of the book page.
//

import SwiftUI
import UIKit
import XCTest
@testable import Palace

@MainActor
final class BookPageLayoutTests: XCTestCase {

    private var window: UIWindow?

    override func tearDown() {
        window?.isHidden = true
        window = nil
        super.tearDown()
    }

    func testLayout_ForEveryKnownPageWidth() {
        for width: CGFloat in [320, 375, 440, 466, 599] {
            XCTAssertEqual(BookPageLayout.make(width: width, dynamicTypeSize: .large), .upright, "\(width)")
            XCTAssertEqual(BookPageLayout.make(width: width, dynamicTypeSize: .accessibility5), .upright, "\(width)")
        }
        for width: CGFloat in [600, 667, 834, 951, 1210] {
            XCTAssertEqual(BookPageLayout.make(width: width, dynamicTypeSize: .large), .sideBySide, "\(width)")
            XCTAssertEqual(BookPageLayout.make(width: width, dynamicTypeSize: .xxxLarge), .sideBySide, "\(width)")
            XCTAssertEqual(BookPageLayout.make(width: width, dynamicTypeSize: .accessibility1), .stackedSmallCover, "\(width)")
        }
    }

    /// A low page gets a smaller cover, so that the title and the buttons stay in view beside it.
    func testCoverHeight_FollowsTheLayoutAndTheHeightOfThePage() {
        XCTAssertEqual(BookPageLayout.sideBySide.coverHeight(pageHeight: 499), 200)
        XCTAssertEqual(BookPageLayout.sideBySide.coverHeight(pageHeight: 500), 280)
        XCTAssertEqual(BookPageLayout.stackedSmallCover.coverHeight(pageHeight: 1210), 120)
        XCTAssertEqual(BookPageLayout.upright.coverHeight(pageHeight: 375), 280)
    }

    /// A wrong first layout would be seen for a moment each time a patron opens a book.
    /// The bar gets a background once the cover is under it; the small header comes in once the title and
    /// buttons are under it, also when a taller cover beside them is still partly in sight.
    func testWideHeaderPosition_FollowsTheScrolledHeader() {
        let positions: [(coverTop: CGFloat, detailsBottom: CGFloat, expected: WideHeaderPosition)] = [
            (74, 300, .open), (64, 290, .open), (63, 289, .underBar), (-141, 65, .underBar), (-142, 64, .gone)
        ]
        for (coverTop, detailsBottom, expected) in positions {
            XCTAssertEqual(WideHeaderPosition.at(coverTop: coverTop, detailsBottom: detailsBottom, barBottom: 64), expected,
                           "cover top \(coverTop)")
        }
    }

    /// A small cover above the title starts its own height and the space below it higher; a cover beside it, level.
    func testCoverAboveDetails_FollowsTheLayout() {
        let wide = BookPage(size: CGSize(width: 667, height: 375), safeArea: EdgeInsets(), dynamicTypeSize: .large)
        let stacked = BookPage(size: CGSize(width: 667, height: 375), safeArea: EdgeInsets(), dynamicTypeSize: .accessibility5)
        XCTAssertEqual(wide.coverAboveDetails, 0)
        XCTAssertEqual(stacked.coverAboveDetails, stacked.coverHeight + 20)
    }

    func testReader_FromTheFirstFrame_BuildsOnlyTheRightLayout() {
        XCTAssertEqual(layouts(width: 375), [.upright])
        XCTAssertEqual(layouts(width: 667), [.sideBySide])
    }

    /// A bar, a mini player or a notch takes room from the page but must not change its layout.
    func testReader_NearTheLimit_IgnoresTheSafeAreaAndTheHeight() {
        for (width, expected): (CGFloat, BookPageLayout) in [(590, .upright), (600, .sideBySide), (610, .sideBySide)] {
            for insets in [UIEdgeInsets.zero, UIEdgeInsets(top: 50, left: 62, bottom: 0, right: 62),
                           UIEdgeInsets(top: 0, left: 0, bottom: 300, right: 0)] {
                XCTAssertEqual(layouts(width: width, insets: insets), [expected], "\(width) \(insets)")
            }
        }
    }

    /// A window pulled slowly over the limit changes its layout once in each direction.
    func testReader_WhileAWindowCrossesTheLimit_ChangesTheLayoutOnce() {
        let widths = Array(stride(from: CGFloat(590), through: 610, by: 2))

        XCTAssertEqual(layouts(widths: widths), [.upright, .sideBySide])
        XCTAssertEqual(layouts(widths: widths.reversed()), [.sideBySide, .upright])
    }

    // MARK: - Helpers

    private final class Seen { var layouts: [BookPageLayout] = [] }

    private func layouts(width: CGFloat, insets: UIEdgeInsets = .zero) -> [BookPageLayout] {
        layouts(widths: [width], insets: insets)
    }

    /// Each layout that the reader builds, in order, without repeats in a row.
    private func layouts(widths: [CGFloat], insets: UIEdgeInsets = .zero) -> [BookPageLayout] {
        let seen = Seen()
        let controller = UIHostingController(rootView: BookPageReader { page -> Color in
            if seen.layouts.last != page.layout { seen.layouts.append(page.layout) }
            return Color.clear
        })
        controller.additionalSafeAreaInsets = insets
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: widths[0], height: 700))
        self.window = window
        window.rootViewController = controller
        window.isHidden = false
        for width in widths {
            window.frame.size.width = width
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        window.isHidden = true
        return seen.layouts
    }
}
