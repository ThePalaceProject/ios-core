//
//  DeveloperSettingsViewModel.swift
//  Palace
//
//  Copyright © 2025 The Palace Project. All rights reserved.
//
//  View model backing the Testing (developer settings) screen and the
//  app-level Advanced screen.
//

import Foundation
import PalaceLogging
import PalacePreferences
import SwiftUI
import MessageUI
import WebKit
import PalaceCatalog
import PalaceBookRegistry
import PalaceUtilities

/// Owns all Testing / Advanced screen state and actions. The two SwiftUI
/// screens (`DeveloperSettingsView`, `AppAdvancedSettingsView`) share this one
/// view model so the action logic is written once.
///
/// Toggle state is stored in:
///   - `TPPSettings` for beta-libraries + LCP passphrase
///   - `DebugSettings` (UserDefaults-backed) for badge logging / holds / error sims
///   - `RemoteFeatureFlags` local-override UserDefaults keys for the feature flags
/// The `@Published` mirrors are seeded from those stores on `init` and each
/// setter writes through to them.
@MainActor
final class DeveloperSettingsViewModel: ObservableObject {

    // MARK: - Dependencies (injected; default to the production graph)

    private let settings: TPPSettings
    private let accountsManager: AccountsManager
    /// Loans registry — used by the DEBUG test-holds picker to fire the
    /// holds-changed signal that refreshes the tab badge.
    private let bookRegistry: TPPBookRegistryProvider
    private let debugSettings: DebugSettings
    /// Concrete on purpose: this screen toggles the `*LocalOverrideKey` statics
    /// and the DEBUG force-submit override, which are not on `FeatureFlagProviding`.
    private let featureFlags: RemoteFeatureFlags
    /// Where the RemoteFeatureFlags overrides are written. Defaults to
    /// `.standard`, which is where the shared `RemoteFeatureFlags` reads them.
    private let overrideDefaults: UserDefaults
    /// Log-archive export seam for the dev-tools audiobook-logs email. Defaults
    /// to a fresh `AudiobookFileLogger()` rather than `.shared`.
    private let audiobookLogExporter: any LogArchiveExporting
    private let triageBotKeyAdmin = TriageBotKeyAdmin()

    // MARK: - Library Settings

    @Published var useBetaLibraries: Bool {
        didSet { settings.useBetaLibraries = useBetaLibraries }
    }

    @Published var enterLCPPassphraseManually: Bool {
        didSet { settings.enterLCPPassphraseManually = enterLCPPassphraseManually }
    }

    // MARK: - Triage Bot

    @Published var triageBotEnabled: Bool {
        didSet { overrideDefaults.set(triageBotEnabled, forKey: RemoteFeatureFlags.triageBotLocalOverrideKey) }
    }

    @Published var triageBotTicketSubmissionEnabled: Bool {
        didSet { overrideDefaults.set(triageBotTicketSubmissionEnabled, forKey: RemoteFeatureFlags.triageBotTicketSubmissionLocalOverrideKey) }
    }

    @Published var triageBotAIFallbackEnabled: Bool {
        didSet { overrideDefaults.set(triageBotAIFallbackEnabled, forKey: RemoteFeatureFlags.triageBotAIFallbackLocalOverrideKey) }
    }

    #if DEBUG
    /// DEBUG-only: force ticket submission to fail so QA / simdrive / the chaos
    /// run can reach the error+retry card (AC-8/9). See RemoteFeatureFlags
    /// `triageBotForceSubmitFailureLocalOverrideKey`.
    @Published var triageBotForceSubmitFailure: Bool {
        didSet { overrideDefaults.set(triageBotForceSubmitFailure, forKey: RemoteFeatureFlags.triageBotForceSubmitFailureLocalOverrideKey) }
    }
    #endif

    /// "Stored" / "Not set" trailing status for the Anthropic key row.
    @Published var anthropicKeyStatus: String

    // MARK: - Feature Flags

    @Published var inAppPlaybackNavEnabled: Bool {
        didSet { overrideDefaults.set(inAppPlaybackNavEnabled, forKey: RemoteFeatureFlags.inAppPlaybackNavLocalOverrideKey) }
    }

    /// Local override for LCP audiobook streaming-from-license. Lets QA
    /// force streaming on/off without a Firebase round-trip.
    @Published var lcpAudiobookStreamingEnabled: Bool {
        didSet { overrideDefaults.set(lcpAudiobookStreamingEnabled, forKey: RemoteFeatureFlags.lcpAudiobookStreamingLocalOverrideKey) }
    }

    @Published var appRatingForceEligible: Bool {
        didSet { overrideDefaults.set(appRatingForceEligible, forKey: RemoteFeatureFlags.appRatingForceEligibleLocalOverrideKey) }
    }

    /// Shows the EPUB reader's drag-to-navigate chapter scrubber.
    /// Prototype only — local override, no remote flag behind it.
    @Published var chapterScrubberEnabled: Bool {
        didSet { overrideDefaults.set(chapterScrubberEnabled, forKey: RemoteFeatureFlags.chapterScrubberLocalOverrideKey) }
    }

    /// Test-only side loading. The remote flag `side_loading_enabled`
    /// defaults to false and is GLOBAL (it does not opt into the per-device
    /// override), so flipping it in Firebase would expose a test affordance to
    /// every patron. This local override is the intended QA switch — it shipped
    /// in 3.3.0 with no writer outside tests, leaving the feature unreachable.
    @Published var sideLoadingEnabled: Bool {
        didSet { overrideDefaults.set(sideLoadingEnabled, forKey: RemoteFeatureFlags.sideLoadingLocalOverrideKey) }
    }

