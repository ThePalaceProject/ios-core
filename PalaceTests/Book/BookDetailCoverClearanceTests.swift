//
//  BookDetailCoverClearanceTests.swift
//  PalaceTests
//
//  The book detail title starts below the cover. The cover is placed under the
//  navigation bar, but the scrolling content starts at the top of the screen,
//  so the title's padding has to follow the cover when the bar is taller.
//

import CoreGraphics
import XCTest
@testable import Palace

final class BookDetailCoverClearanceTests: XCTestCase {

    /// The cover's height and the bottom position the screen computes for it when expanded.
    private let coverHeight: CGFloat = 280
    private let imageBottomPosition: CGFloat = 430

    /// A taller top bar (116 points, a Pro Max on iOS 27) puts the cover's bottom at 446 points:
    /// the title moves down to start 10 points below it instead of under it.
    func testTitleTopPadding_WhenTheTopBarIsTall_StartsTheTitleBelowTheCover() {
        let coverTop: CGFloat = 116 + 50

        let padding = BookDetailView.titleTopPadding(
            imageBottomPosition: imageBottomPosition, coverTopInScreen: coverTop, coverHeight: coverHeight)

        XCTAssertEqual(padding, coverTop + coverHeight + 10)
        XCTAssertGreaterThan(padding, coverTop + coverHeight)
    }

    /// A shorter top bar (an iPhone SE, or a Pro Max on iOS 26) already leaves room under the
    /// cover: the title keeps its position, so those layouts do not move.
    func testTitleTopPadding_WhenTheCoverAlreadyClearsTheTitle_KeepsTheTitleWhereItWas() {
        for topBar: CGFloat in [64, 100] {
            let padding = BookDetailView.titleTopPadding(
                imageBottomPosition: imageBottomPosition, coverTopInScreen: topBar + 50, coverHeight: coverHeight)

            XCTAssertEqual(padding, imageBottomPosition + 10, "top bar \(topBar)")
        }
    }

    /// Before the cover has been laid out its position reads 0, and the title keeps the computed position.
    func testTitleTopPadding_BeforeTheCoverIsMeasured_UsesTheComputedPosition() {
        let padding = BookDetailView.titleTopPadding(
            imageBottomPosition: imageBottomPosition, coverTopInScreen: 0, coverHeight: coverHeight)

        XCTAssertEqual(padding, imageBottomPosition + 10)
    }
}
