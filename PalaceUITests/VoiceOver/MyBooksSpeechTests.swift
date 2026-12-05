//
//  MyBooksSpeechTests.swift
//  PalaceUITests
//
//  What VoiceOver says on My Books after one borrow.
//

import XCTest

final class MyBooksSpeechTests: VoiceOverSpeechTestCase {

    /// The borrowed book is one button with its author and a hint, and the
    /// row's actions are offered through the rotor rather than as extra stops.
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
}
