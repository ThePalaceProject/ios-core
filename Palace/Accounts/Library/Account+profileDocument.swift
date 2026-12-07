//
//  Account+profileDocument.swift
//  Palace
//
//  Created by Vladimir Fedorov on 09.11.2023.
//  Copyright © 2023 The Palace Project. All rights reserved.
//

import Foundation
import PalaceLogging

/// What a profile-document fetch produced, for callers that must know
/// whether a failure was already reported.
enum ProfileDocumentFetch: Equatable {
    case document(UserProfileDocument)
    /// The request failed and the failure was reported (an error, or an
    /// outcome event for a 401).
    case failedAndReported
    /// The library's authentication document has no profile URL.
    case skippedNoProfileURL
    /// No request was sent: the stored credentials cannot authenticate it.
    case skippedCredentialsCannotAuthenticate
}

extension Account {


    /// Whether stored credentials can authenticate a `/patrons/me/` request
    /// *right now*.
    ///
    /// `hasCredentials()` only says something is stored; an expired bearer token
    /// satisfies it and the server answers 401 with an OPDS auth-document body.
    ///
    /// An expired token is not always a doomed request, though: on 401,
    /// `TPPNetworkResponder` refreshes the token reactively and re-drives the
    /// task, independent of `enableTokenRefresh`. Blocking every expired token
    /// would remove that repair, so the gate blocks only when the token has
    /// expired and `isTokenRefreshRequired()` says no refresh can repair it.
    /// (That predicate is not identical to the responder's: the responder also
    /// requires `tokenURL != nil` on every arm.)
    ///
    /// `tokenHasExpired` is false for barcode/PIN credentials and for tokens
    /// with no expiry date, so basic-auth libraries are unaffected. OIDC stores
    /// no expiry either, so this arm cannot fire there.
    static func canAuthenticateProfileRequest(hasCredentials: Bool,
                                              tokenHasExpired: Bool,
                                              tokenRefreshWillRepair: Bool) -> Bool {
        guard hasCredentials else { return false }
        return !tokenHasExpired || tokenRefreshWillRepair
    }

    /// - Parameter performRequest: injected request seam so tests can observe
    ///   whether the request was issued. Production passes nil and gets the
    ///   real executor. `@Sendable` because this method is nonisolated, so the
    ///   seam is invoked from whatever executor the caller is on; a test that
    ///   records through it needs its own synchronization.
    /// - Parameter userAccount: injected account seam so tests can stage
    ///   credentials. Production passes nil and gets the shared account for
    ///   this library's UUID.
    /// - Parameter enableTokenRefresh: whether the executor may proactively
    ///   refresh a near-expiry bearer token before issuing this request.
    ///   Defaults to `false`: background profile polls for arbitrary libraries
    ///   should not spend a token exchange. The Adobe borrow path passes `true`
    ///   so an expired session gets a fresh token and the current licensor
    ///   instead of a 401 and a stale stored licensor. The executor
    ///   only refreshes token/OAuth credentials with a `tokenURL`, so this is a
    ///   no-op for basic auth and for a healthy session.
    /// - Parameter cachePolicy: the request's cache policy. The production
    ///   executor caches header-less responses for three hours, so a caller
    ///   that needs the current Adobe client token passes
    ///   `.reloadIgnoringLocalCacheData`.
    ///
    /// `async`. This used to take a completion and hop it to the main
    /// queue itself, because the network layer delivers off the main actor
    /// while the closure a `@MainActor` caller passed inherited main-actor
    /// isolation, so the runtime isolation check crashed the app when it ran off the main actor. Awaiting resumes on the caller's
    /// own actor, so no hop is needed and none can be forgotten.
    ///
    /// Deliberately NOT `@MainActor`. All three callers are nonisolated
    /// (`AdobeDRMService.freshLicensorFromProfileDocument`,
    /// `NotificationService.performTokenRegistration` and `.deleteToken`), so
    /// annotating it would put the keychain-backed credential gate and the
    /// document decode on the main actor for no caller's benefit — and would
    /// force `UserProfileDocument` to be `Sendable` just to hand the result
    /// back. Resuming on the caller's actor is a property of `async` alone.
    func getProfileDocument(
        performRequest: (@Sendable (URLRequest, Bool) async -> NYPLResult<Data>)? = nil,
        userAccount injectedUserAccount: TPPUserAccount? = nil,
        enableTokenRefresh: Bool = false,
        cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy
    ) async -> UserProfileDocument? {
        let result = await fetchProfileDocument(performRequest: performRequest,
                                                userAccount: injectedUserAccount,
                                                enableTokenRefresh: enableTokenRefresh,
                                                cachePolicy: cachePolicy)
        if case .document(let document) = result { return document }
        return nil
    }