    /// Local override for MDM library pre-selection. Defaults OFF,
    /// and the Firebase flag is global rather than per-device, so this toggle is
    /// the intended QA switch — exactly as with side loading above, whose
    /// override shipped in 3.3.0 with no writer and left the feature
    /// unreachable. The row rendering this is in the Feature Flags section.
    @Published var managedLibraryConfigurationEnabled: Bool {
        didSet {
            overrideDefaults.set(
                managedLibraryConfigurationEnabled,
                forKey: RemoteFeatureFlags.managedLibraryConfigurationLocalOverrideKey
            )
            refreshManagedLibraryStatus()
        }
    }

    // MARK: - Library Registry Debugging

    /// Bare host, or a full https:// URL. Mirrors
    /// `TPPSettings.customLibraryRegistryServer`.
    @Published var customRegistryInput: String

    // MARK: - MDM Managed App Configuration

    /// Identifier or catalog URL to push as a stand-in MDM payload.
    @Published var managedLibraryInput: String = ""

    /// One-line read-out of what the app currently sees. Refreshed after each
    /// action rather than computed per render, so reading the screen cannot
    /// itself walk the registry on every SwiftUI pass.
    @Published var managedLibraryStatus: String = ""

    // MARK: - Badge Testing (DEBUG)

    @Published var badgeLoggingEnabled: Bool {
        didSet { debugSettings.isBadgeLoggingEnabled = badgeLoggingEnabled }
    }

    /// Per-book local position trace. Off by default; see
    /// `DebugSettings.isAudiobookPositionTraceEnabled` for why this is not the
    /// triage-bot diagnostics toggle.
    @Published var audiobookPositionTraceEnabled: Bool {
        didSet { debugSettings.isAudiobookPositionTraceEnabled = audiobookPositionTraceEnabled }
    }

    /// Format and DRM labels on catalog covers.
    @Published var coverFormatAndDRMLabelsEnabled: Bool {
        didSet { debugSettings.showsCoverFormatAndDRMLabels = coverFormatAndDRMLabelsEnabled }
    }

    @Published var testHoldsConfiguration: DebugSettings.TestHoldsConfiguration {
        didSet { debugSettings.testHoldsConfiguration = testHoldsConfiguration }
    }

    // MARK: - Error Simulation

    @Published var simulatedBorrowError: DebugSettings.SimulatedBorrowError {
        didSet { debugSettings.simulatedBorrowError = simulatedBorrowError }
    }

    @Published var simulatedSyncFailure: DebugSettings.SimulatedSyncFailure {
        didSet { debugSettings.simulatedSyncFailure = simulatedSyncFailure }
    }

    // MARK: - Async-loaded display state

    /// "Loading..." → actual FCM token (or "No token").
    @Published var fcmToken: String = "Loading..."

    /// Whether enhanced monitoring is on (drives the "🔍 Enhanced" badge on the
    /// Send Error Logs row).
    @Published var isEnhancedLoggingEnabled: Bool = false

    // MARK: - Init

    init(
        settings: TPPSettings = AppContainer.production().settings,
        accountsManager: AccountsManager = AppContainer.production().accountsManager,
        bookRegistry: TPPBookRegistryProvider = AppContainer.production().bookRegistry,
        debugSettings: DebugSettings = AppContainer.production().debugSettings,
        featureFlags: RemoteFeatureFlags = .shared,
        overrideDefaults: UserDefaults = .standard,
        audiobookLogExporter: any LogArchiveExporting = AudiobookFileLogger()
    ) {
        self.settings = settings
        self.accountsManager = accountsManager
        self.bookRegistry = bookRegistry
        self.debugSettings = debugSettings
        self.featureFlags = featureFlags
        self.overrideDefaults = overrideDefaults
        self.audiobookLogExporter = audiobookLogExporter

        // Seed the published mirrors from the live values, exactly as the UIKit
        // cell builders did (they read the effective flag so QA sees live state).
        self.useBetaLibraries = settings.useBetaLibraries
        self.enterLCPPassphraseManually = settings.enterLCPPassphraseManually

        self.triageBotEnabled = featureFlags.isTriageBotEnabled
        self.triageBotTicketSubmissionEnabled = featureFlags.isTriageBotTicketSubmissionEnabled
        self.triageBotAIFallbackEnabled = featureFlags.isTriageBotAIFallbackEnabled
        #if DEBUG
        self.triageBotForceSubmitFailure = featureFlags.isTriageBotForceSubmitFailureEnabled
        #endif
        self.anthropicKeyStatus = triageBotKeyAdmin.hasStoredKey ? "Stored" : "Not set"

        self.inAppPlaybackNavEnabled = featureFlags.isInAppPlaybackNavEnabled
        self.lcpAudiobookStreamingEnabled = featureFlags.isLCPAudiobookStreamingEnabled
        self.appRatingForceEligible = featureFlags.isAppRatingForceEligible
        self.chapterScrubberEnabled = featureFlags.isChapterScrubberEnabled
        self.sideLoadingEnabled = featureFlags.isSideLoadingEnabled
        self.managedLibraryConfigurationEnabled = featureFlags.isManagedLibraryConfigurationEnabled

        self.customRegistryInput = settings.customLibraryRegistryServer ?? ""
        self.managedLibraryStatus = ManagedLibraryDebugOverride.statusDescription(
            preconfigurator: .production(),
            defaults: .standard,
            featureEnabled: featureFlags.isManagedLibraryConfigurationEnabled
        )

        self.badgeLoggingEnabled = debugSettings.isBadgeLoggingEnabled
        self.audiobookPositionTraceEnabled = debugSettings.isAudiobookPositionTraceEnabled
        self.coverFormatAndDRMLabelsEnabled = debugSettings.showsCoverFormatAndDRMLabels
        self.testHoldsConfiguration = debugSettings.testHoldsConfiguration
        self.simulatedBorrowError = debugSettings.simulatedBorrowError
        self.simulatedSyncFailure = debugSettings.simulatedSyncFailure
    }

