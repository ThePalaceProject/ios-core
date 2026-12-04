//
//  SignInModalView.swift
//  Palace
//
//  Copyright © 2025 The Palace Project. All rights reserved.
//

import SwiftUI
import PalaceLogging

/// SwiftUI sign-in modal that wraps AccountDetailView for use in checkout/borrow flows
struct SignInModalView: View {
    let libraryAccountID: String
    let completion: (() -> Void)?
    private let appContainer: AppContainer
    private let dismisser: SignInModalDismisser
    /// The account page's view model when the caller built it; nil builds one.
    private let accountViewModel: AccountDetailViewModel?

    init(libraryAccountID: String, completion: (() -> Void)?, appContainer: AppContainer,
         dismisser: SignInModalDismisser, accountViewModel: AccountDetailViewModel? = nil) {
        self.libraryAccountID = libraryAccountID
        self.completion = completion
        self.appContainer = appContainer
        self.dismisser = dismisser
        self.accountViewModel = accountViewModel
    }

    var body: some View {
        NavigationStack {
            // forceReauthMode: true ensures sign-in form is shown even if user has stale credentials
            // This is needed for re-auth flows (e.g., after 401 from borrow)
            //
            // The sheet closes after a sign-in made in it, not on any change of
            // the account to signed in: another request the server accepts can
            // mark refused credentials signed in again, and the sheet must stay
            // open for the patron to enter new ones.
            //
            // `completion` is not called here. The close is non-blocking, and a
            // completion that presents a new sheet (e.g.
            // BookDetailViewModel.startDownloadAfterAuth setting
            // `showHalfSheet = true`) while this one animates away leaves the
            // book detail view gesture-locked. The completion runs from
            // `SignInModalDismissalHosting.onDidFullyDismiss`, after the UIKit
            // transition has completed.
            AccountDetailView(viewModel: accountViewModel
                                ?? AccountDetailViewModel(libraryAccountID: libraryAccountID, appContainer: appContainer),
                              settings: appContainer.settings, forceReauthMode: true,
                              onSignInCompleted: { [dismisser] authState in
                                  dismisser.signInCompleted(authState: authState)
                              })
                .navigationTitle(Strings.Generic.signin)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) { cancelButton }
                    // Flag-gated Help entry point (PP-4812). Hidden entirely when
                    // the triage-bot kill-switch is off via HelpEntryPointPolicy.
                    ToolbarItem(placement: .navigationBarTrailing) {
                        HelpButton(entryPoint: .signIn)
                    }
                }
                .toolbarBackground(.visible, for: .navigationBar)
                .toolbarBackground(Color(UIColor.systemGroupedBackground), for: .navigationBar)
        }
    }

    /// Whether a sign-in made in the sheet left the account signed in, so the
    /// sheet closes.
    static func shouldAutoDismiss(authState: TPPAccountAuthState) -> Bool {
        return authState == .loggedIn
    }

    private var cancelButton: some View {
        Button(Strings.Generic.cancel) {
            // Same race-window argument as the auto-dismiss above — completion fires from
            // SignInModalDismissalHosting.onDidFullyDismiss, not here. Cancel callers
            // (e.g. BookDetailViewModel.ensureAuthAndExecute's outer completion) check
            // `hasCredentials()`/`authState` to decide what to do, so the cancel path
            // works the same regardless of when the completion runs.
            dismisser.dismissWhenSettled()
        }
        .accessibilityIdentifier("signInModal.cancel")
        .accessibilityLabel(Strings.Generic.cancel)
    }
}

/// Bridge class to present SignInModalView from Objective-C.
/// @MainActor serializes the request gate — prevents
/// duplicate modals from concurrent 401 responses on different threads.
@MainActor
@objcMembers
class SignInModalPresenter: NSObject {

    /// Guards against presenting multiple sign-in modals simultaneously.
    /// Without this, each 401 response from concurrent network requests
    /// (catalog refresh, bookmark sync, user profile fetch) would stack
    /// another modal, trapping the user in an infinite loop.
    /// One modal at a time for the static API; internal so a test can hold a
    /// modal open without UIKit.
    static let gate = SignInModalRequestGate()

