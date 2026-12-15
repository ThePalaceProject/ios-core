//
// TPPSignInBusinessLogic+SignOut.swift
// The Palace Project
//
// Created by Ettore Pasquini on 11/3/20.
// Copyright © 2020 NYPL Labs. All rights reserved.
//

import Foundation
import WebKit
import PalaceLogging
import PalacePreferences
import PalaceUtilities

/// Sendable carrier for the non-Sendable `() -> Void` sign-out `completion`
/// closure captured by WebKit's `@Sendable` `removeData` completion closures in
/// `performFinalSignOutCleanup` (the two `self == nil` fallback branches) and
/// `clearWebViewData`. Boxing avoids marking those `completion` params
/// `@Sendable` — whose ultimate source is `completeLogOutProcess`'s
/// `{ [weak self] in … }` closure capturing the non-Sendable
/// `TPPSignInBusinessLogic self` (see handoff §F); making `completion`
/// `@Sendable` cannot be done while the class is neither `Sendable` nor
/// `@MainActor`. INVARIANT — the boxed closure is invoked exactly once, on the
/// main queue: every `removeData` call site here runs inside a
/// `DispatchQueue.main.async` (or WebKit's main-thread completion), and each
/// sign-out path calls `completion` on exactly one terminal branch. Mirrors
/// `ForceResetCompletionBox` / `VoidWorkBox`.
private final class SignOutCompletionBox: @unchecked Sendable {
    let call: () -> Void
    init(_ call: @escaping () -> Void) { self.call = call }
}

/// Runs the end of a sign-out once, for whichever comes first: the Adobe
/// deauthorization callback or the timeout. The callback arrives on an Adobe
/// thread, hence the lock; the action itself runs on the main actor.
private final class SignOutDeauthorizationLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private let action: @MainActor () -> Void

    init(_ action: @escaping @MainActor () -> Void) { self.action = action }

    /// Runs the action on the first call only.
    /// - Parameters:
    ///   - timedOut: whether this call is the timeout, for the log.
    ///   - onFirst: runs before the action, and only if this call is first.
    func fire(timedOut: Bool, onFirst: () -> Void = {}) {
        let first = lock.withLock { () -> Bool in
            guard !fired else { return false }
            fired = true
            return true
        }
        guard first else { return }
        if timedOut {
            Log.error(#file, "Adobe deauthorization did not answer in time — signing out locally")
        }
        onFirst()
        Task { @MainActor in self.action() }
    }
}

extension TPPSignInBusinessLogic {

    // MARK: - Sign-Out Race Condition Guard
    //
    // Race condition: sign-out request returns 401 (token expired after idle)
    // → DRM deauthorization starts asynchronously → user signs back in before
    // DRM callback fires → callback triggers completeLogOutProcess() which
    // clears the user's NEW credentials.
    //
    // Fix: performLogOut() captures the userAccount's signInGeneration.
    // finalizeSignIn() increments it (via cancelPendingSignOut).
    // completeLogOutProcess() checks if it changed — if so, the user
    // re-authenticated and we skip cleanup.
    //
    // The counter lives on the TPPUserAccount (shared per library) so that
    // it works across different business-logic instances for the same library,
    // while being naturally isolated per library. No global mutable state.

    /// Reference-stable sentinel type for the two associated-object keys.
    /// Swift 6 `complete` mode rejects `static var …Key = 0` (its address was
    /// used as the association key) as "nonisolated global shared mutable
    /// state." A trivial empty `final class` is `Sendable`, and
    /// `Unmanaged.passUnretained(key).toOpaque()` yields the same stable
    /// `UnsafeRawPointer` on every call — a drop-in replacement for `&intKey`
    /// that carries no mutable state. The associated *values* remain unchanged
    /// (`Int` snapshot / `Bool` in-progress flag).
    private final class AssocKey: Sendable {}
    private static let signOutSnapshotKey = AssocKey()
    private static let signOutInProgressKey = AssocKey()
    private static let deauthorizationTimeoutKey = AssocKey()
    private static let deauthorizationSchedulerKey = AssocKey()
    private static let networkCacheClearerKey = AssocKey()

    private final class CacheClearerBox {
        let clear: @MainActor @Sendable () -> Void
        init(_ clear: @escaping @MainActor @Sendable () -> Void) { self.clear = clear }
    }

