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

    /// After a borrow with VoiceOver on, the status is spoken first and focus
    /// then lands on Read, so the patron can open the book with one double tap.
    func testBorrow_WithVoiceOver_FocusLandsOnReadAfterStatus() throws {
        launch(scenario: FixtureLibrary.scenario, resetState: true)
        signInWithLibraryCard()
        step("Open the book's detail page") {
            openTab(AccessibilityID.TabBar.catalogTab)
            dismissSavePasswordPromptIfShown()
            let row = waitFor(app.buttons[AccessibilityID.BookList.cell(FixtureLibrary.bookID)],
                              "the catalog does not list the book")
            tapWhenHittable(row.staticTexts[FixtureLibrary.bookTitle], "the catalog row's title takes no taps")
            waitFor(app.staticTexts[AccessibilityID.BookDetail.title], "the book detail page did not open")
        }
        try step("Borrow with VoiceOver gestures") {
            try startVoiceOver()
            try expectSpoken(SpokenText.BookDetail.borrow)
            // The catalog row underneath has its own Get button; use the one on screen.
            let get = hittable(app.buttons.matching(identifier: AccessibilityID.BookDetail.getButton),
                               "the detail page's Get button is not on screen")
            get.doubleTap()
            waitFor(app.buttons.matching(identifier: AccessibilityID.BookDetail.readButton).firstMatch,
                    "the borrowed book never became readable", timeout: 60)
        }
        try step("VoiceOver speaks the latest status, then moves to Read") {
            let heard = try utterancesUntilFocusSettles()
            assertBorrowSpeech(heard)
        }
    }

    /// At a large text size the return sheet's content is taller than the sheet and scrolls.
    /// Focus still lands on the book title, and a swipe reaches Return Loan below it.
    func testReturnSheet_AtExtraLargeText_FocusesTitleThenReachesReturnLoan() throws {
        launch(scenario: FixtureLibrary.scenario, resetState: true,
               arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL"])
        signInWithLibraryCard()
        borrowFixtureBookFromDetailPage()
        try step("Open the return sheet with VoiceOver gestures") {
            try startVoiceOver()
            let returnButton = hittable(app.buttons.matching(identifier: AccessibilityID.BookDetail.returnButton),
                                        "the detail page's Return button is not on screen")
            returnButton.doubleTap()
            waitFor(app.staticTexts.matching(NSPredicate(format: "identifier == %@ AND label ==[c] %@",
                                                         AccessibilityID.BookDetail.halfSheet, "Returning")).firstMatch,
                    "the return sheet did not open")
        }
        try step("Focus is on the title, and Return Loan follows the author") {
            // The sheet moves focus to the title a moment after it opens.
            var spoken = try speech.current()
            let deadline = Date().addingTimeInterval(3)
            while spoken != SpokenText.ReturnSheet.title, Date() < deadline {
                _ = XCTWaiter().wait(for: [XCTestExpectation(description: "focus moves")], timeout: 0.25)
                spoken = try speech.current()
            }
            XCTAssertEqual(spoken, SpokenText.ReturnSheet.title, "Heard:\n\(speech.transcript)")
            XCTAssertEqual(try speech.next(), SpokenText.ReturnSheet.author)
            try expectSpoken(SpokenText.ReturnSheet.returnLoan, maxSteps: 4)
        }
    }

    /// The fixture download finishes at once, so only its completion is
    /// spoken, and Read is the last thing VoiceOver says.
    private func assertBorrowSpeech(_ heard: [String], file: StaticString = #filePath, line: UInt = #line) {
        let transcript = "Heard:\n\(speech.transcript)"
        XCTAssertFalse(heard.contains(SpokenText.BorrowSheet.borrowed), transcript, file: file, line: line)
        XCTAssertFalse(heard.contains(SpokenText.BorrowSheet.downloadStarted), transcript, file: file, line: line)
        XCTAssertEqual(Array(heard.suffix(2)), [SpokenText.BorrowSheet.downloadCompleted, SpokenText.BorrowSheet.read],
                       transcript, file: file, line: line)
    }

    /// Reads what VoiceOver says four times a second until it says Read or
    /// 20 seconds pass, and returns each change in order. `current()` reports
    /// announcements as well as the focused element; a message shorter than
    /// the sampling interval can be missed, so the order check is the strict one.
    private func utterancesUntilFocusSettles() throws -> [String] {
        var heard: [String] = []
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            let spoken = try speech.current()
            if heard.last != spoken { heard.append(spoken) }
            if spoken == SpokenText.BorrowSheet.read { break }
            _ = XCTWaiter().wait(for: [XCTestExpectation(description: "speech moves on")], timeout: 0.25)
        }
        return heard
    }
}
