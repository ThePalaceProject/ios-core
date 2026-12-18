//
//  WideBookPageTests.swift
//  PalaceTests
//
//  The book page on a screen at least 600 points wide: a phone on its side or an iPad.
//

import SwiftUI
import UIKit
import XCTest
@testable import Palace
import PalaceBookModel

@MainActor
final class WideBookPageTests: XCTestCase {

    private var host: AccessibilityAuditHost?
    private var container: AppContainer!
    private var book: TPPBook!

    private let smallPhoneOnItsSide = CGSize(width: 667, height: 375)
    private let tabletUpright = CGSize(width: 834, height: 1210)
    private let tabletOnItsSide = CGSize(width: 1210, height: 834)

    override class func tearDown() {
        MainActor.assumeIsolated { AccessibilityRuntime.restore() }
        super.tearDown()
    }

    override func setUp() async throws {
        try await super.setUp()
        let flags = MockFeatureFlagProvider()
        flags.isTriageBotEnabled = true // Shows the Help button in the bar.
        container = makeTestAppContainer(featureFlags: flags)
        book = TPPBookMocker.snapshotEPUB()
    }

    override func tearDown() async throws {
        host?.tearDown()
        host = nil
        container = nil
        book = nil
        try await super.tearDown()
    }

    func testPage_WhenItOpens_ShowsTheTitleAndBorrowButtonBesideTheCover() throws {
        for size in [smallPhoneOnItsSide, tabletUpright, tabletOnItsSide] {
            let host = try showPage(size)

            let title = try title(host), borrow = try borrow(host)
            XCTAssertGreaterThan(title.minX, 150, "the title is not beside the cover at \(size)")
            XCTAssertGreaterThan(borrow.minX, 150, "the button is not beside the cover at \(size)")
            XCTAssertGreaterThan(borrow.minY, title.maxY, "\(size)")
            XCTAssertLessThanOrEqual(borrow.maxY, size.height, "the button is below the screen at \(size)")
        }
    }

    /// Beside a cover the largest text has room for a few letters in a line only.
    func testPage_AtTheLargestTextSize_StartsTheTitleAtTheLeftEdge() throws {
        for size in [smallPhoneOnItsSide, tabletUpright, tabletOnItsSide] {
            let title = try title(try showPage(size, textSize: .accessibility5))

            XCTAssertLessThan(title.minX, 60, "\(size)")
        }
    }

    /// The header's text is light on a dark cover color, so it cannot be read below the colored area.
    func testColoredArea_WithALongTitle_ReachesBelowTheButton() throws {
        book.title = longTitle
        for textSize in [DynamicTypeSize.large, .xxxLarge, .accessibility5] {
            let host = try showPage(tabletUpright, textSize: textSize)

            let borrow = try borrow(host)
            let colors = leftEdge(host)
            XCTAssertLessThan(borrow.maxY, tabletUpright.height, "the button must be on screen for this test")
            XCTAssertNotEqual(colors[Int(borrow.maxY)], colors.last, "the colored area ends above the button's end at \(textSize)")
        }
    }

    /// In the narrow column beside the cover the title needs four lines and the authors three.
    func testLongTitleAndAuthorList_AreShownInFull() throws {
        book.title = longTitle
        book.bookAuthors = ["Wilhelmina Featherstonehaugh-Cholmondeley", "Bartholomew Oluwaseun Adeyemi",
                            "Maria Guadalupe Hernandez de la Cruz", "Konstantinos Papadopoulos"]
            .map { TPPBookAuthor(authorName: $0, relatedBooksURL: nil) }
        let authors = try XCTUnwrap(book.authors)
        for size in [smallPhoneOnItsSide, tabletUpright, tabletOnItsSide] {
            for textSize in [DynamicTypeSize.large, .accessibility5] {
                let host = try showPage(size, textSize: textSize)
                for (text, font) in [(longTitle, Font.title3), (authors, .subheadline)] {
                    let shown = try onlyFrame(of: text, host)
                    let column = CGSize(width: size.width - 30 - shown.minX, height: .greatestFiniteMagnitude)
                    func height(_ text: String) -> CGFloat {
                        UIHostingController(rootView: Text(text).font(font).environment(\.dynamicTypeSize, textSize))
                            .sizeThatFits(in: column).height
                    }
                    XCTAssertGreaterThanOrEqual(shown.height, height(text) - 2, "\(text) at \(size), \(textSize)")
                    if size == smallPhoneOnItsSide, textSize == .large {
                        XCTAssertGreaterThan(height(text), height("A") * 2.5, "too short for this test: \(text)")
                    }
                }
            }
        }
    }

