//
//  BookDetailCollapsedHeaderAccessibilityTests.swift
//  PalaceTests
//
//  Book detail shows its action buttons twice: in the expanded title block and in the
//  collapsed header. Only the visible copy may be a VoiceOver stop, or VoiceOver
//  moves between the two and loops.
//

import SwiftUI
import UIKit
import XCTest
@testable import Palace
import PalaceBookModel

@MainActor
final class BookDetailCollapsedHeaderAccessibilityTests: XCTestCase {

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

    /// At the largest size VoiceOver reaches one Borrow button at rest and one after the
    /// header collapses: the copy that is faded out leaves the tree with its title block.
    func testBookDetail_AtLargestTextSize_OffersOneBorrowButtonAtRestAndCollapsed() throws {
        let root = NavigationStack { BookDetailView(book: TPPBookMocker.snapshotEPUB()) }
            .environment(\.appContainer, makeTestAppContainer())
            .environment(\.dynamicTypeSize, .accessibility5)
        let host = AccessibilityAuditHost(UIHostingController(rootView: root))
        self.host = host
        // The expanded title block sits below this line and the collapsed header above it.
        let headerBottom: CGFloat = 200
        awaitCondition { self.borrowButtons(in: host).contains { $0.frame.minY >= headerBottom } }
        let atRest = borrowButtons(in: host)
        let scrollView = try XCTUnwrap(firstScrollView(in: host.window))

        for offset in stride(from: CGFloat(100), through: 1200, by: 100) {
            scrollView.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
            host.settle(0.1)
        }
        awaitCondition { self.borrowButtons(in: host).contains { (0..<headerBottom).contains($0.frame.minY) } }
        let collapsed = borrowButtons(in: host)

        XCTAssertEqual(atRest.count, 1, "Borrow buttons in the tree at rest: \(atRest.map(\.frame))")
        XCTAssertEqual(collapsed.count, 1, "Borrow buttons in the tree once collapsed: \(collapsed.map(\.frame))")
        XCTAssertEqual(collapsed.first.map { (0..<headerBottom).contains($0.frame.minY) }, true,
                       "the Borrow button left is not the collapsed header's: \(collapsed.map(\.frame))")
    }

    /// With VoiceOver off the title block fades out when the header collapses, and the small header's title
    /// takes its place. Only VoiceOver keeps the block in the page.
    func testBookDetail_WithVoiceOverOff_TheSmallHeaderReplacesTheTitle() throws {
        XCTAssertFalse(UIAccessibility.isVoiceOverRunning, "turn VoiceOver off in this simulator")
        let book = TPPBookMocker.snapshotEPUB()
        let root = NavigationStack { BookDetailView(book: book) }
            .environment(\.appContainer, makeTestAppContainer())
        let host = AccessibilityAuditHost(UIHostingController(rootView: root), size: CGSize(width: 375, height: 667))
        self.host = host
        let titleTops = { AccessibilityTraversalAudit.traverse(host.window).filter { $0.label == book.title }.map(\.frame.minY) }
        let headerBottom: CGFloat = 200
        awaitCondition { titleTops().contains { $0 >= headerBottom } }
        let atRest = titleTops()
        let scrollView = try XCTUnwrap(firstScrollView(in: host.window))
        let top = scrollView.contentOffset.y

        scroll(scrollView, through: [40, 80, 120, 160].map { top + $0 }, host)
        awaitCondition { titleTops().contains { (0..<headerBottom).contains($0) } }

        XCTAssertEqual(atRest.map { $0 >= headerBottom }, [true], "titles at rest: \(atRest)")
        XCTAssertEqual(titleTops().map { (0..<headerBottom).contains($0) }, [true], "titles once collapsed: \(titleTops())")
    }

    /// Back at the top the open header returns, also when the scroll stops there without a pull
    /// past the top. Otherwise the collapsed header stays over the cover.
    func testBookDetail_ScrolledBackToTheTop_OpensTheHeaderForAnyPull() throws {
        let root = NavigationStack { BookDetailView(book: TPPBookMocker.snapshotEPUB()) }
            .environment(\.appContainer, makeTestAppContainer())
        let host = AccessibilityAuditHost(UIHostingController(rootView: root), size: CGSize(width: 375, height: 667))
        self.host = host
        let headerBottom: CGFloat = 200
        awaitCondition { self.borrowButtons(in: host).contains { $0.frame.minY >= headerBottom } }
        let scrollView = try XCTUnwrap(firstScrollView(in: host.window))
        let top = scrollView.contentOffset.y

        for pull in [CGFloat(0), 10, 40, 120] {
            scroll(scrollView, through: [60, 120, 180, 240].map { top + $0 }, host)
            awaitCondition { self.borrowButtons(in: host).contains { (0..<headerBottom).contains($0.frame.minY) } }

            scroll(scrollView, through: [180, 120, 60, 0, -pull, -pull / 2, 0].map { top + $0 }, host)
            awaitCondition { self.borrowButtons(in: host).allSatisfy { $0.frame.minY >= headerBottom } }

            let buttons = borrowButtons(in: host)
            XCTAssertEqual(buttons.map { $0.frame.minY >= headerBottom }, [true],
                           "Borrow buttons after a pull of \(pull): \(buttons.map(\.frame))")
        }
    }

    private func scroll(_ scrollView: UIScrollView, through offsets: [CGFloat], _ host: AccessibilityAuditHost) {
        for offset in offsets {
            scrollView.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
            host.settle(0.1)
        }
    }

    private func borrowButtons(in host: AccessibilityAuditHost) -> [AXAuditElement] {
        AccessibilityTraversalAudit.traverse(host.window).filter { $0.label == Strings.BookButton.borrow }
    }

    private func firstScrollView(in view: UIView) -> UIScrollView? {
        for subview in view.subviews {
            if let match = subview as? UIScrollView ?? firstScrollView(in: subview) { return match }
        }
        return nil
    }
}
