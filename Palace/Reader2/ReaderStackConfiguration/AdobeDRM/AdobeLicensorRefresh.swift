//
//  AdobeLicensorRefresh.swift
//  Palace
//
//  Re-mints the Adobe licensor immediately before device activation (PP-3649).
//  The CM's short client token expires after 60 minutes, but it is stored once
//  at sign-in and activation happens at the first Adobe borrow, which can be
//  much later. Adobe rejects a stale token as "Incorrect barcode or PIN". This
//  mirrors Android's `BorrowACSM.adobeDeviceActivate`, which re-fetches the
//  patron profile before activating.
//

import Foundation
import PalaceLogging

enum AdobeLicensorRefresh {

    /// A licensor is only worth activating with if it carries both halves
    /// Adobe needs. Mirrors the guard in `ensureDeviceActivated`, so a
    /// refreshed-but-empty document cannot displace a usable stored one.
    static func isUsable(_ licensor: [String: Any]?) -> Bool {
        guard let licensor else { return false }
        guard let vendor = licensor["vendor"] as? String, !vendor.isEmpty else { return false }
        guard let clientToken = licensor["clientToken"] as? String, !clientToken.isEmpty else { return false }
        return true
    }

    /// Whether the licensor's token is already past its expiry.
    ///
    /// Returns false when the expiry cannot be read, so a malformed token is
    /// not reported as stale. `resolve` uses it to stop activation when the
    /// refresh fails; sign-out and the account reset use it for logging.
    static func isExpired(_ licensor: [String: Any]?, now: Date = Date()) -> Bool {
        guard let expiry = expiry(of: licensor) else { return false }
        return expiry < now
    }

    private static func expiry(of licensor: [String: Any]?) -> Date? {
        guard let clientToken = licensor?["clientToken"] as? String else { return nil }
        return AdobeClientToken.expiry(clientToken)
    }

    /// Whether the stored licensor outlives the fetched one. Compares the two
    /// CM-issued expiries with each other, not with the device clock, so a
    /// fast clock cannot discard a newly minted token. Ties and an unreadable
    /// expiry go to the fetched licensor.
    private static func storedOutlivesFetched(stored: [String: Any]?, fetched: [String: Any]?) -> Bool {
        guard isUsable(stored),
              let storedExpiry = expiry(of: stored),
              let fetchedExpiry = expiry(of: fetched) else { return false }
        return storedExpiry > fetchedExpiry
    }

    /// Chooses the licensor to activate with, preferring a freshly minted one.
    ///
    /// Falls back to `stored` when the fetch yields nothing usable — offline,
    /// a server error, or a library with no Adobe DRM — unless the stored token
    /// is already expired: Adobe rejects an expired token, so activation stops
    /// here instead. A stored token whose expiry cannot be read is not known to
    /// be expired and is still used. Also keeps `stored` when it expires later
    /// than the fetched one, which happens when the profile came from the URL
    /// cache.
    ///
    /// - Returns: the licensor to use, and whether it came from the fetch
    ///   (the caller persists only in that case).
    /// - Throws: `PalaceError.drm(.licensorRefreshFailed)` when the fetch
    ///   yields nothing usable and the stored token is expired.
    static func resolve(
        stored: [String: Any]?,
        fetch: () async -> [String: Any]?
    ) async throws -> (licensor: [String: Any]?, wasRefreshed: Bool) {
        if isExpired(stored) {
            // The line that would have named PP-3649 in one reading.
            Log.info(#file, "Stored Adobe licensor is past its expiry — refreshing before activation")
        }

        let fetched = await fetch()
        guard isUsable(fetched) else {
            if isExpired(stored) {
                Log.error(#file, "Licensor refresh failed and the stored Adobe licensor is expired — stopping before activation")
                throw PalaceError.drm(.licensorRefreshFailed)
            }
            // Logged unconditionally; when nothing is stored, `ensureDeviceActivated`
            // logs that at error level next.
            Log.info(#file, "Licensor refresh yielded nothing usable — falling back to the stored licensor")
            return (stored, false)
        }
        if storedOutlivesFetched(stored: stored, fetched: fetched) {
            Log.warn(#file, "Fetched Adobe licensor expires before the stored one — keeping the stored licensor")
            return (stored, false)
        }
        Log.info(#file, "Refreshed Adobe licensor before activation")
        return (fetched, true)
    }
}