    /// `getProfileDocument`, keeping why no document came back. Token
    /// registration uses it to tell a reported failure from a request that
    /// was never sent.
    /// - Parameter unauthorizedIsOutcome: record a 401 as an outcome event
    ///   instead of an error. Only for a caller that reports the failure
    ///   itself when it persists.
    func fetchProfileDocument(
        performRequest: (@Sendable (URLRequest, Bool) async -> NYPLResult<Data>)? = nil,
        userAccount injectedUserAccount: TPPUserAccount? = nil,
        enableTokenRefresh: Bool = false,
        cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy,
        unauthorizedIsOutcome: Bool = false
    ) async -> ProfileDocumentFetch {
        guard let profileHref = self.details?.userProfileUrl,
              let profileUrl = URL(string: profileHref)
        else {
            // Can be a normal situation, no active user account
            return .skippedNoProfileURL
        }

        // The user-profile endpoint is authenticated; without credentials it
        // returns 401 with an OPDS auth-document body. Anonymous libraries
        // (Palace Bookshelf / DPLA) advertise a `userProfileUrl` in their
        // auth document but no app surface needs the result for an anonymous
        // user. Skipping avoids a /patrons/me/ 401 storm on every cold relaunch,
        // since NotificationService calls this on each account rehydration.
        let userAccount = injectedUserAccount ?? TPPUserAccount.sharedAccount(libraryUUID: self.uuid)
        if !Account.canAuthenticateProfileRequest(
            hasCredentials: userAccount.hasCredentials(),
            tokenHasExpired: userAccount.authTokenHasExpired,
            tokenRefreshWillRepair: userAccount.isTokenRefreshRequired()) {
            return .skippedCredentialsCannotAuthenticate
        }

        var request = URLRequest(url: profileUrl)
        request.cachePolicy = cachePolicy
        // This is `self.uuid`'s profile, fetched with that library's
        // credentials — and `getProfileDocument` is called for non-current
        // libraries (LibrariesSectionViewModel). Naming the account keeps a 401
        // retry authenticating as this library rather than the selected one.
        // `enableTokenRefresh` is passed through the seam so tests can observe it.
        let send = performRequest ?? { req, refresh in
            await AppContainer.production().networkExecutor.execute(
                req, enableTokenRefresh: refresh, accountId: self.uuid)
        }

        switch await send(request.applyCustomUserAgent(), enableTokenRefresh) {
        case .success(let data, _):
            do {
                return .document(try UserProfileDocument.fromData(data))
            } catch {
                self.errorReporter.report(error, summary: "Error parsing user profile document")
            }
        case .failure(let error, let response):
            // A 401 means the server no longer accepts the stored credentials.
            // It is an outcome only for a caller that files its own error when
            // the failure persists; for the others (the Adobe licensor refresh
            // on borrow) this report is the only record of it.
            if unauthorizedIsOutcome, let status = (response as? HTTPURLResponse)?.statusCode, status == 401 {
                self.outcomeRecorder.record(OutcomeEvent(name: "profile_document_unauthorized", parameters: [
                    "status": String(status), "library_uuid": self.uuid
                ]))
            } else {
                self.errorReporter.report(error, summary: "Error retrieveing user profile document")
            }
        }
        return .failedAndReported
    }

}
