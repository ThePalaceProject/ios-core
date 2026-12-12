//
//  LastSessionCrashProbeTests.swift
//  PalaceTests
//
//  The rating prompt's crash check: a crash blocks it, a normal
//  close, a force-quit or an iOS background stop never does.
//

import XCTest
@testable import Palace

final class CleanExitMarkerTests: XCTestCase {

  private var directory: URL!
  private var fileURL: URL { directory.appendingPathComponent("marker") }

  override func setUpWithError() throws {
    try super.setUpWithError()
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("CleanExitMarkerTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: directory)
    directory = nil
    try super.tearDownWithError()
  }

  /// A new instance stands for the next launch of the app.
  private func nextLaunch() -> CleanExitMarker { CleanExitMarker(fileURL: fileURL) }

  /// The process ended while the scene was active: a crash.
  func testEndedWhileActive_nextLaunchFindsTheMarkerSet() {
    nextLaunch().markActive()
    XCTAssertTrue(nextLaunch().wasSetAtLaunch)
  }

  /// A normal close and a force-quit from the app switcher both pass through
  /// resign-active before the process ends.
  func testEndedAfterResigningActive_nextLaunchFindsTheMarkerClear() {
    let marker = nextLaunch()
    marker.markActive()
    marker.markInactive()
    XCTAssertFalse(nextLaunch().wasSetAtLaunch)
  }

  /// The launch reading is fixed at init: this process setting the marker
  /// does not turn its own launch into "after a crash".
  func testWasSetAtLaunch_ignoresThisProcessesOwnMarking() {
    let marker = nextLaunch()
    marker.markActive()
    XCTAssertFalse(marker.wasSetAtLaunch)
  }

  /// Clearing twice, or before any set, is harmless.
  func testMarkInactive_withoutAMarker_isHarmless() {
    let marker = nextLaunch()
    marker.markInactive()
    marker.markInactive()
    XCTAssertFalse(nextLaunch().wasSetAtLaunch)
  }
}

final class LastSessionCrashProbeTests: XCTestCase {

  private func probe(crashlytics: Bool, marker: Bool) -> LastSessionCrashProbe {
    LastSessionCrashProbe(crashlyticsSaysPreviousRunCrashed: { crashlytics },
                          markerWasSetAtLaunch: { marker })
  }

  func testFirstSession_noSignal_isCrashFree() {
    XCTAssertTrue(probe(crashlytics: false, marker: false).wasLastSessionCrashFree())
  }

  /// Crashlytics catches a crash the marker misses (in the background).
  func testFirstSession_crashlyticsOnly_isNotCrashFree() {
    XCTAssertFalse(probe(crashlytics: true, marker: false).wasLastSessionCrashFree())
  }

  /// The marker catches a crash Crashlytics did not report.
  func testFirstSession_markerOnly_isNotCrashFree() {
    XCTAssertFalse(probe(crashlytics: false, marker: true).wasLastSessionCrashFree())
  }

  func testFirstSession_bothSignals_isNotCrashFree() {
    XCTAssertFalse(probe(crashlytics: true, marker: true).wasLastSessionCrashFree())
  }

  /// The app's wiring: Crashlytics answers "was the last session crash-free?",
  /// so the factory must not read its `true` as a crash.
  private func factoryProbe(crashlyticsCrashFree: Bool, markerSet: Bool) throws -> LastSessionCrashProbe {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("LastSessionCrashProbeTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    let fileURL = directory.appendingPathComponent("marker")
    if markerSet { CleanExitMarker(fileURL: fileURL).markActive() }
    return LastSessionCrashProbe.make(
      crashlyticsSaysLastSessionCrashFree: { crashlyticsCrashFree },
      marker: CleanExitMarker(fileURL: fileURL))
  }

  func testFactory_crashlyticsCrashFreeAndMarkerClear_isCrashFree() throws {
    XCTAssertTrue(try factoryProbe(crashlyticsCrashFree: true, markerSet: false).wasLastSessionCrashFree())
  }

  func testFactory_crashlyticsReportsACrash_isNotCrashFree() throws {
    XCTAssertFalse(try factoryProbe(crashlyticsCrashFree: false, markerSet: false).wasLastSessionCrashFree())
  }

  func testFactory_markerLeftSet_isNotCrashFree() throws {
    XCTAssertFalse(try factoryProbe(crashlyticsCrashFree: true, markerSet: true).wasLastSessionCrashFree())
  }

  /// A later session in the same process follows one that did not crash, even
  /// though Crashlytics keeps answering for the whole process.
  func testLaterSessionInTheSameProcess_isCrashFree() {
    let sut = probe(crashlytics: true, marker: true)
    XCTAssertFalse(sut.wasLastSessionCrashFree())
    XCTAssertTrue(sut.wasLastSessionCrashFree())
    XCTAssertTrue(sut.wasLastSessionCrashFree())
  }
}

final class AppTerminationSequenceTests: XCTestCase {

