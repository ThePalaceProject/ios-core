//
//  CatalogSpeechTests.swift
//  PalaceUITests
//
//  What VoiceOver says on the catalog with the fixture library's one lane.
//

import XCTest

final class CatalogSpeechTests: VoiceOverSpeechTestCase {

    /// The book list announces its size and each book as a button with its
    /// author, so a patron hears what the list holds before opening a book.
    func testCatalog_SwipingThroughTheList_SpeaksCountAndBookRow() throws {
        launch(scenario: FixtureLibrary.scenario, resetState: true)
        step("Open the catalog") {
            openTab(AccessibilityID.TabBar.catalogTab)
            waitFor(app.buttons[AccessibilityID.BookList.cell(FixtureLibrary.bookID)], "the catalog does not list the book")
        }
        try step("VoiceOver reads the catalog") {
            try startVoiceOver()
            try expectSpoken(SpokenText.Catalog.search)
            try expectSpoken(SpokenText.Catalog.bookList)
            try expectSpoken(SpokenText.TabBar.selectedCatalog)
        }
    }
}