    // MARK: - Engineering-tools gating (verbatim port)

    /// Engineering tools render in DEBUG, simulator, and TestFlight, but are
    /// hidden from production App Store users. Pure, testable core.
    nonisolated static func shouldShowEngineeringTools(receiptURL: URL?,
                                                       fileExists: (String) -> Bool) -> Bool {
        guard let receiptURL else { return true }
        if receiptURL.lastPathComponent == "sandboxReceipt" { return true }
        let isProductionAppStore = receiptURL.lastPathComponent == "receipt"
            && fileExists(receiptURL.path)
        return !isProductionAppStore
    }

    /// Whether the engineering-only sections should be shown on this build.
    var showEngineeringTools: Bool {
        Self.shouldShowEngineeringTools(
            receiptURL: Bundle.main.appStoreReceiptURL,
            fileExists: { FileManager.default.fileExists(atPath: $0) }
        )
    }

    enum LibrarySettingsRow {
        case hiddenLibraries
        case lcpPassphraseManually
    }

    /// Operations staff check test-mode libraries in the App Store
    /// build before launch, so the hidden-libraries toggle stays on that build.
    nonisolated static func librarySettingsRows(showEngineeringTools: Bool) -> [LibrarySettingsRow] {
        showEngineeringTools ? [.hiddenLibraries, .lcpPassphraseManually] : [.hiddenLibraries]
    }

    var librarySettingsRows: [LibrarySettingsRow] {
        Self.librarySettingsRows(showEngineeringTools: showEngineeringTools)
    }

    // MARK: - Async refreshers

    /// Loads the current FCM token into `fcmToken`. Mirrors `cellForFCMToken`.
    func loadFCMToken() async {
        let token = await NotificationService.shared.currentFCMToken()
        fcmToken = token ?? "No token"
    }

    /// Loads the enhanced-logging flag into `isEnhancedLoggingEnabled`. Mirrors
    /// the async `Task` in `cellForSendErrorLogs`.
    func loadEnhancedLoggingStatus() async {
        isEnhancedLoggingEnabled = await DeviceSpecificErrorMonitor.shared.isEnhancedLoggingEnabled()
    }

    // MARK: - Triage Bot: Anthropic key

