//
//  OutcomeEventRecorderSpy.swift
//  PalaceTests
//
//  Records non-error outcome events so tests can assert that an expected
//  outcome left the error channel and is still recorded.
//

import Foundation
@testable import Palace

final class OutcomeEventRecorderSpy: OutcomeEventRecording, @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [OutcomeEvent] = []

    var events: [OutcomeEvent] { lock.withLock { _events } }

    func events(named name: String) -> [OutcomeEvent] {
        events.filter { $0.name == name }
    }

    func record(_ event: OutcomeEvent) {
        lock.withLock { _events.append(event) }
    }
}