  /// On iPad-on-Mac the termination path ends in `_exit(0)`; the marker must be
  /// clear before that, or a normal Cmd-Q reads as a crash.
  func testRun_recordsTheCleanExitAndClearsTheMarkerBeforeCleanupAndExit() {
    var calls: [String] = []
    AppTerminationSequence.run(
      recordCleanExit: { calls.append("record") },
      clearCleanExitMarker: { calls.append("clear") },
      cleanUp: { calls.append("cleanUp") },
      exitIfNeeded: { calls.append("exit") })
    XCTAssertEqual(calls, ["record", "clear", "cleanUp", "exit"])
  }
}

/// The real scene callbacks drive the marker: set while active, clear on every
/// way out of active.
@MainActor
final class SceneDelegateCleanExitMarkerTests: XCTestCase {

  private var directory: URL!
  private var fileURL: URL { directory.appendingPathComponent("marker") }

  override func setUpWithError() throws {
    try super.setUpWithError()
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("SceneDelegateCleanExitMarkerTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: directory)
    directory = nil
    try super.tearDownWithError()
  }

  private func makeSceneDelegate() -> SceneDelegate {
    let sceneDelegate = SceneDelegate()
    sceneDelegate.foregroundShelfSync = nil
    sceneDelegate.ratingSessionRecorder = nil
    sceneDelegate.activationDuties = nil
    sceneDelegate.activityPolicy = ActivityPolicy(
      notificationCenter: NotificationCenter(),
      thermalState: { .nominal },
      isLowPowerModeEnabled: { false },
      scheduler: TimerTickScheduler()
    )
    let registry = TPPBookRegistryMock()
    sceneDelegate.positionRegistry = { registry }
    sceneDelegate.cleanExitMarker = CleanExitMarker(fileURL: fileURL)
    return sceneDelegate
  }

  private func nextLaunchFindsMarkerSet() -> Bool {
    CleanExitMarker(fileURL: fileURL).wasSetAtLaunch
  }

  /// A crash while the app is on screen.
  func testEndedWhileActive_readsAsACrash() throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first)
    let sceneDelegate = makeSceneDelegate()
    sceneDelegate.sceneWillEnterForeground(scene)
    sceneDelegate.sceneDidBecomeActive(scene)
    XCTAssertTrue(nextLaunchFindsMarkerSet())
  }

  /// Home, or the app switcher then a force-quit: the scene resigns first.
  func testResignedActive_readsAsClean() throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first)
    let sceneDelegate = makeSceneDelegate()
    sceneDelegate.sceneDidBecomeActive(scene)
    sceneDelegate.sceneWillResignActive(scene)
    XCTAssertFalse(nextLaunchFindsMarkerSet())
  }

  /// A normal close or an iOS background stop. Background entry clears the
  /// marker on its own, without relying on the resign before it.
  func testEnteredBackground_readsAsClean() throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first)
    let sceneDelegate = makeSceneDelegate()
    sceneDelegate.sceneDidBecomeActive(scene)
    sceneDelegate.sceneDidEnterBackground(scene)
    XCTAssertFalse(nextLaunchFindsMarkerSet())
  }

  /// Control Center then back: active again, so a crash now still counts.
  func testReactivated_readsAsACrashAgain() throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first)
    let sceneDelegate = makeSceneDelegate()
    sceneDelegate.sceneDidBecomeActive(scene)
    sceneDelegate.sceneWillResignActive(scene)
    sceneDelegate.sceneDidBecomeActive(scene)
    XCTAssertTrue(nextLaunchFindsMarkerSet())
  }

  /// The test host is a full app launch; it must not write the app's marker.
  func testSceneDelegate_underXCTest_hasNoDefaultMarker() {
    XCTAssertNil(SceneDelegate().cleanExitMarker)
  }
}
