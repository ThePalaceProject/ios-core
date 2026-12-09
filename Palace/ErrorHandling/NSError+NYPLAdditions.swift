//
//  NSError+NYPLAdditions.swift
//  The Palace Project
//
//  Created by Ettore Pasquini on 5/22/20.
//  Copyright © 2020 NYPL Labs. All rights reserved.
//

import Foundation

extension NSError {

    /// The localized description and recovery suggestion, if present, separated
    /// by a newline.
    @objc var localizedDescriptionWithRecovery: String {
        guard let suggestion = localizedRecoverySuggestion else {
            return localizedDescription
        }

        guard !suggestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return localizedDescription
        }

        return localizedDescription + "\n\n" + suggestion
    }

    /// Whether this is a transport failure from no connection or an unreachable
    /// host. Work that can finish later (a queued return, a deferred Adobe
    /// release) treats it as "not now" rather than as a failure to report.
    var isConnectivityError: Bool {
        guard domain == NSURLErrorDomain else { return false }
        switch code {
        case NSURLErrorNotConnectedToInternet,
             NSURLErrorNetworkConnectionLost,
             NSURLErrorCannotConnectToHost,
             NSURLErrorTimedOut,
             NSURLErrorDataNotAllowed,
             NSURLErrorInternationalRoamingOff,
             NSURLErrorCannotFindHost:
            return true
        default:
            return false
        }
    }
}
