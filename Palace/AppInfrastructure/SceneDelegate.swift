//
//  SceneDelegate.swift
//  Palace
//
//  Created for scene-based app lifecycle support.
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import UIKit
import SwiftUI
import PalaceLogging
import PalaceBookRegistry

/// Scene delegate for the main app window.
/// Required when using UIApplicationSceneManifest for CarPlay support.
class SceneDelegate: UIResponder, UIWindowSceneDelegate {

    /// Tracks whether the main phone scene has connected at least once.
    /// Used by CarPlay to determine if user has the phone app open.
    static var hasMainSceneConnected = false

    var window: UIWindow?

    /// The only foreground sync: in this scene-based app UIKit does not call
    /// `applicationDidBecomeActive`. The registry is resolved when a foreground
    /// actually syncs, so creating the delegate never touches the container.
    ///
    /// Nil in the unit-test host: its launch is a real app launch, and a real
    /// registry sync plus a write to the shared timestamp would run under
    /// every test. Tests that exercise the wiring set their own instance.
    lazy var foregroundShelfSync: ForegroundShelfSync? = Self.isRunningUnderXCTest
        ? nil
        : ForegroundShelfSync(sync: ForegroundShelfSync.registrySync(
            registry: { AppContainer.production().bookRegistry },
            updateBadge: { NotificationService.updateAppIconBadge(heldBooks: $0) }
        ))

    /// Counts one rating-prompt session per foreground. UIKit does not
    /// call `applicationDidBecomeActive` in this scene-based app, and an
    /// activation without a foreground (Control Center, an alert) is not a
    /// session. Nil in the unit-test host, for the same reason as the shelf sync.
    lazy var ratingSessionRecorder: (() -> Void)? = Self.isRunningUnderXCTest
        ? nil
        : { AppContainer.production().appRatingService.recordSession() }

    /// Set while this main window scene is active, for the rating prompt's
    /// crash check. Only this delegate touches it: CarPlay scenes use
    /// `CarPlaySceneDelegate`. Nil in the unit-test host.
    lazy var cleanExitMarker: CleanExitMarker? = Self.isRunningUnderXCTest
        ? nil
        : AppContainer.production().cleanExitMarker

    /// Writes the launch line on the first foreground. Nil in the unit-test host.
    lazy var appLaunchRecorder: AppLaunchRecorder? = Self.isRunningUnderXCTest
        ? nil
        : (UIApplication.shared.delegate as? TPPAppDelegate)?.appLaunchRecorder

    /// Work done each time the scene becomes active. Nil in the
    /// unit-test host, so a test launch does not fetch Remote Config.
    lazy var activationDuties: SceneActivationDuties? = Self.isRunningUnderXCTest
        ? nil
        : .production()

    /// Work done each time the scene enters the background. UIKit does not
    /// call `applicationDidEnterBackground` in this scene-based app.
    lazy var backgroundDuties: SceneBackgroundDuties = .production()

    /// Where a browser sign-in's universal-link redirect goes: the redirect
    /// address and the relay the waiting sign-in listens to. Resolved when a
    /// link arrives; tests set their own.
    var signInRedirectTarget: () -> (universalLinksURL: URL, relay: SignInRedirectRelay) = {
        let container = AppContainer.production()
        return (container.settings.universalLinksURL, container.signInRedirects)
    }

    /// Registry whose coalesced EPUB positions are written on background entry.
    /// UIKit reports background entry here, not to the app delegate.
    var positionRegistry: () -> TPPBookRegistryProvider = { AppContainer.production().bookRegistry }

    /// Receives the main scene's visibility. Resolved on first use; tests set
    /// their own instance.
    lazy var activityPolicy: ActivityPolicy = AppContainer.production().activityPolicy

