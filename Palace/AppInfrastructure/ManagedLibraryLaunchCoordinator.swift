//
//  ManagedLibraryLaunchCoordinator.swift
//  Palace
//
//  Every place the app applies an MDM library pre-selection, behind one
//  injected feature flag: the launch step, the registry retry, the
//  configuration watcher and the re-check when Remote Config finishes a fetch.
//  `TPPAppDelegate` keeps only the picker. The launch states and events are
//  described in docs/architecture/managed-library-launch.md.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import Combine
import Foundation
import PalaceFeatureFlags
import PalaceLogging

/// The MDM pre-selection flag as the launch path reads it.
enum ManagedLibraryFlagReading: Equatable {
    case on
    case off
    /// Reads off, but only because nothing has said otherwise yet: no local
    /// override, no value from Remote Config on this install, and this launch's
    /// fetch has not finished. A fresh install starts here.
    case unknown

    static func resolve(isEnabled: Bool, isSettled: Bool, fetchCompleted: Bool) -> ManagedLibraryFlagReading {
        if isEnabled { return .on }
        return isSettled || fetchCompleted ? .off : .unknown
    }
}

/// The flag as a dependency, so each call site's off state can be tested.
struct ManagedLibraryFeatureFlag {
    /// The effective value: local override first, then Remote Config.
    var isEnabled: () -> Bool
    /// True when the value comes from a local override or from Remote Config
    /// (activated on this launch or an earlier one), not from the built-in default.
    var isSettled: () -> Bool
}

extension ManagedLibraryFeatureFlag {
    static func production(flags: FeatureFlagProviding) -> ManagedLibraryFeatureFlag {
        ManagedLibraryFeatureFlag(
            isEnabled: { flags.isManagedLibraryConfigurationEnabled },
            isSettled: { flags.isManagedLibraryConfigurationValueSettled }
        )
    }
}

extension Notification.Name {
    /// Posted after each Remote Config fetch attempt ends (success, error or
    /// timeout). Not posted for a call skipped because a fetch was in flight.
    static let remoteConfigFetchDidFinish = Notification.Name("PalaceRemoteConfigFetchDidFinish")
}

@MainActor
final class ManagedLibraryLaunchCoordinator {

    /// What the coordinator asks of the app delegate, which owns the picker.
    struct Host {
        /// Runs the first-run decision again (`presentFirstRunFlowIfNeeded`).
        var rerunFirstRunFlow: () -> Void
        /// A library became current after the first-run decision; any picker
        /// on screen is now wrong.
        var libraryApplied: () -> Void
    }

    /// Where the launch path is, for the re-check after a Remote Config fetch.
    private enum Phase {
        /// The first-run decision has not reached the managed step yet.
        case notEvaluated
        /// A configuration is present and the flag is unknown: the first-run
        /// decision is held until the fetch ends or the wait expires.
        case waitingForFlag
        /// Decided with the flag off or unknown.
        case decidedWithoutFeature
        /// Decided with the flag on; the feature's own paths took over.
        case decidedWithFeature
    }

    var host: Host?

    private let flag: ManagedLibraryFeatureFlag
    private let defaults: UserDefaults
    private let preconfigurator: ManagedLibraryPreconfigurator
    private let catalogLoaded: AnyPublisher<Void, Never>
    private let notificationCenter: NotificationCenter
    private let now: () -> Date
    private let waitLimit: TimeInterval
    private let reportDiagnostics: (ManagedLibraryDecision, _ waitHasExpired: Bool) -> Void

    private var phase = Phase.notEvaluated
    private var fetchCompleted = false
    /// Keyed to the configuration, so a value pushed while the app starts gets
    /// its own full wait.
    private var waitClock = ManagedLibraryWaitClock()
    private var watcher: ManagedLibraryConfigurationWatcher?
    private var registryRetry: AnyCancellable?
    private var fetchObserver: ObserverRegistration?

