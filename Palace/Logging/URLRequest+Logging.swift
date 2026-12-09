//
//  URLRequest+NYPL.swift
//  The Palace Project
//
//  Created by Ettore Pasquini on 4/8/20.
//  Copyright © 2020 NYPL Labs. All rights reserved.
//

import Foundation

extension URLRequest {

    /// Since a request can include sensitive data such as access tokens, etc,
    /// this computed variable includes a "safe" set of data that we can log.
    var loggableString: String {
        let methodAndURL = "\(httpMethod ?? "") \(url.map { LogRedaction.redact($0.absoluteString) } ?? "")"
        let headers = allHTTPHeaderFields?.filter {
            $0.key.lowercased() != "authorization"
        } ?? [:]

        return "\(methodAndURL)\n  headers: \(headers)"
    }
}

/// Removes query values from what an error report or log line carries. A
/// query can hold tokens and identifiers (the FCM token, signed download
/// URLs), so every value is replaced and only the parameter names are kept.
/// A URL can reach a report inside a request, a response, an error's
/// failing-URL key or a description, so the redaction works on text and on
/// those objects alike.
enum LogRedaction {
    /// A literal pattern, so it compiles; every redaction test exercises it.
    private static let queryValue = try? NSRegularExpression(pattern: "(?<=[?&])([^=&#\\s\"'<>?]+)=[^&#\\s\"'<>]*")

    static func redact(_ text: String) -> String {
        guard let regex = queryValue else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1=REDACTED")
    }

    /// A copy of `value` safe to report: URLs and responses become redacted
    /// text, errors keep domain and code with a redacted `userInfo`, and
    /// collections are redacted element by element.
    static func redact(_ value: Any) -> Any {
        switch value {
        case let text as String:
            return redact(text)
        case let url as URL:
            return redact(url.absoluteString)
        case let response as HTTPURLResponse:
            return "HTTP \(response.statusCode) \(response.url.map { redact($0.absoluteString) } ?? "")"
        case let response as URLResponse:
            return response.url.map { redact($0.absoluteString) } ?? "N/A"
        case let dictionary as [String: Any]:
            return dictionary.mapValues { redact($0) }
        case let array as [Any]:
            return array.map { redact($0) }
        case let error as Error:
            return redact(error as NSError)
        default:
            return value
        }
    }

    static func redact(_ error: NSError) -> NSError {
        NSError(domain: error.domain, code: error.code, userInfo: error.userInfo.mapValues { redact($0) })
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
