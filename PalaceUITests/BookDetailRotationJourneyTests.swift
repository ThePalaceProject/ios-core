//
//  BookDetailRotationJourneyTests.swift
//  PalaceUITests
//
//  A patron scrolls a book page until its header collapses, then turns the phone.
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

    private func assertHeaderOnScreen(_ moment: String, file: StaticString = #filePath, line: UInt = #line) {
        _ = hittable(app.staticTexts.matching(NSPredicate(format: "label == %@", FixtureLibrary.bookTitle)),
                     "the header shows no title \(moment)", timeout: 10, file: file, line: line)
        _ = hittable(app.buttons.matching(identifier: AccessibilityID.BookDetail.getButton),
                     "the header shows no borrow button \(moment)", timeout: 10, file: file, line: line)
    }
}
