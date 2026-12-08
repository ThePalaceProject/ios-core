//
//  ManagedLibraryLaunchCoordinatorTests.swift
//  PalaceTests
//
//  The MDM pre-selection flag at every place the app applies a configuration.
//  Cells follow the states and events table in
//  docs/architecture/managed-library-launch.md.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import Combine
import XCTest
import PalaceCatalog
@testable import Palace

private final class CoordinatorRegistryStub: ManagedLibraryRegistryReading {
    var registryHasLoaded = true
    var accounts: [Account] = []
    func managedLibraryAccount(uuid: String) -> Account? { accounts.first { $0.uuid == uuid } }
    func managedLibraryAccounts() -> [Account] { accounts }
}

@MainActor
final class ManagedLibraryLaunchCoordinatorTests: XCTestCase {

    private let schoolId = "urn:uuid:681710a7-d1c2-4649-a29d-4fbd08e8861e"

    private var suiteName: String!
    private var defaults: UserDefaults!
    private var center: NotificationCenter!
    private var registry: CoordinatorRegistryStub!
    private var catalogLoaded: PassthroughSubject<Void, Never>!
    private var selected: [String] = []
    private var reported: [ManagedLibraryDecision] = []
    private var reportedWaitExpired: [Bool] = []
    private var reruns = 0
    private var libraryAppliedCalls = 0
    private var enabled = false
    private var settled = false
    private var now = Date(timeIntervalSince1970: 1_000_000)

