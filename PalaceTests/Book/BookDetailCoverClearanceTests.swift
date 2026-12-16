//
//  BookDetailCoverClearanceTests.swift
//  PalaceTests
//
//  The book detail title starts below the cover. The cover is placed under the
//  navigation bar, but the scrolling content starts at the top of the screen,
//  so the title's padding has to follow the cover when the bar is taller.
//

import SwiftUI
import UIKit
import XCTest
@testable import Palace
import PalaceBookModel

@MainActor
final class BookDetailCoverClearanceTests: XCTestCase {

    private var host: AccessibilityAuditHost?

    override class func tearDown() {
        MainActor.assumeIsolated { AccessibilityRuntime.restore() }
        super.tearDown()
    }

    override func tearDown() {
        host?.tearDown()
        host = nil
        super.tearDown()
    }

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

    /// A turned iPad keeps its scroll position, so the cover of an open header would lie on the title.
    func testStartsCollapsed_WhenTheStackedLayoutOpensScrolled_IsTrue() {
        XCTAssertTrue(BookDetailView.startsCollapsed(isFullSize: false, contentTop: -60))
    }

    func testStartsCollapsed_WhenTheStackedLayoutOpensAtTheTop_KeepsTheHeaderOpen() {
        XCTAssertFalse(BookDetailView.startsCollapsed(isFullSize: false, contentTop: 0))
    }

    /// A scroll can come to rest a fraction of a point short of the top.
    func testIsAtTop_AllowsARoundingErrorButNoScrolledPoint() {
        XCTAssertTrue(BookDetailView.isAtTop(-0.5))
        XCTAssertFalse(BookDetailView.isAtTop(-1))
    }

    /// The side-by-side header scrolls with the page and has no collapsed form.
    func testStartsCollapsed_WhenTheSideBySideLayoutOpensScrolled_KeepsTheHeaderOpen() {
        XCTAssertFalse(BookDetailView.startsCollapsed(isFullSize: true, contentTop: -60))
    }

    /// The screen itself, under a top bar tall enough to push the cover past the fixed title
    /// offset: the title still starts below the cover, so the cover never covers it.
    func testBookDetail_UnderATallTopBar_StartsTheTitleBelowTheCover() throws {
        let book = TPPBookMocker.snapshotEPUB()
        let root = NavigationStack { BookDetailView(book: book) }
            .environment(\.appContainer, makeTestAppContainer())
        let controller = UIHostingController(rootView: root)
        controller.additionalSafeAreaInsets.top = 100
        let host = AccessibilityAuditHost(controller)
        self.host = host
        host.settle(0.6)

        let coverBottom = controller.view.safeAreaInsets.top + 50 + BookDetailView.expandedCoverHeight
        XCTAssertGreaterThan(coverBottom, 440, "the top bar is not tall enough for the cover to reach the fixed title offset")
        let titles = AccessibilityTraversalAudit.traverse(host.window).filter { $0.label == book.title }
        let expandedTitle = try XCTUnwrap(titles.max { $0.frame.minY < $1.frame.minY }, "no title in the tree")

        XCTAssertGreaterThanOrEqual(expandedTitle.frame.minY, coverBottom,
                                    "the title starts at \(expandedTitle.frame.minY), above the cover's bottom at \(coverBottom)")
    }
}
