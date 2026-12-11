//
//  AppLaunchRecorderTests.swift
//  PalaceTests
//
//  The launch line in the device log that says how the previous session ended.
//

import UIKit
import XCTest
@testable import Palace

final class AppLaunchRecorderTests: XCTestCase {

    private final class InMemoryStore: AppLaunchStateStore {
        var values: [String: Any] = [:]
        func object(forKey defaultName: String) -> Any? { values[defaultName] }
        func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
        func removeObject(forKey defaultName: String) { values[defaultName] = nil }
    }

    private let previousLaunch = Date(timeIntervalSince1970: 1_796_976_000) // 2026-12-11T08:00:00Z
    private let now = Date(timeIntervalSince1970: 1_796_983_200)            // 2026-12-11T10:00:00Z

    private var store: InMemoryStore!
    private var lines: [String]!

    override func setUp() {
        super.setUp()
        store = InMemoryStore()
        lines = []
    }

    private func makeRecorder(now: Date? = nil) -> AppLaunchRecorder {
        let clock = now ?? self.now
        return AppLaunchRecorder(store: store, now: { clock }, write: { [unowned self] in self.lines.append($0) })
    }

    func testRecordLaunch_OnFirstLaunch_SaysNoPreviousLaunch() {
        makeRecorder().recordLaunch(state: .foreground)

        XCTAssertEqual(lines, ["App launch: launched in foreground, state read 0.0 s after launch, previous launch none, previous session ended none"])
    }

    func testRecordLaunch_AfterWillTerminate_SaysTerminatedNormally() {
        store.values[AppLaunchRecorder.lastLaunchDateKey] = previousLaunch
        store.values[AppLaunchRecorder.cleanExitKey] = true

        makeRecorder().recordLaunch(state: .foreground)

        XCTAssertEqual(lines, ["App launch: launched in foreground, state read 0.0 s after launch, previous launch 2026-12-11T08:00:00Z, previous session ended terminated normally"])
    }

    func testRecordLaunch_WithoutWillTerminate_SaysWithoutWillTerminate() {
        store.values[AppLaunchRecorder.lastLaunchDateKey] = previousLaunch

        makeRecorder().recordLaunch(state: .foreground)

        XCTAssertEqual(lines, ["App launch: launched in foreground, state read 0.0 s after launch, previous launch 2026-12-11T08:00:00Z, previous session ended without willTerminate"])
    }

    /// A background launch after a session with no clean exit is the signal that
    /// iOS ended the app while it played in the background.
    func testRecordLaunch_InBackground_ReportsBackground() {
        store.values[AppLaunchRecorder.lastLaunchDateKey] = previousLaunch

        makeRecorder().recordLaunch(state: .background)

        XCTAssertEqual(lines, ["App launch: launched in background, state read 0.0 s after launch, previous launch 2026-12-11T08:00:00Z, previous session ended without willTerminate"])
    }

    /// The log exporter prints this key as "Last Launch".
    func testRecordLaunch_StoresThisLaunchDateUnderTheExporterKey() {
        makeRecorder().recordLaunch(state: .foreground)

        XCTAssertEqual(store.values["LastAppLaunchDate"] as? Date, now)
    }

    /// The flag is read, then cleared, so one clean exit does not mark every later launch as clean.
    func testRecordLaunch_ClearsTheCleanExitFlag() {
        store.values[AppLaunchRecorder.lastLaunchDateKey] = previousLaunch
        store.values[AppLaunchRecorder.cleanExitKey] = true

        makeRecorder().recordLaunch(state: .foreground)
        makeRecorder(now: now.addingTimeInterval(3_600)).recordLaunch(state: .foreground)

        XCTAssertNil(store.values[AppLaunchRecorder.cleanExitKey])
        XCTAssertEqual(lines.last, "App launch: launched in foreground, state read 0.0 s after launch, previous launch 2026-12-11T10:00:00Z, previous session ended without willTerminate")
    }

    func testRecordLaunch_CalledTwice_WritesOneLineAndKeepsTheFirstDate() {
        let recorder = makeRecorder()
        recorder.recordLaunch(state: .foreground)
        store.values[AppLaunchRecorder.cleanExitKey] = true

        recorder.recordLaunch(state: .background)

        XCTAssertEqual(lines, ["App launch: launched in foreground, state read 0.0 s after launch, previous launch none, previous session ended none"])
        XCTAssertEqual(store.values[AppLaunchRecorder.cleanExitKey] as? Bool, true)
        XCTAssertEqual(store.values[AppLaunchRecorder.lastLaunchDateKey] as? Date, now)
    }

    func testRecordWillTerminate_ThenNextLaunch_SaysTerminatedNormally() {
        makeRecorder().recordLaunch(state: .foreground)
        makeRecorder().recordWillTerminate()

        makeRecorder(now: now.addingTimeInterval(60)).recordLaunch(state: .foreground)

        XCTAssertEqual(lines.last, "App launch: launched in foreground, state read 0.0 s after launch, previous launch 2026-12-11T10:00:00Z, previous session ended terminated normally")
    }

    func testBeginLaunch_StoresTheDateAndClearsTheFlagWithoutWriting() {
        store.values[AppLaunchRecorder.lastLaunchDateKey] = previousLaunch
        store.values[AppLaunchRecorder.cleanExitKey] = true

        makeRecorder().beginLaunch()

        XCTAssertEqual(lines, [])
        XCTAssertEqual(store.values[AppLaunchRecorder.lastLaunchDateKey] as? Date, now)
        XCTAssertNil(store.values[AppLaunchRecorder.cleanExitKey])
    }

