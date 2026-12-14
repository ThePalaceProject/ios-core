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

    /// The bottom position the screen computes for the cover, as `updateImageBottomPosition` does.
    private func imageBottomPosition(scale: CGFloat) -> CGFloat {
        80 + max(280 * scale, 80) + 70
    }

    /// A taller top bar (116 points, a Pro Max on iOS 27) puts the cover's bottom at 446 points:
    /// the title moves down to start 10 points below it instead of under it.
    func testTitleTopPadding_WhenTheTopBarIsTall_StartsTheTitleBelowTheCover() {
        let padding = BookDetailView.titleTopPadding(
            imageBottomPosition: imageBottomPosition(scale: 1), coverTopInScreen: 116 + 50, imageScale: 1)

        XCTAssertEqual(padding, 456)
    }

    /// A shorter top bar (an iPhone SE, or a Pro Max on iOS 26) already leaves room under the
    /// cover: the title keeps its position, so those layouts do not move.
    func testTitleTopPadding_WhenTheCoverAlreadyClearsTheTitle_KeepsTheTitleWhereItWas() {
        for topBar: CGFloat in [64, 100] {
            let padding = BookDetailView.titleTopPadding(
                imageBottomPosition: imageBottomPosition(scale: 1), coverTopInScreen: topBar + 50, imageScale: 1)

            XCTAssertEqual(padding, 440, "top bar \(topBar)")
        }
    }

    /// While the header collapses the cover shrinks from a fixed top, so the title keeps
    /// moving up with it; with a short top bar it follows the old position at every scale.
    func testTitleTopPadding_WhileTheHeaderCollapses_FollowsTheShrinkingCover() {
        for topBar: CGFloat in [64, 100] {
            let padding = BookDetailView.titleTopPadding(
                imageBottomPosition: imageBottomPosition(scale: 0.5), coverTopInScreen: topBar + 50, imageScale: 0.5)

            XCTAssertEqual(padding, 300, "top bar \(topBar)")
        }

        let tallBarPadding = BookDetailView.titleTopPadding(
            imageBottomPosition: imageBottomPosition(scale: 0.5), coverTopInScreen: 116 + 50, imageScale: 0.5)
        XCTAssertEqual(tallBarPadding, 316)
    }

    /// Before the cover has been laid out its position reads 0, and the title keeps the computed position.
    func testTitleTopPadding_BeforeTheCoverIsMeasured_UsesTheComputedPosition() {
        let padding = BookDetailView.titleTopPadding(
            imageBottomPosition: imageBottomPosition(scale: 1), coverTopInScreen: 0, imageScale: 1)

        XCTAssertEqual(padding, 440)
    }
}
