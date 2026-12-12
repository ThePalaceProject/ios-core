//
//  DeveloperSettingsView.swift
//  Palace
//
//  Copyright © 2025 The Palace Project. All rights reserved.
//
//  The "Testing" screen: engineering-tier sections, plus the hidden-libraries
//  toggle that App Store builds also show. Support-tier content
//  (Send Error Logs, Data & Reset) is in `AppAdvancedSettingsView`;
//  both share `DeveloperSettingsViewModel`.
//

import SwiftUI
import PalaceUIKit

struct DeveloperSettingsView: View {
    typealias DisplayStrings = Strings.TPPDeveloperSettingsTableViewController

    @StateObject private var viewModel: DeveloperSettingsViewModel

    init(viewModel: DeveloperSettingsViewModel = DeveloperSettingsViewModel()) {
        _viewModel = StateObject(wrappedValue: viewModel)
    }

    var body: some View {
        List {
            // App Store builds show only the hidden-libraries toggle,
            // so a patron who trips the version long-press cannot
            // flip behavior-changing flags. Patron functions live in the
            // always-visible Advanced screen.
            librarySettingsSection
            if viewModel.showEngineeringTools {
                triageBotSection
                featureFlagsSection
                libraryRegistryDebuggingSection
                managedAppConfigurationSection
                developerToolsSection
                pushNotificationTestingSection
                #if DEBUG
                badgeTestingSection
                #endif
                errorSimulationSection
                #if DEBUG
                mockBackendSection
                sessionTokenTestingSection
                resetAccountTestingSection
                #endif
            }
        }
        .listStyle(GroupedListStyle())
        .navigationBarTitle(DisplayStrings.developerSettingsTitle)
        .task {
            await viewModel.loadFCMToken()
        }
    }

    /// The presenter used by alert / action-sheet / mail actions.
    private func present(_ action: (UIViewController) -> Void) {
        guard let vc = DeveloperSettingsPresenter.topViewController() else { return }
        action(vc)
    }

    // MARK: - MDM Managed App Configuration

    /// Stands in for an MDM by writing the REAL `com.apple.configuration.managed`
    /// key, so everything downstream is the production path. Gated by
    /// `showEngineeringTools` (DEBUG + simulator + TestFlight) rather than
    /// `#if DEBUG`, which would remove it from the build QA uses on hardware.
    @ViewBuilder private var managedAppConfigurationSection: some View {
        Section(
            header: Text("MDM Managed App Configuration"),
            footer: Text("Writes the same UserDefaults key an MDM writes, so this exercises the real pre-selection path. Apply runs it now when MDM Library Pre-selection is on; relaunch to exercise cold-start ordering.")
        ) {
            DevManagedLibraryRow(
                input: $viewModel.managedLibraryInput,
                status: viewModel.managedLibraryStatus,
                onApply: { present { viewModel.applyManagedLibraryConfiguration(from: $0) } },
                onForget: { present { viewModel.forgetManagedLibraryFingerprint(from: $0) } },
                onClear: { present { viewModel.clearManagedLibraryConfiguration(from: $0) } }
            )
            NavigationLink {
                ManagedLibraryTestingInfoView()
            } label: {
                Text("How this works")
                    .palaceFont(.body)
            }
        }
    }

    // MARK: - Library Settings

    @ViewBuilder private var librarySettingsSection: some View {
        Section(header: Text("Library Settings")) {
            ForEach(viewModel.librarySettingsRows, id: \.self) { row in
                switch row {
                case .hiddenLibraries:
                    DevToggleRow(title: "Enable Hidden Libraries", isOn: $viewModel.useBetaLibraries)
                case .lcpPassphraseManually:
                    DevToggleRow(title: "Enter LCP Passphrase Manually", isOn: $viewModel.enterLCPPassphraseManually)
                }
            }
        }
    }

    // MARK: - Triage Bot

