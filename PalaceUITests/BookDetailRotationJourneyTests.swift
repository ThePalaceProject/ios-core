//
//  BookDetailRotationJourneyTests.swift
//  PalaceUITests
//
//  A patron scrolls a book page, then turns the device.
//

import XCTest

final class BookDetailRotationJourneyTests: JourneyTestCase {

    /// The collapsed header keeps the title and the borrow button on screen through a rotation in both directions.
    func testRotatingAScrolledBookPage_KeepsTitleAndBorrowButtonOnScreen() {
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        // The fixture's page is short; large text makes it long enough to scroll.
        launch(scenario: FixtureLibrary.scenario, resetState: true,
               arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"])

        step("Open the book's detail page") {
            openTab(AccessibilityID.TabBar.catalogTab)
            let row = waitFor(app.buttons[AccessibilityID.BookList.cell(FixtureLibrary.bookID)],
                              "the catalog does not list the book")
            tapWhenHittable(row.staticTexts[FixtureLibrary.bookTitle], "the catalog row's title takes no taps")
            waitFor(app.staticTexts[AccessibilityID.BookDetail.title], "the book detail page did not open")
        }

        step("Scroll until the header collapses") {
            app.swipeUp()
            app.swipeUp()
            assertHeaderOnScreen("after scrolling")
        }

        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait] {
            step("Turn the phone (\(orientation.rawValue))") {
                XCUIDevice.shared.orientation = orientation
                let wide = orientation.isLandscape
                waitUntil(NSPredicate { [app] _, _ in
                    guard let frame = app?.frame else { return false }
                    return (frame.width > frame.height) == wide
                }, on: self, "the app did not rotate")
                assertHeaderOnScreen("after turning the phone")
            }
        }
    }

    /// An iPad shows another layout after the turn. The page is still scrolled, so the new layout starts
    /// with the collapsed header: an open one would lie over the title and the borrow button.
    func testTurningAScrolledBookPageToLandscape_OnIPad_KeepsTitleAndBorrowButtonOnScreen() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "only an iPad changes the page's layout")
        XCUIDevice.shared.orientation = .portrait
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        launch(scenario: FixtureLibrary.scenario, resetState: true,
               arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])

        step("Open the book's detail page") {
            // The app opens on the catalog; an iPad's tabs are not in a tab bar element.
            let row = waitFor(app.buttons[AccessibilityID.BookList.cell(FixtureLibrary.bookID)],
                              "the catalog does not list the book")
            tapWhenHittable(row.staticTexts[FixtureLibrary.bookTitle], "the catalog row's title takes no taps")
            waitFor(app.staticTexts[AccessibilityID.BookDetail.title], "the book detail page did not open")
        }

        step("Scroll the page a little") {
            let title = app.staticTexts[AccessibilityID.BookDetail.title]
            let before = title.frame.minY
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -200)),
                        withVelocity: .slow, thenHoldForDuration: 0.3)
            XCTAssertLessThan(title.frame.minY, before - 50, "the page did not scroll")
        }

        step("Turn the iPad to landscape") {
            XCUIDevice.shared.orientation = .landscapeLeft
            waitUntil(NSPredicate { [app] _, _ in
                guard let frame = app?.frame else { return false }
                return frame.width > frame.height
            }, on: self, "the app did not rotate")
            assertHeaderOnScreen("after turning the iPad")
            // An element under the cover still counts as hittable, so compare the frames.
            let cover = app.descendants(matching: .any)[AccessibilityID.BookDetail.coverImage]
            let title = hittable(app.staticTexts.matching(NSPredicate(format: "label == %@", FixtureLibrary.bookTitle)),
                                 "the header shows no title")
            let overlap = cover.exists ? cover.frame.intersection(title.frame).height : 0
            XCTAssertLessThanOrEqual(overlap, 0, "the cover hides \(overlap) points of the title")
        }
    }

    private func assertHeaderOnScreen(_ moment: String, file: StaticString = #filePath, line: UInt = #line) {
        _ = hittable(app.staticTexts.matching(NSPredicate(format: "label == %@", FixtureLibrary.bookTitle)),
                     "the header shows no title \(moment)", timeout: 10, file: file, line: line)
        _ = hittable(app.buttons.matching(identifier: AccessibilityID.BookDetail.getButton),
                     "the header shows no borrow button \(moment)", timeout: 10, file: file, line: line)
    }
}
