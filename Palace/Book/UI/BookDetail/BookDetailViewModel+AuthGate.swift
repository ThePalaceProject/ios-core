//
//  BookDetailViewModel+AuthGate.swift
//  Palace
//
//  The detail screen's sign-in gate: when it asks for a sign-in, and how it
//  presents the sign-in sheet.
//

import Combine
import Foundation
import PalaceBookModel
import PalaceLogging

extension BookDetailViewModel {

    /// The request a gated action sends. Only a borrow opens the sign-in sheet
    /// itself when the server refuses a barcode/PIN (`BorrowOperation`); a
    /// fulfilment download or a book open shows an error instead.
    enum GatedRequest: Equatable {
        case borrow
        case other
    }

    /// Get on a book not on loan or on a ready hold borrows first, through
    /// the refusal path; Download of a loan is a fulfilment.
    static func gatedRequest(forDownloadFrom state: TPPBookState) -> GatedRequest {
        DownloadStartReducer.borrowsBeforeDownload(state) ? .borrow : .other
    }

    /// Whether the gate asks the patron to sign in before running the action.
    static func promptsSignInBeforeAction(for account: TPPUserAccount,
                                          request: GatedRequest) -> Bool {
        promptsSignInBeforeAction(needsAuth: account.needsAuth,
                                  hasCredentials: account.hasCredentials(),
                                  authState: account.authState,
                                  authDefinition: account.authDefinition,
                                  request: request)
    }

    static func promptsSignInBeforeAction(needsAuth: Bool,
                                          hasCredentials: Bool,
                                          authState: TPPAccountAuthState,
                                          authDefinition: AccountDetails.Authentication?,
                                          request: GatedRequest) -> Bool {
        let needsSignIn = needsAuth && !hasCredentials
        // .credentialsStale means we still hold credentials but a 401
        // has marked the session expired. For browser sign-in, reading the
        // cached book proceeds straight to a hung reader (no fresh
        // fulfillment, no fresh DRM grant) without an intervening sign-in,
        // so re-auth is forced here. HelpSpot 17716 (Cornell SAML).
        // A barcode/PIN borrow goes to the server instead: it may still accept
        // them, and a refusal opens the sign-in sheet there.
        let serverDecides = authDefinition?.isBasic == true && request == .borrow
        let needsReauth = authState == .credentialsStale && !serverDecides
        return needsSignIn || needsReauth
    }

    // MARK: - Running the gate

    /// The account the gate reads.
    private var gateAccount: TPPUserAccount {
        dependencies.currentUserAccount?() ?? accountsManager.currentUserAccount
    }

    /// Whether the half-sheet is shown. The sheet's binding reads this: a
    /// sign-in sheet open on the half-sheet keeps it up after `showHalfSheet`
    /// turns false.
    var halfSheetIsPresented: Bool {
        showHalfSheet || halfSheetPresence.isHeldForSignIn
    }

    func halfSheetDidAppear() {
        halfSheetPresence.didAppear()
        halfSheetPresence.watchSignInSheets(dependencies.signInPresenter.isPresentingPublisher) { [weak self] in
            self?.objectWillChange.send()
        }
    }

    func halfSheetDidDisappear() {
        halfSheetPresence.didDisappear()
    }

