//
//  DeveloperSettingsViewModelTests.swift
//  PalaceTests
//
//  Covers the SwiftUI Developer Settings view model that replaced
//  TPPDeveloperSettingsTableViewController. Two behavior surfaces matter:
//  (1) the feature-flag local overrides must write THROUGH to the same
//  UserDefaults keys RemoteFeatureFlags reads (a flip here must be
//  indistinguishable from the old UIKit screen), and (2) the engineering-tier
//  gating (`shouldShowEngineeringTools`) — ported verbatim from the retired VC,
//  so its test moves here too.
//

import XCTest
@testable import Palace
import PalaceBookRegistry

@MainActor
final class DeveloperSettingsEngineeringTierTests: XCTestCase {

    // Pure decision — no view-model construction, runs everywhere. Mirrors the
    // retired DeveloperSettingsTierTests, now pointed at the SwiftUI VM.

    func testEngineeringTools_noReceiptURL_isDeveloperBuild_shown() {
        // No App Store receipt at all → a dev build → tools shown.
        XCTAssertTrue(
            DeveloperSettingsViewModel.shouldShowEngineeringTools(receiptURL: nil, fileExists: { _ in false }),
            "A build with no receipt URL is a dev build and must show engineering tools")
    }

    func testEngineeringTools_sandboxReceipt_isTestFlight_shown() {
        let url = URL(fileURLWithPath: "/path/to/sandboxReceipt")
        XCTAssertTrue(
            DeveloperSettingsViewModel.shouldShowEngineeringTools(receiptURL: url, fileExists: { _ in true }),
            "A TestFlight build (sandboxReceipt) must show engineering tools")
    }

    func testEngineeringTools_realAppStoreReceipt_hidden() {
        // "receipt" named AND the file exists → real App Store install → hidden.
        let url = URL(fileURLWithPath: "/path/to/receipt")
        XCTAssertFalse(
            DeveloperSettingsViewModel.shouldShowEngineeringTools(receiptURL: url, fileExists: { _ in true }),
            "A production App Store install must HIDE engineering tools")
    }

    func testEngineeringTools_receiptNameButMissingFile_isDevSim_shown() {
        // DEBUG/sim reports a "receipt"-named URL whose file does NOT exist — the
        // name check alone wrongly hid the tools (caught via simdrive 2026-06-08).
        let url = URL(fileURLWithPath: "/path/to/receipt")
        XCTAssertTrue(
            DeveloperSettingsViewModel.shouldShowEngineeringTools(receiptURL: url, fileExists: { _ in false }),
            "A 'receipt'-named URL whose file is absent is a dev/sim build — tools must show")
    }

    /// Staff check test-mode libraries in the App Store build, so that
    /// build keeps the hidden-libraries toggle and nothing else.
    func testLibrarySettingsRows_AppStoreBuild_ShowsOnlyHiddenLibraries() {
        XCTAssertEqual(
            DeveloperSettingsViewModel.librarySettingsRows(showEngineeringTools: false),
            [.hiddenLibraries])
    }

    /// TestFlight, simulator and debug builds keep every library setting.
    func testLibrarySettingsRows_EngineeringBuild_ShowsEveryLibrarySetting() {
        XCTAssertEqual(
            DeveloperSettingsViewModel.librarySettingsRows(showEngineeringTools: true),
            [.hiddenLibraries, .lcpPassphraseManually])
    }
}

@MainActor
final class DeveloperSettingsViewModelOverrideTests: XCTestCase {

