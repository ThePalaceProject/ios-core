//
//  VoiceOverSpeechTestCase.swift
//  PalaceUITests
//
//  Base class for tests of what VoiceOver says. A test walks to a screen with
//  VoiceOver off, turns it on, then moves focus and asserts the spoken text.
//  Expected text lives in SpokenText.swift. Without the VoiceOver service
//  (Xcode 26 SDK, or an iOS runtime before 27) setUp throws XCTSkip, so the
//  test is reported skipped and never launches the app.
//

import XCTest

@MainActor
class VoiceOverSpeechTestCase: JourneyTestCase {

    /// Swipes allowed while looking for one element. A screen's elements fit
    /// well inside it; the cap turns a missing element into a failure with the
    /// transcript instead of an endless walk.
    static let defaultMaxSteps = 40

    var speech = VoiceOverSpeech()

    override func setUpWithError() throws {
        try VoiceOverSpeech.requireService()
        try super.setUpWithError()
    }

    override func tearDown() {
        // Also turned off by the teardown block `startVoiceOver` adds; this
        // covers a test that failed between enabling and registering it.
        speech.disable()
        super.tearDown()
    }

    /// Turns VoiceOver on for the screen on display. Teardown blocks run last
    /// in, first out, so VoiceOver is off again before the journey's own
    /// cleanup relaunches the app to sign out.
    func startVoiceOver() throws {
        try speech.enable()
        addTeardownBlock { @MainActor [weak self] in
            guard let self else { return }
            speech.disable()
            // Printed on every run so a QA pass can quote the utterances from the log.
            print("VoiceOver transcript for \(name):\n\(speech.transcript)")
            let transcript = XCTAttachment(string: speech.transcript.description)
            transcript.name = "VoiceOver transcript"
            if let run = testRun, run.failureCount + run.unexpectedExceptionCount > 0 {
                transcript.lifetime = .keepAlways
            }
            add(transcript)
        }
    }

    /// Swipes forward until VoiceOver says `expected` exactly. Fails with the
    /// transcript when the cap is reached first.
    @discardableResult
    func expectSpoken(_ expected: String,
                      maxSteps: Int = defaultMaxSteps,
                      file: StaticString = #filePath,
                      line: UInt = #line) throws -> String? {
        try expectSpoken(where: { $0 == expected }, described: "\"\(expected)\"",
                         maxSteps: maxSteps, file: file, line: line)
    }

    /// Swipes forward until an utterance satisfies `matches`.
    @discardableResult
    func expectSpoken(where matches: (String) -> Bool,
                      described description: String,
                      maxSteps: Int = defaultMaxSteps,
                      file: StaticString = #filePath,
                      line: UInt = #line) throws -> String? {
        let found = try speech.moveForward(until: matches, maxSteps: maxSteps)
        if found == nil {
            XCTFail("VoiceOver did not say \(description) before the end of the screen or \(maxSteps) swipes. Heard:\n\(speech.transcript)",
                    file: file, line: line)
        }
        return found
    }
}
