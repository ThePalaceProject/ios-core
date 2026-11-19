//
//  URLRequest+Extensions.swift
//  Palace
//
//  Created by Maurice Carrier on 1/11/24.
//  Copyright © 2024 The Palace Project. All rights reserved.
//

import Foundation

extension URLRequest {
    init(url: URL, applyingCustomUserAgent: Bool) {
        self.init(url: url)
        // Disable optimistic HTTP/3 on all Palace requests. Some library
        // servers advertise h3 but have broken QUIC — iOS retries twice
        // (~260ms wasted) before falling back to h2. The session still
        // upgrades to h3 via Alt-Svc after the first successful h2 response.
        self.assumesHTTP3Capable = false

        if applyingCustomUserAgent {
            self.applyCustomUserAgent()
        }
    }

    /// Creates a request with HTTP/3 optimistic attempts disabled.
    static func withoutHTTP3Assumption(url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.assumesHTTP3Capable = false
        return request
    }

    /// Adds `identity`'s token after any User-Agent already set; a request
    /// that already carries it is left as is, so stamping twice is harmless.
    @discardableResult mutating func applyCustomUserAgent(_ identity: ClientIdentity = .app) -> URLRequest {
        assumesHTTP3Capable = false
        setValue(identity.userAgentHeader(appendingTo: value(forHTTPHeaderField: "User-Agent")),
                 forHTTPHeaderField: "User-Agent")
        return self
    }
}
