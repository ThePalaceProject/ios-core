//
//  RemoteFeatureFlags.swift
//  Palace
//
//  Created for Remote Feature Flag & Device-Specific Monitoring
//  Copyright © 2025 The Palace Project. All rights reserved.
//

import Foundation
import FirebaseCore
import FirebaseAnalytics
import PalaceLogging
import PalaceFeatureFlags

/// The slice of `FirebaseManager` that `RemoteFeatureFlags` actually consumes.
///
/// This exists so a test can PIN the Remote Config side the way it already pins
/// `UserDefaults`. Before it, every flag getter that fell through its local
/// override read `FirebaseManager.shared` — a dependency no test could reach —
/// so a test asserting a flag's default was really asserting whatever Remote
/// Config value that machine happened to hold. That passes on CI's fresh
/// simulators, which never fetch, and fails on any device that has run the app
/// since the flag was switched on.
///
/// `FirebaseManager` is `final`, so a protocol is the only available seam.
protocol RemoteConfigProviding: Sendable {
    func fetchAndActivateRemoteConfig() async -> Bool
    func getBoolValue(forKey key: FirebaseManager.RemoteConfigKey, checkingDeviceSpecific: Bool) -> Bool
    func getDoubleValue(forKey key: FirebaseManager.RemoteConfigKey) -> Double
    /// The server's raw string for `key`, or nil when the value did not come
    /// from the server (a registered default or an unset key).
    func remoteStringValue(forKey key: FirebaseManager.RemoteConfigKey) -> String?
    func isEnhancedLoggingEnabled() -> Bool
    func getDeviceInfo() -> [String: String]
    func setUserPropertiesForTargeting()
}

/// Conformance only — every member already exists with these signatures, so
/// this adds no behaviour and changes no threading.
extension FirebaseManager: RemoteConfigProviding {}

/// Remote feature flags using Firebase Remote Config.
///
/// NOTE: This class delegates all Firebase RemoteConfig access to FirebaseManager
/// to prevent race conditions that cause the "recursive_mutex lock failed" crash.
/// Do NOT access RemoteConfig directly from this class.
/// `@unchecked Sendable` (required by `FeatureFlagProviding`): the only mutable
/// stored property, `lastFetchTime`, is guarded by `lock`; the rest are `let`.
final class RemoteFeatureFlags: @unchecked Sendable {
    static let shared = RemoteFeatureFlags()

    private var lastFetchTime: Date?
    private let fetchInterval: TimeInterval = 3600 // 1 hour
    private let lock = NSLock()

    /// `UserDefaults` backing store for local-override reads (CarPlay
    /// cache, reset-account override, triage-bot override, etc.).
    /// `.shared` binds `.standard`; tests construct a fresh instance
    /// via the explicit initializer with a per-suite
    /// `UserDefaults(suiteName:)` so override checks don't leak
    /// across tests. There is NO fallback once injected.
    private let defaults: UserDefaults

    /// Remote Config backing store, injected for the same reason `defaults` is:
    /// a flag getter that falls through its local override reads THIS, so a test
    /// that pins only `defaults` is still at the mercy of the machine's fetched
    /// Remote Config state. Tests pass a stub; there is NO fallback once injected.
    private let injectedRemoteConfig: RemoteConfigProviding?

    /// Resolves `FirebaseManager.shared` LAZILY, on first read, and this is
    /// load-bearing rather than stylistic.
    ///
    /// `RemoteFeatureFlags.shared` is constructed by `AppContainer.production()`
    /// inside `applicationDidFinishLaunching`, which runs BEFORE
    /// `FirebaseApp.configure()`. Binding `FirebaseManager.shared` as a default
    /// ARGUMENT instead moves that touch to construction time, where
    /// `FirebaseManager.init` reaches `+[FIRRemoteConfig remoteConfig]` and
    /// Firebase throws `FIRAppNotConfigured` — the app terminates on launch for
    /// every user. That is not hypothetical: it is what the first draft of this
    /// change did, and the test host crashed before a single test ran.
    ///
    /// Keep the resolution here, in the getter. Do not "simplify" it back into
    /// a default argument.
    private var remoteConfig: RemoteConfigProviding {
        injectedRemoteConfig ?? FirebaseManager.shared
    }

    // MARK: - Feature Flag Keys

    /// The flag enum lives in the PalaceFeatureFlags package; this alias keeps
    /// `RemoteFeatureFlags.FeatureFlag` references compiling.
    typealias FeatureFlag = PalaceFeatureFlag