    /// At the top the bar's buttons have the colors of the header. Over a scrolled header the bar gets the system's
    /// background, and its buttons the system's text color. At the end the bar lies on the small header again.
    func testBarButtons_OverAScrolledPage_ChangeToTheSystemTextColor() throws {
        for style in [UIUserInterfaceStyle.light, .dark] {
            let host = try showPage(smallPhoneOnItsSide, textSize: .accessibility5)
            host.window.overrideUserInterfaceStyle = style
            let page = try XCTUnwrap(scrollView(in: host.window))
            let end = page.contentSize.height + page.adjustedContentInset.bottom - page.bounds.height
            for (offset, isOverTheHeader) in [(0, false), (200, true), (end, false), (0, false)] {
                page.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
                try host.waitUntilStill("offset \(offset), style \(style.rawValue)")

                XCTAssertEqual(try barButtonsHaveTheSystemColor(host, style), isOverTheHeader,
                               "offset \(offset), style \(style.rawValue)")
            }
        }
    }

    /// Once its buttons have scrolled away, a wide page shows the small header too, so a patron can always borrow.
    func testSmallHeader_AfterTheButtonsScrolledAway_KeepsTitleAndBorrowOnScreen() throws {
        for textSize in [DynamicTypeSize.large, .accessibility5] {
            let host = try showPage(smallPhoneOnItsSide, textSize: textSize)
            let page = try XCTUnwrap(scrollView(in: host.window))
            let barBottom = try XCTUnwrap(navigationBarBottom(in: host.window))
            let buttonsAway = try borrow(host).maxY - barBottom
            let end = page.contentSize.height + page.adjustedContentInset.bottom - page.bounds.height
            for offset in [buttonsAway + 20, end, 0] {
                page.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
                try host.waitUntilStill("offset \(offset), \(textSize)")

                for label in [try XCTUnwrap(book.title), Strings.BookButton.borrow] {
                    let onScreen = AccessibilityTraversalAudit.traverse(host.window)
                        .filter { $0.label == label && $0.frame.minY >= barBottom - 10 }
                    XCTAssertEqual(onScreen.count, 1, "\(label) at offset \(offset), \(textSize)")
                    if offset > 0 { XCTAssertLessThan(onScreen.first?.frame.maxY ?? .infinity, smallPhoneOnItsSide.height / 2 + 40) }
                }
            }
        }
    }

    /// The buttons on the colored area use the color of the title beside them: white on a dark or middle gray
    /// header, black on a light one. The upright page shows them on the colored area after it collapsed its header.
    func testButtonsOnTheColoredArea_UseTheColorOfTheTitle() throws {
        let covers: [(gray: CGFloat, light: Bool, dark: Bool)] = [(0.1, true, true), (0.47, true, false), (0.95, false, false)]
        for (gray, isWhiteInLight, isWhiteInDark) in covers {
            for (style, isWhite) in [(UIUserInterfaceStyle.light, isWhiteInLight), (.dark, isWhiteInDark)] {
                for size in [smallPhoneOnItsSide, CGSize(width: 375, height: 667)] {
                    let host = try showPage(size)
                    // After the page has loaded its cover, which sets the header color from the image.
                    book.dominantUIColor = UIColor(white: gray, alpha: 1)
                    host.window.overrideUserInterfaceStyle = style
                    if size.width < 600 {
                        try XCTUnwrap(scrollView(in: host.window)).setContentOffset(CGPoint(x: 0, y: 200), animated: false)
                    }
                    try host.waitUntilStill("cover \(gray), style \(style.rawValue), \(size)")

                    let button = try borrow(host)
                    let filling = brightness(in: CGRect(x: button.minX + 4, y: button.midY - 2, width: 4, height: 4), host)
                    XCTAssertEqual(filling.lowerBound, isWhite ? 1 : 0, accuracy: 0.1, "cover \(gray), style \(style.rawValue), \(size)")
                }
            }
        }
    }

