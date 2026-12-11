//
//  TPPSignInBusinessLogic+UI.swift
//  The Palace Project
//
//  Created by Ettore Pasquini on 10/26/20.
//  Copyright © 2020 NYPL Labs. All rights reserved.
//

import UIKit
import PalaceBookRegistry
import PalaceUtilities
import PalaceLogging
import PalaceCatalog

extension TPPSignInBusinessLogic {

    /// - Returns: Whether it is possible to sign up for a new account or not.
    @objc func registrationIsPossible() -> Bool {
        return !isSignedIn() && loadedAccountDetails?.signUpUrl != nil
    }

    @objc func isSamlPossible() -> Bool {
        // SAML reauth inherits the existing 15s reauth-coordinator
        // timeout — do not wrap in additional `withTimeout`. Sync `@objc`
        // signature is preserved; reading `loadState` does not block.
        // On `.detailsFailed` this returns `false`, matching the legacy
        // nil-semantic — the migration does NOT crash on `.detailsFailed`.
        loadedAccountDetails?.auths.contains { $0.isSaml } ?? false
    }

    /// Finalizes the sign in process by updating the user account for the
    /// library we are signing in to and calling the completion handler in
    /// case that was set, as well as dismissing the presented view controller
    /// in case the `uiDelegate` was a modal.
    /// - Note: This does not log the error/message to Crashlytics.
    /// - Parameters:
    ///   - drmSuccess: whether the DRM authorization was successful or not.
    ///   Ignored if the app is built without DRM support.
    ///   - error: The error encountered during sign-in, if any.
    ///   - errorMessage: Error message to display, taking priority over `error`.
    ///   This can be a localization key.
    func finalizeSignIn(forDRMAuthorization drmSuccess: Bool,
                        error: Error? = nil,
                        errorMessage: String? = nil) {
        // `TPPMainThreadRun.asyncIfNeeded` guarantees this body runs on the main
        // thread. The body touches `@MainActor` state (`UIViewController.view`/
        // `.superview`/`.presentingViewController`, `TPPAlertUtils`,
        // `TPPPresentationUtils`), so assert the isolation the hop already
        // provides. `assumeIsolated` preserves the exact sync-if-already-on-main
        // ordering the `defer`-driven `businessLogicDidCompleteSignIn` callback
        // depends on (a `Task { @MainActor }` swap would defer and reorder it).
        TPPMainThreadRun.asyncIfNeeded {
          MainActor.assumeIsolated {
            defer {
                self.uiDelegate?.businessLogicDidCompleteSignIn(self)
            }

            // Cancel any pending sign-out for this library so that
            // a stale DRM deauthorization callback cannot wipe these new
            // credentials after we save them.
            self.cancelPendingSignOut()

            let barcode = self.capturedBarcode ?? self.uiDelegate?.username
            let pin = self.capturedPin ?? self.uiDelegate?.pin

            self.updateUserAccount(forDRMAuthorization: drmSuccess,
                                   withBarcode: barcode,
                                   pin: pin,
                                   authToken: self.authToken,
                                   expirationDate: self.authTokenExpiration,
                                   patron: self.patron,
                                   cookies: self.cookies
            )

            #if FEATURE_DRM_CONNECTOR
            guard drmSuccess else {
                // Holds and My Books handle this like a finished sync: they
                // reload and leave their loading state.
                self.bookRegistry.reportSyncEnded()

                let alert = TPPAlertUtils.alert(title: Strings.Error.loginErrorTitle,
                                                message: errorMessage,
                                                error: error as NSError?)
                self.presentDRMFailureAlert(alert)
                return
            }
            #endif

            // ignoreSignedInState is cleared by `.userAccountUpdated` dispatch
            // inside `updateUserAccount`. Restore the persisted auth state too.
            self.userAccount.markLoggedIn()

            let completionHandler = self.refreshAuthCompletion
            self.refreshAuthCompletion = nil

            if !self.isLoggingInAfterSignUp, let vc = self.uiDelegate as? UIViewController {
                if vc.view.superview != nil || vc.presentingViewController != nil {
                    self.uiDelegate?.dismiss(animated: true, completion: completionHandler)
                    return
                }
            }

            completionHandler?()
          }
        }
    }

