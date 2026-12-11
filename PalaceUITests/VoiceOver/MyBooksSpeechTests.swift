//
//  MyBooksSpeechTests.swift
//  PalaceUITests
//
//  What VoiceOver says on My Books after one borrow.
//

import XCTest

final class MyBooksSpeechTests: VoiceOverSpeechTestCase {

    /// The borrowed book is one button with its author and a hint; its
    /// buttons are not extra swipe stops.
    func testMyBooks_AfterBorrow_SpeaksTheBookRow() throws {
        launch(scenario: FixtureLibrary.scenario, resetState: true)
        signInWithLibraryCard()
        borrowFixtureBookFromDetailPage()
        step("Open My Books") {
            openTab(AccessibilityID.TabBar.myBooksTab)
            waitFor(app.descendants(matching: .any)[AccessibilityID.MyBooks.gridView], "My Books shows no shelf")
        }
        try step("VoiceOver reads the shelf") {
            try startVoiceOver()
            try expectSpoken(SpokenText.MyBooks.search)
            XCTAssertEqual(try speech.next(), SpokenText.MyBooks.sort)
            XCTAssertEqual(try speech.next(), SpokenText.fixtureBookRow)
            try expectSpoken(SpokenText.TabBar.selectedMyBooks)
        }
    }

    /// The row's buttons are offered in the Actions rotor by name, so a patron
    /// who moves by swiping can read or return without finding them by touch.
    func testMyBooks_BookRowActions_NameTheRowButtons() throws {
        launch(scenario: FixtureLibrary.scenario, resetState: true)
        signInWithLibraryCard()
        borrowFixtureBookFromDetailPage()
        step("Open My Books") {
            openTab(AccessibilityID.TabBar.myBooksTab)
            waitFor(app.descendants(matching: .any)[AccessibilityID.MyBooks.gridView], "My Books shows no shelf")
        }
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", AccessibilityID.BookList.cellPrefix))
            .firstMatch
        waitFor(row, "My Books shows no book row")
        try step("VoiceOver names the row's actions") {
            try startVoiceOver()
            try expectSpoken(SpokenText.fixtureBookRow)
            continueAfterFailure = true
            // A one-finger swipe down on the focused element is VoiceOver's
            // "next action" gesture; it speaks the action's name.
            row.swipeDown()
            XCTAssertEqual(try speech.current(), SpokenText.MyBooks.readAction)
            row.swipeDown()
            XCTAssertEqual(try speech.current(), SpokenText.MyBooks.returnAction)
        }
    }
}