    /// Presents the paste/clear secure-text alert.
    func presentAnthropicKeyEntry(from presenter: UIViewController) {
        let hasKey = triageBotKeyAdmin.hasStoredKey
        let alert = UIAlertController(
            title: "Anthropic API Key",
            message: "Paste a key to enable the Triage Bot AI fallback on this device. "
                + "The key is stored only in this device's Keychain — never in the app "
                + "binary or source. Production users can't reach this screen, so their "
                + "AI fallback stays off.",
            preferredStyle: .alert
        )
        alert.addTextField { textField in
            textField.placeholder = "sk-ant-…"
            textField.isSecureTextEntry = true
            textField.autocapitalizationType = .none
            textField.autocorrectionType = .no
            textField.spellCheckingType = .no
        }
        alert.addAction(UIAlertAction(title: "Save", style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            let raw = alert?.textFields?.first?.text ?? ""
            _ = self.triageBotKeyAdmin.save(raw)
            self.anthropicKeyStatus = self.triageBotKeyAdmin.hasStoredKey ? "Stored" : "Not set"
        })
        if hasKey {
            alert.addAction(UIAlertAction(title: "Clear Key", style: .destructive) { [weak self] _ in
                guard let self else { return }
                _ = self.triageBotKeyAdmin.clear()
                self.anthropicKeyStatus = self.triageBotKeyAdmin.hasStoredKey ? "Stored" : "Not set"
            })
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        presenter.present(alert, animated: true)
    }

    // MARK: - Feature Flags: rating actions

    /// Fires the app-rating book-completed trigger immediately.
    func triggerRatingPromptNow() {
        AppContainer.production().ratingPromptPresenter.handleTrigger(.bookCompleted)
    }

    /// Clears all app-rating engagement state, then confirms.
    func resetRatingState(from presenter: UIViewController) {
        // Destructive action → confirm before acting (all destructive
        // actions prompt, even engineering-only ones).
        let alert = UIAlertController(
            title: "Reset Rating State?",
            message: "Clears all app-rating engagement signals on this device (prompt-eligibility counters and history).",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Reset", style: .destructive) { [weak presenter] _ in
            AppContainer.production().appRatingService.resetEngagementState()
            guard let presenter else { return }
            let done = TPPAlertUtils.alert(title: "Rating State Reset",
                                           message: "All app-rating engagement signals have been cleared.")
            TPPAlertUtils.presentFromViewControllerOrNil(alertController: done, viewController: presenter, animated: true, completion: nil)
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        presenter.present(alert, animated: true, completion: nil)
    }

    // MARK: - MDM Managed App Configuration actions

    /// Writes the entered value into the real `com.apple.configuration.managed`
    /// key, then runs the production apply behind the same feature flag as the
    /// launch path, and reports what it did.
    ///
    /// Applying now rather than asking for a relaunch is deliberate: with the
    /// flag on, this runs the launch path's `applyIfNeeded()`. A relaunch still
    /// exercises the cold-start ordering (bundled registry first, network crawl
    /// second) and the wait for the first Remote Config fetch.
    func applyManagedLibraryConfiguration(from presenter: UIViewController) {
        let report = ManagedLibraryDebugOverride.applyReport(
            outcome: ManagedLibraryDebugOverride.write(raw: managedLibraryInput, defaults: .standard),
            featureEnabled: featureFlags.isManagedLibraryConfigurationEnabled,
            apply: { ManagedLibraryPreconfigurator.production().applyIfNeeded() }
        )
        refreshManagedLibraryStatus()
        presentAlert(title: report.title, message: report.message, from: presenter)
    }

    /// Removes a configuration this screen wrote. Leaves a real one alone.
    func clearManagedLibraryConfiguration(from presenter: UIViewController) {
        let cleared = ManagedLibraryDebugOverride.clear(defaults: .standard)
        managedLibraryInput = ""
        refreshManagedLibraryStatus()
        presentAlert(
            title: cleared ? "Configuration cleared" : "Nothing cleared",
            message: cleared
                ? "The managed configuration this screen wrote has been removed."
                : "The configuration present came from an MDM, not from here.",
            from: presenter)
    }

    /// Forgets the applied fingerprint so the same value can be tested again
    /// without reinstalling the app.
    func forgetManagedLibraryFingerprint(from presenter: UIViewController) {
        ManagedLibraryDebugOverride.forgetAppliedFingerprint(defaults: .standard)
        refreshManagedLibraryStatus()
        presentAlert(title: "Ready to re-apply",
                     message: "The next attempt will apply the configuration again.",
                     from: presenter)
    }

    /// Re-reads the status line. Called after every action so the read-out can
    /// never lag the state it describes.
    func refreshManagedLibraryStatus() {
        managedLibraryStatus = ManagedLibraryDebugOverride.statusDescription(
            preconfigurator: .production(),
            defaults: .standard,
            featureEnabled: featureFlags.isManagedLibraryConfigurationEnabled
        )
    }

    // MARK: - Library Registry Debugging actions

    /// Clears the custom registry server.
    func clearCustomRegistry(from presenter: UIViewController) {
        customRegistryInput = ""
        settings.customLibraryRegistryServer = nil
        accountsManager.clearCache()
        presentAlert(title: "Configuration Updated",
                     message: "Registry has been reset to default",
                     from: presenter)
    }

    /// Sets the custom registry server + reloads.
    func setCustomRegistry(from presenter: UIViewController) {
        accountsManager.clearCache()

        let text = customRegistryInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            presentAlert(title: "Configuration Update Failed",
                         message: "Please enter a valid server URL",
                         from: presenter)
            return
        }

        settings.customLibraryRegistryServer = text
        let message = String(format: "Registry server: %@", text)
        accountsManager.clearCache()
        accountsManager.updateAccountSet { [weak self] isSuccess in
            guard let self else { return }
            if isSuccess {
                self.presentAlert(title: "Configuration Updated", message: message, from: presenter)
            } else {
                self.presentAlert(title: "Configuration Update Failed",
                                  message: "Please enter a valid server URL",
                                  from: presenter)
            }
        }
    }

    // MARK: - Data & Reset (support tier — surfaces on the Advanced screen)

    /// Clears the cache + image cache and confirms.
    func clearCachedData(from presenter: UIViewController) {
        // Clear Cached Data is now patron-reachable via the always-visible
        // Advanced menu, so it must confirm before acting — no destructive action
        // fires on a single accidental tap.
        let confirm = UIAlertController(
            title: "Clear Cached Data?",
            message: "Clears cached catalog data and cover images on this device. Your libraries, downloads, and saved logins are not affected.",
            preferredStyle: .alert)
        confirm.addAction(UIAlertAction(title: "Clear", style: .destructive) { [weak self, weak presenter] _ in
            guard let self else { return }
            self.accountsManager.clearCache()
            ImageCache.shared.clear()
            guard let presenter else { return }
            let done = TPPAlertUtils.alert(title: "Data Management", message: "Cache Cleared")
            presenter.present(done, animated: true, completion: nil)
        })
        confirm.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        presenter.present(confirm, animated: true, completion: nil)
    }

    /// "Reset This Library" confirmation → `performScopedReset`.
    func confirmResetThisLibrary(from presenter: UIViewController) {
        presentResetConfirmation(
            title: "Reset This Library?",
            message: "Signs you out of the current library and deletes its downloads, bookmarks, and saved login on this device. Other libraries and your server loans/holds are not affected.",
            confirmTitle: "Reset Library",
            from: presenter
        ) { logic, done in logic.performScopedReset(completion: done) }
    }

    /// "Full Reset" confirmation → `performForceReset`.
    func confirmFullReset(from presenter: UIViewController) {
        presentResetConfirmation(
            title: "Full Reset — All Libraries?",
            message: "Signs you out of EVERY library on this device and re-activates DRM device-wide. Use only if resetting a single library did not fix the problem. Server loans/holds are not affected.",
            confirmTitle: "Full Reset",
            from: presenter
        ) { logic, done in logic.performForceReset(completion: done) }
    }

    /// Builds the current-account business logic.
    private func currentAccountBusinessLogic() -> TPPSignInBusinessLogic? {
        let container = AppContainer.production()
        guard let accountId = container.accountsManager.currentAccountId,
              let registry = container.bookRegistry as? TPPBookRegistrySyncing else { return nil }
        return TPPSignInBusinessLogic(
            libraryAccountID: accountId,
            libraryAccountsProvider: container.accountsManager,
            urlSettingsProvider: container.settings,
            bookRegistry: registry,
            bookDownloadsCenter: container.downloadCenter,
            userAccountProvider: TPPUserAccount.self,
            uiDelegate: nil,
            drmAuthorizer: container.drmAuthorizerProvider(),
            appNetwork: container.networkExecutor
        )
    }

    /// Presents the destructive confirmation alert.
    private func presentResetConfirmation(title: String, message: String, confirmTitle: String,
                                          from presenter: UIViewController,
                                          action: @escaping (TPPSignInBusinessLogic, @escaping () -> Void) -> Void) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: confirmTitle, style: .destructive) { [weak self, weak presenter] _ in
            guard let self, let logic = self.currentAccountBusinessLogic() else { return }
            action(logic) {
                DispatchQueue.main.async {
                    let doneAlert = UIAlertController(title: "Reset complete", message: "You may need to sign in again.", preferredStyle: .alert)
                    doneAlert.addAction(UIAlertAction(title: "OK", style: .default))
                    presenter?.present(doneAlert, animated: true)
                }
            }
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        presenter.present(alert, animated: true)
    }