    private var suiteName: String!
    private var testDefaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // `makeViewModel()` builds against a TEST container, not `.production()`,
        // but `AccountsManager` can still round-trip TPPKeychain, so this guards
        // against SecItem -34018.
        //
        // It is a safety net, NOT a CI carve-out: `b57b3af43` signs
        // the test host ad-hoc and `CODE_SIGNING_ALLOWED=YES`, so the keychain
        // works on CI and these tests report real verdicts there. An earlier
        // version of this comment said they only ran locally, which would have
        // made the toggle gate below look unenforced on the board.
        try KeychainAvailability.skipIfUnavailable()
        suiteName = "test.DeveloperSettings.\(ProcessInfo.processInfo.globallyUniqueString)"
        testDefaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        testDefaults?.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    /// Builds the VM against a TEST container, never `AppContainer.production()`.
    ///
    /// The init defaults four dependencies to `.production()` and `featureFlags`
    /// to `.shared`. Taking those defaults constructs a real `AccountsManager`,
    /// which starts the background `loadCatalogs` Task whenever
    /// `deferInitialLoadCatalogsForTesting` is false — and
    /// `AppContainerResetTests` sets it to false on purpose to exercise the
    /// un-deferred path. Full-suite, that background fetch raced this class and
    /// hung `AppContainerResetTests` for the full 120s timeout (CI run
    /// 35355866267). `makeTestAppContainer()` pins the flag before building the
    /// manager, so this class no longer contributes that race.
    ///
    /// Seeding from a test-scoped `RemoteFeatureFlags` also stops the `@Published`
    /// mirrors being initialised from `UserDefaults.standard` while the assertions
    /// read `testDefaults` — the write and the read now address one store.
    private func makeViewModel(
        debugSettings: DebugSettings? = nil,
        bookRegistry: TPPBookRegistryProvider? = nil
    ) -> DeveloperSettingsViewModel {
        let container = makeTestAppContainer()
        return DeveloperSettingsViewModel(
            settings: container.settings,
            accountsManager: container.accountsManager,
            bookRegistry: bookRegistry ?? container.bookRegistry,
            debugSettings: debugSettings ?? container.debugSettings,
            featureFlags: RemoteFeatureFlags(defaults: testDefaults),
            overrideDefaults: testDefaults
        )
    }

    #if DEBUG
    /// Holds reads the test books on a registry change, so picking a test-holds
    /// configuration must announce one along with storing the choice.
    func testApplyTestHoldsConfiguration_StoresItAndAnnouncesARegistryChange() {
        let registry = TPPBookRegistryMock()
        let debugSettings = DebugSettings(defaults: testDefaults)
        let vm = makeViewModel(debugSettings: debugSettings, bookRegistry: registry)

        vm.applyTestHoldsConfiguration(.mixedHolds)

        XCTAssertEqual(debugSettings.testHoldsConfiguration, .mixedHolds)
        XCTAssertEqual(registry.notifyRegistryChangedCount, 1)
    }
    #endif

    // Each feature-flag toggle must WRITE THROUGH to the RemoteFeatureFlags
    // local-override key in the injected store — the exact key the app reads.

    func testTriageBotToggle_writesThroughToLocalOverrideKey() {
        let vm = makeViewModel()
        let start = testDefaults.object(forKey: RemoteFeatureFlags.triageBotLocalOverrideKey) as? Bool
        vm.triageBotEnabled = !(vm.triageBotEnabled)
        XCTAssertEqual(
            testDefaults.object(forKey: RemoteFeatureFlags.triageBotLocalOverrideKey) as? Bool,
            vm.triageBotEnabled,
            "Flipping triageBotEnabled must write through to its local-override key")
        XCTAssertNotEqual(testDefaults.object(forKey: RemoteFeatureFlags.triageBotLocalOverrideKey) as? Bool, start)
    }

    func testInAppPlaybackNavToggle_writesThroughToLocalOverrideKey() {
        let vm = makeViewModel()
        vm.inAppPlaybackNavEnabled = true
        XCTAssertEqual(
            testDefaults.object(forKey: RemoteFeatureFlags.inAppPlaybackNavLocalOverrideKey) as? Bool, true,
            "Enabling In-App Playback Navigation must persist to its local-override key")
        vm.inAppPlaybackNavEnabled = false
        XCTAssertEqual(
            testDefaults.object(forKey: RemoteFeatureFlags.inAppPlaybackNavLocalOverrideKey) as? Bool, false,
            "Disabling it must persist false — the override is a real write, not a one-way set")
    }

