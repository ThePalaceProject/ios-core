//  NowPlayingDryStreamShapeTests.swift
//
//  Code 403 fires when the coordinator believes audio is playing and no Now
//  Playing write landed for over 30 s. These tests pin the fields the event
//  carries so a real stall (engine playing, position frozen) can be told apart
//  from a stopped engine, an interruption, or a suspended app.

import AVFoundation
import MediaPlayer
import UIKit
import XCTest
@testable import Palace
@testable import PalaceAudiobookToolkit

@MainActor
final class NowPlayingDryStreamShapeTests: XCTestCase {

    private var coordinator: NowPlayingCoordinator!
    private var notificationCenter: NotificationCenter!
    private let clock = LockIsolated<Date>(Date(timeIntervalSinceReferenceDate: 2_000_000))
    private let engine = LockIsolated<NowPlayingEngineReading?>(nil)
    private let logged = LockIsolated<[[String: Any]]>([])

    private var t0: Date { Date(timeIntervalSinceReferenceDate: 2_000_000) }

    override func setUp() {
        super.setUp()
        clock.value = t0
        engine.value = nil
        logged.value = []
        notificationCenter = NotificationCenter()
        coordinator = NowPlayingCoordinator(
            applicationStateProvider: { .active },
            dryStreamLogger: { [logged] _, metadata in
                logged.withValue { $0.append(metadata ?? [:]) }
            },
            now: { [clock] in clock.value },
            infoCenter: SpyNowPlayingInfoCenter(),
            engineProbe: { [engine] in engine.value },
            notificationCenter: notificationCenter
        )
    }

