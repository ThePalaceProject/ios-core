//
//  SignInSpeechTests.swift
//  PalaceUITests
//
//  What VoiceOver says on a library's sign-in form before the patron types.
//

import XCTest

final class SignInSpeechTests: VoiceOverSpeechTestCase {

    /// The form speaks each field with its kind, and the Sign in button as
    /// dimmed until both fields hold text, so a patron hears why it does nothing.
    func testSignInForm_BeforeTyping_SpeaksFieldsAndDimmedSignIn() throws {
        launch(scenario: FixtureLibrary.scenario, resetState: true)
        step("Open the fixture library's sign-in form") {
            openTab(AccessibilityID.TabBar.settingsTab)
            tapWhenHittable(app.descendants(matching: .any)[AccessibilityID.Settings.manageLibrariesButton],
                            "Settings has no Libraries row")
            tapWhenHittable(app.staticTexts[FixtureLibrary.libraryName].firstMatch,
                            "the fixture library row takes no taps")
            waitFor(app.textFields[AccessibilityID.SignIn.barcodeField], "the sign-in form has no barcode field")
        }
        try step("VoiceOver reads the form") {
            try startVoiceOver()
            try expectSpoken(SpokenText.SignIn.heading)
            try expectSpoken(SpokenText.SignIn.libraryName)
            try expectSpoken(SpokenText.SignIn.barcodeField)
            try expectSpoken(SpokenText.SignIn.pinField)
            try expectSpoken(SpokenText.SignIn.showPIN)
            try expectSpoken(SpokenText.SignIn.signInDimmed)
        }
    }
}