    // MARK: - Developer Tools: Send Error Logs (support tier — Advanced screen)

    /// Presents the "Device Info" action sheet-style alert with Copy/Preview/Send
    /// actions.
    func sendErrorLogs(from presenter: UIViewController) {
        Task { [weak presenter] in
            let deviceID = DeviceSpecificErrorMonitor.shared.getDeviceID()
            let firebaseKey = FirebaseManager.enhancedLoggingDeviceKey(forDeviceID: deviceID)
            let isEnhanced = await DeviceSpecificErrorMonitor.shared.isEnhancedLoggingEnabled()

            let infoMessage = """
      Device ID: \(deviceID)
      Firebase Key: \(firebaseKey)
      Enhanced Logging: \(isEnhanced ? "✅ Enabled" : "❌ Disabled")

      Share the Firebase Key with support to enable enhanced error logging remotely.
      """

            await MainActor.run {
                guard let presenter else { return }
                let alert = UIAlertController(
                    title: "Device Info",
                    message: infoMessage,
                    preferredStyle: .alert
                )
                alert.addAction(UIAlertAction(title: "Copy Device ID", style: .default) { _ in
                    UIPasteboard.general.string = deviceID
                })
                alert.addAction(UIAlertAction(title: "Copy Firebase Key", style: .default) { _ in
                    UIPasteboard.general.string = firebaseKey
                })
                alert.addAction(UIAlertAction(title: "Preview Logs", style: .default) { [weak presenter] _ in
                    guard let presenter else { return }
                    self.previewLogs(from: presenter)
                })
                alert.addAction(UIAlertAction(title: "Send Logs", style: .default) { [weak presenter] _ in
                    Task {
                        guard let presenter else { return }
                        await ErrorLogExporter.shared.sendErrorLogs(from: presenter)
                    }
                })
                alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
                presenter.present(alert, animated: true)
            }
        }
    }

    /// Presents the log-preview view controller.
    func previewLogs(from presenter: UIViewController) {
        Task { [weak presenter] in
            let loadingAlert = UIAlertController(
                title: "Collecting Logs",
                message: "Please wait...",
                preferredStyle: .alert
            )
            await MainActor.run {
                presenter?.present(loadingAlert, animated: true)
            }

            let logData = await ErrorLogExporter.shared.collectLogsForPreview()

            await MainActor.run {
                loadingAlert.dismiss(animated: true) {
                    guard let presenter else { return }
                    let previewVC = LogPreviewViewController(logData: logData)
                    let nav = UINavigationController(rootViewController: previewVC)
                    nav.modalPresentationStyle = .fullScreen
                    previewVC.navigationItem.leftBarButtonItem = UIBarButtonItem(
                        systemItem: .done,
                        primaryAction: UIAction { [weak nav] _ in nav?.dismiss(animated: true) }
                    )
                    presenter.present(nav, animated: true)
                }
            }
        }
    }

    // MARK: - Developer Tools: Email Audiobook Logs (engineering)

    /// Retained mail delegate — `MFMailComposeViewController.mailComposeDelegate`
    /// is weak, so the delegate must outlive the presentation. Held here on the
    /// view model for the composer's lifetime.
    private let audiobookMailDelegate = AudiobookMailComposeDelegate()

    /// Composes the audiobook-logs email with per-file attachments.
    func emailAudiobookLogs(from presenter: UIViewController) {
        guard MFMailComposeViewController.canSendMail() else {
            let alert = TPPAlertUtils.alert(title: "Mail Unavailable", message: "Cannot send email. Please configure an email account.")
            presenter.present(alert, animated: true, completion: nil)
            return
        }

        let mailComposer = MFMailComposeViewController()
        mailComposer.mailComposeDelegate = audiobookMailDelegate
        mailComposer.setSubject("Audiobook Logs")
        mailComposer.setToRecipients(["logs@thepalaceproject.org"])
        mailComposer.setPreferredSendingEmailAddress("LyrasisDebugging@email.com")

        if let logsDirectoryUrl = audiobookLogExporter.logArchiveDirectoryURL() {
            let fileManager = FileManager.default
            let logFiles = try? fileManager.contentsOfDirectory(at: logsDirectoryUrl, includingPropertiesForKeys: nil)

            logFiles?.forEach { logFileUrl in
                if let logData = try? Data(contentsOf: logFileUrl) {
                    mailComposer.addAttachmentData(logData, mimeType: "text/plain", fileName: logFileUrl.lastPathComponent)
                }
            }
        }

        presenter.present(mailComposer, animated: true, completion: nil)
    }

    // MARK: - Developer Tools: Export QA State (engineering)

    func exportQAState(from presenter: UIViewController) {
        QAStateExportPresenter.export(from: presenter, accounts: qaExportAccounts())
    }

    /// The current and added libraries with a credential-presence check each.
    /// The added list is read from defaults directly: the `settingsAccountIdsList`
    /// getter writes a default list when none is stored.
    func qaExportAccounts(defaults: UserDefaults = .standard) -> [QAStateExportAccount] {
        let scope = AccountsManagerAccountScopeAdapter(accountsManager: accountsManager)
        return QAStateExport.accounts(currentID: accountsManager.currentAccountId,
                                      addedIDs: defaults.array(forKey: TPPSettings.settingsLibraryAccountsKey) as? [String] ?? [],
                                      name: { [accountsManager] in accountsManager.account($0)?.name },
                                      hasCredentials: { scope.hasCredentials(forAccount: $0) })
    }

    // MARK: - Push Notification Testing (engineering)

