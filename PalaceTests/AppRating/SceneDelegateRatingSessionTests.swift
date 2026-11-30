//
//  SceneDelegateRatingSessionTests.swift
//  PalaceTests
//
//  The rating prompt's session count is driven by the scene lifecycle
//  (PP-5690): one session per foreground, none per activation.
//

import XCTest
import PalacePreferences
@testable import Palace

@MainActor
final class SceneDelegateRatingSessionTests: XCTestCase {

  private var suiteName: String!
  private var defaults: UserDefaults!
  private var settings: TPPSettings!

  override func setUp() {
    super.setUp()
    suiteName = "SceneDelegateRatingSessionTests-\(UUID().uuidString)"
    defaults = UserDefaults(suiteName: suiteName)
    settings = TPPSettings(defaults: defaults)
  }

  override func tearDown() {
    defaults.removePersistentDomain(forName: suiteName)
    settings = nil; defaults = nil; suiteName = nil
    super.tearDown()
  }

  /// A scene delegate whose foreground side effects are all test-owned, with a
  /// real rating service over an isolated settings suite.
  private func makeSceneDelegate() -> SceneDelegate {
    let sceneDelegate = SceneDelegate()
    sceneDelegate.foregroundShelfSync = nil
    sceneDelegate.activityPolicy = ActivityPolicy(
      notificationCenter: NotificationCenter(),
      thermalState: { .nominal },
      isLowPowerModeEnabled: { false },
      scheduler: TimerTickScheduler()
    )
    let registry = TPPBookRegistryMock()
    sceneDelegate.positionRegistry = { registry }
    let service = AppRatingService(tracker: RatingEngagementTracker(settings: settings))
    sceneDelegate.ratingSessionRecorder = { service.recordSession() }
    return sceneDelegate
  }

  /// UIKit does not call `applicationDidBecomeActive` in this scene-based app,
  /// so the scene's foreground callback is what must count the session.
  func testEachForeground_countsOneSession() throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first)
    let sceneDelegate = makeSceneDelegate()

    sceneDelegate.sceneWillEnterForeground(scene)
    sceneDelegate.sceneDidBecomeActive(scene)
    XCTAssertEqual(settings.appRatingSessionCount, 1)

    sceneDelegate.sceneWillResignActive(scene)
    sceneDelegate.sceneDidEnterBackground(scene)
    sceneDelegate.sceneWillEnterForeground(scene)
    sceneDelegate.sceneDidBecomeActive(scene)
    XCTAssertEqual(settings.appRatingSessionCount, 2)
  }

  /// Control Center, a system alert or Face ID resigns and re-activates the
  /// scene without leaving the foreground. That is not a new session.
  func testActivationWithoutForeground_doesNotCountASession() throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first)
    let sceneDelegate = makeSceneDelegate()
    sceneDelegate.sceneWillEnterForeground(scene)
    sceneDelegate.sceneDidBecomeActive(scene)

    for _ in 0..<3 {
      sceneDelegate.sceneWillResignActive(scene)
      sceneDelegate.sceneDidBecomeActive(scene)
    }

    XCTAssertEqual(settings.appRatingSessionCount, 1)
  }

  /// Two foregrounds take the patron past the first-session rule, so with the
  /// other thresholds met the prompt becomes reachable.
  func testSecondForeground_leavesTheFirstSession() throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first)
    let sceneDelegate = makeSceneDelegate()
    let config = RatingConfig(minSessions: 2, minBooksCompleted: 0, cooldownDays: 90, lifetimePromptCap: 3)
    let service = AppRatingService(tracker: RatingEngagementTracker(settings: settings),
                                   configProvider: { config })

    sceneDelegate.sceneWillEnterForeground(scene)
    XCTAssertFalse(service.isEligible(for: .borrowSucceeded), "first session")
    sceneDelegate.sceneWillEnterForeground(scene)
    XCTAssertTrue(service.isEligible(for: .borrowSucceeded))
  }

  /// The test host is a full app launch; its own foreground must not write the
  /// app's real rating counters under every test.
  func testSceneDelegate_underXCTest_hasNoDefaultRecorder() {
    XCTAssertNil(SceneDelegate().ratingSessionRecorder)
  }
}