    override func tearDown() {
        coordinator = nil
        notificationCenter = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func reading(playing: Bool = true, waiting: Bool = false, offset: TimeInterval?) -> NowPlayingEngineReading {
        NowPlayingEngineReading(isPlaying: playing, isWaitingForData: waiting, bookOffset: offset)
    }

    private func writePlayingTick(elapsed: TimeInterval = 10) {
        coordinator.updateNowPlaying(
            title: "Chapter 1", artist: nil, album: nil,
            elapsed: elapsed, duration: 600, isPlaying: true, playbackRate: .normalTime
        )
    }

    private func checkAfter(_ seconds: TimeInterval) -> [String: Any]? {
        clock.value = t0.addingTimeInterval(seconds)
        coordinator.applicationDidBecomeActive()
        return logged.value.last
    }

    private func postInterruption(_ type: AVAudioSession.InterruptionType) {
        notificationCenter.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue]
        )
    }

    // MARK: - Classification table

    /// No player is bound, so nothing is known about the audio.
    func testShape_WhenNoEngine_IsEngineUnbound() {
        let shape = DryStreamShape.classify(engine: nil, engineAtLastUpdate: nil, interruptionActive: false)
        XCTAssertEqual(shape, .engineUnbound)
    }

    /// An open interruption explains silence even when the player still reports a rate.
    func testShape_WhenInterruptionActive_IsInterruptedEvenIfEngineReportsPlaying() {
        let shape = DryStreamShape.classify(
            engine: reading(offset: 100), engineAtLastUpdate: reading(offset: 100), interruptionActive: true)
        XCTAssertEqual(shape, .interrupted)
    }

    /// The player stopped but the coordinator was never told.
    func testShape_WhenEngineNotPlaying_IsEngineNotPlaying() {
        let shape = DryStreamShape.classify(
            engine: reading(playing: false, offset: 100), engineAtLastUpdate: reading(offset: 100), interruptionActive: false)
        XCTAssertEqual(shape, .engineNotPlaying)
    }

    /// The player wants to play and has no data: a buffering stall.
    func testShape_WhenEngineWaitingForData_IsWaitingForData() {
        let shape = DryStreamShape.classify(
            engine: reading(waiting: true, offset: 100), engineAtLastUpdate: reading(offset: 100), interruptionActive: false)
        XCTAssertEqual(shape, .waitingForData)
    }

    /// Without a position at both ends the advance cannot be measured.
    func testShape_WhenNoBaselineReading_IsPlayingAdvanceUnknown() {
        let shape = DryStreamShape.classify(engine: reading(offset: 100), engineAtLastUpdate: nil, interruptionActive: false)
        XCTAssertEqual(shape, .playingAdvanceUnknown)
    }

    func testShape_WhenCurrentOffsetMissing_IsPlayingAdvanceUnknown() {
        let shape = DryStreamShape.classify(
            engine: reading(offset: nil), engineAtLastUpdate: reading(offset: 100), interruptionActive: false)
        XCTAssertEqual(shape, .playingAdvanceUnknown)
    }

    func testShape_WhenBaselineOffsetMissing_IsPlayingAdvanceUnknown() {
        let shape = DryStreamShape.classify(
            engine: reading(offset: 100), engineAtLastUpdate: reading(offset: nil), interruptionActive: false)
        XCTAssertEqual(shape, .playingAdvanceUnknown)
    }

    /// Audio kept moving while no write landed: the HelpSpot 17865 shape.
    func testShape_WhenOffsetAdvancedPastTolerance_IsPlayingPositionMoved() {
        let shape = DryStreamShape.classify(
            engine: reading(offset: 101.01), engineAtLastUpdate: reading(offset: 100), interruptionActive: false)
        XCTAssertEqual(shape, .playingPositionMoved)
    }

    /// A jump backwards is movement too, not a frozen position.
    func testShape_WhenOffsetMovedBackwards_IsPlayingPositionMoved() {
        let shape = DryStreamShape.classify(
            engine: reading(offset: 70), engineAtLastUpdate: reading(offset: 100), interruptionActive: false)
        XCTAssertEqual(shape, .playingPositionMoved)
    }

    /// Player says playing and the position did not move beyond jitter: a true stall.
    func testShape_WhenOffsetMovedExactlyTolerance_IsPlayingFrozen() {
        let shape = DryStreamShape.classify(
            engine: reading(offset: 101), engineAtLastUpdate: reading(offset: 100), interruptionActive: false)
        XCTAssertEqual(shape, .playingFrozen)
    }

    // MARK: - Fields on the 403 event

    func testCheck_WhenEngineAdvancedSinceLastUpdate_ReportsAdvanceAndMovedShape() {
        engine.value = reading(offset: 100)
        writePlayingTick()
        engine.value = reading(offset: 145)

        let metadata = checkAfter(45)

        XCTAssertEqual(logged.value.count, 1)
        XCTAssertEqual(metadata?["dryStreamShape"] as? String, DryStreamShape.playingPositionMoved.rawValue)
        XCTAssertEqual(metadata?["engineAdvanceSeconds"] as? Double ?? -1, 45, accuracy: 0.001)
        XCTAssertEqual(metadata?["engineIsPlaying"] as? Bool, true)
        XCTAssertEqual(metadata?["engineIsWaitingForData"] as? Bool, false)
        XCTAssertEqual(metadata?["interruptionActive"] as? Bool, false)
    }

    /// The 403 still fires when the engine stopped; the event says so instead of being dropped.
    func testCheck_WhenEngineStoppedWithoutTellingCoordinator_StillLogsWithEngineNotPlaying() {
        engine.value = reading(offset: 100)
        writePlayingTick()
        engine.value = reading(playing: false, offset: 112)

        let metadata = checkAfter(600)

        XCTAssertEqual(logged.value.count, 1)
        XCTAssertEqual(metadata?["dryStreamShape"] as? String, DryStreamShape.engineNotPlaying.rawValue)
        XCTAssertEqual(metadata?["engineIsPlaying"] as? Bool, false)
        XCTAssertEqual(metadata?["engineAdvanceSeconds"] as? Double ?? -1, 12, accuracy: 0.001)
        XCTAssertEqual(metadata?["secondsSinceLastUpdate"] as? Double ?? -1, 600, accuracy: 0.001)
    }

    func testCheck_WhenNoEngineBound_ReportsUnboundWithoutEngineFields() {
        writePlayingTick()

        let metadata = checkAfter(45)

        XCTAssertEqual(metadata?["dryStreamShape"] as? String, DryStreamShape.engineUnbound.rawValue)
        XCTAssertNil(metadata?["engineIsPlaying"])
        XCTAssertNil(metadata?["engineAdvanceSeconds"])
    }

    /// After a clear, a new book's position must not be measured against the old book's.
    func testCheck_AfterClearAndReplay_DoesNotMeasureAdvanceAgainstPreviousBook() {
        engine.value = reading(offset: 5_000)
        writePlayingTick()
        coordinator.clearNowPlaying()
        coordinator.setPlaybackState(playing: true)
        engine.value = reading(offset: 10)

        let metadata = checkAfter(48)

        XCTAssertEqual(logged.value.count, 1)
        XCTAssertEqual(metadata?["dryStreamShape"] as? String, DryStreamShape.playingAdvanceUnknown.rawValue)
        XCTAssertNil(metadata?["engineAdvanceSeconds"])
    }

    /// A pause/play write refreshes the last write but not the last full update; both are reported.
    func testCheck_ReportsSecondsSinceLastWriteSeparatelyFromLastUpdate() {
        writePlayingTick()
        clock.value = t0.addingTimeInterval(20)
        coordinator.setPlaybackState(playing: true)

        let metadata = checkAfter(45)

        XCTAssertEqual(metadata?["secondsSinceLastUpdate"] as? Double ?? -1, 45, accuracy: 0.001)
        XCTAssertEqual(metadata?["secondsSinceLastWrite"] as? Double ?? -1, 25, accuracy: 0.001)
    }

    func testCheck_WhenInterruptionBeganAndDidNotEnd_ReportsInterrupted() async {
        engine.value = reading(offset: 100)
        writePlayingTick()

        postInterruption(.began)
        await awaitConditionAsync { [coordinator] in coordinator?.isAudioSessionInterrupted == true }
        let metadata = checkAfter(45)

        XCTAssertEqual(metadata?["dryStreamShape"] as? String, DryStreamShape.interrupted.rawValue)
        XCTAssertEqual(metadata?["interruptionActive"] as? Bool, true)
    }

    func testCheck_WhenInterruptionEnded_DoesNotReportInterrupted() async {
        engine.value = reading(offset: 100)
        writePlayingTick()

        postInterruption(.began)
        await awaitConditionAsync { [coordinator] in coordinator?.isAudioSessionInterrupted == true }
        postInterruption(.ended)
        await awaitConditionAsync { [coordinator] in coordinator?.isAudioSessionInterrupted == false }
        let metadata = checkAfter(45)

        XCTAssertEqual(metadata?["dryStreamShape"] as? String, DryStreamShape.playingFrozen.rawValue)
        XCTAssertEqual(metadata?["interruptionActive"] as? Bool, false)
    }

    /// A gap close to the time spent in the background points at a suspended app.
    func testCheck_ReportsSecondsSinceEnteringBackground() async {
        writePlayingTick()
        clock.value = t0.addingTimeInterval(5)

        notificationCenter.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        await awaitConditionAsync { [coordinator] in coordinator?.lastEnteredBackgroundAt != nil }
        let metadata = checkAfter(605)

        XCTAssertEqual(metadata?["secondsSinceEnteredBackground"] as? Double ?? -1, 600, accuracy: 0.001)
    }

    // MARK: - Precedence

    /// With no player there is nothing to classify, even during an interruption.
    func testShape_WhenNoEngineAndInterruptionActive_IsEngineUnbound() {
        let shape = DryStreamShape.classify(engine: nil, engineAtLastUpdate: nil, interruptionActive: true)
        XCTAssertEqual(shape, .engineUnbound)
    }

    /// An interruption explains a stopped player, so it is reported first.
    func testShape_WhenInterruptionActiveAndEngineNotPlaying_IsInterrupted() {
        let shape = DryStreamShape.classify(
            engine: reading(playing: false, offset: 100), engineAtLastUpdate: reading(offset: 100), interruptionActive: true)
        XCTAssertEqual(shape, .interrupted)
    }

    // MARK: - Stale evidence

    /// iOS does not always send `.ended` (a patron can resume from the UI after
    /// a call), so playback seen by an update ends the interruption.
    func testCheck_WhenPlayerPlaysAfterInterruptionWithoutEnded_DoesNotReportInterrupted() async {
        engine.value = reading(offset: 100)
        postInterruption(.began)
        await awaitConditionAsync { [coordinator] in coordinator?.isAudioSessionInterrupted == true }

        writePlayingTick()
        let metadata = checkAfter(45)

        XCTAssertEqual(metadata?["dryStreamShape"] as? String, DryStreamShape.playingFrozen.rawValue)
        XCTAssertEqual(metadata?["interruptionActive"] as? Bool, false)
    }

    func testClear_EndsInterruption() async {
        postInterruption(.began)
        await awaitConditionAsync { [coordinator] in coordinator?.isAudioSessionInterrupted == true }

        coordinator.clearNowPlaying()

        XCTAssertFalse(coordinator.isAudioSessionInterrupted)
    }

    /// Control Center and banners make the app active again without a
    /// background visit, so an older visit must not be reported a second time.
    func testCheck_SecondActivationWithoutBackground_OmitsBackgroundField() async {
        writePlayingTick()
        notificationCenter.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        await awaitConditionAsync { [coordinator] in coordinator?.lastEnteredBackgroundAt != nil }
        let first = checkAfter(605)

        let second = checkAfter(700)

        XCTAssertEqual(logged.value.count, 2)
        XCTAssertNotNil(first?["secondsSinceEnteredBackground"])
        XCTAssertNil(second?["secondsSinceEnteredBackground"])
    }

    // MARK: - When 403 fires does not read the player

    func testCheck_WhenCoordinatorNotPlayingButPlayerPlays_DoesNotLog() {
        engine.value = reading(offset: 100)
        coordinator.updateNowPlaying(
            title: "Chapter 1", artist: nil, album: nil,
            elapsed: 10, duration: 600, isPlaying: false, playbackRate: .normalTime
        )
        engine.value = reading(offset: 100)

        _ = checkAfter(600)

        XCTAssertEqual(logged.value.count, 0)
    }

    func testCheck_WhenStreamFreshAndPlayerFrozen_DoesNotLog() {
        engine.value = reading(offset: 100)
        writePlayingTick()

        _ = checkAfter(30)

        XCTAssertEqual(logged.value.count, 0)
    }

    func testCheck_WhenNeverBackgrounded_OmitsBackgroundField() {
        writePlayingTick()

        let metadata = checkAfter(45)

        XCTAssertNotNil(metadata)
        XCTAssertNil(metadata?["secondsSinceEnteredBackground"])
    }
}
