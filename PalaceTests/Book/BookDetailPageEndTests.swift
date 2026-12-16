//
//  BookDetailPageEndTests.swift
//  PalaceTests
//
//  The end of a book page scrolls clear of what is drawn over it: the tab bar
//  or home indicator, and the audiobook sample bar while a sample plays.
//

import SwiftUI
import UIKit
import XCTest
@testable import Palace
import PalaceBookModel
import PalaceCatalog

@MainActor
final class BookDetailPageEndTests: XCTestCase {

    private var host: AccessibilityAuditHost?
    private var container: AppContainer!
    private var book: TPPBook!
    /// Kept until `tearDown`. On iOS 18 the Swift runtime aborts in an `isolated deinit`
    /// that runs inside an XCTest wait, because XCTest sets a task-local value there.
    private var samplePlayer: AudiobookSamplePlayer?
    private let phone = CGSize(width: 375, height: 667)

    override class func tearDown() {
        MainActor.assumeIsolated { AccessibilityRuntime.restore() }
        super.tearDown()
    }

    override func setUp() async throws {
        try await super.setUp()
        container = makeTestAppContainer()
        book = TPPBookMocker.snapshotAudiobook()
        // A file that is not there: the bar opens and no request leaves the test.
        book.previewLink = TPPOPDSAcquisition(
            relation: .sample, type: "audio/mpeg",
            hrefURL: URL(fileURLWithPath: "/nonexistent/sample.mp3"),
            indirectAcquisitions: [], availability: TPPOPDSAcquisitionAvailabilityUnlimited()
        )
    }

    override func tearDown() async throws {
        container.samplePreviewManager.close()
        host?.tearDown()
        host = nil
        samplePlayer = nil
        container = nil
        book = nil
        try await super.tearDown()
    }

    /// Without a sample the last line of the page can be scrolled above the bottom safe area.
    func testPageEnd_WithoutSampleBar_IsAboveTheSafeArea() throws {
        let host = showPage(bottomSafeArea: 83)

        try scrollToEnd(host)

        XCTAssertLessThanOrEqual(try lastLine(host).frame.maxY, phone.height - 83)
    }

    /// The sample bar covers the end of the page, so the page scrolls further by its height.
    func testPageEnd_WhileSampleBarShows_ScrollsFurtherByTheBarsHeight() throws {
        let host = showPage(bottomSafeArea: 0)
        let before = pageHeight(host)

        container.samplePreviewManager.toggle(for: book)
        awaitCondition { self.sampleBarShows(host) }
        awaitCondition { self.pageHeight(host) >= before + 80 }

        XCTAssertEqual(pageHeight(host), before + 80, accuracy: 1)
    }

    /// Closing the sample gives the room back.
    func testPageEnd_AfterSampleBarCloses_HasNoExtraRoom() throws {
        let host = showPage(bottomSafeArea: 0)
        let before = pageHeight(host)
        container.samplePreviewManager.toggle(for: book)
        samplePlayer = container.samplePreviewManager.toolbar?.player
        awaitCondition { self.pageHeight(host) > before + 1 }

        container.samplePreviewManager.close()
        awaitCondition { abs(self.pageHeight(host) - before) < 1 }

        XCTAssertFalse(sampleBarShows(host))
        XCTAssertEqual(pageHeight(host), before, accuracy: 1)
    }

    // MARK: - Helpers

    private func showPage(bottomSafeArea: CGFloat) -> AccessibilityAuditHost {
        let controller = UIHostingController(
            rootView: NavigationStack { BookDetailView(book: book) }.environment(\.appContainer, container)
        )
        let host = AccessibilityAuditHost(controller, size: phone)
        controller.additionalSafeAreaInsets.bottom = max(0, bottomSafeArea - controller.view.safeAreaInsets.bottom)
        host.settle(0.6)
        self.host = host
        return host
    }

    private func scrollToEnd(_ host: AccessibilityAuditHost) throws {
        let page = try XCTUnwrap(scrollView(in: host.window), "the book page has no scroll view")
        // The header shrinks while the page scrolls, which shortens the page.
        for _ in 0..<12 {
            let end = page.contentSize.height + page.adjustedContentInset.bottom - page.bounds.height
            page.setContentOffset(CGPoint(x: 0, y: max(-page.adjustedContentInset.top, end)), animated: false)
            host.settle(0.1)
        }
    }

    private func lastLine(_ host: AccessibilityAuditHost) throws -> AXAuditElement {
        try XCTUnwrap(AccessibilityTraversalAudit.traverse(host.window).max { $0.frame.maxY < $1.frame.maxY })
    }

    private func sampleBarShows(_ host: AccessibilityAuditHost) -> Bool {
        AccessibilityTraversalAudit.traverse(host.window).contains { $0.label == Strings.Generic.skipBack30 }
    }

    private func pageHeight(_ host: AccessibilityAuditHost) -> CGFloat {
        scrollView(in: host.window)?.contentSize.height ?? 0
    }

    private func scrollView(in view: UIView) -> UIScrollView? {
        (view as? UIScrollView) ?? view.subviews.lazy.compactMap(scrollView(in:)).first
    }
}
