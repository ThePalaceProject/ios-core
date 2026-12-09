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
        step("Open Add Library") {
            openTab(AccessibilityID.TabBar.settingsTab)
            tapWhenHittable(app.descendants(matching: .any)[AccessibilityID.Settings.manageLibrariesButton],
                            "Settings has no Libraries row")
            tapWhenHittable(app.descendants(matching: .any)[AccessibilityID.Libraries.addLibraryButton],
                            "the Libraries list has no Add Library button")
            waitFor(app.searchFields.firstMatch, "the Add Library sheet did not open")
        }
        try step("VoiceOver reads the sheet's title and Close button") {
            try startVoiceOver()
            try expectSpoken(SpokenText.AddLibrary.heading)
            try expectSpoken(SpokenText.AddLibrary.closeButton)
        }
        step("Close the sheet with VoiceOver") {
            app.buttons[AccessibilityID.Libraries.addLibraryCloseButton].doubleTap()
            waitUntil(NSPredicate(format: "exists == false"), on: app.searchFields.firstMatch,
                      "the Add Library sheet is still open after Close")
            let rows = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH %@", "\(AccessibilityID.Libraries.row)."))
            XCTAssertEqual(rows.count, 1, "Close added a library")
        }
    }
}
