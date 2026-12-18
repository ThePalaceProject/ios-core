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

    /// A long author list at the largest text size: at the end of the page its last row sits just above the
    /// tab bar. The page measured its full height but laid out shorter text, so the end showed only blank page.
    func testPageEnd_WithALongAuthorListAtTheLargestTextSize_ShowsTheLastRowAboveTheTabBar() throws {
        giveTheBookALongTitleAndFifteenAuthors()
        let host = showPage(bottomSafeArea: 83, dynamicTypeSize: .accessibility5)

        try scrollToEnd(host)

        let lastRow = try XCTUnwrap(element(startingWith: Strings.BookDetailView.distributor.uppercased(), in: host))
        let visibleBottom = phone.height - 83
        XCTAssertLessThanOrEqual(lastRow.frame.maxY, visibleBottom)
        XCTAssertGreaterThan(lastRow.frame.maxY, visibleBottom - 100, "blank page under the last row")
    }

    /// The common case: default text size and one author. The last row ends just above the tab bar, not
    /// under it and not far above it.
    func testPageEnd_AtTheDefaultTextSizeWithOneAuthor_ShowsTheLastRowJustAboveTheTabBar() throws {
        let host = showPage(bottomSafeArea: 83)

        try scrollToEnd(host)

        let lastRow = try XCTUnwrap(element(startingWith: Strings.BookDetailView.distributor.uppercased(), in: host))
        let visibleBottom = phone.height - 83
        XCTAssertLessThanOrEqual(lastRow.frame.maxY, visibleBottom)
        XCTAssertGreaterThan(lastRow.frame.maxY, visibleBottom - 100, "blank page under the last row")
    }

    /// The wide page (title beside the cover) at the largest text size that keeps it wide: at the end its last
    /// row is above the tab bar, not under it. Laid out shorter than measured, the page stopped 34 pt short.
    func testPageEnd_OnAWidePageWithALongAuthorList_ShowsTheLastRowAboveTheTabBar() throws {
        giveTheBookALongTitleAndFifteenAuthors()
        let phoneOnItsSide = CGSize(width: 667, height: 375)
        let host = showPage(bottomSafeArea: 53, size: phoneOnItsSide, dynamicTypeSize: .xxxLarge)

        try scrollToEnd(host)

        let lastRow = try XCTUnwrap(element(startingWith: Strings.BookDetailView.distributor.uppercased(), in: host))
        let visibleBottom = phoneOnItsSide.height - 53
        XCTAssertLessThanOrEqual(lastRow.frame.maxY, visibleBottom)
        XCTAssertGreaterThan(lastRow.frame.maxY, visibleBottom - 100, "blank page under the last row")
    }

    /// A long description opens folded to a few lines; More opens all of it and Less folds it again.
    func testDescription_WhenLong_FoldsAndUnfoldsWithMoreAndLess() throws {
        book.summary = Array(repeating: "A long description of the book that runs over many lines.", count: 30)
            .joined(separator: " ")
        let host = showPage(bottomSafeArea: 83)
        let folded = try informationHeadingTop(host)

        try activate(Strings.BookDetailView.more.capitalized, in: host)
        awaitCondition { (try? self.informationHeadingTop(host)).map { $0 > folded + 300 } ?? false }
        try activate(Strings.BookDetailView.less.capitalized, in: host)
        awaitCondition { (try? self.informationHeadingTop(host)).map { abs($0 - folded) < 1 } ?? false }

        XCTAssertEqual(try informationHeadingTop(host), folded, accuracy: 1)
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

    /// A page that fits the screen once its header has collapsed keeps that header after the finger
    /// lifts. Back at the top the header opens and pushes the last lines off the screen.
    func testPageEnd_OnAPageThatFitsWhenCollapsed_StaysReadableAfterTheScroll() throws {
        book.summary = nil
        let size = CGSize(width: 375, height: 760)
        let host = showPage(bottomSafeArea: 34, size: size)
        let page = try XCTUnwrap(scrollView(in: host.window))
        XCTAssertGreaterThan(try lastLine(host).frame.maxY, size.height - 34, "the open page must not fit")

        for offset in stride(from: CGFloat(40), through: 240, by: 40) {
            page.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
            host.settle(0.1)
        }
        // Where the scroll view comes to rest once the finger lifts.
        page.setContentOffset(CGPoint(x: 0, y: endOffset(of: page)), animated: false)
        host.settle(0.6)

        XCTAssertLessThanOrEqual(try lastLine(host).frame.maxY, size.height - 34)
    }

    /// A short page has its full length before the header closes. If the length changed together with the
    /// header, a turned iPad would move the scrolled page back to its top.
    func testPageHeight_OnAPageShorterThanTheScreen_DoesNotWaitForTheHeaderToClose() throws {
        book.summary = nil
        let host = showPage(bottomSafeArea: 34, size: CGSize(width: 375, height: 1000))
        let page = try XCTUnwrap(scrollView(in: host.window))

        XCTAssertLessThan(try lastLine(host).frame.maxY, 900, "the open page must be shorter than the screen")
        XCTAssertGreaterThan(endOffset(of: page), 0)
    }

    /// A page that fits under the collapsed header comes to rest just below its top after a short drag.
    func testHeader_WhereverAScrollStopsOnAShortPage_ShowsOneTitleAndBorrowButton() throws {
        book.summary = nil
        try assertOneHeaderAtEveryStop(showPage(bottomSafeArea: 34, size: CGSize(width: 375, height: 760)))
    }

    func testHeader_WhereverAScrollStopsOnALongPage_ShowsOneTitleAndBorrowButton() throws {
        try assertOneHeaderAtEveryStop(showPage(bottomSafeArea: 83))
    }

    // MARK: - Helpers

    /// Scrolls down and back in small steps and lets the page stop after each one. A patron always has one
    /// title and one Borrow button, and nothing of the open header stays behind the collapsed one.
    private func assertOneHeaderAtEveryStop(
        _ host: AccessibilityAuditHost, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let page = try XCTUnwrap(scrollView(in: host.window), file: file, line: line)
        func stop(at offset: CGFloat) throws {
            page.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
            try host.waitUntilStill("at \(offset)", file: file, line: line)
        }
        for offset: CGFloat in [40, 80, 120, 80, 40] { try stop(at: offset) }
        let collapsed = headerPixels(host)
        try stop(at: 0)
        XCTAssertNotEqual(headerPixels(host), collapsed, "the header must be open at the top", file: file, line: line)

        var collapsedStops = 0
        for peak: CGFloat in [16, 30] {
            let down = Array(stride(from: CGFloat(0), through: peak, by: 2))
            for offset in down + down.reversed() {
                try stop(at: offset)
                let elements = AccessibilityTraversalAudit.traverse(host.window)
                let titles = elements.filter { $0.label == book.title }
                let place = "at \(offset) in a scroll to \(peak)"
                XCTAssertEqual(titles.count, 1, "titles \(place)", file: file, line: line)
                XCTAssertEqual(elements.filter { $0.label == Strings.BookButton.borrow }.count, 1,
                               "Borrow buttons \(place)", file: file, line: line)
                guard titles.contains(where: { $0.frame.minY < 150 }) else { continue }
                collapsedStops += 1
                XCTAssertEqual(headerPixels(host), collapsed, "the open header left a part behind \(place)",
                               file: file, line: line)
            }
        }
        XCTAssertGreaterThan(collapsedStops, 0, "the header never collapsed", file: file, line: line)
    }

    /// The header's picture, down to just above the collapsed header's lower edge.
    private func headerPixels(_ host: AccessibilityAuditHost) -> Data? {
        pixels(host, height: 130)
    }

    private func pixels(_ host: AccessibilityAuditHost, height: CGFloat) -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: host.window.bounds.width, height: height), format: format)
            .image { _ in host.window.drawHierarchy(in: host.window.bounds, afterScreenUpdates: true) }
            .pngData()
    }

    private func showPage(
        bottomSafeArea: CGFloat, size: CGSize? = nil, dynamicTypeSize: DynamicTypeSize = .large
    ) -> AccessibilityAuditHost {
        let controller = UIHostingController(
            rootView: NavigationStack { BookDetailView(book: book) }
                .environment(\.appContainer, container)
                .environment(\.dynamicTypeSize, dynamicTypeSize)
        )
        let host = AccessibilityAuditHost(controller, size: size ?? phone)
        controller.additionalSafeAreaInsets.bottom = max(0, bottomSafeArea - controller.view.safeAreaInsets.bottom)
        host.settle(0.6)
        self.host = host
        return host
    }

    /// A real catalog title of this shape left a blank page end: a long title and fifteen authors.
    private func giveTheBookALongTitleAndFifteenAuthors() {
        book.title = "Gastric Cancer Risk Diagnosis and Prevention in the Era of Precision Medicine"
        book.bookAuthors = (1...15).map { TPPBookAuthor(authorName: "Shotaro Author\($0)", relatedBooksURL: nil) }
    }

    private func element(startingWith prefix: String, in host: AccessibilityAuditHost) -> AXAuditElement? {
        AccessibilityTraversalAudit.traverse(host.window).first { $0.label.hasPrefix(prefix) }
    }

    /// The INFORMATION heading's top on the page, which moves with the description's height.
    private func informationHeadingTop(_ host: AccessibilityAuditHost) throws -> CGFloat {
        let heading = try XCTUnwrap(element(startingWith: Strings.BookDetailView.information.uppercased(), in: host))
        return heading.frame.minY + (scrollView(in: host.window)?.contentOffset.y ?? 0)
    }

    private func activate(_ label: String, in host: AccessibilityAuditHost) throws {
        let button = try XCTUnwrap(AccessibilityTraversalAudit.traverse(host.window).first { $0.label == label }, label)
        _ = AccessibilityTraversalAudit.activate(button, in: host.window)
    }

    private func scrollToEnd(_ host: AccessibilityAuditHost) throws {
        let page = try XCTUnwrap(scrollView(in: host.window), "the book page has no scroll view")
        // The header shrinks while the page scrolls, which shortens the page.
        for _ in 0..<12 {
            page.setContentOffset(CGPoint(x: 0, y: endOffset(of: page)), animated: false)
            host.settle(0.1)
        }
    }

    private func endOffset(of page: UIScrollView) -> CGFloat {
        let end = page.contentSize.height + page.adjustedContentInset.bottom - page.bounds.height
        return max(-page.adjustedContentInset.top, end)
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
