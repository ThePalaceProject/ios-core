//
//  URLRequest+NYPL.swift
//  The Palace Project
//
//  Created by Ettore Pasquini on 4/8/20.
//  Copyright © 2020 NYPL Labs. All rights reserved.
//

import Foundation

extension URLRequest {

    /// Query items whose value identifies the device or the patron. The FCM
    /// push-token exists check sends `device_token` in the query.
    static let redactedQueryItemNames: Set<String> = ["device_token"]

    /// Since a request can include sensitive data such as access tokens, etc,
    /// this computed variable includes a "safe" set of data that we can log.
    var loggableString: String {
        let methodAndURL = "\(httpMethod ?? "") \(url.map(Self.loggableURLString) ?? "")"
        let headers = allHTTPHeaderFields?.filter {
            $0.key.lowercased() != "authorization"
        } ?? [:]

        return "\(methodAndURL)\n  headers: \(headers)"
    }

    private static func loggableURLString(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems,
              items.contains(where: { redactedQueryItemNames.contains($0.name) }) else {
            return url.absoluteString
        }
        components.queryItems = items.map {
            redactedQueryItemNames.contains($0.name) ? URLQueryItem(name: $0.name, value: "REDACTED") : $0
        }
        return components.url?.absoluteString ?? url.absoluteString
    }
}

@objc extension NSURLRequest {
    var loggableString: String {
        return (self as URLRequest).loggableString
    }
}

extension URLRequest {
    var isTokenAuthorized: Bool {
        self.allHTTPHeaderFields?["Authorization"]?.hasPrefix("Bearer") ?? false
    }
}
