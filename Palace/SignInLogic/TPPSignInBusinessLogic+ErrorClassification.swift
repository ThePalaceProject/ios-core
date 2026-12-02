//
//  TPPSignInBusinessLogic+ErrorClassification.swift
//  Palace
//
//  How a sign-in failure is classified: what the patron is shown, and
//  whether it is an error or the patron's own input. Split out of
//  TPPSignInBusinessLogic.swift to keep that file under its size cap.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import Foundation
import Combine
import CoreLocation
import PalaceLogging
import PalaceCatalog
import PalaceAuth
import PalaceUtilities

extension TPPSignInBusinessLogic {

    /// Whether the server refused the credentials the patron typed. Only the
    /// invalid-credentials problem types qualify; an expired or blocked card
    /// and every server fault stay errors.
    nonisolated static func isInvalidCredentialsRefusal(_ problemDocument: TPPProblemDocument) -> Bool {
        // Shared with borrow's sign-in-again decision; a type added there moves here too.
        BorrowReducerCore.credentialsProblemTypes.contains(problemDocument.type ?? "")
    }

    /// Classifies a sign-in failure into a user-facing (title, message) pair.
    /// Precedence: server-supplied problem document > network-connectivity
    /// error > default "invalid credentials". Without the connectivity check,
    /// a dropped Wi-Fi or LTE during sign-in was misreported as bad creds.
    ///
    /// A returned title of `""` means the server asked for no title at all
    /// (`show_title: false`); `nil` means it supplied none and the caller may
    /// substitute its own. Callers must keep those two cases distinct.
    // `nonisolated`: pure error classifier over an `NSError` + optional
    // problem document, no actor state. Kept off `@MainActor` so nonisolated
    // callers (and the PalaceAuth `AuthReducer` mirror) can invoke it directly.
    nonisolated static func userFacingSignInError(
        for error: NSError,
        problemDocument: TPPProblemDocument?
    ) -> (title: String?, message: String?) {
        if let problemDocument {
            // `show_title: false` marks a `detail` that should stand on its own
            // — a library's patron-blocking-rule message, where the standard
            // "Blocked by library policy." title is framing the library asked
            // us to drop. Empty rather than nil: nil means "the server gave us
            // no title" and the display layer substitutes its own
            // ("Login Failed"), which is exactly what suppression must avoid.
            return (problemDocument.shouldShowTitle ? problemDocument.title : TPPProblemDocument.suppressedTitle, problemDocument.detail)
        }
        if isNetworkConnectivityError(error) {
            return (Strings.Error.networkUnavailableErrorTitle,
                    Strings.Error.networkUnavailableErrorMessage)
        }
        // A transient server hiccup surfaced by TokenRequest after retries were
        // exhausted (5xx / 429 / 408) is NOT bad credentials — show the
        // "try again" message rather than misreporting it as invalid creds
        // (HelpSpot 18046). Reuses the existing network-unavailable copy.
        if isTransientServerError(error) {
            return (Strings.Error.networkUnavailableErrorTitle,
                    Strings.Error.networkUnavailableErrorMessage)
        }
        return (Strings.Error.invalidCredentialsErrorTitle,
                Strings.Error.invalidCredentialsErrorMessage)
    }

    /// True when the error is a transient HTTP failure surfaced by
    /// `TokenRequest` after its bounded retry was exhausted (5xx / 429 / 408).
    /// A genuine 401/403 has a different code and is NOT matched here, so it
    /// still falls through to the "Invalid Credentials" message.
    nonisolated static func isTransientServerError(_ error: NSError) -> Bool {
        guard error.domain == TokenRequest.httpErrorDomain else { return false }
        return error.code == 408 || error.code == 429 || (500...599).contains(error.code)
    }

    /// True when the error is from URLSession indicating the request never
    /// reached the server (lost connection, DNS failure, TLS handshake, etc).
    nonisolated static func isNetworkConnectivityError(_ error: NSError) -> Bool {
        guard error.domain == NSURLErrorDomain else { return false }
        switch error.code {
        case NSURLErrorNotConnectedToInternet,
             NSURLErrorTimedOut,
             NSURLErrorNetworkConnectionLost,
             NSURLErrorCannotFindHost,
             NSURLErrorCannotConnectToHost,
             NSURLErrorDNSLookupFailed,
             NSURLErrorDataNotAllowed,
             NSURLErrorInternationalRoamingOff,
             NSURLErrorSecureConnectionFailed:
            return true
        default:
            return false
        }
    }
}