    init(
        flag: ManagedLibraryFeatureFlag,
        defaults: UserDefaults,
        preconfigurator: ManagedLibraryPreconfigurator,
        catalogLoaded: AnyPublisher<Void, Never>,
        notificationCenter: NotificationCenter,
        now: @escaping () -> Date = Date.init,
        waitLimit: TimeInterval = ManagedLibraryPreconfigurator.registryWaitLimit,
        reportDiagnostics: @escaping (ManagedLibraryDecision, _ waitHasExpired: Bool) -> Void
    ) {
        self.flag = flag
        self.defaults = defaults
        self.preconfigurator = preconfigurator
        self.catalogLoaded = catalogLoaded
        self.notificationCenter = notificationCenter
        self.now = now
        self.waitLimit = waitLimit
        self.reportDiagnostics = reportDiagnostics
    }

    var flagReading: ManagedLibraryFlagReading {
        .resolve(isEnabled: flag.isEnabled(), isSettled: flag.isSettled(), fetchCompleted: fetchCompleted)
    }

    /// Listens for the end of each Remote Config fetch, and starts the
    /// configuration watcher when the flag is already on.
    func start() {
        if fetchObserver == nil {
            let target = WeakCoordinator(self)
            // Posted from the fetch's task; the work runs on main.
            let token = notificationCenter.addObserver(
                forName: .remoteConfigFetchDidFinish, object: nil, queue: nil
            ) { _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { target.value?.remoteConfigFetchDidFinish() }
                }
            }
            fetchObserver = ObserverRegistration(center: notificationCenter, token: token)
        }
        startWatchingIfEnabled()
    }

    // MARK: - Launch step

    /// The managed part of the first-run decision. `.presentPicker` means
    /// "nothing to say", including while the catalog has not loaded.
    func launchStep(accountsHaveLoaded: Bool) -> ManagedLibraryLaunchStep {
        guard accountsHaveLoaded else { return .presentPicker }

        switch flagReading {
        case .off:
            phase = .decidedWithoutFeature
            return .presentPicker
        case .unknown:
            // Reading the dictionary is the only cost an unmanaged install pays.
            guard let identity = ManagedAppConfiguration.configurationIdentity(defaults: defaults) else {
                phase = .decidedWithoutFeature
                return .presentPicker
            }
            if waitClock.elapsed(for: identity, now: now()) < waitLimit {
                phase = .waitingForFlag
                return .waitForRegistry
            }
            Log.info(#file, "Managed configuration present but the feature flag is still unknown; showing the picker.")
            phase = .decidedWithoutFeature
            return .presentPicker
        case .on:
            phase = .decidedWithFeature
            return launchStepWithFeatureOn()
        }
    }

    private func launchStepWithFeatureOn() -> ManagedLibraryLaunchStep {
        let decision = preconfigurator.applyIfNeeded()
        let elapsed = waitClock.elapsed(
            for: ManagedAppConfiguration.configurationIdentity(defaults: defaults), now: now()
        )
        let step = ManagedLibraryPreconfigurator.launchStep(for: decision, elapsed: elapsed, limit: waitLimit)
        // Silent until the registry wait has expired: before that an
        // unresolved library is the ordinary cold-launch state.
        reportDiagnostics(decision, elapsed >= waitLimit)
        // The wait expired with a configuration still pending: show the picker
        // but keep trying, because a slow school network outlasts any timeout.
        if step == .presentPicker, decision == .unresolved || decision == .registryNotLoaded {
            armRegistryRetry()
        }
        return step
    }

    // MARK: - Remote Config

    /// The flag may have changed. A fresh install reads the built-in default
    /// (off) until its first fetch ends, so this is where a first launch
    /// learns the feature is on.
    func remoteConfigFetchDidFinish() {
        fetchCompleted = true
        Log.info(#file, "Remote Config fetch finished; managed library flag reads \(flagReading).")
        guard flagReading == .on else {
            // Off for good: stop holding the picker.
            if phase == .waitingForFlag { host?.rerunFirstRunFlow() }
            return
        }
        startWatchingIfEnabled()
        switch phase {
        case .notEvaluated, .decidedWithFeature:
            // The launch path has not reached the managed step yet, or it ran
            // with the flag on and its own paths are listening.
            return
        case .waitingForFlag:
            host?.rerunFirstRunFlow()
        case .decidedWithoutFeature:
            phase = .decidedWithFeature
            handleLateDecision(preconfigurator.applyIfNeeded())
        }
    }

    // MARK: - After the launch decision

    /// Watches for a configuration that lands or changes after launch. Not
    /// installed while the flag is off.
    private func startWatchingIfEnabled() {
        guard watcher == nil, flagReading == .on else { return }
        let watcher = ManagedLibraryConfigurationWatcher(
            defaults: defaults,
            preconfigurator: preconfigurator,
            isFeatureEnabled: flag.isEnabled,
            notificationCenter: notificationCenter
        )
        self.watcher = watcher
        watcher.start { [weak self] decision in
            MainActor.assumeIsolated { self?.handleLateDecision(decision) }
        }
    }

    /// A decision made after the first-run decision: by the watcher, or by the
    /// re-check after a fetch.
    private func handleLateDecision(_ decision: ManagedLibraryDecision) {
        let elapsed = waitClock.elapsed(
            for: ManagedAppConfiguration.configurationIdentity(defaults: defaults), now: now()
        )
        reportDiagnostics(decision, elapsed >= waitLimit)
        switch ManagedLibraryPreconfigurator.watchAction(for: decision) {
        case .dismissPicker:
            disarmRegistryRetry()
            host?.libraryApplied()
        case .keepTrying:
            armRegistryRetry()
        case .doNothing:
            break
        }
    }

    /// Re-applies on each registry change until the configured library is
    /// found. Both callers run only with the flag on; the retry re-checks it.
    private func armRegistryRetry() {
        guard registryRetry == nil else { return }
        registryRetry = catalogLoaded.sink { [weak self] in
            MainActor.assumeIsolated { self?.registryDidChange() }
        }
    }

    private func registryDidChange() {
        // The flag is remote and can go off while the retry is armed.
        guard flagReading == .on else { return }
        guard case .apply = preconfigurator.applyIfNeeded() else { return }
        disarmRegistryRetry()
        host?.libraryApplied()
    }

    /// The patron chose a library; stop applying over their choice.
    func disarmRegistryRetry() {
        registryRetry = nil
    }
}

/// Carries the coordinator from the posting thread to main without keeping it
/// alive. Read only on main.
private final class WeakCoordinator: @unchecked Sendable {
    weak var value: ManagedLibraryLaunchCoordinator?
    init(_ value: ManagedLibraryLaunchCoordinator) { self.value = value }
}

/// Removes its observer when released, so the coordinator needs no deinit.
private final class ObserverRegistration: @unchecked Sendable {
    private let center: NotificationCenter
    private let token: NSObjectProtocol
    init(center: NotificationCenter, token: NSObjectProtocol) {
        self.center = center
        self.token = token
    }
    deinit { center.removeObserver(token) }
}

extension ManagedLibraryLaunchCoordinator {
    static func production(appContainer: AppContainer) -> ManagedLibraryLaunchCoordinator {
        ManagedLibraryLaunchCoordinator(
            flag: .production(flags: appContainer.featureFlags),
            defaults: .standard,
            preconfigurator: .production(appContainer: appContainer),
            catalogLoaded: appContainer.accountsManager.catalogLoadedPublisher,
            notificationCenter: .default,
            reportDiagnostics: { decision, waitHasExpired in
                ManagedLibraryDiagnostics.reportIfNeeded(
                    decision: decision,
                    waitHasExpired: waitHasExpired,
                    defaults: .standard,
                    reporter: ManagedLibraryCrashlyticsReporter()
                )
            }
        )
    }
}