    /// Copies the current FCM token to the pasteboard with confirmation.
    func copyFCMToken(from presenter: UIViewController) {
        Task { [weak presenter] in
            let token = await NotificationService.shared.currentFCMToken()
            await MainActor.run {
                guard let presenter else { return }
                if let token {
                    UIPasteboard.general.string = token
                    let alert = TPPAlertUtils.alert(
                        title: "FCM Token Copied",
                        message: "Token copied to clipboard.\n\n\(token.prefix(20))...\(token.suffix(20))"
                    )
                    presenter.present(alert, animated: true)
                } else {
                    let alert = TPPAlertUtils.alert(
                        title: "No FCM Token",
                        message: "Push notifications may not be configured. Check that notification permissions are granted."
                    )
                    presenter.present(alert, animated: true)
                }
            }
        }
    }

    enum TestNotificationType {
        case holdAvailable
        case loanExpiry

        var title: String {
            switch self {
            case .holdAvailable: return "Your hold is ready"
            case .loanExpiry: return "Loan expiring soon"
            }
        }

        var body: String {
            switch self {
            case .holdAvailable: return "The title you reserved is available for checkout."
            case .loanExpiry: return "Your loan expires in 3 days. Return or renew to keep reading."
            }
        }

        var categoryIdentifier: String {
            switch self {
            case .holdAvailable: return HoldNotificationCategoryIdentifier
            case .loanExpiry: return "NYPLLoanExpiryNotificationCategory"
            }
        }

        var userInfo: [String: String] {
            switch self {
            case .holdAvailable: return ["type": "hold_available"]
            case .loanExpiry: return ["type": "loan_expiry"]
            }
        }
    }

