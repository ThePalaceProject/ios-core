//
//  AudiobookSeekBarJourneyTests.swift
//  PalaceUITests
//
//  A sighted patron seeks with the in-app player's seek bar, with VoiceOver off,
//  while the fixture audiobook plays its silent ten-minute track.
//

import XCTest

final class AudiobookSeekBarJourneyTests: JourneyTestCase {

    /// A press held on the bar, then lifted, seeks to that point, and the bar
    /// then follows playback again. The drag cancel that runs after each lift
    /// must not drop this seek.
    func testSeekBar_PressHeldThenLifted_SeeksThereAndFollowsPlayback() {
        let bar = openPlayingAudiobook()
        step("Hold a press at three quarters of the bar, then lift") {
            bar.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5)).press(forDuration: 0.8)
            assertSeeks(bar, to: 0.75)
        }
    }

    /// A drag along the bar seeks to where the finger lifts, and the bar then
    /// follows playback again.
    func testSeekBar_DraggedAndLifted_SeeksThereAndFollowsPlayback() {
        let bar = openPlayingAudiobook()
        step("Drag from three quarters to one quarter of the bar, then lift") {
            bar.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5))
                .press(forDuration: 0.3, thenDragTo: bar.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)))
            assertSeeks(bar, to: 0.25)
        }
    }

    // MARK: - Steps

    private static let scenario = "journey_audiobook_playback"

    /// The position lands near `fraction` of the chapter, then keeps advancing.
    private func assertSeeks(_ bar: XCUIElement, to fraction: Double) {
        let target = Int(fraction * FixtureLibraryAudiobook.chapterSeconds)
        // Playback keeps running while the seek lands, so allow a few seconds past it.
        let landed = NSPredicate { _, _ in (target - 5...target + 15).contains(self.elapsedSeconds(bar)) }
        waitUntil(landed, on: bar, "the bar did not seek near \(target) s; it shows \(elapsedSeconds(bar)) s", timeout: 10)
        let afterSeek = elapsedSeconds(bar)
        let advanced = NSPredicate { _, _ in self.elapsedSeconds(bar) > afterSeek }
        waitUntil(advanced, on: bar, "the bar stopped following playback at \(afterSeek) s", timeout: 10)
    }

    /// Borrows the audiobook, opens it in the in-app player from My Books and
    /// waits until it plays.
    private func openPlayingAudiobook() -> XCUIElement {
        launch(scenario: Self.scenario, resetState: true, arguments: FixtureLibraryAudiobook.inAppPlayerArguments)
        signInWithLibraryCard()
        borrowAudiobookFromDetailPage()
        let bar = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Playback position")).firstMatch
        step("Open the audiobook from My Books and let it play") {
            openTab(AccessibilityID.TabBar.myBooksTab)
            waitUntil(NSPredicate(format: "enabled == true"), on: shelfListenButton(), "the shelf's Listen button is not ready")
            shelfListenButton().tap()
            waitFor(bar, "the player shows no seek bar", timeout: 60)
            waitFor(app.buttons["Pause"], "the player never started playing", timeout: 60)
            let started = elapsedSeconds(bar)
            let advanced = NSPredicate { _, _ in self.elapsedSeconds(bar) > started }
            // The fixture track can take a while to start on a loaded machine.
            waitUntil(advanced, on: bar, "the position did not advance, so the track is not playing", timeout: 30)
        }
        return bar
    }

    /// Chapter seconds from the seek bar's value, "15%, 1:30".
    private func elapsedSeconds(_ bar: XCUIElement) -> Int {
        let value = (bar.value as? String) ?? ""
        let time = value.split(separator: ",").last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return time.split(separator: ":").compactMap { Int($0) }.reduce(0) { $0 * 60 + $1 }
    }
}
