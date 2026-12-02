//
//  WebsiteDataClearing.swift
//  Palace
//
//  The full account reset's web-data wipe. Injected so tests do not wait on
//  the shared WebKit data store, whose callback can stall under load.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import Foundation
import WebKit

protocol WebsiteDataClearing: Sendable {
    /// Removes every website data type, of any age, from the app's web data
    /// store. Calls `completion` once, after the removal has finished.
    @MainActor func removeAllWebsiteData(completion: @escaping @Sendable () -> Void)
}

struct WebKitWebsiteDataClearer: WebsiteDataClearing {
    @MainActor func removeAllWebsiteData(completion: @escaping @Sendable () -> Void) {
        WKWebsiteDataStore.default().removeData(
            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
            modifiedSince: Date(timeIntervalSince1970: 0)
        ) {
            completion()
        }
    }
}
