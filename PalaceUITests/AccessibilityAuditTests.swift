//
//  AccessibilityAuditTests.swift
//  PalaceUITests
//
//  Runs Apple's accessibility audit on each main screen, at the default and the
//  largest text size, against the fixture library. The tests record findings;
//  they do not judge them. scripts/check-a11y-audit-baseline.py compares the
//  records with PalaceUITests/AccessibilityAudit/baseline.json.
//  See docs/Testing/accessibility-audit-coverage.md.
//

import UIKit
import XCTest

/// The screen walks shared by both text sizes. Not run itself.
class AccessibilityAuditTestCase: JourneyTestCase {

    /// The audit runs several times per screen: navigation is the slow part,
    /// and repeated passes show which findings come and go between runs.
    static let passes = 3
    /// `performAccessibilityAudit`'s "Audit failed to complete in time".
    static let auditTimedOut = -56

    class var textSize: String { "default" }
    class var sizeArguments: [String] { [] }

    override class var defaultTestSuite: XCTestSuite {
        self == AccessibilityAuditTestCase.self ? XCTestSuite(name: "\(self)") : super.defaultTestSuite
    }

    // MARK: - Screens

    func testSettings() {
        launchFixture()
        step("Open Settings") { openTab(AccessibilityID.TabBar.settingsTab) }
        let probe = app.descendants(matching: .any)[AccessibilityID.Settings.manageLibrariesButton]
        audit(screen: "settings", anchor: probe, probe: probe)
    }

    func testAddLibrary() {
        launchFixture()
        step("Open Add Library") {
            openLibraries()
            tapWhenHittable(app.descendants(matching: .any)[AccessibilityID.Libraries.addLibraryButton],
                            "the Libraries list has no Add Library button")
        }
        audit(screen: "add_library", anchor: app.searchFields.firstMatch)
    }

    func testSignIn() {
        launchFixture()
        step("Open the fixture library's sign-in form") {
            openLibraries()
            tapWhenHittable(app.staticTexts[FixtureLibrary.libraryName].firstMatch, "the fixture library row takes no taps")
        }
        audit(screen: "sign_in", anchor: app.textFields[AccessibilityID.SignIn.barcodeField])
    }

    func testCatalog() {
        launchFixture()
        step("Open the catalog") { openTab(AccessibilityID.TabBar.catalogTab) }
        audit(screen: "catalog", anchor: app.buttons[AccessibilityID.BookList.cell(FixtureLibrary.bookID)])
    }

    func testBookDetail() {
        launchFixture()
        step("Open the book's detail page") {
            openTab(AccessibilityID.TabBar.catalogTab)
            let row = waitFor(app.buttons[AccessibilityID.BookList.cell(FixtureLibrary.bookID)],
                              "the catalog does not list the book")
            tapWhenHittable(row.staticTexts[FixtureLibrary.bookTitle], "the catalog row's title takes no taps")
        }
        step("Wait for the header to take the cover's color") { waitForCoverColoredHeader() }
        audit(screen: "book_detail", anchor: app.staticTexts[AccessibilityID.BookDetail.title])
    }

    func testMyBooks() {
        launchFixture()
        signInWithLibraryCard()
        borrowFixtureBookFromDetailPage()
        step("Open My Books") { openTab(AccessibilityID.TabBar.myBooksTab) }
        audit(screen: "my_books", anchor: app.descendants(matching: .any)[AccessibilityID.MyBooks.gridView])
    }

    /// Audits the reader's own controls. The book text is web content, which
    /// follows the reader's font settings rather than the system text size.
    func testEPUBReader() {
        launchFixture()
        signInWithLibraryCard()
        borrowFixtureBookFromDetailPage()
        step("Open the book and show the reader's controls") {
            openTab(AccessibilityID.TabBar.myBooksTab)
            let shelf = waitFor(app.descendants(matching: .any)[AccessibilityID.MyBooks.gridView], "My Books shows no shelf")
            waitFor(shelf.buttons.matching(identifier: AccessibilityID.BookDetail.readButton).firstMatch,
                    "the shelf offers no Read button").tap()
            waitFor(app.webViews.staticTexts["Chapter One: The Breakwater"].firstMatch, "the reader shows no page")
            // The reader hides its controls while reading; a tap in the middle
            // shows them, and a tap that lands while the page settles is lost.
            let toc = app.buttons["Table of contents"]
            let deadline = Date().addingTimeInterval(Self.defaultTimeout)
            while !(toc.exists && toc.isHittable), Date() < deadline {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                _ = toc.waitForExistence(timeout: 3)
            }
        }
        audit(screen: "epub_reader", anchor: app.buttons["Table of contents"])
    }