    private static let isRunningUnderXCTest =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }

        guard session.role == .windowApplication else {
            Log.info(#file, "Ignoring non-application scene role: \(session.role.rawValue)")
            return
        }

        Log.info(#file, "📱 Main app scene connecting")
        SceneDelegate.hasMainSceneConnected = true

        // when running as "Designed for iPad" on Apple Silicon Macs
        // the default window size (~715x800pt) is undersized for Mac monitors.
        // Set a Mac-class minimum and request a larger initial geometry so the
        // first-launch experience uses the available screen real estate.
        // ProcessInfo.isiOSAppOnMac is false on iPad / iPhone — guard ensures
        // no behavioral change on those platforms.
        Self.applyMacWindowGeometry(to: windowScene)

        // Create window for this scene
        let newWindow = UIWindow(windowScene: windowScene)
        newWindow.tintColor = TPPConfiguration.mainColor()
        newWindow.tintAdjustmentMode = .normal

        // Create root view controller directly to avoid any timing issues
        let container = AppContainer.production()
        let rootView = AppTabHostView()
            .environment(\.appContainer, container)
        let hostingController = UIHostingController(rootView: rootView)
        newWindow.rootViewController = hostingController
        newWindow.makeKeyAndVisible()

        // Instrument first-frame timing (AppLaunchTracker). The window is now
        // key + visible, so the initial frame is committed; paired with
        // `processStart` (recorded in TPPAppDelegate) this yields timeToFirstFrame.
        Task {
            await AppLaunchTracker.shared.recordMilestone(.firstFrame)
        }

        window = newWindow

        // Also set on AppDelegate for backward compatibility
        if let appDelegate = UIApplication.shared.delegate as? TPPAppDelegate {
            appDelegate.window = newWindow
        }

        Log.info(#file, "📱 Main app window configured successfully")

        // A URL that launched the app arrives here, not in scene(_:openURLContexts:).
        if let url = connectionOptions.urlContexts.first?.url {
            Self.handleOpenURL(url)
        }
        // A universal link that launched the app arrives here, not in scene(_:continue:).
        for userActivity in connectionOptions.userActivities {
            routeUserActivity(userActivity)
        }
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        Log.info(#file, "📱 Main app scene disconnected")
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        activityPolicy.setScene(.active)
        cleanExitMarker?.markActive()
        activationDuties?.run()
    }

    func sceneWillResignActive(_ scene: UIScene) {
        activityPolicy.setScene(.inactive)
        cleanExitMarker?.markInactive()
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        appLaunchRecorder?.recordLaunch(state: .foreground)
        activityPolicy.setScene(.inactive)
        foregroundShelfSync?.appWillEnterForeground()
        ratingSessionRecorder?()
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        cleanExitMarker?.markInactive()
        // A suspended app can be ended without `applicationWillTerminate`, so
        // write positions still inside their 15 s interval now.
        positionRegistry().flushPendingPositions()
        activityPolicy.setScene(.background)
        backgroundDuties.run()
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        guard let url = URLContexts.first?.url else { return }
        Self.handleOpenURL(url)
    }

    func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
        routeUserActivity(userActivity)
    }

    // MARK: - Universal links

    private func routeUserActivity(_ userActivity: NSUserActivity) {
        let target = signInRedirectTarget()
        Self.routeSignInRedirect(userActivity,
                                 universalLinksURL: target.universalLinksURL,
                                 to: target.relay)
    }

    /// Hands a universal link on the sign-in redirect host to the sign-in
    /// waiting in the browser. Returns whether the link was that redirect.
    @discardableResult
    static func routeSignInRedirect(_ userActivity: NSUserActivity,
                                    universalLinksURL: URL,
                                    to relay: SignInRedirectRelay) -> Bool {
        guard userActivity.activityType == NSUserActivityTypeBrowsingWeb,
              let url = userActivity.webpageURL,
              url.host == universalLinksURL.host else {
            return false
        }
        Log.info(#file, "Sign-in redirect received as a universal link")
        relay.deliver(url)
        return true
    }

    // MARK: - Opened URLs

    /// Whether `url` is the one the CarPlay app uses to open the phone app.
    static func isCarPlayLaunchURL(_ url: URL) -> Bool {
        url.scheme == "PalaceApp" && url.host == "carplay"
    }

    /// The app registers one URL scheme, used only by CarPlay to bring the
    /// phone app forward; playback needs no further routing.
    private static func handleOpenURL(_ url: URL) {
        if isCarPlayLaunchURL(url) {
            Log.info(#file, "📱 App opened from CarPlay - ready for playback")
        }
    }

    // MARK: - Mac geometry

    /// Mac-friendly default window dimensions (in points) for "Designed for iPad"
    /// on Apple Silicon Macs. Pulled out as a constant so tests can assert without
    /// instantiating a UIWindowScene.
    static let macPreferredWindowSize = CGSize(width: 1100, height: 800)
    static let macMinimumWindowSize = CGSize(width: 700, height: 500)

    /// Apply iPadOnMac-only window size hints. No-op on iPhone / iPad. The
    /// `requestGeometryUpdate` is best-effort — older macOS versions may
    /// ignore the size hint, but the minimum-size restriction always sticks
    /// and prevents the window from being shrunk into a broken layout.
    static func applyMacWindowGeometry(to windowScene: UIWindowScene) {
        guard ProcessInfo.processInfo.isiOSAppOnMac else { return }

        windowScene.sizeRestrictions?.minimumSize = macMinimumWindowSize

        let preferences = UIWindowScene.GeometryPreferences.Mac(
            systemFrame: CGRect(origin: .zero, size: macPreferredWindowSize)
        )
        windowScene.requestGeometryUpdate(preferences) { error in
            Log.info(#file, "Mac initial-size request rejected: \(error.localizedDescription)")
        }
    }
}

/// What the app does each time its scene becomes active. UIKit does not call
/// `applicationDidBecomeActive` in this scene-based app, so this runs from
/// `sceneDidBecomeActive` instead.
@MainActor
struct SceneActivationDuties {
    /// Fetches and activates Remote Config. Firebase's minimum fetch interval
    /// rate-limits it, so running it on every activation is cheap.
    let refreshRemoteConfig: () async -> Void
    /// Re-reads the CarPlay flag so its cached value follows Remote Config.
    let refreshCarPlayFlagCache: () -> Void

    /// Starts the duties. The CarPlay cache is read after the fetch completes,
    /// so it sees the newly activated value.
    @discardableResult
    func run() -> Task<Void, Never> {
        Task {
            await refreshRemoteConfig()
            refreshCarPlayFlagCache()
        }
    }

    static func production() -> SceneActivationDuties {
        SceneActivationDuties(
            refreshRemoteConfig: { _ = await FirebaseManager.shared.fetchAndActivateRemoteConfig() },
            refreshCarPlayFlagCache: { _ = AppContainer.production().featureFlags.isCarPlayEnabled }
        )
    }
}

/// What the app does each time its scene enters the background. UIKit does not
/// call `applicationDidEnterBackground` in this scene-based app, so this runs
/// from `sceneDidEnterBackground` instead.
@MainActor
struct SceneBackgroundDuties {
    /// Whether Adobe DRM has decrypted content in this process.
    let adobeDRMWasUsed: () -> Bool
    /// Installs the iPad-on-Mac exit interceptor that skips C++ static
    /// destructors. Idempotent, and a no-op off the Mac.
    let installStaticDestructorBypass: () -> Void

    /// Background entry follows every Adobe decrypt so far, so Adobe's static
    /// destructor is already registered and the interceptor, registered after
    /// it, runs first at exit. See `AdobeDRMService.registerStaticDestructorBypassIfNeeded`.
    func run() {
        guard adobeDRMWasUsed() else { return }
        Log.info(#file, "Scene entered background after Adobe DRM use; exit bypass requested")
        installStaticDestructorBypass()
    }

    static func production() -> SceneBackgroundDuties {
        #if FEATURE_DRM_CONNECTOR
        SceneBackgroundDuties(
            adobeDRMWasUsed: { AdobeDRMService.didUseAdobeDRMThisSession },
            installStaticDestructorBypass: { AdobeDRMService.registerStaticDestructorBypassIfNeeded() }
        )
        #else
        SceneBackgroundDuties(adobeDRMWasUsed: { false }, installStaticDestructorBypass: {})
        #endif
    }
}