    // MARK: - Initialization

    /// Designated initializer. Defaults to `.standard` so the
    /// `static let shared = RemoteFeatureFlags()` site keeps working
    /// unchanged. Tests construct a per-suite instance with their
    /// own `UserDefaults(suiteName:)` to isolate override-key state.
    /// Access stays `internal` (not `public`) — production code uses
    /// `.shared`; only the test target needs the seam.
    /// `remoteConfig` defaults to `nil`, NOT to `FirebaseManager.shared` — see
    /// the `remoteConfig` property for why binding the singleton here crashes
    /// the app on launch.
    init(defaults: UserDefaults = .standard,
         remoteConfig: RemoteConfigProviding? = nil) {
        self.defaults = defaults
        self.injectedRemoteConfig = remoteConfig
    }

    // MARK: - Setup

    /// Call this on app launch to fetch remote config.
    func initialize() async {
        await fetchAndActivate()
    }

    // MARK: - Fetching

    /// Fetch and activate remote config.
    @discardableResult
    func fetchAndActivate() async -> Bool {
        let success = await remoteConfig.fetchAndActivateRemoteConfig()

        lock.withLock { lastFetchTime = Date() }

        return success
    }

    /// Fetch if needed (respects fetch interval).
    func fetchIfNeeded() async {
        guard shouldFetch() else { return }
        await fetchAndActivate()
    }

