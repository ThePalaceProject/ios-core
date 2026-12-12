//
//  QAStateLogFilter.swift
//  Palace
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import Foundation

/// Removes credential-shaped text from log lines before they leave the phone
/// in the QA state export. The persisted log already redacts URL query values
/// (`LogRedaction`); this also covers values a line names or shows by shape:
/// authorization and cookie headers, bearer tokens, JWTs, e-mail addresses,
/// device identifiers, card and barcode digit runs, and `key=value` or
/// `key: value` pairs whose key names a credential.
enum QAStateLogFilter {
    static let redacted = "[redacted]"

    private struct Rule {
        let regex: NSRegularExpression
        let template: String
    }

    private static let credentialKeys = [
        "pin", "pins", "password", "passcode", "pwd", "pass", "barcode", "card", "cardnumber", "card_number",
        "token", "access_token", "refresh_token", "id_token", "client_token", "clienttoken", "auth",
        "authorization_identifier", "authorizationidentifier", "patron", "patronid", "patron_id",
        "username", "user", "email", "mail", "secret", "apikey", "api_key", "signature", "sig",
        "session", "sessionid", "session_id", "deviceid", "device_id", "udid", "serial", "serialnumber",
        "serial_number", "ecid", "imei", "licensor"
    ]

    private static let patterns: [(String, String)] = [
        (#"(?i)\b((?:proxy-)?authorization["']?\s*[:=]\s*["']?)(?:(?:bearer|basic|digest|token|negotiate)\s+)?[^\s"',;]+"#, "$1" + redacted),
        (#"(?im)\b((?:set-)?cookie["']?\s*:\s*)[^\r\n]+"#, "$1" + redacted),
        (#"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{8,}"#, "$1 " + redacted),
        (#"\beyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]*"#, redacted),
        (#"(?i)(?<![\w-])("# + credentialKeys.joined(separator: "|") + #")(["']?\s*[:=]\s*["']?)[^\s"',;&)\]}]+"#, "$1$2" + redacted),
        (#"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, redacted),
        (#"(?i)(?<![0-9a-z])[0-9a-f]{8}-?[0-9a-f]{16}(?![0-9a-z])"#, redacted),
        (#"(?i)(?<![0-9a-z])[0-9a-f]{40}(?![0-9a-z])"#, redacted),
        (#"(?<!\w)(?:\d{4}(?:[ -]\d{4}){2,3}(?:[ -]\d{1,4})?|\d{4}[ -]\d{6}[ -]\d{4,5}|\d[ -]\d{4}[ -]\d{5}[ -]\d{4}|\d{5}[ -]\d{5}[ -]\d{4})(?!\w)"#, redacted),
        (#"(?<!\w)\d{12,19}(?!\w)"#, redacted)
    ]

    /// nil when a pattern does not compile; the caller then leaves the log out.
    private static let rules: [Rule]? = {
        let compiled = patterns.compactMap { pattern, template in
            (try? NSRegularExpression(pattern: pattern)).map { Rule(regex: $0, template: template) }
        }
        return compiled.count == patterns.count ? compiled : nil
    }()

    /// The text with every match replaced, or nil when the filter is unavailable.
    static func filter(_ text: String) -> String? {
        guard let rules else { return nil }
        return rules.reduce(text) { text, rule in
            rule.regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                                withTemplate: rule.template)
        }
    }
}