    func testAppRatingForceEligibleToggle_writesThroughToLocalOverrideKey() {
        let vm = makeViewModel()
        vm.appRatingForceEligible = true
        XCTAssertEqual(
            testDefaults.object(forKey: RemoteFeatureFlags.appRatingForceEligibleLocalOverrideKey) as? Bool, true,
            "Bypass Rating Eligibility must persist to its local-override key")
    }

    // Side loading shipped in 3.3.0 with NO writer for its local
    // override outside tests, so the Settings section it gates was unreachable
    // in any build. These pin the toggle that makes it reachable.

    /// This `didSet` is the ONLY production writer of the flag the
    /// position trace reads, and nulling its body left 121 tests green.
    ///
    /// Without it the instrument is unreachable in the field: the toggle moves,
    /// nothing is stored, the recorder's `diagnosticsEnabled` closure keeps
    /// reading false, and no trace is ever written. By this change's own thesis
    /// an empty fleet reads as "no defect" — so the failure mode is the silent
    /// false negative the whole instrument exists to remove, arriving at the
    /// outermost layer where none of its own tests look.
    ///
    /// Side loading shipped dark in 3.3.0 for exactly this shape: an override
    /// with no writer outside test.
    func testAudiobookPositionTraceToggle_writesThroughToDebugSettings() {
        let scoped = DebugSettings(defaults: testDefaults)
        let vm = makeViewModel(debugSettings: scoped)

        vm.audiobookPositionTraceEnabled = true
        XCTAssertTrue(scoped.isAudiobookPositionTraceEnabled,
                      "turning the trace ON must persist — otherwise a deliberate "
                      + "trace run records nothing and reads as a clean result")

        vm.audiobookPositionTraceEnabled = false
        XCTAssertFalse(scoped.isAudiobookPositionTraceEnabled,
                       "and turning it OFF must persist too; that write is what "
                       + "triggers the purge of the positions it recorded")
    }

    /// The write-through only matters if it lands where the RECORDER looks.
    /// Asserting the toggle alone would pass even against a writer aimed at a
    /// key nothing consults — the original side-loading defect's shape.
    ///
    /// It calls `AudiobookPositionTraceRecorder.defaultDiagnosticsEnabled` —
    /// the same function the shipped init defaults to — so gutting that reader
    /// breaks this test. Asserting against a locally re-implemented copy does
    /// not: that is what the first version of this test did, and it passed
    /// against a production closure returning `false` unconditionally.
    ///
    /// What it does NOT cover, stated so the name is not read as more than it
    /// is: both sides here are pointed at the same injected suite, so it pins
    /// the WRITE-then-READ contract, not the production wiring that makes those
    /// two stores the same one. `AppContainer.swift:776` hands Settings a
    /// `DebugSettings()` over `.standard`, which is also what
    /// `defaultDiagnosticsEnabled()` defaults to — repoint that and the toggle
    /// stops reaching the recorder with every test here still green. Measured
    /// in review. That layer needs its own test and does not have one.
    func testAudiobookPositionTraceToggle_isTheFlagTheRecorderActuallyReads() {
        let scoped = DebugSettings(defaults: testDefaults)
        let vm = makeViewModel(debugSettings: scoped)
        // The recorder's OWN reader, not a copy of it. Calling
        // `AudiobookPositionTraceRecorder.defaultDiagnosticsEnabled` is what makes
        // this test's name true: an earlier version re-implemented the same
        // expression here and passed with the production closure gutted to
        // `{ false }`.
        let asTheRecorderReadsIt = {
            AudiobookPositionTraceRecorder.defaultDiagnosticsEnabled(defaults: self.testDefaults)
        }

        vm.audiobookPositionTraceEnabled = true
        XCTAssertTrue(asTheRecorderReadsIt(),
                      "the recorder must see the toggle a tester just moved")

        vm.audiobookPositionTraceEnabled = false
        XCTAssertFalse(asTheRecorderReadsIt())
    }