    @ViewBuilder private var triageBotSection: some View {
        Section(header: Text("Triage Bot")) {
            DevToggleRow(title: "Enabled (master)", isOn: $viewModel.triageBotEnabled)
            DevToggleRow(title: "Ticket Submission (Email)", isOn: $viewModel.triageBotTicketSubmissionEnabled)
            DevToggleRow(title: "AI Fallback (Claude)", isOn: $viewModel.triageBotAIFallbackEnabled)
            #if DEBUG
            DevToggleRow(title: "Force Submit Failure (debug)", isOn: $viewModel.triageBotForceSubmitFailure)
            #endif
            DevDisclosureValueRow(
                title: "Anthropic API Key",
                value: viewModel.anthropicKeyStatus
            ) {
                present { viewModel.presentAnthropicKeyEntry(from: $0) }
            }
        }
    }

    // MARK: - Developer Tools (engineering)

    /// Engineering-tier Developer Tools ("Email Audiobook Logs", "Export QA State"); the patron-facing
    /// "Send Error Logs" is on the Advanced screen.
    @ViewBuilder private var developerToolsSection: some View {
        Section(header: Text("Developer Tools")) {
            DevToggleRow(title: "Show Format and DRM on Covers",
                         isOn: $viewModel.coverFormatAndDRMLabelsEnabled)
            DevDisclosureValueRow(title: "Email Audiobook Logs", value: "") {
                present { viewModel.emailAudiobookLogs(from: $0) }
            }
            DevSubtitleDisclosureRow(
                title: "Export QA State",
                subtitle: "Log, book registry and test settings as a zip for QA. No sign-in details or patron identifiers."
            ) {
                present { viewModel.exportQAState(from: $0) }
            }
            .accessibilityHint("Opens the share sheet with the zip file.")
        }
    }

    // MARK: - Feature Flags

    @ViewBuilder private var featureFlagsSection: some View {
        Section(header: Text("Feature Flags")) {
            DevToggleRow(title: "In-App Playback Nav (force on)", isOn: $viewModel.inAppPlaybackNavEnabled)
            DevToggleRow(title: "LCP Audiobook Streaming", isOn: $viewModel.lcpAudiobookStreamingEnabled)
            DevToggleRow(title: "EPUB Chapter Scrubber", isOn: $viewModel.chapterScrubberEnabled)
            DevToggleRow(title: "Side Loading", isOn: $viewModel.sideLoadingEnabled)
            DevToggleRow(title: "MDM Library Pre-selection",
                         isOn: $viewModel.managedLibraryConfigurationEnabled)
            DevToggleRow(title: "Bypass Rating Eligibility (UI testing only)", isOn: $viewModel.appRatingForceEligible)
            DevActionRow(title: "Trigger Rating Prompt Now", color: .blue) {
                viewModel.triggerRatingPromptNow()
            }
            DevActionRow(title: "Reset Rating State", color: .red) {
                present { viewModel.resetRatingState(from: $0) }
            }
        }
    }

    // MARK: - Library Registry Debugging

    @ViewBuilder private var libraryRegistryDebuggingSection: some View {
        Section(header: Text("Library Registry Debugging")) {
            DevRegistryDebuggingRow(
                input: $viewModel.customRegistryInput,
                onClear: { present { viewModel.clearCustomRegistry(from: $0) } },
                onSet: { present { viewModel.setCustomRegistry(from: $0) } }
            )
        }
    }

    // MARK: - Push Notification Testing

    @ViewBuilder private var pushNotificationTestingSection: some View {
        Section(header: Text("Push Notification Testing")) {
            DevMonospaceValueRow(title: "FCM Token", value: viewModel.fcmToken)
                // Tapping the FCM row copies the token.
                .contentShape(Rectangle())
                .onTapGesture { present { viewModel.copyFCMToken(from: $0) } }
            DevSubtitleDisclosureRow(
                title: "Send Hold Available",
                subtitle: "Schedules a test notification with delay"
            ) {
                present { viewModel.scheduleTestNotification(type: .holdAvailable, from: $0) }
            }
            DevSubtitleDisclosureRow(
                title: "Send Loan Expiry Warning",
                subtitle: "Schedules a test notification with delay"
            ) {
                present { viewModel.scheduleTestNotification(type: .loanExpiry, from: $0) }
            }
        }
    }

    // MARK: - Badge Testing (DEBUG)