    override func setUp() {
        super.setUp()
        suiteName = "ManagedLibraryLaunchCoordinatorTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        center = NotificationCenter()
        registry = CoordinatorRegistryStub()
        registry.accounts = [makeAccount(schoolId)]
        catalogLoaded = PassthroughSubject()
        selected = []
        reported = []
        reportedWaitExpired = []
        reruns = 0
        libraryAppliedCalls = 0
        enabled = false
        settled = false
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        center = nil
        registry = nil
        catalogLoaded = nil
        suiteName = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeAccount(_ id: String) -> Account {
        Account(
            publication: OPDS2Publication(
                links: [OPDS2Link(href: "https://example.org/\(id.suffix(6))/",
                                  rel: "http://opds-spec.org/catalog")],
                metadata: OPDS2Publication.Metadata(id: id, title: "School"),
                images: nil
            ),
            imageCache: MockImageCache()
        )
    }

    private func makeCoordinator() -> ManagedLibraryLaunchCoordinator {
        let preconfigurator = ManagedLibraryPreconfigurator(
            defaults: defaults,
            registry: registry,
            dependencies: ManagedLibraryApplyDependencies(
                addedLibraryIds: { [] },
                setAddedLibraryIds: { _ in },
                setMainFeedURL: { _ in },
                selectLibrary: { [unowned self] in selected.append($0.uuid) },
                loadAuthenticationDocument: { _ in },
                announceLibraryChanged: { }
            )
        )
        let coordinator = ManagedLibraryLaunchCoordinator(
            flag: ManagedLibraryFeatureFlag(
                isEnabled: { [unowned self] in enabled },
                isSettled: { [unowned self] in settled }
            ),
            defaults: defaults,
            preconfigurator: preconfigurator,
            catalogLoaded: catalogLoaded.eraseToAnyPublisher(),
            notificationCenter: center,
            now: { [unowned self] in now },
            reportDiagnostics: { [unowned self] decision, waitHasExpired in
                reported.append(decision)
                reportedWaitExpired.append(waitHasExpired)
            }
        )
        coordinator.host = ManagedLibraryLaunchCoordinator.Host(
            rerunFirstRunFlow: { [unowned self] in reruns += 1 },
            libraryApplied: { [unowned self] in libraryAppliedCalls += 1 }
        )
        return coordinator
    }

    private func configure() {
        defaults.set(["defaultLibraryId": schoolId], forKey: ManagedAppConfiguration.userDefaultsKey)
    }

    /// Lets queued main-queue work (watcher and fetch deliveries) run.
    private func drainMainQueue() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 2)
    }

    private func postConfigurationChange() {
        center.post(name: UserDefaults.didChangeNotification, object: defaults)
        drainMainQueue()
    }

    // MARK: - Flag reading

    /// "Unknown" exists only before the first fetch ends; after it, a default reads as off.
    func testFlagReading_ResolvesEveryInputCombination() {
        let table: [(enabled: Bool, settled: Bool, fetched: Bool, expected: ManagedLibraryFlagReading)] = [
            (false, false, false, .unknown),
            (false, false, true, .off),
            (false, true, false, .off),
            (false, true, true, .off),
            (true, false, false, .on),
            (true, false, true, .on),
            (true, true, false, .on),
            (true, true, true, .on),
        ]
        for row in table {
            XCTAssertEqual(
                ManagedLibraryFlagReading.resolve(isEnabled: row.enabled, isSettled: row.settled,
                                                  fetchCompleted: row.fetched),
                row.expected, "\(row)"
            )
        }
    }

    // MARK: - Launch step: flag x configuration x fetch

    func testLaunch_FlagUnknown_NoConfiguration_ShowsThePickerWithoutWaiting() {
        let coordinator = makeCoordinator()

        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .presentPicker)
        XCTAssertEqual(selected, [])
    }

    /// A fresh managed install: hold the picker for the first fetch, apply nothing yet.
    func testLaunch_FlagUnknown_Configured_WaitsWithoutApplying() {
        configure()
        let coordinator = makeCoordinator()

        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .waitForRegistry)
        XCTAssertEqual(selected, [])
        XCTAssertEqual(reported, [])
    }

    /// The hold is bounded: at the limit the picker shows and nothing is applied.
    func testLaunch_FlagUnknown_Configured_ShowsThePickerOnceTheWaitExpires() {
        configure()
        let coordinator = makeCoordinator()
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .waitForRegistry)

        now += ManagedLibraryPreconfigurator.registryWaitLimit - 0.1
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .waitForRegistry)
        now += 0.1
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .presentPicker)
        XCTAssertEqual(selected, [])
    }

    func testLaunch_FlagOff_FetchPending_NoConfiguration_ShowsThePicker() {
        settled = true
        let coordinator = makeCoordinator()

        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .presentPicker)
        XCTAssertEqual(selected, [])
    }

    func testLaunch_FlagOff_FetchPending_Configured_ShowsThePickerAndAppliesNothing() {
        settled = true
        configure()
        let coordinator = makeCoordinator()

        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .presentPicker)
        XCTAssertEqual(selected, [])
        XCTAssertEqual(reported, [])
        XCTAssertNil(defaults.string(forKey: ManagedLibraryPreconfigurator.appliedFingerprintKey))
    }

    func testLaunch_FlagOff_FetchDone_NoConfiguration_ShowsThePicker() {
        let coordinator = makeCoordinator()
        coordinator.remoteConfigFetchDidFinish()

        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .presentPicker)
        XCTAssertEqual(selected, [])
    }

    func testLaunch_FlagOff_FetchDone_Configured_ShowsThePickerAndAppliesNothing() {
        configure()
        let coordinator = makeCoordinator()
        coordinator.remoteConfigFetchDidFinish()

        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .presentPicker)
        XCTAssertEqual(selected, [])
    }

    func testLaunch_FlagOn_FetchPending_NoConfiguration_ShowsThePicker() {
        enabled = true
        let coordinator = makeCoordinator()

        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .presentPicker)
        XCTAssertEqual(selected, [])
    }

    /// A later launch reads the activated value from an earlier fetch and applies at once.
    func testLaunch_FlagOn_FetchPending_Configured_SelectsTheLibrary() {
        enabled = true
        configure()
        let coordinator = makeCoordinator()

        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .libraryApplied)
        XCTAssertEqual(selected, [schoolId])
    }

    func testLaunch_FlagOn_FetchDone_NoConfiguration_ShowsThePicker() {
        enabled = true
        let coordinator = makeCoordinator()
        coordinator.remoteConfigFetchDidFinish()

        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .presentPicker)
        XCTAssertEqual(selected, [])
    }

    func testLaunch_FlagOn_FetchDone_Configured_SelectsTheLibraryOnce() {
        enabled = true
        configure()
        let coordinator = makeCoordinator()
        coordinator.remoteConfigFetchDidFinish()

        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .libraryApplied)
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .presentPicker)
        XCTAssertEqual(selected, [schoolId], "applied once per configuration value")
    }

    func testLaunch_BeforeTheCatalogLoads_SaysNothingAndAppliesNothing() {
        enabled = true
        configure()
        let coordinator = makeCoordinator()

        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: false), .presentPicker)
        XCTAssertEqual(selected, [])
    }

    // MARK: - Fetch finished

    /// The first-launch case: the fetch turns the flag on while the picker is held.
    func testFetchFinished_WhileHoldingForTheFlag_FlagOn_RerunsAndTheRerunApplies() {
        configure()
        let coordinator = makeCoordinator()
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .waitForRegistry)

        enabled = true
        coordinator.remoteConfigFetchDidFinish()

        XCTAssertEqual(reruns, 1)
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .libraryApplied)
        XCTAssertEqual(selected, [schoolId])
    }

    /// Off after the fetch: stop holding at once, apply nothing.
    func testFetchFinished_WhileHoldingForTheFlag_FlagOff_RerunsAndShowsThePicker() {
        configure()
        let coordinator = makeCoordinator()
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .waitForRegistry)

        coordinator.remoteConfigFetchDidFinish()

        XCTAssertEqual(reruns, 1)
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .presentPicker)
        XCTAssertEqual(selected, [])
    }

    /// Decided while off, then turned on: the configuration applies and the picker goes.
    func testFetchFinished_AfterDecidingWhileOff_FlagOn_AppliesAndDismissesThePicker() {
        settled = true
        configure()
        let coordinator = makeCoordinator()
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .presentPicker)

        enabled = true
        coordinator.remoteConfigFetchDidFinish()

        XCTAssertEqual(selected, [schoolId])
        XCTAssertEqual(libraryAppliedCalls, 1)
        XCTAssertEqual(reruns, 0)
    }

    func testFetchFinished_AfterDecidingWhileOff_FlagStillOff_DoesNothing() {
        settled = true
        configure()
        let coordinator = makeCoordinator()
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .presentPicker)

        coordinator.remoteConfigFetchDidFinish()

        XCTAssertEqual(selected, [])
        XCTAssertEqual(reruns, 0)
        XCTAssertEqual(libraryAppliedCalls, 0)
    }

    /// Unmanaged install, flag turned on: nothing to apply, nothing re-run.
    func testFetchFinished_NoConfiguration_FlagOn_ChangesNothing() {
        let coordinator = makeCoordinator()
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .presentPicker)

        enabled = true
        coordinator.remoteConfigFetchDidFinish()

        XCTAssertEqual(selected, [])
        XCTAssertEqual(reruns, 0)
        XCTAssertEqual(libraryAppliedCalls, 0)
    }

    /// Before the managed step runs, the launch path itself will apply.
    func testFetchFinished_BeforeTheLaunchStep_FlagOn_LeavesItToTheLaunchStep() {
        configure()
        let coordinator = makeCoordinator()

        enabled = true
        coordinator.remoteConfigFetchDidFinish()

        XCTAssertEqual(selected, [])
        XCTAssertEqual(reruns, 0)
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .libraryApplied)
        XCTAssertEqual(selected, [schoolId])
    }

    func testFetchFinished_AfterDecidingWithTheFlagOn_DoesNotApplyAgain() {
        enabled = true
        configure()
        let coordinator = makeCoordinator()
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .libraryApplied)

        coordinator.remoteConfigFetchDidFinish()

        XCTAssertEqual(selected, [schoolId])
        XCTAssertEqual(reruns, 0)
        XCTAssertEqual(libraryAppliedCalls, 0)
    }

    /// The wiring: the fetch's notification reaches the coordinator.
    func testFetchFinishedNotification_ReachesTheCoordinator() {
        configure()
        let coordinator = makeCoordinator()
        coordinator.start()
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .waitForRegistry)

        enabled = true
        center.post(name: .remoteConfigFetchDidFinish, object: nil)
        drainMainQueue()

        XCTAssertEqual(reruns, 1)
    }

    /// Unmanaged at launch, configured before the fetch ends, then turned on: applied then.
    func testFetchFinished_ConfigurationArrivedAfterAnUnmanagedLaunch_FlagOn_Applies() {
        let coordinator = makeCoordinator()
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .presentPicker)
        configure()

        enabled = true
        coordinator.remoteConfigFetchDidFinish()

        XCTAssertEqual(selected, [schoolId])
        XCTAssertEqual(libraryAppliedCalls, 1)
    }

    func testFetchFinished_NoConfiguration_FlagOff_ChangesNothing() {
        let coordinator = makeCoordinator()
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .presentPicker)

        coordinator.remoteConfigFetchDidFinish()

        XCTAssertEqual(selected, [])
        XCTAssertEqual(reruns, 0)
        XCTAssertEqual(libraryAppliedCalls, 0)
    }

    /// The hold expired before the fetch ended; a late "on" still applies and dismisses the picker.
    func testFetchFinished_AfterTheFlagWaitExpired_FlagOn_AppliesAndReportsTheWaitExpired() {
        configure()
        let coordinator = makeCoordinator()
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .waitForRegistry)
        now += ManagedLibraryPreconfigurator.registryWaitLimit
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .presentPicker)

        enabled = true
        coordinator.remoteConfigFetchDidFinish()

        XCTAssertEqual(selected, [schoolId])
        XCTAssertEqual(libraryAppliedCalls, 1)
        XCTAssertEqual(reported, [.apply(uuid: schoolId)])
        XCTAssertEqual(reportedWaitExpired, [true])
    }

    /// Turned on after the picker, library not in the registry yet: keep trying on registry changes.
    func testFetchFinished_AfterDecidingWhileOff_LibraryMissing_RetriesOnRegistryChange() {
        settled = true
        configure()
        registry.accounts = []
        let coordinator = makeCoordinator()
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .presentPicker)

        enabled = true
        coordinator.remoteConfigFetchDidFinish()
        XCTAssertEqual(selected, [])
        registry.accounts = [makeAccount(schoolId)]
        catalogLoaded.send(())

        XCTAssertEqual(selected, [schoolId])
        XCTAssertEqual(libraryAppliedCalls, 1)
    }

    /// A second fetch after the late apply does not run the apply path again.
    func testFetchFinished_Twice_AfterDecidingWhileOff_AppliesAndReportsOnce() {
        settled = true
        configure()
        let coordinator = makeCoordinator()
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .presentPicker)

        enabled = true
        coordinator.remoteConfigFetchDidFinish()
        coordinator.remoteConfigFetchDidFinish()

        XCTAssertEqual(reported, [.apply(uuid: schoolId)])
        XCTAssertEqual(libraryAppliedCalls, 1)
    }

    // MARK: - Diagnostics

    /// Silent about an unresolved library until the wait has expired, then reported as expired.
    func testDiagnostics_LaunchStep_ReportsTheWaitAsExpiredOnlyAtTheLimit() {
        enabled = true
        configure()
        registry.accounts = []
        let coordinator = makeCoordinator()

        _ = coordinator.launchStep(accountsHaveLoaded: true)
        now += ManagedLibraryPreconfigurator.registryWaitLimit - 0.1
        _ = coordinator.launchStep(accountsHaveLoaded: true)
        now += 0.1
        _ = coordinator.launchStep(accountsHaveLoaded: true)

        XCTAssertEqual(reported, [.unresolved, .unresolved, .unresolved])
        XCTAssertEqual(reportedWaitExpired, [false, false, true])
    }

    /// A configuration changed after launch is reported too.
    func testDiagnostics_WatcherDecision_IsReported() {
        enabled = true
        let coordinator = makeCoordinator()
        coordinator.start()

        configure()
        postConfigurationChange()

        XCTAssertEqual(reported, [.apply(uuid: schoolId)])
    }

    /// Starting twice must not register a second listener and re-run the flow twice.
    func testStart_Twice_HandlesEachFetchEndOnce() {
        configure()
        let coordinator = makeCoordinator()
        coordinator.start()
        coordinator.start()
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .waitForRegistry)

        enabled = true
        center.post(name: .remoteConfigFetchDidFinish, object: nil)
        drainMainQueue()

        XCTAssertEqual(reruns, 1)
    }

    // MARK: - Configuration watcher

    func testWatcher_FlagOffAtStart_IsNotInstalled() {
        settled = true
        let coordinator = makeCoordinator()
        coordinator.start()

        configure()
        postConfigurationChange()

        XCTAssertEqual(selected, [])
        XCTAssertEqual(libraryAppliedCalls, 0)
    }

    func testWatcher_FlagOnAtStart_AppliesALateConfiguration() {
        enabled = true
        let coordinator = makeCoordinator()
        coordinator.start()

        configure()
        postConfigurationChange()

        XCTAssertEqual(selected, [schoolId])
        XCTAssertEqual(libraryAppliedCalls, 1)
    }

    /// The flag can go off mid-session; the installed watcher must then apply nothing.
    func testWatcher_FlagTurnedOffAfterStart_AppliesNothing() {
        enabled = true
        let coordinator = makeCoordinator()
        coordinator.start()

        enabled = false
        settled = true
        configure()
        postConfigurationChange()

        XCTAssertEqual(selected, [])
        XCTAssertEqual(libraryAppliedCalls, 0)
    }

    /// Unmanaged at launch, flag on after the fetch: a configuration that lands later still applies.
    func testWatcher_InstalledWhenTheFetchTurnsTheFlagOn() {
        let coordinator = makeCoordinator()
        coordinator.start()
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .presentPicker)

        enabled = true
        coordinator.remoteConfigFetchDidFinish()
        configure()
        postConfigurationChange()

        XCTAssertEqual(selected, [schoolId])
        XCTAssertEqual(libraryAppliedCalls, 1)
    }

    // MARK: - Registry retry

    /// Expired wait with the library not yet in the registry: picker, then retry on each registry change.
    private func launchPastTheWaitWithTheLibraryMissing(_ coordinator: ManagedLibraryLaunchCoordinator) {
        registry.accounts = []
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .waitForRegistry)
        now += ManagedLibraryPreconfigurator.registryWaitLimit
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .presentPicker)
        registry.accounts = [makeAccount(schoolId)]
    }

    func testRegistryRetry_FlagOn_AppliesWhenTheLibraryArrives() {
        enabled = true
        configure()
        let coordinator = makeCoordinator()
        launchPastTheWaitWithTheLibraryMissing(coordinator)

        catalogLoaded.send(())

        XCTAssertEqual(selected, [schoolId])
        XCTAssertEqual(libraryAppliedCalls, 1)
    }

    func testRegistryRetry_FlagTurnedOffWhileArmed_AppliesNothing() {
        enabled = true
        configure()
        let coordinator = makeCoordinator()
        launchPastTheWaitWithTheLibraryMissing(coordinator)

        enabled = false
        settled = true
        catalogLoaded.send(())

        XCTAssertEqual(selected, [])
        XCTAssertEqual(libraryAppliedCalls, 0)
    }

    /// The patron chose a library; the retry stops applying over that choice.
    func testRegistryRetry_DisarmedByThePatronsChoice_AppliesNothing() {
        enabled = true
        configure()
        let coordinator = makeCoordinator()
        launchPastTheWaitWithTheLibraryMissing(coordinator)

        coordinator.disarmRegistryRetry()
        catalogLoaded.send(())

        XCTAssertEqual(selected, [])
    }

    /// With the flag off at launch, a pending configuration arms no retry.
    func testRegistryRetry_FlagOffAtLaunch_IsNeverArmed() {
        settled = true
        configure()
        registry.accounts = []
        let coordinator = makeCoordinator()
        XCTAssertEqual(coordinator.launchStep(accountsHaveLoaded: true), .presentPicker)

        registry.accounts = [makeAccount(schoolId)]
        catalogLoaded.send(())

        XCTAssertEqual(selected, [])
    }
}
