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
