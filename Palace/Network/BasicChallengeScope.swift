//
//  BasicChallengeScope.swift
//  Palace
//
//  Reports a Basic challenge declined because its host is not one of the
//  library's (PP-5639), so a library host missing from the set shows in logs.
//

import Foundation
import PalaceLogging

enum BasicChallengeScope {
    /// Logs a warning and returns its text when `challenge` is HTTP Basic from
    /// a host outside `libraryServiceHosts`; nil otherwise.
    @discardableResult
    static func warnIfDeclined(_ challenge: URLAuthenticationChallenge,
                               libraryServiceHosts: Set<String>,
                               libraryId: String?) -> String? {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodHTTPBasic else { return nil }
        let host = challenge.protectionSpace.host.lowercased()
        guard !libraryServiceHosts.contains(where: { $0.lowercased() == host }) else { return nil }
        let message = "Declined a Basic challenge from \(host): not a host of library \(libraryId ?? "<none>") "
            + "(host set empty: \(libraryServiceHosts.isEmpty))"
        Log.warn(#file, message)
        return message
    }
}