    // MARK: - Helpers

    /// The book detail header is neutral gray until the cover's color is
    /// computed, then animates to that color; the Back button's contrast is
    /// measured against whichever is on screen. Waits until a header pixel is
    /// colored and the same in two screenshots taken apart, so the audit sees
    /// the header a patron sees. The fixture cover is red, so its header color
    /// is never neutral.
    private func waitForCoverColoredHeader() {
        let deadline = Date().addingTimeInterval(Self.defaultTimeout)
        var previous: HeaderSample?
        var current = HeaderSample(app.screenshot().image)
        while !(current?.isColored == true && current == previous) {
            guard Date() < deadline else {
                XCTFail("the book detail header did not take the cover's color (last sample \(String(describing: current)), waited \(Int(Self.defaultTimeout))s)")
                return
            }
            _ = XCTWaiter().wait(for: [XCTestExpectation(description: "header color settles")], timeout: 0.5)
            previous = current
            current = HeaderSample(app.screenshot().image)
        }
    }

    private func launchFixture() {
        launch(scenario: FixtureLibrary.scenario, resetState: true, arguments: Self.sizeArguments)
    }

    private func openLibraries() {
        openTab(AccessibilityID.TabBar.settingsTab)
        tapWhenHittable(app.descendants(matching: .any)[AccessibilityID.Settings.manageLibrariesButton],
                        "Settings has no Libraries row")
        waitFor(app.descendants(matching: .any)
                    .matching(identifier: "\(AccessibilityID.Libraries.row).\(FixtureLibrary.libraryID)").firstMatch,
                "the fixture library is not in the Libraries list")
    }

    /// Audits the screen `anchor` belongs to and writes one record. `probe`, when
    /// given, is an element whose height shows the text size took effect.
    private func audit(screen: String, anchor: XCUIElement, probe: XCUIElement? = nil) {
        step("Audit \(screen) at the \(Self.textSize) text size") {
            waitFor(anchor, "the \(screen) screen did not show its anchor element")
            dismissSavePasswordPromptIfShown(timeout: 1)
            if app.keyboards.count > 0 {
                app.keyboards.buttons["Done"].firstMatch.tapIfHittable()
            }
            XCTAssertEqual(app.keyboards.count, 0, "the keyboard covers \(screen); the audit would include it")
            var passes: [[[String: String]]] = []
            var timeouts = 0
            while passes.count < Self.passes {
                var issues: [[String: String]] = []
                do {
                    try app.performAccessibilityAudit(for: .all) { issue in
                        issues.append(Self.record(issue))
                        return true
                    }
                } catch let error as NSError where error.code == Self.auditTimedOut && timeouts < Self.passes {
                    // A busy simulator can run out the audit's own time limit
                    // on a long screen; the pass is repeated, not skipped.
                    timeouts += 1
                    continue
                } catch {
                    XCTFail("the accessibility audit of \(screen) did not run: \(error)")
                    return
                }
                passes.append(issues)
            }
            let elementCount = app.descendants(matching: .any).count
            XCTAssertGreaterThan(elementCount, 0, "the \(screen) screen exposes no elements to audit")
            var payload: [String: Any] = [
                "screen": screen,
                "textSize": Self.textSize,
                "anchor": anchor.identifier.isEmpty ? anchor.label : anchor.identifier,
                "elementCount": elementCount,
                "auditTypes": "all",
                "auditTimeouts": timeouts,
                "completed": true,
                "iosVersion": UIDevice.current.systemVersion,
                "device": ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? UIDevice.current.model,
                "passes": passes,
            ]
            if let probe, probe.exists {
                payload["probeHeight"] = Double(probe.frame.height)
            }
            write(payload, named: "\(screen).\(Self.textSize)")
        }
    }

