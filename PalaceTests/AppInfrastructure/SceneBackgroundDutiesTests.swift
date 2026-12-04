//
//  SceneBackgroundDutiesTests.swift
//  PalaceTests
//
//  UIKit does not call `applicationDidEnterBackground` in a scene-based app, so
//  the background work runs from `SceneDelegate.sceneDidEnterBackground`.
//

import XCTest
@testable import Palace

@MainActor
final class SceneBackgroundDutiesTests: XCTestCase {

  private var installs = 0

  override func tearDown() {
    installs = 0
    super.tearDown()
  }

  private func makeDuties(adobeDRMWasUsed: Bool) -> SceneBackgroundDuties {
    SceneBackgroundDuties(
      adobeDRMWasUsed: { adobeDRMWasUsed },
      installStaticDestructorBypass: { [weak self] in self?.installs += 1 }
    )
  }

  private func makeSceneDelegate(duties: SceneBackgroundDuties) -> SceneDelegate {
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
    sceneDelegate.backgroundDuties = duties
    return sceneDelegate
  }

  /// After an Adobe decrypt, background entry installs the exit interceptor
  /// that keeps the iPad-on-Mac quit from running Adobe's faulting destructor.
  func testSceneDidEnterBackground_AfterAdobeDRMUse_InstallsTheExitBypass() throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first)
    let sceneDelegate = makeSceneDelegate(duties: makeDuties(adobeDRMWasUsed: true))

    sceneDelegate.sceneDidEnterBackground(scene)

    XCTAssertEqual(installs, 1)
  }

  /// Without an Adobe decrypt there is no Adobe destructor to skip, and an
  /// early install could run before the destructor is registered.
  func testSceneDidEnterBackground_WithoutAdobeDRMUse_DoesNotInstallTheExitBypass() throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first)
    let sceneDelegate = makeSceneDelegate(duties: makeDuties(adobeDRMWasUsed: false))

    sceneDelegate.sceneDidEnterBackground(scene)

    XCTAssertEqual(installs, 0)
  }

  /// Foreground and activation are not background entry; they leave the
  /// install to the next time the app goes to the background.
  func testForegroundAndActivation_DoNotInstallTheExitBypass() throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first)
    let sceneDelegate = makeSceneDelegate(duties: makeDuties(adobeDRMWasUsed: true))

    sceneDelegate.sceneWillEnterForeground(scene)
    sceneDelegate.sceneDidBecomeActive(scene)
    sceneDelegate.sceneWillResignActive(scene)

    XCTAssertEqual(installs, 0)
  }

  /// Each background entry asks again; the Adobe service makes the install
  /// itself happen at most once.
  func testEachBackgroundEntry_AsksForTheInstall() throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first)
    let sceneDelegate = makeSceneDelegate(duties: makeDuties(adobeDRMWasUsed: true))

    sceneDelegate.sceneDidEnterBackground(scene)
    sceneDelegate.sceneWillEnterForeground(scene)
    sceneDelegate.sceneDidEnterBackground(scene)

    XCTAssertEqual(installs, 2)
  }

  /// The production duties read the session flag that the Adobe reader path
  /// sets, so a decrypt in this process turns the install on.
  func testProductionDuties_FollowTheAdobeSessionFlag() {
    AdobeDRMService.resetAdobeDRMUsedForTesting()
    defer { AdobeDRMService.resetAdobeDRMUsedForTesting() }
    let duties = SceneBackgroundDuties.production()
    XCTAssertFalse(duties.adobeDRMWasUsed())

    AdobeDRMService.markAdobeDRMUsed()

    XCTAssertTrue(duties.adobeDRMWasUsed())
  }
}

/// The CarPlay app opens the phone app with `PalaceApp://carplay`. UIKit sends
/// that URL to the scene delegate, not to `application(_:open:options:)`.
final class SceneDelegateOpenURLTests: XCTestCase {

  func testCarPlayURL_IsRecognised() throws {
    XCTAssertTrue(SceneDelegate.isCarPlayLaunchURL(try XCTUnwrap(URL(string: "PalaceApp://carplay"))))
  }

  func testOtherHostOnTheAppScheme_IsNotRecognised() throws {
    XCTAssertFalse(SceneDelegate.isCarPlayLaunchURL(try XCTUnwrap(URL(string: "PalaceApp://library"))))
  }

  func testCarPlayHostOnAnotherScheme_IsNotRecognised() throws {
    XCTAssertFalse(SceneDelegate.isCarPlayLaunchURL(try XCTUnwrap(URL(string: "https://carplay"))))
  }
}
