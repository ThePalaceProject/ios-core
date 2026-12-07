//
//  VoiceOverSpeech.swift
//  PalaceUITests
//
//  Drives VoiceOver through XCUIVoiceOverService and returns what it speaks.
//  The service ships with the Xcode 27 SDK and runs on iOS 27 or later; on an
//  older SDK or runtime every call throws XCTSkip, so speech tests report
//  skipped instead of passing. See docs/Testing/accessibility-audit-coverage.md.
//

import XCTest

/// What VoiceOver said on each move, in order, for failure messages.
struct SpeechTranscript: CustomStringConvertible {
    private(set) var utterances: [String] = []

    mutating func append(_ utterance: String) { utterances.append(utterance) }

    var description: String {
        utterances.enumerated().map { "\($0.offset): \($0.element)" }.joined(separator: "\n")
    }
}

struct VoiceOverStillOn: Error, CustomStringConvertible {
    var description: String { "VoiceOver is still on after disable()" }
}

@MainActor
struct VoiceOverSpeech {

    /// Thrown by every call when this build or runtime has no VoiceOver service.
    static func unavailable() -> XCTSkip {
        XCTSkip("VoiceOver speech tests need the Xcode 27 SDK and an iOS 27 or later simulator")
    }

    /// Throws XCTSkip unless the VoiceOver service can run here.
    static func requireService() throws {
        #if compiler(>=6.4)
        guard #available(iOS 27.0, *) else { throw unavailable() }
        #else
        throw unavailable()
        #endif
    }

    private(set) var transcript = SpeechTranscript()

    func enable() throws {
        #if compiler(>=6.4)
        guard #available(iOS 27.0, *) else { throw Self.unavailable() }
        try XCUIDevice.shared.voiceOverService.enable()
        #else
        throw Self.unavailable()
        #endif
    }

    /// Turns VoiceOver off. Safe to call when it is already off. Throws when it
    /// stays on, because the next test on this simulator would run with it on.
    func disable() throws {
        #if compiler(>=6.4)
        guard #available(iOS 27.0, *) else { return }
        let service = XCUIDevice.shared.voiceOverService
        if service.isEnabled { try service.disable() }
        if service.isEnabled { throw VoiceOverStillOn() }
        #endif
    }

    /// What VoiceOver says for the element it is on now.
    mutating func current() throws -> String {
        #if compiler(>=6.4)
        guard #available(iOS 27.0, *) else { throw Self.unavailable() }
        let utterance = try XCUIDevice.shared.voiceOverService.currentSpeech().utterance
        transcript.append("[current] \(utterance)")
        return utterance
        #else
        throw Self.unavailable()
        #endif
    }

    mutating func next() throws -> String {
        #if compiler(>=6.4)
        guard #available(iOS 27.0, *) else { throw Self.unavailable() }
        let utterance = try XCUIDevice.shared.voiceOverService.moveForward().utterance
        transcript.append(utterance)
        return utterance
        #else
        throw Self.unavailable()
        #endif
    }

    mutating func previous() throws -> String {
        #if compiler(>=6.4)
        guard #available(iOS 27.0, *) else { throw Self.unavailable() }
        let utterance = try XCUIDevice.shared.voiceOverService.moveBackward().utterance
        transcript.append("[back] \(utterance)")
        return utterance
        #else
        throw Self.unavailable()
        #endif
    }

    /// Swipes forward until an utterance matches, at most `maxSteps` times.
    /// Returns the matching utterance, or nil when the cap is reached or focus
    /// stops moving (VoiceOver repeats the last element at the end of a screen).
    mutating func moveForward(until matches: (String) -> Bool, maxSteps: Int) throws -> String? {
        var previous: String?
        var repeats = 0
        for _ in 0..<maxSteps {
            let utterance = try next()
            if matches(utterance) { return utterance }
            repeats = utterance == previous ? repeats + 1 : 0
            if repeats >= 2 { return nil }
            previous = utterance
        }
        return nil
    }
}