    /// Presents the delay-picker action sheet then schedules.
    func scheduleTestNotification(type: TestNotificationType, from presenter: UIViewController) {
        let alert = UIAlertController(
            title: "Schedule \(type.title)",
            message: "Choose a delay. Background the app before the notification fires to test tap-to-navigate.",
            preferredStyle: .actionSheet
        )

        for delay in [5, 10, 15, 30] {
            alert.addAction(UIAlertAction(title: "\(delay) seconds", style: .default) { [weak self, weak presenter] _ in
                guard let self, let presenter else { return }
                self.fireTestNotification(type: type, delay: TimeInterval(delay), from: presenter)
            })
        }

        alert.addAction(UIAlertAction(title: "Immediately", style: .default) { [weak self, weak presenter] _ in
            guard let self, let presenter else { return }
            self.fireTestNotification(type: type, delay: 1, from: presenter)
        })

        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))

        if let popover = alert.popoverPresentationController {
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(x: presenter.view.bounds.midX,
                                        y: presenter.view.bounds.midY,
                                        width: 0, height: 0)
            popover.permittedArrowDirections = []
        }

        presenter.present(alert, animated: true)
    }

    /// Fires the local test notification.
    private func fireTestNotification(type: TestNotificationType, delay: TimeInterval, from presenter: UIViewController) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak presenter] settings in
            guard settings.authorizationStatus == .authorized else {
                DispatchQueue.main.async {
                    let alert = TPPAlertUtils.alert(
                        title: "Notifications Disabled",
                        message: "Enable notifications in Settings → Palace to test push notifications."
                    )
                    presenter?.present(alert, animated: true)
                }
                return
            }

            let content = UNMutableNotificationContent()
            content.title = type.title
            content.body = type.body
            content.sound = .default
            content.categoryIdentifier = type.categoryIdentifier
            content.userInfo = type.userInfo

            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
            let request = UNNotificationRequest(
                identifier: "palace-test-\(type.categoryIdentifier)-\(Date().timeIntervalSince1970)",
                content: content,
                trigger: trigger
            )

            UNUserNotificationCenter.current().add(request) { error in
                DispatchQueue.main.async {
                    if let error {
                        let alert = TPPAlertUtils.alert(title: "Error", message: error.localizedDescription)
                        presenter?.present(alert, animated: true)
                    } else {
                        let alert = TPPAlertUtils.alert(
                            title: "Notification Scheduled",
                            message: "Firing in \(Int(delay))s. Background the app now to test tap-to-navigate."
                        )
                        presenter?.present(alert, animated: true)
                    }
                }
            }
        }
    }

    // MARK: - Error Simulation pickers (engineering)

    /// Presents the borrow-error picker action sheet.
    func showErrorSimulationPicker(from presenter: UIViewController) {
        let alert = UIAlertController(
            title: "Simulate Borrow Error",
            message: "Select an error type to simulate when borrowing books. The error will appear until you set it back to 'None'.",
            preferredStyle: .actionSheet
        )

        for errorType in DebugSettings.SimulatedBorrowError.allCases {
            let isSelected = debugSettings.simulatedBorrowError == errorType
            let checkmark = isSelected ? " ✓" : ""

            alert.addAction(UIAlertAction(title: errorType.displayName + checkmark, style: .default) { [weak self, weak presenter] _ in
                guard let self else { return }
                self.simulatedBorrowError = errorType

                if errorType != .none {
                    let confirmAlert = TPPAlertUtils.alert(
                        title: "Error Simulation Enabled",
                        message: "'\(errorType.displayName)' will be shown when you try to borrow any book. Remember to disable this when done testing."
                    )
                    presenter?.present(confirmAlert, animated: true)
                }
            })
        }

        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        anchorActionSheet(alert, to: presenter)
        presenter.present(alert, animated: true)
    }

    /// Presents the sync-failure picker action sheet.
    func showSyncFailurePicker(from presenter: UIViewController) {
        let alert = UIAlertController(
            title: "Simulate Sync Failure",
            message: "Simulates the loans feed sync failing silently \u{2014} the exact scenario reported by users where hold notifications don't convert to checkouts.\n\nEnable, then pull-to-refresh on Holds or switch to foreground.",
            preferredStyle: .actionSheet
        )

        for failureType in DebugSettings.SimulatedSyncFailure.allCases {
            let isSelected = debugSettings.simulatedSyncFailure == failureType
            let checkmark = isSelected ? " \u{2713}" : ""

            alert.addAction(UIAlertAction(title: failureType.displayName + checkmark, style: .default) { [weak self, weak presenter] _ in
                guard let self else { return }
                self.simulatedSyncFailure = failureType

                if failureType != .none {
                    let confirmAlert = TPPAlertUtils.alert(
                        title: "Sync Failure Enabled",
                        message: "'\(failureType.displayName)' will be simulated on every sync. Go to Holds and pull to refresh \u{2014} notice how nothing happens and no error is shown.\n\nDisable when done testing."
                    )
                    presenter?.present(confirmAlert, animated: true)
                }
            })
        }

        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        anchorActionSheet(alert, to: presenter)
        presenter.present(alert, animated: true)
    }

    // MARK: - DEBUG-only actions

    #if DEBUG
    /// Presents the test-holds config picker action sheet.
    func showTestHoldsPicker(from presenter: UIViewController) {
        let alert = UIAlertController(
            title: "Test Holds Configuration",
            message: "Select a test configuration to verify badge behavior.\n\nNote: This creates mock books with specific availability states. The app will use real data when set to 'None'.",
            preferredStyle: .actionSheet
        )

        for config in DebugSettings.TestHoldsConfiguration.allCases {
            let isSelected = debugSettings.testHoldsConfiguration == config
            let checkmark = isSelected ? " ✓" : ""

            alert.addAction(UIAlertAction(title: config.displayName + checkmark, style: .default) { [weak self, weak presenter] _ in
                guard let self else { return }
                self.applyTestHoldsConfiguration(config)

                if config != .none {
                    let confirmAlert = TPPAlertUtils.alert(
                        title: "Test Holds Enabled",
                        message: "Badge should show: \(config.expectedBadgeCount)\n\nGo to the Reservations tab to see the test books. Remember to disable when done testing."
                    )
                    presenter?.present(confirmAlert, animated: true)
                }
            })
        }

        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        anchorActionSheet(alert, to: presenter)
        presenter.present(alert, animated: true)
    }

    /// Stores the test-holds configuration and tells Holds and the tab badge,
    /// which read the test books in place of the registry's holds.
    func applyTestHoldsConfiguration(_ config: DebugSettings.TestHoldsConfiguration) {
        testHoldsConfiguration = config
        bookRegistry.notifyRegistryChanged()
        // The tab badge refreshes from the holds-changed publisher.
        bookRegistry.notifyHoldsChanged()
    }

    /// Drives the ErrorDetail preview flow.
    func showPreviewErrorDetails(from presenter: UIViewController) {
        Task { [weak presenter] in
            let tracker = ErrorActivityTracker.shared
            await tracker.log("User tapped 'Get' on 'The Great Gatsby'", category: .ui)
            await tracker.log("Initiating borrow for 'The Great Gatsby'", category: .borrow)
            await tracker.log("Authenticating with library credentials", category: .auth)
            await tracker.log("Auth succeeded — patron ID confirmed", category: .auth)
            await tracker.log("Requesting loan from https://circulation.example.org/loans", category: .network)
            await tracker.log("Received HTTP 403 from circulation server", category: .network)
            await tracker.log("[DEBUG] Preview: Simulated error for testing Error Details view", category: .general)

            let sampleProblemDoc = TPPProblemDocument.fromDictionary([
                "type": TPPProblemDocument.TypePatronLoanLimit,
                "title": "Loan limit reached",
                "status": 403,
                "detail": "You have reached your checkout limit of 10 items. Please return a title to borrow more."
            ])

            let sampleError = NSError(
                domain: "org.thepalaceproject.SimulatedError",
                code: 403,
                userInfo: [
                    NSLocalizedDescriptionKey: "Loan limit reached. You have checked out the maximum number of items.",
                    NSLocalizedRecoverySuggestionErrorKey: "Please return one or more titles before borrowing again."
                ]
            )

            let detail = await ErrorDetail.capture(
                title: "Borrow Failed",
                message: "Unable to borrow 'The Great Gatsby'. You have reached your loan limit.",
                error: sampleError,
                problemDocument: sampleProblemDoc,
                bookIdentifier: "urn:isbn:9780743273565",
                bookTitle: "The Great Gatsby"
            )

            await MainActor.run {
                guard let presenter else { return }
                let detailVC = ErrorDetailViewController(errorDetail: detail)
                let nav = UINavigationController(rootViewController: detailVC)
                presenter.present(nav, animated: true)
            }
        }
    }

    // MARK: - Session Token Testing (DEBUG)

    /// Dates the current library's session token an hour in the past, keeping
    /// the token, card, PIN and sign-in state. `setAuthToken` leaves the sign-in
    /// state alone for an expired token, so the account stays signed in.
    /// Returns false when the account holds no token to expire.
    static func expireSessionToken(of user: TPPUserAccount, now: Date = Date()) -> Bool {
        guard let token = user.authToken else { return false }
        user.setAuthToken(token, barcode: user.barcode, pin: user.PIN,
                          expirationDate: now.addingTimeInterval(-3600))
        Log.info(#file, "Developer settings: session token expired for the current library")
        return true
    }

    func expireSessionToken(from presenter: UIViewController) {
        let expired = Self.expireSessionToken(of: accountsManager.currentUserAccount)
        presentResetAccountAlert(
            title: expired ? "Session Token Expired" : "No Session Token",
            message: expired
                ? "The token now expired an hour ago. The next request or audiobook open refreshes it."
                : "The current library has no token. Sign in to a library that uses token sign-in first.",
            from: presenter
        )
    }

    // MARK: - Reset Account Testing (DEBUG)

    /// Step 1: force the patron's app into the broken state.
    func simulateResetAccountStuckState(from presenter: UIViewController) {
        guard let account = accountsManager.currentAccount else {
            presentResetAccountAlert(title: "No Current Account",
                                     message: "Add and select a library first, then come back here.",
                                     from: presenter)
            return
        }

        let user = accountsManager.currentUserAccount

        account.hasUpdatedToken = true
        user.markCredentialsStale()

        let corruptedToken = "INVALID_SIMULATED_STUCK_STATE_BEARER_TOKEN"
        let pastDate = Date(timeIntervalSinceNow: -3600)
        user.setAuthToken(
            corruptedToken,
            barcode: user.barcode,
            pin: user.PIN,
            expirationDate: pastDate
        )

        UserDefaults.standard.removeObject(forKey: TPPSignInBusinessLogic.nextOIDCSessionEphemeralKey)

        presentResetAccountAlert(
            title: "Stuck State Simulated",
            message: """
                Set on \(account.name):
                • hasUpdatedToken = true (push-reg short-circuit)
                • authState = credentialsStale
                • bearer token = corrupted (next borrow/sync will 401)
                • token expirationDate = 1 hour ago
                • nextOIDCSessionEphemeral flag = unset (cleared)

                Now: try a borrow or pull-to-refresh — should fail with auth error. THEN: Settings → Accounts → tap \(account.name) → Reset This Library Account.

                After Reset, come back here and tap Inspect — every line should look CLEAN (false / loggedOut / true for the ephemeral flag if the library is OIDC).

                NOTE — Reset Account does NOT clear Adobe DRM device activation. If a patron's symptom is "can borrow but can't READ", that's PP-3649 (Adobe DRM regression in 3.0.0) and lives in the private DRM submodule. Reset Account fixes the SAML/OIDC/push-token surfaces; PP-3649 needs its own fix.
                """,
            from: presenter
        )
    }

    /// Step 2: dump the state Reset Account touches.
    func inspectResetAccountState(from presenter: UIViewController) {
        guard let account = accountsManager.currentAccount else {
            presentResetAccountAlert(title: "No Current Account",
                                     message: "Add and select a library first.",
                                     from: presenter)
            return
        }
        let user = accountsManager.currentUserAccount

        let ephemeralFlagSet = UserDefaults.standard.bool(forKey: TPPSignInBusinessLogic.nextOIDCSessionEphemeralKey)

        let webDataStore = WKWebsiteDataStore.default()
        webDataStore.fetchDataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes()) { [weak self, weak presenter] records in
            DispatchQueue.main.async {
                guard let self, let presenter else { return }
                let lines = [
                    "Library: \(account.name) (\(account.uuid))",
                    "",
                    "hasUpdatedToken: \(account.hasUpdatedToken)",
                    "authState: \(user.authState)",
                    "hasCredentials: \(user.hasCredentials())",
                    "barcode present: \(user.barcode != nil)",
                    "PIN present: \(user.PIN != nil)",
                    "authToken present: \(user.authToken != nil)",
                    "",
                    "WKWebsiteDataStore records: \(records.count)",
                    "  (cookies, local storage, IndexedDB, etc. across ALL hosts — Reset wipes everything)",
                    "",
                    "nextOIDCSessionEphemeral flag: \(ephemeralFlagSet ? "SET (next OIDC session will be ephemeral)" : "unset (silent SSO active)")",
                    "",
                    "Expected after Reset: hasUpdatedToken=false, authState=loggedOut, hasCredentials=false, ephemeral flag SET (consumed-and-cleared by next OIDC sign-in)."
                ]
                self.presentResetAccountAlert(
                    title: "Account State",
                    message: lines.joined(separator: "\n"),
                    from: presenter
                )
            }
        }
    }

    /// Step 3: directly set the one-shot flag.
    func setNextOIDCEphemeralFlagForTesting(from presenter: UIViewController) {
        UserDefaults.standard.set(true, forKey: TPPSignInBusinessLogic.nextOIDCSessionEphemeralKey)
        presentResetAccountAlert(
            title: "Ephemeral Flag Set",
            message: """
                The next OIDC ASWebAuthenticationSession will be created with prefersEphemeralWebBrowserSession = true.

                To verify: sign out of an OIDC library, then sign back in. You should be forced through a real IdP authentication (not a silent SSO redirect).

                After that one session, the flag self-clears and silent SSO is restored.
                """,
            from: presenter
        )
    }

    private func presentResetAccountAlert(title: String, message: String, from presenter: UIViewController) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        presenter.present(alert, animated: true)
    }
    #endif

    // MARK: - Helpers

    /// Presents a simple info alert on the given presenter (matches the
    /// registry cell's `showAlert`, which uses `TPPAlertUtils.alert`).
    private func presentAlert(title: String, message: String, from presenter: UIViewController) {
        let alert = TPPAlertUtils.alert(title: title, message: message)
        presenter.present(alert, animated: true, completion: nil)
    }

    /// Anchors an action-sheet's iPad popover to the center of the presenter so
    /// it doesn't crash on iPad.
    private func anchorActionSheet(_ alert: UIAlertController, to presenter: UIViewController) {
        if let popover = alert.popoverPresentationController {
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(x: presenter.view.bounds.midX,
                                        y: presenter.view.bounds.midY,
                                        width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
    }
}

// MARK: - Audiobook mail delegate

/// Dismisses the audiobook-logs mail composer on finish.
@MainActor
private final class AudiobookMailComposeDelegate: NSObject, @preconcurrency MFMailComposeViewControllerDelegate {
    func mailComposeController(_ controller: MFMailComposeViewController,
                              didFinishWith result: MFMailComposeResult,
                              error: Error?) {
        controller.dismiss(animated: true, completion: nil)
    }
}