    /// Clears the network executor's cache at sign-out. Tests replace it to
    /// observe the call.
    var networkCacheClearer: @MainActor @Sendable () -> Void {
        get {
            if let box = objc_getAssociatedObject(self, Unmanaged.passUnretained(Self.networkCacheClearerKey).toOpaque()) as? CacheClearerBox {
                return box.clear
            }
            return { @MainActor @Sendable [appNetwork] in appNetwork.clearCache() }
        }
        set { objc_setAssociatedObject(self, Unmanaged.passUnretained(Self.networkCacheClearerKey).toOpaque(), CacheClearerBox(newValue), .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    typealias DeauthorizationTimeoutScheduler = (TimeInterval, @escaping @Sendable () -> Void) -> Void

    private final class SchedulerBox {
        let schedule: DeauthorizationTimeoutScheduler
        init(_ schedule: @escaping DeauthorizationTimeoutScheduler) { self.schedule = schedule }
    }

    /// Arms the deauthorization timeout. Tests replace it to fire the timeout
    /// on demand instead of waiting on a timer.
    var deauthorizationTimeoutScheduler: DeauthorizationTimeoutScheduler {
        get {
            let box = objc_getAssociatedObject(self, Unmanaged.passUnretained(Self.deauthorizationSchedulerKey).toOpaque()) as? SchedulerBox
            return box?.schedule ?? { delay, work in
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            }
        }
        set { objc_setAssociatedObject(self, Unmanaged.passUnretained(Self.deauthorizationSchedulerKey).toOpaque(), SchedulerBox(newValue), .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    /// How long sign-out waits for Adobe device deauthorization before it
    /// signs the patron out locally anyway. Tests shorten it.
    var adobeDeauthorizationTimeout: TimeInterval {
        get { objc_getAssociatedObject(self, Unmanaged.passUnretained(Self.deauthorizationTimeoutKey).toOpaque()) as? TimeInterval ?? 30 }
        set { objc_setAssociatedObject(self, Unmanaged.passUnretained(Self.deauthorizationTimeoutKey).toOpaque(), newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    /// The signInGeneration captured when performLogOut() was called.
    private var signOutSnapshot: Int {
        get { objc_getAssociatedObject(self, Unmanaged.passUnretained(Self.signOutSnapshotKey).toOpaque()) as? Int ?? -1 }
        set { objc_setAssociatedObject(self, Unmanaged.passUnretained(Self.signOutSnapshotKey).toOpaque(), newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    /// Guards against re-entrant performLogOut() calls. A second call while
    /// sign-out is in progress would re-set isLoading=true and potentially
    /// leave the UI stuck in a "Signing Out..." spinner.
    private var isSignOutInProgress: Bool {
        get { objc_getAssociatedObject(self, Unmanaged.passUnretained(Self.signOutInProgressKey).toOpaque()) as? Bool ?? false }
        set { objc_setAssociatedObject(self, Unmanaged.passUnretained(Self.signOutInProgressKey).toOpaque(), newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    /// Called by finalizeSignIn() to invalidate any in-flight sign-out
    /// for this library's user account.
    func cancelPendingSignOut() {
        userAccount.incrementSignInGeneration()
    }

    // MARK: - Test seams (§10.4)
    //
    // The race-condition guard uses `objc_setAssociatedObject` /
    // `objc_getAssociatedObject` to attach `signOutSnapshot` and
    // `isSignOutInProgress` to the `TPPSignInBusinessLogic` instance.
    // That keeps the production surface clean (no stored properties on
    // an extension) but makes the snapshot value hard to observe from a
    // test across the race window. Tests that want to assert the
    // generation snapshot directly can read it via the `#if DEBUG`
    // accessors below.
    #if DEBUG
    /// The `signInGeneration` captured at the start of the current
    /// `performLogOut()` call. Returns -1 if no sign-out has run yet.
    /// Test-only — production code reads the associated-object slot
    /// directly via `signOutSnapshot`.
    @objc var signOutSnapshotForTests: Int {
        signOutSnapshot
    }

    /// Whether a sign-out is currently in flight. Useful for verifying
    /// the re-entrancy guard from a test without scheduling a deferred
    /// DRM callback. Test-only.
    @objc var isSignOutInProgressForTests: Bool {
        isSignOutInProgress
    }
    #endif

    /// Main entry point for logging a user out.
    ///
    /// - Important: Requires to be called from the main thread.
    func performLogOut() async {
        guard !isSignOutInProgress else {
            Log.warn(#file, "Sign-out already in progress — ignoring re-entrant call")
            return
        }
        isSignOutInProgress = true
        signOutSnapshot = userAccount.signInGeneration

        #if FEATURE_DRM_CONNECTOR
        uiDelegate?.businessLogicWillSignOut(self)

        guard var request = self.makeRequest(for: .signOut, context: "Sign Out") else {
            // Without the library's details (an offline launch) there is no
            // profile URL. The request only refreshes the Adobe client token;
            // the release reads the licensor and identifiers stored on the
            // account, and records the activation when it cannot complete.
            Log.error(#file, "Unable to create sign-out request — signing out without asking the library for a new token")
            deauthorizeDevice()
            return
        }

        request.timeoutInterval = 45

        // Built for `libraryAccountID`, not necessarily the current library.
        // enableTokenRefresh stays FALSE here.
        //
        // Turning it on does fetch a fresher licensor, which is what sign-out
        // needs to deauthorize. But it also arms the 401 branch inside
        // `TPPNetworkExecutor.refreshTokenAndResume`:
        // when the proactive refresh itself 401s — an expired card, precisely
        // the case this was meant to help — that path calls
        // `markCredentialsStale()` AND
        // `presentSignInModalForCurrentAccount(...)` whenever the refreshing
        // account is the current one, which sign-out almost always is. The
        // executor then ignores the refresh result, so the sign-out completes
        // underneath the sheet. The patron taps Sign Out and is handed a
        // sign-in prompt for the library they just left.
        //
        // An earlier version of this comment justified the revert by claiming
        // `enableTokenRefresh: true` had no production call sites. That was
        // false, and the way it was reached is worth recording: the census
        // grepped the LITERAL `enableTokenRefresh: true`, while the contract is
        // semantic — `GET(useTokenIfAvailable: Bool = true)` and three siblings
        // forward a defaulted-true straight into the same parameter (the
        // `executeRequest` calls in `TPPNetworkExecutor`'s GET/PUT/POST/DELETE
        // helpers). That arm is live production and runs constantly.
        //
        // The revert stands anyway, on the narrower ground that actually holds:
        // prompting re-auth mid-BORROW is already this app's design, so the
        // borrow leg's opt-in adds a route to an outcome it already produces.
        // Sign-out is the one flow where a sign-in sheet is never the right
        // answer, whatever the rest of the app does.
        //
        // The stale-licensor case is still REPORTED — `deauthorizeDevice` logs
        // an expired licensor and reports the leaked activation to Crashlytics
        // — so what is lost is a repair, not a diagnosis.
        //
        // The borrow path is deliberately different: `freshLicensorFromProfileDocument`
        // DOES opt in, because a patron borrowing with a dead token genuinely
        // needs to re-authenticate and a sign-in prompt is the right answer
        // there. Signing out is the one flow where it never is.
        // Awaited directly rather than wrapped in a `Task`. This
        // method is `async`, so a Task here would let it return as soon as the
        // request was *started* — callers awaiting the sign-out would race it.
        // Both handlers below are main-actor isolated and this method is on a
        // `@MainActor` type, so the await resumes there: no hop to remember,
        // which is what let the class recur.
        do {
            let result = await networker.execute(
                request, enableTokenRefresh: false, accountId: libraryAccountID)
            switch result {
            case .success(let data, let response):
                processLogOut(data: data,
                              response: response,
                              for: request)
            case .failure(let errorWithProblemDoc, let response):
                // Do NOT call removeAll() here. Credential cleanup
                // is handled by completeLogOutProcess() after device
                // deauthorization. Calling it prematurely caused:
                // 1. Licensor wiped before deauthorizeDevice() could use it
                // 2. Double removeAll() → double notification → UI corruption
                // 3. Race condition with re-authentication
                processLogOutError(errorWithProblemDoc,
                                   response: response,
                                   for: request)
            }
        }

        #else
        // No `MainActor.assumeIsolated` here: `performLogOut()` is `async` on a
        // `@MainActor` type, so this body already holds the isolation that the
        // `@MainActor` `TPPAlertUtils.alert(...)` call needs, and the assertion
        // form is unavailable from an async context. Only the noDRM target
        // compiles this arm, which is why the DRM scheme builds without it.
        if bookRegistry.isSyncing {
            let alert = TPPAlertUtils.alert(
                title: Strings.Error.cannotSignOutTitle,
                message: Strings.Error.cannotSignOutMessage)
            uiDelegate?.present(alert, animated: true, completion: nil)
            isSignOutInProgress = false
        } else {
            completeLogOutProcess()
        }
        #endif
    }

    #if FEATURE_DRM_CONNECTOR
    private func processLogOut(data: Data,
                               response: URLResponse?,
                               for request: URLRequest) {
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0

        let profileDoc: UserProfileDocument
        do {
            profileDoc = try UserProfileDocument.fromData(data)
        } catch {
            Log.error(#file, "Unable to parse user profile at sign out (HTTP \(statusCode)): Adobe device deauthorization won't be possible. Proceeding with local cleanup.")
            TPPErrorLogger.logUserProfileDocumentAuthError(
                error as NSError,
                summary: "SignOut: unable to parse user profile doc",
                metadata: [
                    "Request": request.loggableString,
                    "Response": response ?? "N/A",
                    "HTTP status code": statusCode
                ])
            // Proceed to deauthorize even without a fresh licensor token.
            // The user's intent is to sign out — don't leave them stuck.
            self.deauthorizeDevice()
            return
        }

        if let drm = profileDoc.drm?.first,
           let clientToken = drm.clientToken, drm.vendor != nil {

            // Set the fresh Adobe token info into the user account so that the
            // following `deauthorizeDevice` call can use it.
            self.userAccount.setLicensor(drm.licensor)
            Log.info(#file, Self.signOutLicensorRefreshLogMessage(clientToken: clientToken, userID: self.userAccount.userID))
        } else {
            // NOT `toJson()`. `Log.error` is persisted to
            // `Documents/Logs/palace_error.log`, which the patron can export and
            // routinely attaches to support tickets, and the encoded document
            // carries `simplified:authorization_identifier` (the BARCODE) and
            // `drm:clientToken` (a live credential) in full. This branch fires
            // whenever `drm.vendor` is nil — including with a perfectly good
            // client token — so it is not a rare path.
            Log.error(#file, "Licensor token invalid: \(profileDoc.loggableSummary)")
        }

        self.deauthorizeDevice()
    }

    private func processLogOutError(_ errorWithProblemDoc: TPPUserFriendlyError,
                                    response: URLResponse?,
                                    for request: URLRequest) {
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0

        if statusCode == 401 {
            // A 401 on sign-out is expected when the session/token
            // expired during idle. The user's intent is to sign out, so
            // proceed with local cleanup silently instead of showing the
            // confusing "Unexpected Credentials" error.
            Log.info(#file, "Sign-out returned 401 (token expired) — proceeding with local cleanup")
        } else if response == nil, (errorWithProblemDoc as NSError).isConnectivityError {
            // Without a connection the sign-out still completes on the device,
            // and an Adobe release that cannot reach Adobe is recorded and
            // retried at the next sign-in. A failure alert would tell the
            // patron the opposite.
            Log.info(#file, "Sign-out could not reach the library (connection error \((errorWithProblemDoc as NSError).code)) — proceeding with local cleanup")
        } else {
            TPPErrorLogger.logNetworkError(
                errorWithProblemDoc,
                summary: "SignOut: server error",
                request: request,
                response: response,
                metadata: [
                    "AuthMethod": self.selectedAuthentication?.methodDescription ?? "N/A",
                    "HTTP status code": statusCode])

            self.uiDelegate?.businessLogic(self,
                                           didEncounterSignOutError: errorWithProblemDoc,
                                           withHTTPStatusCode: statusCode)
        }

        // Always attempt local device deauthorization + cleanup regardless
        // of the server error code. This ensures the user is logged out
        // locally even if the server rejected the request.
        self.deauthorizeDevice()
    }
    #endif

    private func completeLogOutProcess() {
        // Check if this sign-out operation is still valid. A stale
        // DRM deauthorization callback can fire after the user has already
        // re-authenticated — in that case we must not wipe their new credentials.
        guard userAccount.signInGeneration == signOutSnapshot else {
            Log.warn(#file, "Stale sign-out for library \(libraryAccountID) — user re-authenticated. Skipping credential cleanup")
            isSignOutInProgress = false
            // `TPPMainThreadRun.asyncIfNeeded` (non-`@Sendable` closure) instead
            // of `DispatchQueue.main.async` (whose closure IS `@Sendable`): the
            // latter trips the `complete`-mode "capture of non-Sendable self in
            // a @Sendable closure" diagnostic. Behavior-equivalent — this is the
            // terminal UI callback of the stale path with no downstream ordering
            // dependency; sync-if-already-on-main is indistinguishable here.
            TPPMainThreadRun.asyncIfNeeded { [weak self] in
                guard let self else { return }
                self.uiDelegate?.businessLogicDidFinishDeauthorizing(self)
            }
            return
        }

        // Clearing local state removes the stored auth definition, which is
        // what names the method on a page opened while signed in. A library
        // that is not the selected one has nothing else to fall back on, so
        // hold the method explicitly: the logout token and the identity-
        // provider logout below route on it, and the next Sign in tap on this
        // page uses it. The stored copy dates from sign-in, so prefer the
        // same method from the library's current document.
        let inUse = selectedAuthentication
        selectedAuthentication = signInTargetDetails?.auths.first {
            $0.authType == inUse?.authType && $0.methodDescription == inUse?.methodDescription
        } ?? inUse

        // Capture the access token before removeAll() wipes it.
        // CM logout endpoints (OIDC and SAML SLO) require
        // Authorization: Bearer <token>; we need this for the API calls
        // in performFinalSignOutCleanup.
        let cmLogoutAccessToken: String? = {
            let needsToken = selectedAuthentication?.isOidc == true
                || selectedAuthentication?.samlLogoutHref != nil
            return needsToken ? userAccount.authToken : nil
        }()

        Self.removeLocalLibraryState(libraryAccountID: libraryAccountID,
                                     accountsProvider: libraryAccountsProvider,
                                     downloads: bookDownloadsCenter,
                                     registry: bookRegistry,
                                     userAccount: userAccount,
                                     clearNetworkCache: networkCacheClearer)
        selectedIDP = nil
        samlHelper.clearState()
        dispatch(.signOutCompleted)

        // Clear the IdP session before notifying the UI that sign-out is complete.
        //
        // OAuth: patron authenticates via WKWebView, so clearing WKWebView data
        // invalidates the IdP session on this device.
        //
        // SAML: if the CM advertises a logout link, call the CM's
        // saml_logout_redirect endpoint with Bearer — this invalidates the
        // server-side credential and, if the IdP supports SLO, the IdP session.
        // Then clear WKWebView data to invalidate local cookies.
        //
        // OIDC: the CM's logout endpoint is an authenticated REST API — we call
        // it directly with the captured access token, no browser involved.
        //
        // CRITICAL: all async steps must finish BEFORE notifying the UI delegate.
        performFinalSignOutCleanup(cmLogoutAccessToken: cmLogoutAccessToken) { [weak self] in
            // `asyncIfNeeded` (non-`@Sendable`) instead of `DispatchQueue.main.async`
            // to avoid the `complete`-mode non-Sendable-`self`-in-`@Sendable`-closure
            // diagnostic. Terminal UI callback; behavior-equivalent.
            TPPMainThreadRun.asyncIfNeeded { [weak self] in
                guard let self = self else { return }
                self.isSignOutInProgress = false
                self.uiDelegate?.businessLogicDidFinishDeauthorizing(self)
            }
        }
    }

    /// The sign-out steps that need only the library's collaborators, so a
    /// sign-out whose business logic was released still runs them.
    /// `selectedIDP`, the SAML helper and the reducer state belong to the
    /// business logic and are released with it.
    private static func removeLocalLibraryState(libraryAccountID: String,
                                                accountsProvider: TPPLibraryAccountsProvider,
                                                downloads: TPPBookDownloadsDeleting,
                                                registry: TPPBookRegistrySyncing,
                                                userAccount: TPPUserAccount,
                                                clearNetworkCache: @MainActor () -> Void) {
        // Deregister FCM token BEFORE removing credentials (DELETE request needs auth)
        // Also reset the flag so token re-registers on next sign-in
        if let account = accountsProvider.account(libraryAccountID) {
            NotificationService.shared.deleteToken(for: account)
            account.hasUpdatedToken = false
        }

        downloads.reset(libraryAccountID)
        registry.reset(libraryAccountID)
        userAccount.removeAll()

        // N1: clear the executor's PRIVATE URLCache — the one that actually
        // serves authenticated feeds. Clearing `URLCache.shared` here was a
        // no-op for feeds AND a privacy leak (signed-out authenticated
        // responses could persist in the executor's disk cache).
        clearNetworkCache()
    }

    /// Routes to the appropriate IdP session-clearing step based on auth type.
    ///
    /// OIDC: authenticated API call to CM end-session endpoint, then WKWebView cleanup.
    /// SAML + logout link present: authenticated API call to CM
    ///   saml_logout_redirect, then WKWebView cleanup.
    /// Everything else: WKWebView cleanup only.
    // Swift 6 `complete`: the `completion`-capturing WebKit `removeData`
    // `@Sendable` closures in the `self == nil` fallback branches below (and in
    // `clearWebViewData`) capture a non-Sendable `() -> Void`. Its ultimate
    // source is `completeLogOutProcess`'s `{ [weak self] in … }` closure, which
    // captures the non-Sendable `TPPSignInBusinessLogic self`, so `completion`
    // cannot be made `@Sendable` while the class is neither `Sendable` nor
    // `@MainActor` (handoff §F). We box it (`SignOutCompletionBox`) so the
    // `@Sendable` `removeData` closures capture a Sendable carrier — runtime
    // behavior unchanged (all hops land on main), no unsafe cast on the sign-out
    // critical path.
    private func performFinalSignOutCleanup(cmLogoutAccessToken: String? = nil,
                                            completion: @escaping () -> Void) {
        if selectedAuthentication?.isOidc == true {
            // Built here rather than inside the closure: the logout callback is
            // `@Sendable`, so it cannot capture the non-Sendable `completion`
            // directly. The carrier can cross; the bare closure cannot.
            let completionBox = SignOutCompletionBox(completion)
            oidcLogOut(accessToken: cmLogoutAccessToken) { [weak self] in
                guard let self = self else {
                    // self deallocated — still clear WebView data and call completion
                    // to ensure the UI state is reset.
                    DispatchQueue.main.async {
                        let dataStore = WKWebsiteDataStore.default()
                        let dataTypes = WKWebsiteDataStore.allWebsiteDataTypes()
                        dataStore.removeData(ofTypes: dataTypes, modifiedSince: .distantPast) {
                            if let cookies = HTTPCookieStorage.shared.cookies {
                                for cookie in cookies { HTTPCookieStorage.shared.deleteCookie(cookie) }
                            }
                            completionBox.call()
                        }
                    }
                    return
                }
                // `clearWebViewData` is main-actor isolated and this callback
                // arrives off the main actor. Marking the logout callback
                // `@Sendable` is what makes the compiler say so.
                Task { @MainActor in
                    self.clearWebViewData(completion: completionBox.call)
                }
            }
        } else if selectedAuthentication?.samlLogoutHref != nil {
            let completionBox = SignOutCompletionBox(completion)
            samlLogOut(accessToken: cmLogoutAccessToken) { [weak self] in
                guard let self = self else {
                    DispatchQueue.main.async {
                        let dataStore = WKWebsiteDataStore.default()
                        let dataTypes = WKWebsiteDataStore.allWebsiteDataTypes()
                        dataStore.removeData(ofTypes: dataTypes, modifiedSince: .distantPast) {
                            if let cookies = HTTPCookieStorage.shared.cookies {
                                for cookie in cookies { HTTPCookieStorage.shared.deleteCookie(cookie) }
                            }
                            completionBox.call()
                        }
                    }
                    return
                }
                // `clearWebViewData` is main-actor isolated and this callback
                // arrives off the main actor. Marking the logout callback
                // `@Sendable` is what makes the compiler say so.
                Task { @MainActor in
                    self.clearWebViewData(completion: completionBox.call)
                }
            }
        } else {
            clearWebViewData(completion: completion)
        }
    }

    /// Clears all WebView data including cookies, cache, local storage, and session data.
    /// This ensures SAML/OAuth identity providers are fully signed out.
    /// - Parameter completion: Called when all WebView data and cookies have been cleared.
    ///  This is critical for SAML sign-out to prevent IdP auto-sign-in.
    private func clearWebViewData(completion: @escaping () -> Void) {
        // Skip WebKit cleanup in test environments (no UI context)
        #if DEBUG
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            completion()
            return
        }
        #endif

        // Swift 6 `complete`: box the non-Sendable `completion` before the WebKit
        // `removeData` `@Sendable` completion closure captures it (see
        // `SignOutCompletionBox`); invoked once on the main queue.
        let completionBox = SignOutCompletionBox(completion)
        // WebKit operations MUST run on the main thread
        DispatchQueue.main.async {
            let dataStore = WKWebsiteDataStore.default()
            let dataTypes = WKWebsiteDataStore.allWebsiteDataTypes()

            // Use modifiedSince with distantPast to clear ALL data.
            // This is more reliable than fetch+remove, which may not call
            // its completion handler when there are no records to remove.
            dataStore.removeData(ofTypes: dataTypes, modifiedSince: .distantPast) {
                // Also clear shared cookie storage (synchronous)
                if let cookies = HTTPCookieStorage.shared.cookies {
                    for cookie in cookies {
                        HTTPCookieStorage.shared.deleteCookie(cookie)
                    }
                }

                completionBox.call()
            }
        }
    }

    #if FEATURE_DRM_CONNECTOR
    /// The CM logout request for the selected auth method: OIDC end-session or
    /// SAML logout. Nil for methods without one.
    private func cmLogoutRequest(accessToken: String?) -> URLRequest? {
        if selectedAuthentication?.isOidc == true {
            return oidcLogoutRequest(accessToken: accessToken)
        }
        if selectedAuthentication?.samlLogoutHref != nil {
            return samlLogoutRequest(accessToken: accessToken)
        }
        return nil
    }

    /// The end of a sign-out once deauthorization has answered or timed out.
    ///
    /// Holds the user account strongly and the business logic weakly: the view
    /// model that owns this object can be released while RMSDK works, and the
    /// credentials must still leave the keychain.
    private func finishSignOutAfterDeauthorization() -> @MainActor () -> Void {
        let account = userAccount
        let generation = signOutSnapshot
        let accountID = libraryAccountID
        let accountsProvider = libraryAccountsProvider
        let registry = bookRegistry
        let downloads = bookDownloadsCenter
        let clearNetworkCache = networkCacheClearer
        let networker = self.networker
        let pendingLogouts = pendingLibraryLogouts
        // Built now: the request reads the selected auth method and the token,
        // and both are gone once this object is released.
        let logoutRequest = cmLogoutRequest(accessToken: account.authToken)
        return { [weak self] in
            if let self {
                self.completeLogOutProcess()
                return
            }
            // Same re-sign-in guard as `completeLogOutProcess()`.
            guard account.signInGeneration == generation else { return }
            Self.removeLocalLibraryState(libraryAccountID: accountID,
                                         accountsProvider: accountsProvider,
                                         downloads: downloads,
                                         registry: registry,
                                         userAccount: account,
                                         clearNetworkCache: clearNetworkCache)
            if let logoutRequest {
                Task { @MainActor in
                    let result = await networker.execute(logoutRequest, enableTokenRefresh: false, accountId: accountID)
                    if case .failure(let error, _) = result {
                        Log.info(#file, "Identity-provider logout after a released sign-out: \(error.localizedDescription)")
                    }
                    pendingLogouts.recordIfUnreachable(logoutRequest, libraryUUID: accountID, result: result)
                }
            }

            #if DEBUG
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
                return
            }
            #endif
            let dataStore = WKWebsiteDataStore.default()
            dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                                 modifiedSince: .distantPast) {
                if let cookies = HTTPCookieStorage.shared.cookies {
                    for cookie in cookies {
                        HTTPCookieStorage.shared.deleteCookie(cookie)
                    }
                }
            }
        }
    }

    private func deauthorizeDevice() {
        // A stored record decides at once. Without one, the device's
        // activations are read off the main actor first.
        let inputs = adobeReleaseInputs()
        if let decided = adobeReleaseDecisionWithoutReading(inputs) {
            deauthorizeDevice(decided)
            return
        }
        Task { @MainActor in
            self.deauthorizeDevice(await self.adobeReleaseDecision(inputs))
        }
    }

    private func deauthorizeDevice(_ decision: AdobeDeauthorization.ReleaseDecision) {
        let licensor = userAccount.licensor

        // The connector releases only the activation that matches both
        // identifiers. Without a target there is no activation this account
        // can be shown to own, and a call would only report failure.
        let target: AdobeDeauthorization.ReleaseTarget
        switch decision {
        case .declined(let reason):
            Log.info(#file, reason.logLine)
            completeLogOutProcess()
            return
        case .release(let chosen):
            target = chosen
        }
        if let line = target.logLine {
            Log.info(#file, line)
        }
        let userID = target.userID
        let deviceID = target.deviceID

        // Signing out is the only thing that returns an Adobe activation slot,
        // so every way of not doing it is worth naming. `attempt` is nil only
        // when there is no licensor at all — nothing to authenticate with and
        // nothing for RMSDK to clear.
        guard let attempt = AdobeDeauthorization.attempt(licensor: licensor,
                                                         userID: userID,
                                                         deviceID: deviceID) else {
            Log.error(#file, "Cannot deauthorize this device — the activation stays consumed. Signing out locally anyway.")
            TPPErrorLogger.logInvalidLicensor(withAccountID: libraryAccountID)
            adobePendingReleases.recordSignOutNotReleased(libraryUUID: libraryAccountID,
                                                          userID: userID,
                                                          deviceID: deviceID)
            completeLogOutProcess()
            return
        }

        // A licensor whose client token will not split cannot authenticate, so
        // this release cannot free the server-side slot; the failed answer
        // records it for a retry with the next sign-in's token. The call still
        // goes out, as it did before the retry existed. A release that fails
        // because Adobe cannot be reached leaves the activation on the device,
        // which is what makes the retry possible.
        if !attempt.canReleaseServerSlot {
            Log.error(#file, "Adobe client token is unparseable at sign-out — this release cannot free the slot; it will be recorded for a retry. Token: \(AdobeClientToken.redacted(licensor?["clientToken"] as? String))")
            TPPErrorLogger.logInvalidLicensor(withAccountID: libraryAccountID)
        }

        // The CM's short client token lives 60 minutes (see AdobeLicensorRefresh).
        // On the sign-out paths that could not read a fresh profile document we
        // are about to spend the attempt on a token we can already see is dead;
        // say so, because otherwise the resulting leak has no cause in any log.
        // Computed here rather than inside the completion: `[String: Any]?` is
        // not Sendable and the deauthorize callback is `@Sendable`. A Bool is.
        let licensorWasExpired = AdobeLicensorRefresh.isExpired(licensor)
        if licensorWasExpired {
            Log.error(#file, "Adobe licensor is past its expiry at sign-out — deauthorization will be rejected and the activation slot will leak (PP-3649)")
        }

        if let drmAuthorizer = drmAuthorizer {
            let latch = SignOutDeauthorizationLatch(finishSignOutAfterDeauthorization())
            // Sign-out deletes the activation identifiers whatever Adobe
            // answers, so a release that does not complete is recorded with
            // them and retried with the next fresh licensor.
            let pendingReleases = adobePendingReleases
            let libraryUUID = libraryAccountID
            let libraryName = libraryAccountsProvider.account(libraryAccountID)?.name ?? "unknown"
            let recordNotReleased = { @Sendable in
                pendingReleases.recordSignOutNotReleased(libraryUUID: libraryUUID,
                                                         userID: attempt.userID,
                                                         deviceID: attempt.deviceID)
            }
            drmAuthorizer.deauthorize(
                withUsername: attempt.username,
                password: attempt.password,
                userID: attempt.userID,
                deviceID: attempt.deviceID) { success, error in
                if case .notFreed(let reason) = AdobeDeauthorization.outcome(success: success, error: error) {
                    // Not "expected". E_DEACT_USER_MISMATCH explains the cause
                    // and changes nothing about the consequence: the patron is
                    // one activation closer to the ceiling, with no way to see
                    // it and no way to undo it.
                    Log.error(#file, "Adobe deauthorization failed — activation slot NOT freed: \(reason)")

                    // Reported so the fleet-wide rate is measurable. Until now
                    // the only evidence a leak had happened was the patron
                    // eventually hitting E_ACT_TOO_MANY_ACTIVATIONS, by which
                    // point the sign-out that caused it was long gone.
                    TPPErrorLogger.logError(
                        withCode: .invalidLicensor,
                        summary: "SignOut: Adobe activation NOT released",
                        metadata: ["reason": reason,
                                   "licensorWasExpired": licensorWasExpired])
                    recordNotReleased()
                } else {
                    // Also covers an answer that arrives after the timeout
                    // recorded the activation.
                    pendingReleases.apply(.released(userID: attempt.userID, deviceID: attempt.deviceID))
                    // Kept in palace_error.log, which the Testing menu's QA state
                    // export carries; it names the library, so a tester's log
                    // proves the release per library.
                    Log.record(#file, "Adobe activation released at sign-out for library \"\(libraryName)\"")
                }
                latch.fire(timedOut: false)
            }
            // RMSDK gives no bound on when, or whether, the callback arrives.
            // The patron asked to sign out, so after the timeout the local
            // cleanup runs without it.
            deauthorizationTimeoutScheduler(adobeDeauthorizationTimeout) {
                latch.fire(timedOut: true, onFirst: recordNotReleased)
            }
        } else {
            // No connector, for example an expired certificate. The cleanup
            // deletes the identifiers, so record them first; a retry waits
            // until there is a connector.
            adobePendingReleases.recordSignOutNotReleased(libraryUUID: libraryAccountID,
                                                          userID: userID,
                                                          deviceID: deviceID)
            self.completeLogOutProcess()
        }
    }
    #endif

    /// What sign-out and Reset Account read from the account before clearing it.
    struct AdobeReleaseInputs {
        let recordedUserID: String?
        let recordedDeviceID: String?
        let holdsLicensor: Bool

        var recordedTarget: AdobeDeauthorization.ReleaseTarget? {
            guard let recordedUserID, let recordedDeviceID else { return nil }
            return AdobeDeauthorization.ReleaseTarget(userID: recordedUserID, deviceID: recordedDeviceID, isRecorded: true)
        }
    }

    func adobeReleaseInputs() -> AdobeReleaseInputs {
        AdobeReleaseInputs(recordedUserID: userAccount.userID,
                           recordedDeviceID: userAccount.deviceID,
                           holdsLicensor: userAccount.licensor != nil)
    }

    /// The decision when it needs no read of the device: a stored record, no
    /// licensor, or no connector. Nil when the device must be read.
    func adobeReleaseDecisionWithoutReading(_ inputs: AdobeReleaseInputs) -> AdobeDeauthorization.ReleaseDecision? {
        if let recorded = inputs.recordedTarget { return .release(recorded) }
        if !inputs.holdsLicensor { return .declined(.noLicensor) }
        if drmAuthorizer == nil { return .declined(.noConnector) }
        return nil
    }

    /// The activation to release, or why none is. See
    /// `AdobeDeauthorization.releaseDecision`. The connector, which enters
    /// RMSDK, is read off the main actor and only when the answer depends on
    /// it.
    func adobeReleaseDecision(_ inputs: AdobeReleaseInputs) async -> AdobeDeauthorization.ReleaseDecision {
        var busy = false
        var sole: AdobeActivationIdentifiers?
        var others: [AdobeAccountClaim] = []
        var otherPending: [AdobePendingRelease] = []
        if inputs.recordedTarget == nil, inputs.holdsLicensor {
            let reader = AdobeActivationReader(drmAuthorizer)
            let read = await Task.detached { reader.read() }.value
            busy = read.busy
            sole = read.sole
            if sole != nil {
                others = otherAdobeAccountClaims()
                otherPending = adobePendingReleases.records.filter { $0.libraryUUID != libraryAccountID }
            }
        }
        return AdobeDeauthorization.releaseDecision(recordedUserID: inputs.recordedUserID,
                                                    recordedDeviceID: inputs.recordedDeviceID,
                                                    accountHoldsLicensor: inputs.holdsLicensor,
                                                    connectorBusy: busy,
                                                    soleActivation: sole,
                                                    otherAccounts: others,
                                                    otherLibrariesPendingReleases: otherPending)
    }

    /// The libraries in the library list plus every library whose licensor is
    /// in the keychain: a library removed from the list keeps its keychain
    /// items, and can still be signed in.
    nonisolated static func adobeCensusLibraryIDs() -> [String] {
        let listed = UserDefaults.standard.array(forKey: TPPSettings.settingsLibraryAccountsKey) as? [String] ?? []
        let inKeychain = AdobeDeauthorization.libraryUUIDsHoldingLicensor(
            keychainAccountNames: TPPKeychainManager.genericPasswordAccountNames(),
            licensorKey: TPPUserAccount.licensorStorageKey,
            unsuffixedLibraryUUID: AccountsManager.TPPAccountUUIDs[0])
        return listed + inKeychain
    }

    /// The stored Adobe state of every other library account on this device.
    private func otherAdobeAccountClaims() -> [AdobeAccountClaim] {
        var libraryIDs = adobeUnrecordedRelease.libraryIDsOnDevice()
        if let current = libraryAccountsProvider.currentAccountId { libraryIDs.append(current) }
        return Array(Set(libraryIDs))
            .filter { $0 != libraryAccountID }
            .map { libraryAccountsProvider.userAccount(for: $0) }
            .map { AdobeAccountClaim(isSignedIn: $0.hasCredentials(),
                                     holdsLicensor: $0.licensor != nil,
                                     userID: $0.userID,
                                     deviceID: $0.deviceID) }
    }

    /// The breadcrumb logged when sign-out refreshes the Adobe licensor.
    /// `Log.info` reaches Crashlytics on release devices, so it names no Adobe ID.
    nonisolated static func signOutLicensorRefreshLogMessage(clientToken: String, userID: String?) -> String {
        "Licensor refreshed at sign-out: \(AdobeClientToken.redacted(clientToken)) Adobe user ID: \(userID == nil ? "missing" : "present")"
    }
}

/// Reads the device's activations from a non-isolated task. Holds the
/// connector weakly, as the business logic does.
private final class AdobeActivationReader: @unchecked Sendable {
    private weak var authorizer: TPPDRMAuthorizing?

    init(_ authorizer: TPPDRMAuthorizing?) {
        self.authorizer = authorizer
    }

    /// The device's only activation, unless a workflow is running: RMSDK's
    /// activation list is not read while it may be changing.
    func read() -> (busy: Bool, sole: AdobeActivationIdentifiers?) {
        guard let authorizer else { return (false, nil) }
        if authorizer.workflowsInProgress { return (true, nil) }
        return (false, authorizer.soleActivationIdentifiers())
    }
}

/// What sign-out and Reset Account keep for releasing an activation the
/// account has no stored record of.
@MainActor
struct AdobeUnrecordedReleaseState {
    /// The libraries on this device whose stored Adobe state is read before
    /// such a release. Tests replace it.
    var libraryIDsOnDevice: () -> [String] = { TPPSignInBusinessLogic.adobeCensusLibraryIDs() }
    /// The release Reset Account started, if any.
    var resetRelease: Task<Void, Never>?
}
