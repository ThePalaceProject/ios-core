//
//  BorrowSheetFocusSequencerTests.swift
//  PalaceTests
//
//  Every phase × event cell of the half sheet's VoiceOver focus sequencer.
//

import XCTest
@testable import Palace

final class BorrowSheetFocusSequencerTests: XCTestCase {

    private typealias Sequencer = BorrowSheetFocusSequencer

    /// Drives a fresh sequencer to `phase` through its real events.
    private func sequencer(in phase: Sequencer.Phase) -> Sequencer {
        var sequencer = Sequencer()
        switch phase {
        case .notShown:
            break
        case .waitingForBook:
            _ = sequencer.handle(.appeared(isWaitingForBook: true))
        case .waitingForAnnouncements:
            _ = sequencer.handle(.appeared(isWaitingForBook: true))
            _ = sequencer.handle(.primaryActionShown)
        case .finished:
            _ = sequencer.handle(.appeared(isWaitingForBook: false))
        }
        XCTAssertEqual(sequencer.phase, phase, "setup did not reach \(phase)")
        return sequencer
    }

    private func assertCell(
        _ phase: Sequencer.Phase,
        _ event: Sequencer.Event,
        effect: Sequencer.Effect,
        next: Sequencer.Phase,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        var sequencer = sequencer(in: phase)
        let actual = sequencer.handle(event)
        XCTAssertEqual(actual, effect, "\(phase) + \(event)", file: file, line: line)
        XCTAssertEqual(sequencer.phase, next, "\(phase) + \(event)", file: file, line: line)
    }

    // MARK: - The borrow path

    /// A sheet opened for a borrow does not grab focus for the title, so the
    /// status announcements are not talked over.
    func testAppeared_WhileWaitingForBook_DoesNotMoveFocus() {
        assertCell(.notShown, .appeared(isWaitingForBook: true), effect: .none, next: .waitingForBook)
    }

    /// Any other sheet (return, hold, a book already open-able) focuses the title as before.
    func testAppeared_NotWaiting_FocusesTitle() {
        assertCell(.notShown, .appeared(isWaitingForBook: false), effect: .focus(.title), next: .finished)
    }

    /// Read or Listen appearing asks to wait for the announcements first.
    func testPrimaryActionShown_WhileWaitingForBook_WaitsForAnnouncements() {
        assertCell(.waitingForBook, .primaryActionShown, effect: .awaitAnnouncements, next: .waitingForAnnouncements)
    }

    /// Once the announcements end, focus lands on Read or Listen.
    func testAnnouncementsSettled_AfterPrimaryShown_FocusesPrimaryAction() {
        assertCell(.waitingForAnnouncements, .announcementsSettled, effect: .focus(.primaryAction), next: .finished)
    }

    func testFullBorrowSequence_SpeaksThenFocusesPrimaryActionOnce() {
        var sequencer = Sequencer()
        let effects = [
            sequencer.handle(.appeared(isWaitingForBook: true)),
            sequencer.handle(.primaryActionShown),
            sequencer.handle(.primaryActionShown),
            sequencer.handle(.announcementsSettled),
            sequencer.handle(.announcementsSettled)
        ]
        XCTAssertEqual(effects, [.none, .awaitAnnouncements, .none, .focus(.primaryAction), .none])
    }

    // MARK: - Cells with no effect

    func testNotShown_IgnoresPrimaryActionAndSettle() {
        assertCell(.notShown, .primaryActionShown, effect: .none, next: .notShown)
        assertCell(.notShown, .announcementsSettled, effect: .none, next: .notShown)
    }

    /// A settle report before Read or Listen exists must not move focus.
    func testWaitingForBook_IgnoresRepeatAppearAndEarlySettle() {
        assertCell(.waitingForBook, .appeared(isWaitingForBook: false), effect: .none, next: .waitingForBook)
        assertCell(.waitingForBook, .appeared(isWaitingForBook: true), effect: .none, next: .waitingForBook)
        assertCell(.waitingForBook, .announcementsSettled, effect: .none, next: .waitingForBook)
    }

    func testWaitingForAnnouncements_IgnoresRepeatAppearAndPrimaryShown() {
        assertCell(.waitingForAnnouncements, .appeared(isWaitingForBook: false), effect: .none, next: .waitingForAnnouncements)
        assertCell(.waitingForAnnouncements, .appeared(isWaitingForBook: true), effect: .none, next: .waitingForAnnouncements)
        assertCell(.waitingForAnnouncements, .primaryActionShown, effect: .none, next: .waitingForAnnouncements)
    }

    /// Focus is placed at most once per sheet.
    func testFinished_IgnoresEveryEvent() {
        assertCell(.finished, .appeared(isWaitingForBook: true), effect: .none, next: .finished)
        assertCell(.finished, .appeared(isWaitingForBook: false), effect: .none, next: .finished)
        assertCell(.finished, .primaryActionShown, effect: .none, next: .finished)
        assertCell(.finished, .announcementsSettled, effect: .none, next: .finished)
    }

    // MARK: - Inputs

    func testIsWaitingForBook_ByButtonStateWithNoProgress() {
        let waiting: Set<String> = ["canBorrow", "downloadNeeded", "downloadInProgress"]
        for state in BookButtonState.allCases {
            XCTAssertEqual(
                Sequencer.isWaitingForBook(buttonState: state, progressCue: .idle),
                waiting.contains("\(state)"),
                "\(state)"
            )
        }
    }

    /// A running borrow or download means waiting, whatever the button shows.
    func testIsWaitingForBook_ProgressCueShowing_IsWaiting() {
        XCTAssertTrue(Sequencer.isWaitingForBook(buttonState: .downloadSuccessful, progressCue: .downloading))
        XCTAssertTrue(Sequencer.isWaitingForBook(buttonState: .downloadSuccessful, progressCue: .borrowing))
    }

    func testIsPrimaryAction_OnlyButtonsThatOpenTheBook() {
        let all: [BookButtonType] = [.get, .reserve, .download, .read, .listen, .retry, .cancel, .close,
                                     .sample, .audiobookSample, .remove, .cancelHold, .manageHold,
                                     .return, .returning, .readStreaming]
        XCTAssertEqual(all.filter(Sequencer.isPrimaryAction), [.read, .listen, .readStreaming])
    }
}