    func ensureAuthAndExecute(request: GatedRequest, _ action: @escaping () -> Void) {
        let businessLogic = TPPSignInBusinessLogic(
            libraryAccountID: accountsManager.currentAccount?.uuid ?? "",
            libraryAccountsProvider: accountsManager,
            urlSettingsProvider: settings,
            bookRegistry: (registry as? TPPBookRegistrySyncing) ?? { preconditionFailure("registry must conform to TPPBookRegistrySyncing") }(),
            bookDownloadsCenter: downloadCenter,
            userAccountProvider: TPPUserAccount.self,
            uiDelegate: nil,
            drmAuthorizer: nil,
            appNetwork: dependencies.signInNetwork
        )

        businessLogic.ensureAuthenticationDocumentIsLoaded { [weak self] (_: Bool) in
            DispatchQueue.main.async {
                guard let self = self else { return }

                let account = self.gateAccount
                if Self.promptsSignInBeforeAction(for: account, request: request) {
                    Log.info(#file, "[SAML-REAUTH] ensureAuthAndExecute presenting modal: hasCredentials=\(account.hasCredentials()) authState=\(account.authState)")
                    let halfSheetWasShowing = self.showHalfSheet
                    self.showHalfSheet = false
                    let presentSignIn = { [weak self] in
                        guard let self else { return }
                        self.dependencies.signInPresenter
                            .presentSignInModalForCurrentAccount { [weak self] in
                                guard let self else { return }
                                let post = self.gateAccount
                                // Proceed only if the user actually re-authenticated
                                // — they have credentials AND state is loggedIn.
                                // Cancelling the modal leaves authState unchanged
                                // (still .credentialsStale) and we should NOT call
                                // the action; otherwise we'd hand the reader a stale
                                // book and reproduce the original hang.
                                guard post.hasCredentials() && post.authState == .loggedIn else {
                                    Log.info(#file, "[SAML-REAUTH] Sign-in cancelled or incomplete (hasCredentials=\(post.hasCredentials()) authState=\(post.authState)) — not proceeding with action")
                                    // Clear all processing state: `handleAction` ignores
                                    // taps on a button that is still marked processing.
                                    self.processingButtons.removeAll()
                                    // Re-show the half-sheet only if it was open before
                                    // the modal appeared.
                                    if halfSheetWasShowing {
                                        self.showHalfSheet = true
                                    }
                                    return
                                }
                                // Restore the half-sheet on the success path too — it
                                // was only dismissed to make room for the SAML modal.
                                if halfSheetWasShowing {
                                    self.showHalfSheet = true
                                }
                                action()
                            }
                    }
                    // Hiding the half-sheet only starts its dismissal; a sheet
                    // presented now goes on top of it and closes with it.
                    self.halfSheetPresence.runWhenGone(presentSignIn)
                    return
                }
                action()
            }
        }
    }
}

/// Whether the detail screen's half-sheet is on screen, as its view reports
/// it, and the sign-in sheets that depend on it.
///
/// Hiding the half-sheet only starts its dismissal: a sheet presented in the
/// same turn goes on top of it and closes with it. So the gate's own sign-in
/// waits until the half-sheet has gone, and a sign-in sheet that another flow
/// opens on the half-sheet (a refused barcode/PIN borrow) holds the
/// half-sheet up until that sign-in sheet closes. Waiting work runs when the
/// half-sheet's view reports that it disappeared; until then the sign-in is
/// not presented, and it is dropped with the view model if that never comes.
@MainActor
final class HalfSheetPresence {
    private var isOnScreen = false
    private var whenGone: [() -> Void] = []
    private(set) var isHeldForSignIn = false
    private var signInSheets: AnyCancellable?

    func didAppear() {
        isOnScreen = true
    }

    func didDisappear() {
        isOnScreen = false
        let pending = whenGone
        whenGone = []
        pending.forEach { $0() }
    }

    /// Runs `action` now, or once the half-sheet has disappeared if it is on screen.
    func runWhenGone(_ action: @escaping () -> Void) {
        if isOnScreen {
            whenGone.append(action)
        } else {
            action()
        }
    }

    /// Holds the half-sheet while a sign-in sheet that opened over it is up.
    /// Subscribes once; `onChange` runs when the hold starts or ends.
    func watchSignInSheets(_ isPresenting: AnyPublisher<Bool, Never>, onChange: @escaping () -> Void) {
        guard signInSheets == nil else { return }
        signInSheets = isPresenting.sink { [weak self] isUp in
            guard let self else { return }
            let held = isUp && (self.isOnScreen || self.isHeldForSignIn)
            guard held != self.isHeldForSignIn else { return }
            self.isHeldForSignIn = held
            onChange()
        }
    }
}