    /// A turned device keeps its place on the page. Every layout must then show one title and one Borrow button,
    /// at the top of the page as well as in a page that stays scrolled. Back upright, a scrolled page has its header
    /// collapsed, and the bar lies on the colored area without the wide page's background.
    func testTurningThePage_ThereAndBack_NeverLeavesAnEmptyHeader() throws {
        for scrolled: CGFloat in [0, 120] {
            let host = try showPage(CGSize(width: 375, height: 667))
            host.window.overrideUserInterfaceStyle = .light
            let page = try XCTUnwrap(scrollView(in: host.window))
            page.setContentOffset(CGPoint(x: 0, y: scrolled), animated: false)
            try host.waitUntilStill("scrolled \(scrolled)")

            for size in [smallPhoneOnItsSide, CGSize(width: 375, height: 667)] {
                host.window.frame = CGRect(origin: .zero, size: size)
                try host.waitUntilStill("scrolled \(scrolled), \(size)")
                XCTAssertNoThrow(try title(host), "scrolled \(scrolled), \(size)")
                XCTAssertNoThrow(try borrow(host), "scrolled \(scrolled), \(size)")
            }
            let title = try title(host)
            XCTAssertGreaterThanOrEqual(title.minY, 0, "the upright page lost its title")
            XCTAssertEqual(title.minY < 150, scrolled > 0, "only a scrolled page has its header collapsed, scrolled \(scrolled)")
            XCTAssertFalse(try barButtonsHaveTheSystemColor(host, .light), "the bar kept a background, scrolled \(scrolled)")
            host.tearDown()
        }
    }

    /// The upright page has its colored area behind the cover at the top, and has all of it again after the
    /// page was scrolled down and back to the top.
    func testUprightPage_BackAtTheTop_ShowsTheWholeColoredArea() throws {
        let host = try showPage(CGSize(width: 375, height: 667))
        book.dominantUIColor = UIColor(white: 0.1, alpha: 1)
        host.window.overrideUserInterfaceStyle = .light
        try host.waitUntilStill("at the top")
        let opened = coloredHeight(host)
        XCTAssertGreaterThan(opened, 150, "the upright page has no colored area at the top")

        let page = try XCTUnwrap(scrollView(in: host.window))
        page.setContentOffset(CGPoint(x: 0, y: 120), animated: false)
        try host.waitUntilStill("scrolled")
        page.setContentOffset(.zero, animated: false)
        try host.waitUntilStill("back at the top")

        XCTAssertEqual(coloredHeight(host), opened, accuracy: 2, "the colored area did not open again")
    }

    /// On the upright page the buttons lie on the page's own background: black in light mode, white in dark mode.
    func testUprightPage_AtTheTop_ButtonsUseTheColorOfTheMode() throws {
        for (style, isWhite) in [(UIUserInterfaceStyle.light, false), (.dark, true)] {
            let host = try showPage(CGSize(width: 375, height: 667))
            host.window.overrideUserInterfaceStyle = style
            try host.waitUntilStill("style \(style.rawValue)")

            let button = try borrow(host)
            let filling = brightness(in: CGRect(x: button.minX + 4, y: button.midY - 2, width: 4, height: 4), host)
            XCTAssertEqual(filling.lowerBound, isWhite ? 1 : 0, accuracy: 0.1, "style \(style.rawValue)")
        }
    }

    // MARK: - Helpers

    private let longTitle = "The Remarkable and Entirely True History of the Harbor Pilots of the Northern Islands, "
        + "Volume Two: Storms, Shipwrecks and Extraordinarily Uncharacteristic Weather"

    private func showPage(_ size: CGSize, textSize: DynamicTypeSize = .large) throws -> AccessibilityAuditHost {
        self.host?.tearDown()
        let root = NavigationStack { BookDetailView(book: book) }
            .environment(\.appContainer, container)
            .environment(\.dynamicTypeSize, textSize)
        let host = AccessibilityAuditHost(UIHostingController(rootView: root), size: size)
        self.host = host
        try host.waitUntilStill("after the page opened at \(size)")
        return host
    }

