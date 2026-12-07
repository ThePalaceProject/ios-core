//
//  BookDetailSpeechTests.swift
//  PalaceUITests
//
//  What VoiceOver says on a book's detail page before it is borrowed.
//

import XCTest

final class BookDetailSpeechTests: VoiceOverSpeechTestCase {

    /// The title and section headings are headings and Borrow is a button, in reading
    /// order, so a patron can jump between sections and reach the action after the title.
    func testBookDetail_BeforeBorrow_SpeaksTitleAuthorAndBorrowButton() throws {
        launch(scenario: FixtureLibrary.scenario, resetState: true)
        step("Open the book's detail page") {
            openTab(AccessibilityID.TabBar.catalogTab)
            let row = waitFor(app.buttons[AccessibilityID.BookList.cell(FixtureLibrary.bookID)],
                              "the catalog does not list the book")
            tapWhenHittable(row.staticTexts[FixtureLibrary.bookTitle], "the catalog row's title takes no taps")
            waitFor(app.staticTexts[AccessibilityID.BookDetail.title], "the book detail page did not open")
        }
        try step("VoiceOver reads the detail page") {
            try startVoiceOver()
            try expectSpoken(SpokenText.BookDetail.title)
            XCTAssertEqual(try speech.next(), SpokenText.BookDetail.author)
            XCTAssertEqual(try speech.next(), SpokenText.BookDetail.borrow)
            try expectSpoken(SpokenText.BookDetail.descriptionHeading)
            try expectSpoken(SpokenText.BookDetail.informationHeading)
            try expectSpoken(SpokenText.BookDetail.format)
        }
    }

    /// At the largest text size the INFORMATION heading is hyphenated on screen, and
    /// VoiceOver still reads the plain word as a heading.
    func testBookDetail_AtLargestTextSize_SpeaksInformationHeadingAsOneWord() throws {
        launch(scenario: FixtureLibrary.scenario, resetState: true,
               arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        step("Open the book's detail page") {
            openTab(AccessibilityID.TabBar.catalogTab)
            let row = waitFor(app.buttons[AccessibilityID.BookList.cell(FixtureLibrary.bookID)],
                              "the catalog does not list the book")
            tapWhenHittable(row.staticTexts[FixtureLibrary.bookTitle], "the catalog row's title takes no taps")
            waitFor(app.staticTexts[AccessibilityID.BookDetail.title], "the book detail page did not open")
        }
        try step("VoiceOver reads the INFORMATION heading") {
            try startVoiceOver()
            try expectSpoken(SpokenText.BookDetail.informationHeading)
        }
    }

    /// The fixture's short description fits, so no More button is read, and the
    /// collapsed header's hidden copy of the title is never a stop.
    func testBookDetail_ShortDescription_SpeaksTitleOnceAndNoMoreButton() throws {
        launch(scenario: FixtureLibrary.scenario, resetState: true)
        step("Open the book's detail page") {
            openTab(AccessibilityID.TabBar.catalogTab)
            let row = waitFor(app.buttons[AccessibilityID.BookList.cell(FixtureLibrary.bookID)],
                              "the catalog does not list the book")
            tapWhenHittable(row.staticTexts[FixtureLibrary.bookTitle], "the catalog row's title takes no taps")
            waitFor(app.staticTexts[AccessibilityID.BookDetail.title], "the book detail page did not open")
        }
        try step("VoiceOver reads from the title to the first information row") {
            try startVoiceOver()
            try expectSpoken(SpokenText.BookDetail.title)
            try expectSpoken(SpokenText.BookDetail.format)
            let heard = speech.transcript.utterances
            XCTAssertFalse(heard.contains { $0.hasPrefix(SpokenText.BookDetail.more) }, "Heard:\n\(speech.transcript)")
            XCTAssertEqual(heard.filter { $0.contains(FixtureLibrary.bookTitle) }.count, 1,
                           "Heard:\n\(speech.transcript)")
        }
    }
}
