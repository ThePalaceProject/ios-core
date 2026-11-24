//
//  OutcomeEventRecorder.swift
//  Palace
//
//  Non-error telemetry for expected outcomes: a success, a designed deferral,
//  a sign-in the server refused for wrong credentials. Each event stays
//  countable as its own Firebase Analytics event and leaves a Crashlytics log
//  line on the next report, but it is not a Crashlytics non-fatal error.
//

import Foundation
import FirebaseAnalytics

/// One expected outcome. `name` is the Analytics event name (snake_case,
/// at most 40 characters); `parameters` are flat strings.
struct OutcomeEvent: Equatable, Sendable {
    let name: String
    let parameters: [String: String]
}

/// Records expected outcomes outside the error channel.
protocol OutcomeEventRecording: Sendable {
    func record(_ event: OutcomeEvent)
}

/// Production recorder: an Analytics event plus a Crashlytics log line.
struct FirebaseOutcomeEventRecorder: OutcomeEventRecording {

    /// Analytics drops parameter values longer than 100 characters and
    /// events with more than 25 parameters.
    static let maxParameterValueLength = 100
    static let maxParameterCount = 25

    func record(_ event: OutcomeEvent) {
        let parameters = Self.analyticsParameters(event.parameters)
        Analytics.logEvent(event.name, parameters: parameters.isEmpty ? nil : parameters)
        FirebaseManager.shared.logBreadcrumb(Self.breadcrumb(for: event))
    }

    static func analyticsParameters(_ parameters: [String: String]) -> [String: Any] {
        var result: [String: Any] = [:]
        for key in parameters.keys.sorted().prefix(maxParameterCount) {
            result[key] = String((parameters[key] ?? "").prefix(maxParameterValueLength))
        }
        return result
    }

    static func breadcrumb(for event: OutcomeEvent) -> String {
        let fields = event.parameters.keys.sorted()
            .map { "\($0)=\(event.parameters[$0] ?? "")" }
            .joined(separator: " ")
        return "[outcome] \(event.name) \(fields)"
    }
}