    private func title(_ host: AccessibilityAuditHost) throws -> CGRect {
        try onlyFrame(of: book.title, host)
    }

    private func borrow(_ host: AccessibilityAuditHost) throws -> CGRect {
        try onlyFrame(of: Strings.BookButton.borrow, host)
    }

    private struct NotExactlyOne: Error { let label: String, count: Int }

    private func onlyFrame(of label: String, _ host: AccessibilityAuditHost) throws -> CGRect {
        let found = AccessibilityTraversalAudit.traverse(host.window).filter { $0.label == label }
        guard let first = found.first, found.count == 1 else { throw NotExactlyOne(label: label, count: found.count) }
        return first.frame
    }

    /// The colors down the window's left edge, one for each point. The last one is the page's own background.
    private func leftEdge(_ host: AccessibilityAuditHost) -> [[UInt8]] {
        let height = Int(host.window.bounds.height)
        var bytes = [UInt8](repeating: 0, count: height * 4)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let picture = UIGraphicsImageRenderer(size: host.window.bounds.size, format: format).image { _ in
            host.window.drawHierarchy(in: host.window.bounds, afterScreenUpdates: true)
        }
        guard let image = picture.cgImage?.cropping(to: CGRect(x: 2, y: 0, width: 1, height: height)),
              let context = CGContext(data: &bytes, width: 1, height: height, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: height))
        return (0..<height).map { Array(bytes[$0 * 4 ..< $0 * 4 + 4]) }
    }

    /// How many points down the window's left edge differ from the page's own background.
    private func coloredHeight(_ host: AccessibilityAuditHost) -> CGFloat {
        let colors = leftEdge(host)
        guard let page = colors.last else { return 0 }
        return CGFloat(colors.filter { zip($0, page).prefix(3).map { abs(Int($0) - Int($1)) }.reduce(0, +) > 30 }.count)
    }

    /// The brightness of the darkest and the brightest point of an area: 0 is black, 1 is white.
    private func brightness(in area: CGRect, _ host: AccessibilityAuditHost) -> ClosedRange<Double> {
        let width = Int(area.width), height = Int(area.height)
        var gray = [UInt8](repeating: 0, count: width * height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let picture = UIGraphicsImageRenderer(size: host.window.bounds.size, format: format).image { _ in
            host.window.drawHierarchy(in: host.window.bounds, afterScreenUpdates: true)
        }
        guard let image = picture.cgImage?.cropping(to: CGRect(x: Int(area.minX), y: Int(area.minY), width: width, height: height)),
              let context = CGContext(data: &gray, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              case _ = context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height)),
              let darkest = gray.min(), let brightest = gray.max() else { return 0.5...0.5 }
        return Double(darkest) / 255 ... Double(brightest) / 255
    }

    /// Whether the Help button has the system's text color, which the bar gives it over its own background. No text of
    /// the page lies under the Help button, and the back button has the same color.
    private func barButtonsHaveTheSystemColor(_ host: AccessibilityAuditHost, _ style: UIUserInterfaceStyle) throws -> Bool {
        let back = try onlyFrame(of: Strings.Generic.goBack, host)
        let helpIcon = CGRect(x: host.window.bounds.width - back.minX - 34, y: back.midY - 10, width: 20, height: 20)
        let seen = brightness(in: helpIcon, host)
        return style == .light ? seen.lowerBound < 0.2 : seen.upperBound > 0.8
    }

    /// Where the navigation bar ends in the window. The test window's safe area depends on the simulator it runs on.
    private func navigationBarBottom(in window: UIWindow) -> CGFloat? {
        func bar(in view: UIView) -> UINavigationBar? {
            (view as? UINavigationBar) ?? view.subviews.lazy.compactMap(bar(in:)).first
        }
        return bar(in: window).map { $0.convert($0.bounds, to: window).maxY }
    }

    private func scrollView(in view: UIView) -> UIScrollView? {
        (view as? UIScrollView) ?? view.subviews.lazy.compactMap(scrollView(in:)).first
    }
}