    #if DEBUG
    @ViewBuilder private var badgeTestingSection: some View {
        Section(header: Text("Badge Testing")) {
            DevToggleRow(title: "Enable Badge Logging", isOn: $viewModel.badgeLoggingEnabled)
            DevToggleRow(title: "Audiobook Position Trace (PP-4963)", isOn: $viewModel.audiobookPositionTraceEnabled)
            DevDisclosureValueRow(
                title: "Test Holds Configuration",
                value: viewModel.testHoldsConfiguration.displayName,
                valueColor: viewModel.testHoldsConfiguration == .none ? .secondary : .blue
            ) {
                present { viewModel.showTestHoldsPicker(from: $0) }
            }
        }
    }
    #endif

    // MARK: - Error Simulation

    @ViewBuilder private var errorSimulationSection: some View {
        Section(header: Text("Error Simulation (Testing)")) {
            DevDisclosureValueRow(
                title: "Simulate Borrow Error",
                value: viewModel.simulatedBorrowError.displayName,
                valueColor: viewModel.simulatedBorrowError == .none ? .secondary : .orange
            ) {
                present { viewModel.showErrorSimulationPicker(from: $0) }
            }
            DevDisclosureValueRow(
                title: "Simulate Sync Failure",
                value: viewModel.simulatedSyncFailure.displayName,
                valueColor: viewModel.simulatedSyncFailure == .none ? .secondary : .red
            ) {
                present { viewModel.showSyncFailurePicker(from: $0) }
            }
            #if DEBUG
            DevActionRow(title: "Preview Error Details View", color: .blue) {
                present { viewModel.showPreviewErrorDetails(from: $0) }
            }
            #endif
        }
    }

    // MARK: - Mock Backend (DEBUG)

    #if DEBUG
    @ViewBuilder private var mockBackendSection: some View {
        Section(header: Text("Mock Backend")) {
            MockBackendRow()
        }
    }
    #endif

    // MARK: - Reset Account Testing (DEBUG)

    #if DEBUG
    // MARK: - Session Token Testing (DEBUG)

    @ViewBuilder private var sessionTokenTestingSection: some View {
        Section(header: Text("Session Token Testing")) {
            DevSubtitleDisclosureRow(
                title: "Expire Session Token",
                subtitle: "Dates the current library's token an hour in the past. Keeps the token, card and signed-in state, as when a patron's token lapses."
            ) {
                present { viewModel.expireSessionToken(from: $0) }
            }
        }
    }
    @ViewBuilder private var resetAccountTestingSection: some View {
        Section(header: Text("Reset Account Testing (PP-4282)")) {
            DevSubtitleDisclosureRow(
                title: "1. Simulate Stuck State",
                subtitle: "Marks current account as if push-reg silently failed and SAML credentials went stale. Then go tap Reset Account."
            ) {
                present { viewModel.simulateResetAccountStuckState(from: $0) }
            }
            DevSubtitleDisclosureRow(
                title: "2. Inspect Account State",
                subtitle: "Shows current values for everything Reset Account touches. Use after Simulate (state should look broken) and after Reset (state should look clean)."
            ) {
                present { viewModel.inspectResetAccountState(from: $0) }
            }
            DevSubtitleDisclosureRow(
                title: "3. Set One-Shot Ephemeral Flag",
                subtitle: "Manually sets the next-OIDC-session-ephemeral flag without running a full Reset. Lets you verify the OIDC consume path independently."
            ) {
                present { viewModel.setNextOIDCEphemeralFlagForTesting(from: $0) }
            }
        }
    }
    #endif
}

// MARK: - Mock Backend row

#if DEBUG
/// The Mock Backend disclosure row. Observes `MockBackendService.shared` so the
/// title/subtitle reflect the active scenario (green title when active), then
/// pushes `MockBackendPickerView` via a NavigationLink.
private struct MockBackendRow: View {
    @ObservedObject private var service = MockBackendService.shared

    var body: some View {
        NavigationLink {
            MockBackendPickerView()
                .navigationTitle("Mock Backend")
        } label: {
            if service.isActive, let scenario = service.currentScenario {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Mock Backend: \(scenario.displayName)")
                        .palaceFont(.body)
                        .foregroundStyle(.green)
                    Text("Active — \(scenario.routes.count) routes")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Mock Backend")
                        .palaceFont(.body)
                    Text("Tap to configure")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
#endif