    /// Performs log out verifying that no book registry syncing
    /// or book download/return authorizations are in progress.
    /// - Returns: An alert the caller needs to present in case there's syncing
    /// or book downloading/returning currently happening.
    @objc func logOutOrWarn() -> UIAlertController? {

        let title = Strings.TPPSigninBusinessLogic.signout
        let msg: String
        if bookRegistry.isSyncing {
            msg = Strings.TPPSigninBusinessLogic.annotationSyncMessage
        } else if let drm = drmAuthorizer, drm.workflowsInProgress {
            msg = Strings.TPPSigninBusinessLogic.pendingDownloadMessage
        } else {
            // `logOutOrWarn()` must return its alert synchronously, so the
            // sign-out is started in a Task rather than awaited here.
            Task { await performLogOut() }
            return nil
        }

        // `UIAlertController`/`UIAlertAction` inits + `addAction` are
        // `@MainActor`-isolated, and the `UIAlertAction` handler is a
        // non-Sendable `@MainActor` closure. `logOutOrWarn()` is a synchronous
        // UI method whose only callers are `@MainActor` (`AccountDetailViewModel`
        // is `@MainActor`; the developer-settings VC is a `UIViewController`),
        // so the main-actor precondition provably holds. `assumeIsolated`
        // asserts that for the `complete`-mode checker without a signature
        // change (keeping every `@objc`/synchronous caller source-compatible)
        // and without deferring — the alert must be returned synchronously.
        return MainActor.assumeIsolated {
            let alert = UIAlertController(title: title,
                                          message: msg,
                                          preferredStyle: .alert)
            alert.addAction(
                UIAlertAction(title: title,
                              style: .destructive,
                              handler: { _ in
                                Task { await self.performLogOut() }
                              }))
            alert.addAction(
                UIAlertAction(title: Strings.Generic.wait,
                              style: .cancel,
                              handler: nil))

            return alert
        }
    }
}

// MARK: - Credential validation request

extension TPPSignInBusinessLogic {
    /// `Basic` credentials for the profile request, from the same values
    /// sign-in persists. Sent up front because the network layer answers a
    /// Basic challenge only from the library's own hosts; the URL
    /// is the profile endpoint this library's authentication document names.
    /// Sign-out with empty fields uses the stored card of the library being
    /// signed out; sign-in validates only what was typed.
    func profileRequestBasicAuthorization(for authType: TPPAuthRequestType) -> String? {
        var username = capturedBarcode ?? uiDelegate?.username
        var pin = capturedPin ?? uiDelegate?.pin
        if authType == .signOut, username?.isEmpty != false {
            username = userAccount.barcode
            pin = userAccount.PIN
        }
        guard let username, !username.isEmpty,
              let encoded = "\(username):\(pin ?? "")".data(using: .utf8)?.base64EncodedString() else {
            return nil
        }
        return "Basic \(encoded)"
    }

    /// Reports a token-based validation request built with no token.
    func logValidationWithoutAuthToken(_ selectedAuth: AccountDetails.Authentication,
                                       authTypeStr: String,
                                       context: String) {
        Log.info(#file, "Auth token expected, but none is available.")
        TPPErrorLogger.logError(withCode: .validationWithoutAuthToken,
                                summary: "Error \(authTypeStr): No token available during OAuth/SAML/OIDC authentication validation",
                                metadata: [
                                    "isSAML": selectedAuth.isSaml,
                                    "isOAuth": selectedAuth.isOauth,
                                    "isOIDC": selectedAuth.isOidc,
                                    "context": context,
                                    "uiDelegate nil?": uiDelegate == nil ? "y" : "n"])
    }

    /// Metadata reported to Crashlytics when sign-in fails. It carries no
    /// patron identifier, raw or hashed; `loggableString` drops the
    /// Authorization header.
    nonisolated static func signInLoggingContext(request: URLRequest, uiContext: String) -> [String: Any] {
        ["Request": request.loggableString, "Context": uiContext]
    }
}

// MARK: - Available Features Checks

extension TPPSignInBusinessLogic {
    @objc func librarySupportsBarcodeDisplay() -> Bool {
        // For now, only supports libraries granted access in Accounts.json,
        // is signed in, and has an authorization ID returned from the loans feed.
        return userAccount.hasBarcodeAndPIN() &&
            userAccount.authorizationIdentifier != nil &&
            (selectedAuthentication?.supportsBarcodeDisplay ?? false)
    }

    @objc func shouldShowEULALink() -> Bool {
        // BUG-002 — Account screen leaked "By signing in, you agree to the End
        // User License Agreement." copy post-auth, directly under the Sign-out
        // button. The agreement-acceptance footer is contextually a sign-in
        // affordance; once the patron is signed in they have already agreed,
        // and the standalone EULA entry is reachable via Settings → User
        // Agreement and the Software Licenses sheet. Gate visibility on the
        // sign-in form being the active surface.
        guard loadedAccountDetails?.getLicenseURL(.eula) != nil else {
            return false
        }
        return !isSignedIn()
    }
}
