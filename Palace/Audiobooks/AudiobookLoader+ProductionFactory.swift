//
//  AudiobookLoader+ProductionFactory.swift
//  Palace
//
//  The loader factory `AudiobookSessionManager` uses in production: each open
//  gets a loader that reads the device's reachability, so a downloaded
//  audiobook opens offline without a token refresh.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import Foundation
import PalaceNetwork

extension AudiobookLoader {
    /// Builds each open's loader with the device's reachability, read at open
    /// time. The argument is `forceRefulfill`.
    static func productionFactory(
        reachabilityProvider: @escaping () -> Reachability
    ) -> @MainActor (Bool) -> AudiobookLoader {
        { forceRefulfill in
            AudiobookLoader(forceRefulfill: forceRefulfill,
                            isConnectedToNetwork: { reachabilityProvider().isConnectedToNetwork() })
        }
    }
}
