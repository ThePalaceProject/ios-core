//
//  LCPContentDictionaryCompletion.swift
//  Palace
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import Foundation

/// Delivers a content-dictionary result exactly once. If the load ends
/// without one (its Task was cancelled by a newer load, `cancelPrefetch` or
/// `releaseResources`, or the instance went away), releasing this object
/// delivers a cancellation error, so the caller's wait always ends.
final class LCPContentDictionaryCompletion: @unchecked Sendable {
    // `deliver` is taken under `lock`, so it runs at most once from any thread.
    private let lock = NSLock()
    private var deliver: (@Sendable (NSDictionary?, NSError?) -> Void)?

    init(_ deliver: @escaping @Sendable (NSDictionary?, NSError?) -> Void) {
        self.deliver = deliver
    }

    func fire(_ json: NSDictionary?, _ error: NSError?) {
        take()?(json, error)
    }

    deinit {
        take()?(nil, Self.cancelledError())
    }

    private func take() -> (@Sendable (NSDictionary?, NSError?) -> Void)? {
        lock.withLock {
            defer { deliver = nil }
            return deliver
        }
    }

    static func cancelledError() -> NSError {
        NSError(domain: "Palace.LCPAudiobooks", code: NSUserCancelledError,
                userInfo: [NSLocalizedDescriptionKey: "LCP content load ended without a result"])
    }
}
