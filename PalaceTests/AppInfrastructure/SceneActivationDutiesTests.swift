//
//  SceneActivationDutiesTests.swift
//  PalaceTests
//
//  The work the app did in `applicationDidBecomeActive` now runs from the
//  scene lifecycle: a Remote Config fetch, then the CarPlay flag
//  cache, on each activation.
//

import XCTest
@testable import Palace

@MainActor
final class SceneActivationDutiesTests: XCTestCase {

  private var events: [String] = []

  override func tearDown() {
    events = []
    super.tearDown()
  }

  private func makeDuties(fetchGate: AsyncStream<Void>? = nil) -> SceneActivationDuties {
    SceneActivationDuties(
      refreshRemoteConfig: { [weak self] in
        self?.events.append("fetch-start")
        if let fetchGate { for await _ in fetchGate { break } }
        self?.events.append("fetch-end")
      },
      refreshCarPlayFlagCache: { [weak self] in self?.events.append("carplay") }
    )
  }

  private func makeSceneDelegate(duties: SceneActivationDuties) -> SceneDelegate {
    let sceneDelegate = SceneDelegate()
    sceneDelegate.foregroundShelfSync = nil
    sceneDelegate.ratingSessionRecorder = nil
    sceneDelegate.activityPolicy = ActivityPolicy(
      notificationCenter: NotificationCenter(),
      thermalState: { .nominal },
      isLowPowerModeEnabled: { false },
      scheduler: TimerTickScheduler()
    )
    let registry = TPPBookRegistryMock()
    sceneDelegate.positionRegistry = { registry }
    sceneDelegate.activationDuties = duties
    return sceneDelegate
  }

  /// The main window scene writes the launch line on its first foreground only.
  func testSceneWillEnterForeground_WritesOneForegroundLaunchLine() throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first)
    var lines: [String] = []
    let sceneDelegate = makeSceneDelegate(duties: makeDuties())
    sceneDelegate.appLaunchRecorder = AppLaunchRecorder(store: InMemoryLaunchStateStore(),
                                                        now: { Date(timeIntervalSince1970: 0) },
                                                        write: { lines.append($0) })

    sceneDelegate.sceneWillEnterForeground(scene)
    sceneDelegate.sceneWillEnterForeground(scene)

    XCTAssertEqual(lines, ["App launch: launched in foreground, state read 0.0 s after launch, previous launch none, previous session ended none"])
  }

  private final class InMemoryLaunchStateStore: AppLaunchStateStore {
    var values: [String: Any] = [:]
    func object(forKey defaultName: String) -> Any? { values[defaultName] }
    func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
    func removeObject(forKey defaultName: String) { values[defaultName] = nil }
  }

  /// The CarPlay cache must read the flag after the fetch has activated, not
  /// after a guessed delay.
  func testRun_readsTheCarPlayFlagAfterTheFetchCompletes() async {
    var release: AsyncStream<Void>.Continuation!
    let gate = AsyncStream<Void> { release = $0 }
    let task = makeDuties(fetchGate: gate).run()

    for _ in 0..<50 where !events.contains("fetch-start") { await Task.yield() }
    XCTAssertEqual(events, ["fetch-start"], "the CarPlay cache was read before the fetch finished")

    release.yield(())
    await task.value
    XCTAssertEqual(events, ["fetch-start", "fetch-end", "carplay"])
  }

  /// Each activation refreshes Remote Config, so a change reaches a patron who
  /// returns to the app, not only one who cold-launches it.
  func testEachActivation_runsTheDuties() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first)
    let sceneDelegate = makeSceneDelegate(duties: makeDuties())

    sceneDelegate.sceneWillEnterForeground(scene)
    sceneDelegate.sceneDidBecomeActive(scene)
    sceneDelegate.sceneWillResignActive(scene)
    sceneDelegate.sceneDidBecomeActive(scene)
    for _ in 0..<200 where events.filter({ $0 == "carplay" }).count < 2 { await Task.yield() }

    XCTAssertEqual(events.filter { $0 == "fetch-start" }.count, 2)
    XCTAssertEqual(events.filter { $0 == "carplay" }.count, 2)
  }

  /// Entering the foreground without activating (the scene stays inactive)
  /// does not fetch.
  func testForegroundWithoutActivation_runsNoDuties() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first)
    let sceneDelegate = makeSceneDelegate(duties: makeDuties())

    sceneDelegate.sceneWillEnterForeground(scene)
    for _ in 0..<50 { await Task.yield() }

    XCTAssertEqual(events, [])
  }

  /// The test host is a full app launch; it must not fetch Remote Config.
  func testSceneDelegate_underXCTest_hasNoDefaultDuties() {
    XCTAssertNil(SceneDelegate().activationDuties)
  }
}
