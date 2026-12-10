import Foundation

/// Removes query values from what a log line or error report carries. A query
/// can hold tokens and identifiers (the FCM push token, signed download URLs),
/// so every value is replaced and only the parameter names are kept. A URL can
/// arrive as text, inside a request or response, in an error's failing-URL key
/// or in a description, so the redaction works on text and on those objects.
// PUBLIC_INTENT: the app target redacts reports and request strings with it.
public enum LogRedaction {
    /// A literal pattern, so it compiles; every redaction test exercises it.
    private static let queryValue = try? NSRegularExpression(pattern: "(?<=[?&])([^=&#\\s\"'<>?]+)=[^&#\\s\"'<>]*")

    // PUBLIC_INTENT: called by the app target (loggableString, report building).
    public static func redact(_ text: String) -> String {
        guard let regex = queryValue else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1=REDACTED")
    }

    /// A copy of `value` safe to report: URLs and responses become redacted
    /// text, errors keep domain and code with a redacted `userInfo`, and
    /// collections are redacted element by element.
    // PUBLIC_INTENT: called by the app target on report metadata values.
    public static func redact(_ value: Any) -> Any {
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
            let redacted = redact(error as NSError)
            // A Swift error bridged to NSError keeps only domain and code; its
            // own description is the cause, so it travels as text.
            guard !(type(of: value) is NSError.Type) else { return redacted }
            var userInfo = redacted.userInfo
            userInfo["errorDescription"] = redact(String(describing: error))
            return NSError(domain: redacted.domain, code: redacted.code, userInfo: userInfo)
        default:
            return value
        }
    }

    // PUBLIC_INTENT: called by the app target on reports before Crashlytics.
    public static func redact(_ error: NSError) -> NSError {
        var userInfo = error.userInfo.mapValues { redact($0) }
        if userInfo[NSLocalizedDescriptionKey] == nil {
            userInfo[NSLocalizedDescriptionKey] = redact(error.localizedDescription)
        }
        return NSError(domain: error.domain, code: error.code, userInfo: userInfo)
    }
}