    private func shouldFetch() -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard let lastFetch = lastFetchTime else { return true }
        return Date().timeIntervalSince(lastFetch) > fetchInterval
    }

    // MARK: - Feature Flag Access

    /// Check if feature is enabled (with device-specific override).
    func isFeatureEnabled(_ feature: FeatureFlag) -> Bool {
        // Delegate to FirebaseManager for thread-safe access
        if let managerKey = feature.managerKey {
            return remoteConfig.getBoolValue(
                forKey: managerKey,
                checkingDeviceSpecific: feature.supportsDeviceSpecificOverride
            )
        }

        // For device-specific flags, check via FirebaseManager
        if feature == .enhancedErrorLogging {
            return remoteConfig.isEnhancedLoggingEnabled()
        }

        // Fallback to default
        return feature.defaultValue
    }

    // MARK: - Convenience Properties

    /// UserDefaults key for cached CarPlay feature flag.
    private static let carPlayEnabledCacheKey = "RemoteFeatureFlags.carPlayEnabled"

    /// Whether CarPlay support is enabled.
    /// Uses Firebase Remote Config for runtime control.
    var isCarPlayEnabled: Bool {
        let remoteValue = isFeatureEnabled(.carPlayEnabled)
        let previousCached: Bool? = defaults.object(forKey: Self.carPlayEnabledCacheKey) != nil
            ? defaults.bool(forKey: Self.carPlayEnabledCacheKey)
            : nil
        defaults.set(remoteValue, forKey: Self.carPlayEnabledCacheKey)

        if let prev = previousCached, prev != remoteValue {
            Log.info(#file, "🚗 CarPlay feature flag changed: \(prev) → \(remoteValue)")
        }

        return remoteValue
    }

    /// Cached CarPlay enabled value for use during early app lifecycle
    /// (before Remote Config is fetched). Returns the last known value.
    var isCarPlayEnabledCached: Bool {
        if defaults.object(forKey: Self.carPlayEnabledCacheKey) != nil {
            let cached = defaults.bool(forKey: Self.carPlayEnabledCacheKey)
            Log.debug(#file, "🚗 CarPlay feature flag (cached): \(cached)")
            return cached
        }
        // No cached value - return default
        Log.debug(#file, "🚗 CarPlay feature flag (no cache, using default): \(FeatureFlag.carPlayEnabled.defaultValue)")
        return FeatureFlag.carPlayEnabled.defaultValue
    }

    /// Whether OPDS 2 feed support is enabled.
    /// When disabled, the app falls back to OPDS 1 (XML) for all catalog requests.
    /// Default: true. Set to false in Firebase Remote Config to disable.
    var isOPDS2Enabled: Bool {
        isFeatureEnabled(.opds2Enabled)
    }

    // The `reset_account_enabled` flag (HelpSpot 17716) was retired
    // when the account reset became a permanent Developer Settings feature
    // (initiative init_401f1be1). It no longer gates any UI, so the flag case,
    // its `isResetAccountEnabled` accessor, and the local-override key were
    // removed here and from FirebaseManager.RemoteConfigKey.

    /// UserDefaults override that lets QA / support force the triage bot on
    /// for a specific device without a Firebase round-trip. Settable from
    /// `TPPDeveloperSettingsTableViewController`. Falls through to the
    /// Remote Config flag when nil.
    static let triageBotLocalOverrideKey = "RemoteFeatureFlags.triageBotLocalOverride"

    /// Master kill-switch for the Palace Triage Bot. Defaults OFF in production,
    /// but defaults ON in DEBUG builds so an engineer building from Xcode onto
    /// a device or sim doesn't have to set anything — the feature is visible
    /// automatically. TestFlight and App Store builds still respect the
    /// Firebase Remote Config flag (default off), unchanged.
    ///
    /// Override precedence:
    ///   1. UserDefaults local override (QA / staged demos)
    ///   2. DEBUG build → true
    ///   3. Firebase Remote Config
    ///
    /// When false, the Settings "Get Help" row, the floating help button, and
    /// every other entry point are invisible — no surface area at all.
    var isTriageBotEnabled: Bool {
        if let override = defaults.object(forKey: Self.triageBotLocalOverrideKey) as? Bool {
            return override
        }
        #if DEBUG
        return true
        #else
        return isFeatureEnabled(.triageBotEnabled)
        #endif
    }

    /// UserDefaults override for ticket submission. Mirrors the master
    /// `triageBotLocalOverrideKey` pattern so QA can toggle independently
    /// from `TPPDeveloperSettingsTableViewController`.
    static let triageBotTicketSubmissionLocalOverrideKey = "RemoteFeatureFlags.triageBotTicketSubmissionLocalOverride"

    /// Whether the bot may post real HelpSpot tickets. When false but the bot
    /// is otherwise enabled, the chat still drafts tickets and shows the
    /// preview, but the confirm action copies the JSON payload to the
    /// pasteboard instead of submitting. Used during the demo and during
    /// staged rollout before HelpSpot rate-limit negotiation completes.
    ///
    /// Override precedence:
    ///   1. UserDefaults local override (QA toggle)
    ///   2. DEBUG build → true
    ///   3. Firebase Remote Config
    var isTriageBotTicketSubmissionEnabled: Bool {
        if let override = defaults.object(forKey: Self.triageBotTicketSubmissionLocalOverrideKey) as? Bool {
            return override
        }
        #if DEBUG
        return true
        #else
        return isFeatureEnabled(.triageBotTicketSubmissionEnabled)
        #endif
    }

    /// UserDefaults override for AI fallback. Mirrors the master
    /// `triageBotLocalOverrideKey` pattern so QA can toggle independently
    /// from `TPPDeveloperSettingsTableViewController`.
    static let triageBotAIFallbackLocalOverrideKey = "RemoteFeatureFlags.triageBotAIFallbackLocalOverride"

    /// Whether the triage bot may consult the Claude-backed fallback
    /// classifier when the local keyword matcher returns escalate. Defaults
    /// OFF in production (no Anthropic traffic until a server-proxy path
    /// is in place); defaults ON in DEBUG so dev/device builds exercise
    /// the fallback when an ANTHROPIC_API_KEY is configured in the
    /// engineer's Xcode scheme. Even when this flag is true, the
    /// fallback only fires if the Keychain holds an API key — no key,
    /// no Anthropic traffic.
    ///
    /// Override precedence:
    ///   1. UserDefaults local override (QA toggle)
    ///   2. DEBUG build → true
    ///   3. Firebase Remote Config
    var isTriageBotAIFallbackEnabled: Bool {
        if let override = defaults.object(forKey: Self.triageBotAIFallbackLocalOverrideKey) as? Bool {
            return override
        }
        #if DEBUG
        return true
        #else
        return isFeatureEnabled(.triageBotAIFallbackEnabled)
        #endif
    }

    #if DEBUG
    /// DEBUG-only override that forces ticket submission to fail on demand, so
    /// QA / simdrive / the chaos run can drive the error+retry UI (AC-8/9). On
    /// a bare simulator `MFMailComposeViewController.canSendMail()` is false and
    /// both gateway branches fall back to the always-succeeding clipboard
    /// gateway, so the "Couldn't send / Try again / Copy details / Start over"
    /// card is otherwise unreachable on-screen. Never present in release builds.
    static let triageBotForceSubmitFailureLocalOverrideKey = "RemoteFeatureFlags.triageBotForceSubmitFailureLocalOverride"

    /// When true, `TriageBotFactory` injects a gateway that always throws a
    /// `.transport` failure so the real `.error` recovery card is reachable.
    /// Defaults OFF. Honored via the tappable developer toggle OR the
    /// `-TriageBotForceSubmitFailure 1` launch argument (auto-mapped into
    /// UserDefaults' NSArgumentDomain), so a headless simdrive/chaos run can
    /// force the failure without tapping through Settings. DEBUG-only.
    var isTriageBotForceSubmitFailureEnabled: Bool {
        if let override = defaults.object(forKey: Self.triageBotForceSubmitFailureLocalOverrideKey) as? Bool {
            return override
        }
        return defaults.bool(forKey: "TriageBotForceSubmitFailure")
    }
    #endif

    /// UserDefaults override that lets QA / a developer toggle the
    /// in-app playback nav feature without a Firebase round-trip.
    /// Settable from `TPPDeveloperSettingsTableViewController`. Falls
    /// through to the Remote Config flag when nil. Mirrors the
    /// `resetAccountLocalOverrideKey` pattern.
    static let inAppPlaybackNavLocalOverrideKey = "RemoteFeatureFlags.inAppPlaybackNavLocalOverride"

    /// Whether the in-app playback navigation feature is enabled:
    /// Continue Reading/Listening hero rows on the Catalog top, the
    /// persistent mini-player above the tab bar, and the tap-to-resume
    /// routing that wires both to `AudiobookSessionPresenter`.
    ///
    /// Default off; Firebase Remote Config enables it, so it can be rolled out
    /// and back without a build.
    ///
    /// Firebase wins; the local override can only enable (preview ahead of the
    /// rollout). If the override could disable, a test device that ever
    /// switched it off would be pinned off and could not verify the rollout.
    ///
    /// The decision is the pure `resolveRemoteWinsOptIn`, since a unit test
    /// cannot make `FirebaseManager.shared` return `true`.
    var isInAppPlaybackNavEnabled: Bool {
        Self.resolveRemoteWinsOptIn(
            remote: isFeatureEnabled(.inAppPlaybackNavEnabled),
            localOverride: defaults.object(forKey: Self.inAppPlaybackNavLocalOverrideKey) as? Bool
        )
    }

    /// Pure precedence decision for the Firebase-gated rollout flags: Firebase
    /// ON wins outright, otherwise a local override of `true` enables. A local
    /// `false` can never disable a remote `true`.
    ///
    /// Deliberately NOT applied to every override. `lcpAudiobookStreaming` is
    /// already `true` at 100% in production, so QA would lose the only way to
    /// exercise the non-streaming path; `appRatingForceEligible` is a forcing
    /// switch rather than a rollout gate. Those keep override-wins.
    static func resolveRemoteWinsOptIn(remote: Bool, localOverride: Bool?) -> Bool {
        if remote { return true }
        return localOverride ?? false
    }

    /// UserDefaults override for the continuation cards, independent of the
    /// in-app playback-nav override. Settable from the developer settings.
    static let continuationCardsLocalOverrideKey = "RemoteFeatureFlags.continuationCardsLocalOverride"

    /// Whether the Continue Reading / Continue Listening hero rows are shown at
    /// the top of the Catalog. Split from `isInAppPlaybackNavEnabled` so the
    /// continuation cards and the in-app mini-player roll out independently.
    ///
    /// **Default OFF — Firebase-gated.** The cards are hidden until Firebase
    /// Remote Config sets `continuation_cards_enabled = true` (global or staged).
    ///
    /// Override precedence (mirrors `isInAppPlaybackNavEnabled`): **Firebase
    /// wins; the local override can only ENABLE.** Same rollout family, so it
    /// takes the same rule — pinning one half of the feature off while the
    /// other half follows the rollout is how a device ends up reporting a
    /// half-broken rollout that is actually fine.
    var isContinuationCardsEnabled: Bool {
        Self.resolveRemoteWinsOptIn(
            remote: isFeatureEnabled(.continuationCardsEnabled),
            localOverride: defaults.object(forKey: Self.continuationCardsLocalOverrideKey) as? Bool
        )
    }

    /// UserDefaults override that lets QA / a developer force side loading on
    /// or off without a Firebase round-trip. Settable from the Testing screen's
    /// Feature Flags section (`DeveloperSettingsView`). Falls through to the
    /// DEBUG default / Remote Config flag when nil. Mirrors the
    /// `triageBotLocalOverrideKey` naming pattern.
    static let sideLoadingLocalOverrideKey = "RemoteFeatureFlags.sideLoadingLocalOverride"

    /// Whether the side-loading capability is enabled: the Settings "Side
    /// Loading" import screen and the catalog side-loaded lane. A test-only
    /// feature for exercising the real reader + DRM stack against local files
    /// with no OPDS feed.
    ///
    /// Defaults OFF in production. There is NO DEBUG auto-enable; the feature
    /// is turned on explicitly via the dev-menu local override, otherwise it
    /// falls through to the Firebase Remote Config flag (default off).
    ///
    /// Side loading is a test-only capability enabled via the Testing settings
    /// menu, so it is OFF by default and turned on explicitly by a
    /// tester/QA rather than auto-enabled by build configuration. A build-time
    /// `#if DEBUG` gate would only enable it in local Xcode debug builds anyway
    /// (TestFlight/Release are non-DEBUG), so it would not reach the QA builds
    /// that actually need it — the dev-menu local override does.
    ///
    /// Override precedence:
    ///   1. UserDefaults local override (dev-menu toggle / QA / staged demos)
    ///   2. Firebase Remote Config (default `false`)
    var isSideLoadingEnabled: Bool {
        if let override = defaults.object(forKey: Self.sideLoadingLocalOverrideKey) as? Bool {
            return override
        }
        return isFeatureEnabled(.sideLoadingEnabled)
    }

    /// UserDefaults override letting QA or a developer force MDM library
    /// pre-selection on or off without a Firebase round-trip. Settable from the
    /// Testing screen's Feature Flags section. Falls through to Remote Config
    /// when nil.
    static let managedLibraryConfigurationLocalOverrideKey =
        "RemoteFeatureFlags.managedLibraryConfigurationLocalOverride"

    /// Whether deploy-time library pre-selection from an MDM's Managed App
    /// Configuration is enabled.
    ///
    /// **Defaults OFF.** A device with no managed configuration behaves
    /// identically either way, so this is not protecting unmanaged patrons from
    /// the feature's effects — it is protecting them from its TIMING. The
    /// feature changes the first-run path, which every new install takes, and
    /// that path has not yet been exercised on a real cold launch.
    ///
    /// Override precedence:
    ///   1. UserDefaults local override (dev-menu toggle / QA)
    ///   2. Firebase Remote Config (default `false`)
    var isManagedLibraryConfigurationEnabled: Bool {
        if let override = defaults.object(
            forKey: Self.managedLibraryConfigurationLocalOverrideKey
        ) as? Bool {
            return override
        }
        return isFeatureEnabled(.managedLibraryConfigurationEnabled)
    }

    /// Whether `isManagedLibraryConfigurationEnabled` comes from a local
    /// override or from Remote Config rather than the built-in default. False
    /// on a fresh install until its first fetch activates, so the launch path
    /// can tell "off" from "not known yet".
    var isManagedLibraryConfigurationValueSettled: Bool {
        defaults.object(forKey: Self.managedLibraryConfigurationLocalOverrideKey) is Bool
            || remoteConfig.remoteStringValue(forKey: .managedLibraryConfigurationEnabled) != nil
    }

    /// UserDefaults override that lets QA / a developer force LCP audiobook
    /// streaming on or off without a Firebase round-trip. Settable from
    /// `TPPDeveloperSettingsTableViewController`. Falls through to the Remote
    /// Config flag when nil. Mirrors the `inAppPlaybackNavLocalOverrideKey` pattern.
    static let lcpAudiobookStreamingLocalOverrideKey = "RemoteFeatureFlags.lcpAudiobookStreamingLocalOverride"

    /// Whether LCP audiobook streaming-from-license is enabled. When
    /// ON, an LCP audiobook is playable on the `.lcpl` license alone and the
    /// player streams the encrypted audio on demand via the pinned swift-toolkit
    /// fork (3.11.0 + fix-issue-579); when OFF, the app downloads the full
    /// `.lcpa` before playback (today's behavior).
    ///
    /// **Default ON.** Remote Config has carried this at 100% in production
    /// since the rollout completed, and the in-app fallback now says the same,
    /// so an environment Firebase does not reach — a simulator, CI, a unit
    /// test, the first launch before Remote Config returns — resolves the way
    /// patrons do instead of the opposite way. Firebase can still roll it back
    /// without shipping a build.
    ///
    /// Override precedence:
    ///   1. UserDefaults local override (dev-menu toggle / QA) — wins, both ways.
    ///   2. Firebase Remote Config (`isFeatureEnabled`, default `true`).
    var isLCPAudiobookStreamingEnabled: Bool {
        if let override = defaults.object(forKey: Self.lcpAudiobookStreamingLocalOverrideKey) as? Bool {
            return override
        }
        return isFeatureEnabled(.lcpAudiobookStreamingEnabled)
    }

    // MARK: - App Rating

    /// Master switch for the app-rating prompt. When false, no eligibility
    /// evaluation should proceed. Default ON.
    var isAppRatingPromptEnabled: Bool {
        isFeatureEnabled(.appRatingPromptEnabled)
    }

    /// UserDefaults override that bypasses every rating-eligibility rule, so the
    /// gate's screens can be tested on demand. Shown in Developer Settings as
    /// "Bypass Rating Eligibility". Mirrors the `triageBotLocalOverrideKey`
    /// pattern. The key keeps its original name so existing test setups still work.
    static let appRatingForceEligibleLocalOverrideKey = "RemoteFeatureFlags.appRatingForceEligibleOverride"

    /// Whether the rating prompt bypasses every eligibility rule, for testing the
    /// gate's screens. Defaults to false; no remote flag, local override only.
    /// A prompt shown with this on is not evidence that patrons can reach it.
    var isAppRatingForceEligible: Bool {
      defaults.object(forKey: Self.appRatingForceEligibleLocalOverrideKey) as? Bool ?? false
    }

    // MARK: - OIDC stub callback (test seam)

#if DEBUG
    /// UserDefaults key holding a canned OIDC callback URL. When set,
    /// `oidcLogIn()` delivers it to `handleOIDCCallback` instead of presenting
    /// an `ASWebAuthenticationSession`.
    ///
    /// This exists because the sign-in path above the callback is otherwise
    /// undrivable: a unit test cannot dismiss a system browser, and a simdrive
    /// journey lands on a live IdP consent page it has no credentials for. So
    /// `handleOIDCCallback` is well covered while everything that reaches it is
    /// not covered at all.
    ///
    /// It injects a CALLBACK, not a session. The token still goes through
    /// `validateCredentials()` against the Circulation Manager, so a fabricated
    /// token grants no access — this makes the client path exercisable, it does
    /// not authenticate anyone. DEBUG-only, so it is absent from release builds.
    static let oidcStubCallbackLocalOverrideKey = "RemoteFeatureFlags.oidcStubCallbackOverride"

    /// Second key a QA driver must set to arm the seam outside XCTest.
    ///
    /// Deliberately a UserDefaults key and NOT a launch argument: the simulator
    /// driver used for UI journeys launches apps with `simctl launch <udid>
    /// <bundle-id>` and passes no arguments, so a launch-argument gate could not be
    /// armed by the driver this seam exists to serve — the seam would be reachable
    /// only from XCTest, which does not need it. The driver can, however, write an
    /// app's UserDefaults, which is why the arm is a key.
    static let oidcStubSeamArmedKey = "RemoteFeatureFlags.oidcStubSeamArmed"

    /// The store the seam reads. Tests point this at an isolated suite in
    /// `setUp` and restore it in `tearDown`.
    ///
    /// It exists because `oidcLogIn()` reads the seam with no arguments, so a
    /// test that drives the real sign-in path cannot pass a scoped store at the
    /// call site. Without this the override key lands in the app's persistent
    /// domain on that simulator, where `setUp`/`tearDown` clear it but a crash or
    /// an interrupted run does not — and a leftover callback key next to a
    /// leftover armed key is a DEBUG build that signs in without an identity
    /// provider for whoever picks that simulator up next.
    /// `nonisolated(unsafe)` follows the existing test-override idiom in this
    /// codebase (`TPPAnnotations.accountsManagerOverride` and its siblings): a
    /// value written once from `setUp` before the code under test runs, never
    /// mutated concurrently. It is additionally inside `#if DEBUG`, so unlike
    /// those it does not exist in a shipped build.
    nonisolated(unsafe) static var oidcStubDefaults: UserDefaults = .standard

    /// Whether this process is allowed to use the stub at all.
    ///
    /// Three conditions must hold together, not one: a DEBUG build (Release
    /// configurations carry no DEBUG, so the code is absent from TestFlight), a
    /// context that explicitly armed it (an XCTest run, or a driver that set
    /// `oidcStubSeamArmedKey`), and a callback actually set. A developer running
    /// a DEBUG build from Xcode satisfies none of the last two, so the seam
    /// stays inert for them.
    ///
    /// `environment` and `defaults` are parameters rather than direct
    /// `ProcessInfo`/`.standard` reads so a test can observe BOTH branches. Read
    /// from `ProcessInfo` directly, the XCTest branch always wins inside a test
    /// run and the driver branch is unreachable — the arm that QA depends on
    /// would be the one arm no test covers.
    ///
    /// The eager defaults below are free: this function is declared inside
    /// `#if DEBUG`, so a shipped build contains neither it nor any call to it, and
    /// a default argument is only ever evaluated at a call site. `oidcStubCallback`
    /// is declared unconditionally and therefore cannot do the same — see the note
    /// on its own parameters.
    static func isOIDCStubSeamPermitted(
      environment: [String: String] = ProcessInfo.processInfo.environment,
      defaults: UserDefaults? = nil
    ) -> Bool {
      if environment["XCTestConfigurationFilePath"] != nil { return true }
      // `?? oidcStubDefaults`, not `.standard`: the seam must have ONE answer to
      // "which store do I read". A `.standard` default would let a future caller
      // that omits the argument read the app's real domain instead, and because it
      // is a default argument the `UserDefaults.standard` lint cannot see it.
      return (defaults ?? oidcStubDefaults).bool(forKey: oidcStubSeamArmedKey)
    }

    /// Arm or disarm the seam. Mirrors what the UI-journey driver does when it
    /// writes the app's defaults, so a test exercises the same key QA writes.
    static func setOIDCStubSeamArmedForTesting(_ armed: Bool,
                                               in defaults: UserDefaults? = nil) {
      let defaults = defaults ?? oidcStubDefaults
      if armed {
        defaults.set(true, forKey: oidcStubSeamArmedKey)
      } else {
        defaults.removeObject(forKey: oidcStubSeamArmedKey)
      }
    }

    /// Set or clear the stub. Separate from a plain `defaults.set` so tests and
    /// the Developer Settings row cannot drift from the key above.
    static func setOIDCStubCallbackForTesting(_ url: URL?,
                                              in defaults: UserDefaults? = nil) {
      let defaults = defaults ?? oidcStubDefaults
      if let url {
        defaults.set(url.absoluteString, forKey: oidcStubCallbackLocalOverrideKey)
      } else {
        defaults.removeObject(forKey: oidcStubCallbackLocalOverrideKey)
      }
    }
#endif

    /// The canned OIDC callback URL, or nil when the seam is off.
    ///
    /// Declared unconditionally so the sign-in call site needs no `#if` of its
    /// own — one place owns the gating and the read site stays plain. In release
    /// builds the body is literally `nil`: the override key is never read and
    /// the seam cannot be armed.
    ///
    /// Static, and reading `defaults` directly rather than through an instance:
    /// this is DEBUG-only test scaffolding, not product configuration, so it has
    /// no business travelling through the production flags singleton. Reading it
    /// as `RemoteFeatureFlags.shared.…` added a `.shared` read on the sign-in
    /// path, which new code is not supposed to do.
    static func oidcStubCallback(
      environment: [String: String]? = nil,
      defaults: UserDefaults? = nil
    ) -> URL? {
#if DEBUG
      let store = defaults ?? oidcStubDefaults
      guard isOIDCStubSeamPermitted(
              environment: environment ?? ProcessInfo.processInfo.environment,
              defaults: store),
            let raw = store.string(forKey: oidcStubCallbackLocalOverrideKey),
            !raw.isEmpty
      else { return nil }
      return URL(string: raw)
#else
      nil
#endif
    }

    // MARK: - EPUB Chapter Scrubber

    /// UserDefaults key for the chapter-scrubber prototype toggle in the
    /// Testing menu.
    static let chapterScrubberLocalOverrideKey = "RemoteFeatureFlags.chapterScrubberOverride"

    /// Whether the EPUB reader shows the drag-to-navigate chapter scrubber.
    /// Defaults to false; there is deliberately NO remote flag behind it — this
    /// is a prototype evaluated from the Testing menu, and shipping it
    /// is a separate decision that would introduce a real flag at that point.
    var isChapterScrubberEnabled: Bool {
        Self.isChapterScrubberEnabled(in: defaults)
    }

    /// The flag as what it actually is: one `UserDefaults` read, with no
    /// Firebase, no cache, and no instance state behind it. Exposed statically
    /// so the reader can consult it without holding a singleton or resolving
    /// the composition root — both of which the decomposition ratchets count,
    /// and rightly, since neither would buy anything here.
    static func isChapterScrubberEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: Self.chapterScrubberLocalOverrideKey) as? Bool ?? false
    }

    /// The remote-tunable eligibility thresholds. Any threshold missing or
    /// non-positive in Remote Config falls back to `RatingConfig.fallback`,
    /// except that the server may set the books threshold to 0.
    var appRatingConfig: RatingConfig {
        RatingConfig(
            minSessions: positiveIntOrFallback(.appRatingMinSessions, RatingConfig.fallback.minSessions),
            minBooksCompleted: remoteZeroOrPositiveIntOrFallback(.appRatingMinBooksCompleted,
                                                                 RatingConfig.fallback.minBooksCompleted),
            cooldownDays: positiveIntOrFallback(.appRatingCooldownDays, RatingConfig.fallback.cooldownDays),
            lifetimePromptCap: positiveIntOrFallback(.appRatingLifetimePromptCap, RatingConfig.fallback.lifetimePromptCap)
        )
    }

    /// Reads a numeric Remote Config value, returning `fallback` when the value
    /// is absent or non-positive (guards against a mis-set `0` disabling a
    /// threshold).
    private func positiveIntOrFallback(_ key: FirebaseManager.RemoteConfigKey, _ fallback: Int) -> Int {
        let value = remoteConfig.getDoubleValue(forKey: key)
        return value > 0 ? Int(value) : fallback
    }

    /// Like `positiveIntOrFallback`, but also accepts 0 when the server set it.
    /// Firebase reads an unset key, and a non-numeric server string, as 0 too,
    /// so a 0 counts only when the server's own string parses as zero.
    private func remoteZeroOrPositiveIntOrFallback(_ key: FirebaseManager.RemoteConfigKey,
                                                   _ fallback: Int) -> Int {
        if let raw = remoteConfig.remoteStringValue(forKey: key),
           Double(raw.trimmingCharacters(in: .whitespacesAndNewlines)) == 0 {
            return 0
        }
        return positiveIntOrFallback(key, fallback)
    }

    // MARK: - Device Info for Targeting

    /// Get device info for Firebase targeting.
    func getDeviceInfo() -> [String: String] {
        remoteConfig.getDeviceInfo()
    }

    /// Set user properties for Firebase targeting.
    func setUserPropertiesForTargeting() {
        remoteConfig.setUserPropertiesForTargeting()
    }
}