    /// The row must show the stored state on open. Without the init read-back
    /// the switch renders OFF over a trace that is ON, and a tester toggling it
    /// to "turn it on" silently turns it off.
    /// The cover-labels toggle persists to the setting the cover reads.
    func testCoverLabelsToggle_writesThroughToDebugSettings() {
        let scoped = DebugSettings(defaults: testDefaults)
        let vm = makeViewModel(debugSettings: scoped)

        vm.coverFormatAndDRMLabelsEnabled = true
        XCTAssertTrue(scoped.showsCoverFormatAndDRMLabels)

        vm.coverFormatAndDRMLabelsEnabled = false
        XCTAssertFalse(scoped.showsCoverFormatAndDRMLabels)
    }

    func testCoverLabelsToggle_seedsFromStoredStateOnInit() {
        let scoped = DebugSettings(defaults: testDefaults)
        scoped.showsCoverFormatAndDRMLabels = true

        XCTAssertTrue(makeViewModel(debugSettings: scoped).coverFormatAndDRMLabelsEnabled)
    }

    func testAudiobookPositionTraceToggle_seedsFromStoredStateOnInit() {
        let scoped = DebugSettings(defaults: testDefaults)
        scoped.isAudiobookPositionTraceEnabled = true

        XCTAssertTrue(makeViewModel(debugSettings: scoped).audiobookPositionTraceEnabled,
                      "the view model must read the stored value at init, not default to false")
    }

    func testSideLoadingToggle_writesThroughToLocalOverrideKey() {
        let vm = makeViewModel()
        vm.sideLoadingEnabled = true
        XCTAssertEqual(
            testDefaults.object(forKey: RemoteFeatureFlags.sideLoadingLocalOverrideKey) as? Bool, true,
            "Enabling Side Loading must persist to its local-override key")
        vm.sideLoadingEnabled = false
        XCTAssertEqual(
            testDefaults.object(forKey: RemoteFeatureFlags.sideLoadingLocalOverrideKey) as? Bool, false,
            "Disabling it must persist false — QA must be able to turn the lane back OFF")
    }

    /// The write-through is only useful if the key it writes is the one
    /// `isSideLoadingEnabled` reads. Asserting the toggle alone would pass even
    /// if the VM wrote to a key nothing consults — the original defect's shape.
    func testSideLoadingToggle_isTheKeyTheFlagReaderConsults() {
        let vm = makeViewModel()
        let flags = RemoteFeatureFlags(defaults: testDefaults)

        vm.sideLoadingEnabled = true
        XCTAssertTrue(flags.isSideLoadingEnabled,
                      "Toggling ON must make isSideLoadingEnabled report true — the override outranks the remote flag")

        vm.sideLoadingEnabled = false
        XCTAssertFalse(flags.isSideLoadingEnabled,
                       "Toggling OFF must win over a remote-config true, not merely fall through to it")
    }
}

#if DEBUG
@MainActor
final class DeveloperSettingsExpireSessionTokenTests: XCTestCase {

    /// The debug action lapses the token and keeps everything else, so the
    /// account looks like a patron whose token ran out while signed in.
    func testExpireSessionToken_KeepsTokenCardAndSignedInState() {
        let account = TPPUserAccountMock()
        let now = Date()
        account.setAuthToken("live-token", barcode: "card", pin: "pin",
                             expirationDate: now.addingTimeInterval(3600))
        XCTAssertFalse(account.authTokenHasExpired)

        let expired = DeveloperSettingsViewModel.expireSessionToken(of: account, now: now)

        XCTAssertTrue(expired)
        XCTAssertTrue(account.authTokenHasExpired)
        XCTAssertEqual(account.authToken, "live-token")
        XCTAssertEqual(account.barcode, "card")
        XCTAssertEqual(account.PIN, "pin")
        XCTAssertEqual(account.authState, .loggedIn)
    }

    /// An account with no token has nothing to expire and is left as it was.
    func testExpireSessionToken_WithoutToken_ChangesNothing() {
        let account = TPPUserAccountMock()

        let expired = DeveloperSettingsViewModel.expireSessionToken(of: account)

        XCTAssertFalse(expired)
        XCTAssertNil(account.authToken)
        XCTAssertFalse(account.authTokenHasExpired)
    }
}
#endif
