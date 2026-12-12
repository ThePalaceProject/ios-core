//
//  SettingsSpeechTests.swift
//  PalaceUITests
//
//  What VoiceOver says on the Settings tab. Pins today's labels, traits and
//  hints; a change to them updates SpokenText.swift.
//

import XCTest

final class SettingsSpeechTests: VoiceOverSpeechTestCase {

    /// Swiping through Settings speaks each row with its role, so a patron
    /// knows the Libraries row is a button and the Wi-Fi row is an off switch.
    func testSettings_SwipingThroughRows_SpeaksEachRowWithItsRole() throws {
        launch(scenario: FixtureLibrary.scenario, resetState: true)
        step("Open Settings") {
            openTab(AccessibilityID.TabBar.settingsTab)
            waitFor(app.descendants(matching: .any)[AccessibilityID.Settings.manageLibrariesButton],
                    "Settings has no Libraries row")
        }
        try step("VoiceOver reads the rows in order") {
            try startVoiceOver()
            XCTAssertEqual(try speech.current(), SpokenText.Settings.heading)
            try expectSpoken(SpokenText.Settings.libraries)
            try expectSpoken(SpokenText.Settings.wifiOnlySwitchOff)
            try expectSpoken(SpokenText.Settings.aboutApp)
            try expectSpoken(SpokenText.TabBar.selectedSettings)
        }
    }

    /// Each skip-interval picker speaks its name once and the chosen interval,
    /// so a patron hears which interval is set without opening the picker.
    func testSettings_SkipIntervalPickers_SpeakNameOnceAndTheInterval() throws {
        launch(scenario: FixtureLibrary.scenario, resetState: true)
        step("Open Settings") {
            openTab(AccessibilityID.TabBar.settingsTab)
            waitFor(app.descendants(matching: .any)["settings.skipForwardInterval"],
                    "Settings has no Skip Forward picker")
        }
        try step("VoiceOver reads both pickers with their values") {
            try startVoiceOver()
            try expectSpoken(SpokenText.Settings.skipForward30)
            XCTAssertEqual(try speech.next(), SpokenText.Settings.skipBack30)
        }
    }
}