    /// The line describes the previous session as it was at launch, even when
    /// it is written after this session changed the store.
    func testRecordLaunch_AfterBeginLaunch_UsesTheStateReadAtLaunch() {
        store.values[AppLaunchRecorder.lastLaunchDateKey] = previousLaunch
        let recorder = makeRecorder()
        recorder.beginLaunch()
        recorder.recordWillTerminate()

        recorder.recordLaunch(state: .foreground)

        XCTAssertEqual(lines, ["App launch: launched in foreground, state read 0.0 s after launch, previous launch 2026-12-11T08:00:00Z, previous session ended without willTerminate"])
        XCTAssertEqual(store.values[AppLaunchRecorder.cleanExitKey] as? Bool, true)
    }

    /// Only `.background` counts as a background launch; a scene that is
    /// coming forward is `.inactive`.
    func testLaunchState_FromApplicationState() {
        XCTAssertEqual(AppLaunchState(.background), .background)
        XCTAssertEqual(AppLaunchState(.inactive), .foreground)
        XCTAssertEqual(AppLaunchState(.active), .foreground)
    }

    /// A suspended background launch that the patron opens later reads
    /// "foreground"; the delay since launch is what shows it.
    func testRecordLaunch_WritesHowLongAfterLaunchTheStateWasRead() {
        var clock = now
        let recorder = AppLaunchRecorder(store: store, now: { clock }, write: { [unowned self] in self.lines.append($0) })
        recorder.beginLaunch()
        clock = now.addingTimeInterval(3_600.4)

        recorder.recordLaunch(state: .foreground)

        XCTAssertEqual(lines, ["App launch: launched in foreground, state read 3600.4 s after launch, previous launch none, previous session ended none"])
        XCTAssertEqual(store.values[AppLaunchRecorder.lastLaunchDateKey] as? Date, now)
    }

    // MARK: - Launch that no scene brings forward

    @MainActor
    func testRecordLaunchIfNoSceneCameForward_StillInBackground_SaysBackground() async {
        var waited = false

        await makeRecorder().recordLaunchIfNoSceneCameForward(after: { waited = true },
                                                              applicationState: { .background })

        XCTAssertTrue(waited)
        XCTAssertEqual(lines, ["App launch: launched in background, state read 0.0 s after launch, previous launch none, previous session ended none"])
    }

    /// The state is read after the wait, not before it.
    @MainActor
    func testRecordLaunchIfNoSceneCameForward_ReadsTheStateAfterTheWait() async {
        var state = UIApplication.State.background

        await makeRecorder().recordLaunchIfNoSceneCameForward(after: { state = .active },
                                                              applicationState: { state })

        XCTAssertEqual(lines, ["App launch: launched in foreground, state read 0.0 s after launch, previous launch none, previous session ended none"])
    }

    @MainActor
    func testRecordLaunchIfNoSceneCameForward_AfterASceneWroteTheLine_WritesNothingMore() async {
        let recorder = makeRecorder()
        recorder.recordLaunch(state: .foreground)

        await recorder.recordLaunchIfNoSceneCameForward(after: {}, applicationState: { .background })

        XCTAssertEqual(lines, ["App launch: launched in foreground, state read 0.0 s after launch, previous launch none, previous session ended none"])
    }

    func testRecordLaunch_CleanExitFlagWithoutADate_SaysTerminatedNormally() {
        store.values[AppLaunchRecorder.cleanExitKey] = true

        makeRecorder().recordLaunch(state: .foreground)

        XCTAssertEqual(lines, ["App launch: launched in foreground, state read 0.0 s after launch, previous launch none, previous session ended terminated normally"])
    }

    func testRecordLaunch_WithUnreadableStoredDate_SaysNone() {
        store.values[AppLaunchRecorder.lastLaunchDateKey] = "not a date"

        makeRecorder().recordLaunch(state: .foreground)

        XCTAssertEqual(lines, ["App launch: launched in foreground, state read 0.0 s after launch, previous launch none, previous session ended none"])
    }
}

/// The main window scene writes the launch line when it first enters the foreground.
@MainActor
final class SceneDelegateLaunchLineTests: XCTestCase {

    private final class InMemoryStore: AppLaunchStateStore {
        var values: [String: Any] = [:]
        func object(forKey defaultName: String) -> Any? { values[defaultName] }
        func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
        func removeObject(forKey defaultName: String) { values[defaultName] = nil }
    }

    func testSceneWillEnterForeground_WritesOneForegroundLaunchLine() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first)
        var lines: [String] = []
        let sceneDelegate = SceneDelegate()
        sceneDelegate.foregroundShelfSync = nil
        sceneDelegate.ratingSessionRecorder = nil
        sceneDelegate.activityPolicy = ActivityPolicy(
            notificationCenter: NotificationCenter(),
            thermalState: { .nominal },
            isLowPowerModeEnabled: { false },
            scheduler: TimerTickScheduler()
        )
        sceneDelegate.appLaunchRecorder = AppLaunchRecorder(store: InMemoryStore(),
                                                            now: { Date(timeIntervalSince1970: 0) },
                                                            write: { lines.append($0) })

        sceneDelegate.sceneWillEnterForeground(scene)
        sceneDelegate.sceneWillEnterForeground(scene)

        XCTAssertEqual(lines, ["App launch: launched in foreground, state read 0.0 s after launch, previous launch none, previous session ended none"])
    }
}