    /// Presents the SwiftUI sign-in modal
    /// - Parameters:
    ///   - libraryAccountID: The library account to sign into
    ///   - completion: Called when sign-in completes successfully
    static func presentSignInModal(libraryAccountID: String, appContainer: AppContainer = .production(), completion: (() -> Void)?) {
        guard !gate.isPresenting else {
            Log.debug(#file, "Sign-in modal already presented — request joins it")
            _ = gate.admit(completion)
            return
        }
        guard !appContainer.accountsManager.isAccountSwitching else {
            // No modal during a library switch. Complete now: callers re-check
            // credentials in their completion, and a caller waiting on it must
            // not wait for a modal that will not appear.
            Log.debug(#file, "Account switch in progress — sign-in modal not shown")
            completion?()
            return
        }
        _ = gate.admit(nil)

        let vc = makeSignInModalController(libraryAccountID: libraryAccountID, appContainer: appContainer) {
            // The gate opens before any completion runs, so anything a
            // completion does (e.g. presenting a half-sheet) works against a
            // clean presenter chain.
            gate.close(running: completion)
        }

        TPPPresentationUtils.safelyPresent(vc, animated: true)
    }

    /// Builds the form-sheet controller `presentSignInModal` presents.
    /// `onDidFullyDismiss` runs once, after the UIKit dismissal transition
    /// has completed.
    static func makeSignInModalController(libraryAccountID: String,
                                          appContainer: AppContainer,
                                          dismisser: SignInModalDismisser = SignInModalDismisser(),
                                          accountViewModel: AccountDetailViewModel? = nil,
                                          onDidFullyDismiss: @escaping () -> Void) -> UIViewController {
        // SignInModalView no longer fires the completion itself (its inline
        // dismiss() is non-blocking and racing the completion against the
        // ~300ms UIKit teardown is what produced the BookDetail nav lock —
        // see comment in SignInModalView.body). Pass nil to the view; the
        // outer caller's completion is wired through the hosting controller's
        // onDidFullyDismiss callback so it fires AFTER the UIKit transition.
        let view = SignInModalView(
            libraryAccountID: libraryAccountID,
            completion: nil,
            appContainer: appContainer,
            dismisser: dismisser,
            accountViewModel: accountViewModel
        )

        let vc = SignInModalDismissalHosting(rootView: view, onDidFullyDismiss: onDidFullyDismiss)
        vc.modalPresentationStyle = .formSheet
        dismisser.controller = vc
        return vc
    }

    /// Convenience method for current account
    /// - Parameter completion: Called when sign-in completes successfully
    static func presentSignInModalForCurrentAccount(accountsManager: AccountsManager = AppContainer.production().accountsManager, completion: (() -> Void)?) {
        guard let libraryID = accountsManager.currentAccountId else {
            completion?()
            return
        }

        // Anonymous and COPPA libraries (e.g. Palace Bookshelf) have no credential
        // form to render — presenting the modal would show an empty sheet with no
        // fields and no continue button (SQ-005). Skip the modal and call the
        // completion so the calling flow proceeds without sign-in. This is an
        // architectural invariant: the sign-in modal MUST NOT be presented for
        // an auth method that has no form to render.
        let userAccount = accountsManager.userAccount(for: libraryID)
        if !userAccount.needsAuth {
            Log.info(#file, "Skipping sign-in modal — library \(libraryID) does not require authentication")
            completion?()
            return
        }

        presentSignInModal(libraryAccountID: libraryID, completion: completion)
    }
}

/// Closes the sign-in sheet once no presentation transition is running in
/// its chain. The sheet raises an alert as it appears (for example when the
/// library's authentication document is not loaded yet); dismissing the
/// sheet before that alert's transition has run makes UIKit throw "A view
/// controller not containing an alert controller was asked for its contained
/// alert controller" from a deferred CA-commit block (Crashlytics fe741015).
@MainActor
final class SignInModalDismisser {
    weak var controller: UIViewController?

    /// Upper bound on re-checks, so a chain that never settles still closes.
    static let maxChecks = 50
    /// Delay between re-checks while a presentation is in flight without a
    /// coordinator, so `maxChecks` spans about 2.5 s rather than a few turns.
    static let inFlightPollInterval: TimeInterval = 0.05
    /// Consecutive main-queue turns with nothing in flight before closing.
    /// SwiftUI starts the alert's presentation after the sheet's transition
    /// ends; one extra quiet turn keeps the close behind that start.
    static let requiredQuietChecks = 2

    /// A second request (for example Cancel while an auto-close waits) finds
    /// the first one's dismissal in flight, then no presenter, so the sheet is
    /// closed once.
    func dismissWhenSettled() {
        check(remaining: Self.maxChecks, quietChecks: 0)
    }

    /// Closes the sheet after a sign-in made in it, if the account ended
    /// signed in.
    func signInCompleted(authState: TPPAccountAuthState) {
        guard SignInModalView.shouldAutoDismiss(authState: authState) else { return }
        dismissWhenSettled()
    }

    private func check(remaining: Int, quietChecks: Int) {
        guard let controller else { return }
        if remaining > 0, let busy = Self.firstInFlight(from: controller) {
            let resume = SignInModalSettleResume { [weak self] in
                self?.check(remaining: remaining - 1, quietChecks: 0)
            }
            if let coordinator = busy.transitionCoordinator {
                // `animate` returns false when it does not queue the
                // completion; re-check on the next turn instead of waiting.
                let queued = coordinator.animate(alongsideTransition: nil) { _ in
                    DispatchQueue.main.async { resume.run() }
                }
                if !queued {
                    DispatchQueue.main.async { resume.run() }
                }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.inFlightPollInterval) { resume.run() }
            }
            return
        }
        if remaining > 0, quietChecks + 1 < Self.requiredQuietChecks {
            DispatchQueue.main.async { [weak self] in
                self?.check(remaining: remaining - 1, quietChecks: quietChecks + 1)
            }
            return
        }
        // Dismissing from the presenter closes the sheet and anything it
        // presented; `controller.dismiss` would close only its alert.
        controller.presentingViewController?.dismiss(animated: true)
    }

    /// The first controller in the chain from `controller` with a
    /// presentation or dismissal in flight.
    private static func firstInFlight(from controller: UIViewController) -> UIViewController? {
        var node: UIViewController? = controller
        while let current = node {
            if current.transitionCoordinator != nil || current.isBeingPresented || current.isBeingDismissed {
                return current
            }
            node = current.presentedViewController
        }
        return nil
    }
}

/// Runs a re-check once, whether it is reached from a coordinator completion
/// or from the fallback when the coordinator did not queue one.
@MainActor
private final class SignInModalSettleResume {
    private var action: (() -> Void)?

    init(_ action: @escaping () -> Void) {
        self.action = action
    }

    func run() {
        let pending = action
        action = nil
        pending?()
    }
}

/// Fileprivate hosting controller that fires a callback when the
/// underlying UIKit dismissal transition fully completes — used to delay
/// closing `SignInModalPresenter`'s request gate until the modal is
/// actually gone, not just when SwiftUI's `dismiss()` was called.
/// SwiftUI's `dismiss()` is non-blocking; without this guard, fast user
/// re-taps race the in-flight dismiss and produce "transitioning already"
/// stuck-modal lock-ups (HelpSpot 17716 SAML re-auth invariant). The
/// fire-once-after-fully-dismissed behavior is tested through
/// `SignInModalSheetPresenter`.
fileprivate final class SignInModalDismissalHosting<Content: View>: UIHostingController<Content> {
    private let onDidFullyDismiss: () -> Void
    private var firedOnce = false

    init(rootView: Content, onDidFullyDismiss: @escaping () -> Void) {
        self.onDidFullyDismiss = onDidFullyDismiss
        super.init(rootView: rootView)
    }

    @objc required dynamic init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) is not used; SignInModalDismissalHosting is constructed programmatically")
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // viewDidDisappear fires for reasons other than dismissal (e.g. a
        // view controller pushed on top within an embedded nav stack). We
        // only want to fire when this hosting controller is actually torn
        // down — `presentingViewController == nil` is true after dismissal
        // has fully completed.
        guard !firedOnce, presentingViewController == nil else { return }
        firedOnce = true
        onDidFullyDismiss()
    }
}