    private func write(_ payload: [String: Any], named name: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else {
            XCTFail("could not encode the audit record for \(name)")
            return
        }
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "a11y-audit.\(name).json"
        attachment.lifetime = .keepAlways
        add(attachment)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "a11y-audit.\(name).png"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        // xcodebuild passes TEST_RUNNER_A11Y_AUDIT_OUTPUT to the runner without its prefix.
        if let dir = ProcessInfo.processInfo.environment["A11Y_AUDIT_OUTPUT"], !dir.isEmpty {
            let url = URL(fileURLWithPath: dir).appendingPathComponent("\(name).json")
            do {
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                try data.write(to: url)
            } catch {
                XCTFail("could not write \(url.path): \(error)")
            }
        }
    }

    /// One finding, read through a snapshot: the element can be gone by the
    /// time the handler runs, and reading a vanished element fails the test.
    private static func record(_ issue: XCUIAccessibilityAuditIssue) -> [String: String] {
        let snapshot = try? issue.element?.snapshot()
        return [
            "type": typeName(issue.auditType),
            "description": issue.compactDescription,
            "identifier": snapshot?.identifier ?? "",
            "label": snapshot?.label ?? "",
            "elementType": snapshot.map { elementTypeName($0.elementType) } ?? "",
        ]
    }

    private static func typeName(_ type: XCUIAccessibilityAuditType) -> String {
        let names: [(XCUIAccessibilityAuditType, String)] = [
            (.contrast, "contrast"), (.elementDetection, "elementDetection"), (.hitRegion, "hitRegion"),
            (.sufficientElementDescription, "sufficientElementDescription"), (.dynamicType, "dynamicType"),
            (.textClipped, "textClipped"), (.trait, "trait"),
        ]
        return names.first { $0.0 == type }?.1 ?? "type\(type.rawValue)"
    }

    private static func elementTypeName(_ type: XCUIElement.ElementType) -> String {
        let names: [XCUIElement.ElementType: String] = [
            .button: "button", .staticText: "staticText", .image: "image", .cell: "cell", .other: "other",
            .textField: "textField", .secureTextField: "secureTextField", .link: "link", .switch: "switch",
            .slider: "slider", .navigationBar: "navigationBar", .tabBar: "tabBar", .webView: "webView",
            .scrollView: "scrollView", .collectionView: "collectionView", .table: "table", .window: "window",
            .searchField: "searchField", .toolbar: "toolbar", .progressIndicator: "progressIndicator",
            .activityIndicator: "activityIndicator", .segmentedControl: "segmentedControl", .alert: "alert",
            .sheet: "sheet", .textView: "textView", .menu: "menu", .menuItem: "menuItem",
        ]
        return names[type] ?? "type\(type.rawValue)"
    }
}

final class AccessibilityAuditTests: AccessibilityAuditTestCase {}

/// The same walks at the largest accessibility text size.
final class AccessibilityAuditLargestTextTests: AccessibilityAuditTestCase {
    override class var textSize: String { "largest" }
    override class var sizeArguments: [String] {
        ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
    }
}

private extension XCUIElement {
    func tapIfHittable() {
        if exists && isHittable { tap() }
    }
}

/// One pixel of the book detail header, left of the cover and below the
/// navigation bar, read from a screenshot.
struct HeaderSample: Equatable, CustomStringConvertible {
    /// Relative position of the pixel: clear of the Back button and the cover
    /// at both audited text sizes.
    static let point = CGPoint(x: 0.04, y: 0.30)
    /// Channel spread, out of 255, above which the pixel is not neutral gray.
    static let colorSpread = 24

    let red: Int
    let green: Int
    let blue: Int

    init?(_ image: UIImage) {
        guard let cgImage = image.cgImage else { return nil }
        let x = Int(CGFloat(cgImage.width) * Self.point.x)
        let y = Int(CGFloat(cgImage.height) * Self.point.y)
        guard let pixel = cgImage.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else { return nil }
        var rgba = [UInt8](repeating: 0, count: 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard drawn else { return nil }
        red = Int(rgba[0])
        green = Int(rgba[1])
        blue = Int(rgba[2])
    }

    var isColored: Bool {
        max(red, green, blue) - min(red, green, blue) > Self.colorSpread
    }

    var description: String { "rgb(\(red), \(green), \(blue))" }
}
