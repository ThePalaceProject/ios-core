//
//  AddLibrarySpeechTests.swift
//  PalaceUITests
//
//  What VoiceOver says on the Add Library sheet.
//

import XCTest

final class AddLibrarySpeechTests: VoiceOverSpeechTestCase {

    /// VoiceOver reaches a Close button on the Add Library sheet, and activating
    /// it closes the sheet without adding a library.
    func testAddLibrary_CloseButton_IsSpokenAndClosesWithoutAdding() throws {
        launch(scenario: FixtureLibrary.scenario, resetState: true)
        let libraryRows = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "\(AccessibilityID.Libraries.row)."))
        var rowsBefore = 0
        step("Open Add Library") {
            openTab(AccessibilityID.TabBar.settingsTab)
            tapWhenHittable(app.descendants(matching: .any)[AccessibilityID.Settings.manageLibrariesButton],
                            "Settings has no Libraries row")
            waitFor(libraryRows.firstMatch, "the Libraries list shows no library")
            rowsBefore = libraryRows.count
            tapWhenHittable(app.descendants(matching: .any)[AccessibilityID.Libraries.addLibraryButton],
                            "the Libraries list has no Add Library button")
            waitFor(app.searchFields.firstMatch, "the Add Library sheet did not open")
        }
        try step("VoiceOver reads Close, then the sheet's title") {
            try startVoiceOver()
            // First focus lands on Close or on the title, and its utterance can
            // start with the app name, so the order is asserted from Close.
            let first = try speech.current()
            let close = first.hasSuffix(SpokenText.AddLibrary.closeButton) ? first : try speech.previous()
            XCTAssertTrue(close.hasSuffix(SpokenText.AddLibrary.closeButton), "spoke \"\(close)\"")
            XCTAssertEqual(try speech.next(), SpokenText.AddLibrary.heading)
        }
        step("Close the sheet with VoiceOver") {
            app.buttons[AccessibilityID.Libraries.addLibraryCloseButton].doubleTap()
            waitUntil(NSPredicate(format: "exists == false"), on: app.searchFields.firstMatch,
                      "the Add Library sheet is still open after Close")
            waitFor(libraryRows.firstMatch, "the Libraries list is not shown after Close")
            XCTAssertEqual(libraryRows.count, rowsBefore, "Close changed the Libraries list")
        }
    }
}
