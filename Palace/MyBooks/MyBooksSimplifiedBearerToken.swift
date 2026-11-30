//
//  MyBooksSimplifiedBearerToken.swift
//  Palace
//
//  Created by Maurice Carrier on 6/13/23.
//  Copyright © 2023 The Palace Project. All rights reserved.
//

import Foundation
import PalaceLogging

/// `@unchecked Sendable` (Swift 6 `complete`-mode): the token is returned from
/// `refreshToken` across an executor callback, and is stored across the
/// actor-isolated download-info tracking, so it must be `Sendable`. The stored properties are `var` for the two-phase
/// construction the refresh path uses (build via the `simplifiedBearerToken`
/// factory, then set `fulfillURL` before handing the token to the caller — see
/// `refreshToken`). After that hand-off the token is treated as a value carrier
/// and is not concurrently mutated: each fetch produces a fresh instance and
/// publishes it exactly once. `final`, so the invariant can't be defeated by a
/// subclass (no subclasses exist today).
final class MyBooksSimplifiedBearerToken: @unchecked Sendable {
    var accessToken: String
    var expiration: Date
    var location: URL
    /// The original CM fulfill URL used to obtain this token.
    /// Required for refreshing the token after expiration.
    var fulfillURL: URL?

    var isExpired: Bool {
        Date() >= expiration
    }

    init(accessToken: String, expiration: Date, location: URL, fulfillURL: URL? = nil) {
        self.accessToken = accessToken
        self.expiration = expiration
        self.location = location
        self.fulfillURL = fulfillURL
    }

    static func simplifiedBearerToken(with dictionary: [String: Any]) -> MyBooksSimplifiedBearerToken? {
        guard let locationString = dictionary["location"] as? String,
              let location = URL(string: locationString),
              let accessToken = dictionary["access_token"] as? String,
              let expirationNumber = dictionary["expires_in"] as? Int ?? dictionary["expiration"] as? Int else {
            return nil
        }

        let expirationSeconds = expirationNumber > 0 ? expirationNumber : Int(Date.distantFuture.timeIntervalSinceNow)
        let expiration = Date(timeIntervalSinceNow: TimeInterval(expirationSeconds))

        return MyBooksSimplifiedBearerToken(accessToken: accessToken, expiration: expiration, location: location)
    }

    /// Fetches a fresh bearer token from the given CM fulfill URL, authorized
    /// as library `accountId` (nil: the selected library). Runs in the
    /// background of playback, so a 401 returns nil without refreshing,
    /// marking credentials stale or prompting sign-in.
    /// - Returns: the new token, or nil on any failure.
    static func refreshToken(from fulfillURL: URL,
                             executor: TPPNetworkExecutor,
                             accountId: String?) async -> MyBooksSimplifiedBearerToken? {
        var request = executor.request(for: fulfillURL, accountId: accountId)
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let boxed: SendableNetworkResult = await withCheckedContinuation { continuation in
            executor.executeWithoutAuthRecovery(request, accountId: accountId) {
                continuation.resume(returning: SendableNetworkResult(result: $0))
            }
        }
        let result = boxed.result
        guard case let .success(data, response) = result,
              (response as? HTTPURLResponse)?.statusCode == 200,
              let dictionary = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = simplifiedBearerToken(with: dictionary)
        else {
            Log.error(#file, "Failed to refresh bearer token from \(fulfillURL.host ?? "unknown host")")
            return nil
        }

        token.fulfillURL = fulfillURL
        Log.info(#file, "Successfully refreshed bearer token, expires in \(token.expiration.timeIntervalSinceNow)s")
        return token
    }
}