// App-side Firebase wiring for the package's typed flags. `managerKey`
// names FirebaseManager.RemoteConfigKey (SDK adapter) — it CANNOT move to
// the PalaceFeatureFlags leaf, which is Firebase-free by construction.
extension PalaceFeatureFlag {
    /// Converts to FirebaseManager key if available.
    var managerKey: FirebaseManager.RemoteConfigKey? {
        switch self {
        case .enhancedErrorLogging:
            return .enhancedErrorLoggingEnabled
        case .downloadRetryEnabled:
            return .downloadRetryEnabled
        case .circuitBreakerEnabled:
            return .circuitBreakerEnabled
        case .carPlayEnabled:
            return .carPlayEnabled
        case .opds2Enabled:
            return .opds2Enabled
        case .triageBotEnabled:
            return .triageBotEnabled
        case .triageBotTicketSubmissionEnabled:
            return .triageBotTicketSubmissionEnabled
        case .triageBotAIFallbackEnabled:
            return .triageBotAIFallbackEnabled
        case .inAppPlaybackNavEnabled:
            return .inAppPlaybackNavEnabled
        case .continuationCardsEnabled:
            return .continuationCardsEnabled
        case .sideLoadingEnabled:
            return .sideLoadingEnabled
        case .managedLibraryConfigurationEnabled:
            return .managedLibraryConfigurationEnabled
        case .lcpAudiobookStreamingEnabled:
            return .lcpAudiobookStreamingEnabled
        case .appRatingPromptEnabled:
            return .appRatingPromptEnabled
        case .perBookRegistryStorageEnabled:
            return .perBookRegistryStorageEnabled
        default:
            return nil
        }
    }

    /// Whether this flag also looks up a per-device override key
    /// (`<rawValue>_device_<sanitizedDeviceID>`). Used for staged rollouts
    /// where support enables a feature for one patron at a time via
    /// Firebase Remote Config conditions.
    var supportsDeviceSpecificOverride: Bool {
        switch self {
        case .enhancedErrorLogging:
            return true
        default:
            return false
        }
    }
}

// The single consolidated conformance. All app consumers reach
// this instance as `appContainer.featureFlags` (protocol-typed); packages
// (PalaceCatalog) receive it through their initializers.
extension RemoteFeatureFlags: FeatureFlagProviding {}
