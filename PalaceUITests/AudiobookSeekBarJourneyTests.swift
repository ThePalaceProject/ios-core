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
            assertSeeks(bar, to: 0.75) {
                bar.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5)).press(forDuration: 0.8)
            }
        }
    }

    /// A drag along the bar seeks to where the finger lifts, and the bar then
    /// follows playback again.
    func testSeekBar_DraggedAndLifted_SeeksThereAndFollowsPlayback() {
        let bar = openPlayingAudiobook()
        step("Drag from three quarters to one quarter of the bar, then lift") {
            assertSeeks(bar, to: 0.25) {
                bar.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5))
                    .press(forDuration: 0.3, thenDragTo: bar.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)))
            }
        }
    }
}
