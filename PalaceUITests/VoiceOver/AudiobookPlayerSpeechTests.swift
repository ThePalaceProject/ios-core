//
//  AudiobookPlayerSpeechTests.swift
//  PalaceUITests
//
//  What VoiceOver says and does on the in-app audiobook player's seek bar,
//  while the fixture audiobook plays its silent ten-minute track.
//

import XCTest

final class AudiobookPlayerSpeechTests: VoiceOverSpeechTestCase {

    /// While the book plays, VoiceOver stays on the seek bar, and a swipe up
    /// moves the position forward by the 30 second skip interval.
    func testSeekBar_WhilePlaying_KeepsFocusAndSwipeUpSkipsForward() throws {
        let bar = try openPlayingAudiobook()
        try step("VoiceOver stays on the seek bar while the book plays") {
            try startVoiceOver()
            continueAfterFailure = true
            bar.tap()
            let focused = try speech.current()
            XCTAssertTrue(focused.hasPrefix(SpokenText.AudiobookPlayer.seekBarPrefix), "VoiceOver said \"\(focused)\"")
            wait(seconds: 5)
            let later = try speech.current()
            XCTAssertTrue(later.hasPrefix(SpokenText.AudiobookPlayer.seekBarPrefix),
                          "focus left the seek bar during playback: VoiceOver said \"\(later)\"")
        }
        try step("A swipe up skips forward") {
            let before = elapsedSeconds(bar)
            swipeToAdjust(.up)
            let after = elapsedSeconds(bar)
            // Playback keeps running, so the step lands a few seconds past +30.
            XCTAssertGreaterThanOrEqual(after - before, Self.step, "the position moved from \(before) s to \(after) s")
            XCTAssertLessThan(after - before, Self.step + 10, "the position moved from \(before) s to \(after) s")
            let spoken = try speech.current()
            let spokenSeconds = Self.seconds(in: spoken) ?? -1
            XCTAssertTrue((Self.step...Self.step + 3).contains(spokenSeconds - before),
                          "VoiceOver did not read a time one step after \(Self.timecode(before)): \"\(spoken)\"")
        }
    }

    /// With the book paused, a swipe up moves the position forward 30 s and a
    /// swipe down moves it back 30 s, and VoiceOver reads each new time.
    func testSeekBar_WhilePaused_SwipeUpAndDownMoveThePosition() throws {
        let bar = try openPlayingAudiobook()
        step("Pause the book") {
            tapWhenHittable(app.buttons[SpokenText.AudiobookPlayer.pauseLabel], "the player offers no Pause button")
            waitFor(app.buttons[SpokenText.AudiobookPlayer.playLabel], "the player did not pause")
        }
        try step("A swipe up skips forward and a swipe down skips back") {
            try startVoiceOver()
            continueAfterFailure = true
            bar.tap()
            let focused = try speech.current()
            XCTAssertTrue(focused.hasPrefix(SpokenText.AudiobookPlayer.seekBarPrefix), "VoiceOver said \"\(focused)\"")
            let start = elapsedSeconds(bar)

            swipeToAdjust(.up)
            let forward = elapsedSeconds(bar)
            let spokenForward = try speech.current()
            let forwardSeconds = Self.seconds(in: spokenForward) ?? -1
            // The spoken target is rounded and the shown time is floored, so
            // they can differ by one second.
            XCTAssertTrue((Self.step...Self.step + 1).contains(forwardSeconds - start),
                          "a swipe up from \(Self.timecode(start)) read \"\(spokenForward)\"")
            XCTAssertGreaterThanOrEqual(forward - start, Self.step - 1,
                                        "a swipe up moved the position from \(start) s to \(forward) s")

            let beforeBack = elapsedSeconds(bar)
            swipeToAdjust(.down)
            let shownBack = elapsedSeconds(bar)
            let spokenBack = try speech.current()
            let backSeconds = Self.seconds(in: spokenBack) ?? -1
            XCTAssertTrue((Self.step - 1...Self.step + 1).contains(beforeBack - backSeconds),
                          "a swipe down from \(Self.timecode(beforeBack)) read \"\(spokenBack)\"")
            XCTAssertGreaterThanOrEqual(beforeBack - shownBack, Self.step - 10,
                                        "a swipe down moved the position from \(beforeBack) s to \(shownBack) s")
            XCTAssertTrue(app.buttons[SpokenText.AudiobookPlayer.playLabel].exists, "the steps resumed playback")
        }
    }

    /// After VoiceOver is turned off with the player open, a press on the bar
    /// seeks again: the drag gesture comes back when VoiceOver stops.
    func testSeekBar_AfterVoiceOverIsTurnedOff_PressSeeks() throws {
        let bar = try openPlayingAudiobook()
        try step("VoiceOver reads the bar, then is turned off") {
            try startVoiceOver()
            bar.tap()
            let focused = try speech.current()
            XCTAssertTrue(focused.hasPrefix(SpokenText.AudiobookPlayer.seekBarPrefix), "VoiceOver said \"\(focused)\"")
            try speech.disable()
            wait(seconds: 2)
        }
        step("A press on the bar seeks there") {
            bar.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5)).press(forDuration: 0.8)
            assertSeeks(bar, to: 0.75)
        }
    }

    // MARK: - Steps

    /// The default skip interval, in seconds.
    private static let step = 30

    private enum Direction { case up, down }

    /// VoiceOver's adjust gesture. A swipe that starts on the 44 pt bar is too
    /// short for VoiceOver to read; a window-long swipe adjusts the focused
    /// element, as it does for the native playback speed slider.
    private func swipeToAdjust(_ direction: Direction) {
        switch direction {
        case .up: app.swipeUp()
        case .down: app.swipeDown()
        }
        wait(seconds: 1)
    }

    /// Borrows the audiobook, opens it in the in-app player from My Books and
    /// waits until playback has moved the position.
    private func openPlayingAudiobook() throws -> XCUIElement {
        launch(scenario: Self.scenario, resetState: true, arguments: FixtureLibraryAudiobook.inAppPlayerArguments)
        signInWithLibraryCard()
        borrowAudiobookFromDetailPage()
        let bar = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", SpokenText.AudiobookPlayer.seekBarLabel)).firstMatch
        step("Open the audiobook from My Books and let it play") {
            openTab(AccessibilityID.TabBar.myBooksTab)
            waitUntil(NSPredicate(format: "enabled == true"), on: shelfListenButton(), "the shelf's Listen button is not ready")
            shelfListenButton().tap()
            waitFor(bar, "the player shows no seek bar", timeout: 60)
            waitFor(app.buttons[SpokenText.AudiobookPlayer.pauseLabel], "the player never started playing", timeout: 60)
            let started = elapsedSeconds(bar)
            wait(seconds: 3)
            XCTAssertGreaterThan(elapsedSeconds(bar), started, "the position did not advance, so the track is not playing")
        }
        return bar
    }

    private static let scenario = "journey_audiobook_playback"

    /// The chapter seconds of the first "m:ss" time in an utterance.
    private static func seconds(in utterance: String) -> Int? {
        guard let range = utterance.range(of: #"\d+:\d{2}"#, options: .regularExpression) else { return nil }
        return utterance[range].split(separator: ":").compactMap { Int($0) }.reduce(0) { $0 * 60 + $1 }
    }

    private static func timecode(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func wait(seconds: TimeInterval) {
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "wait \(seconds) s")], timeout: seconds)
    }
}
