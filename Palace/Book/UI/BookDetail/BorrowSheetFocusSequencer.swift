//
//  BorrowSheetFocusSequencer.swift
//  Palace
//
//  Decides where VoiceOver focus goes in the book half sheet. A sheet opened
//  for a borrow lets the borrow and download status be spoken first, then
//  moves focus to Read or Listen. Any other sheet focuses the book title.
//

import Foundation

/// The half-sheet elements VoiceOver focus can be moved to.
enum BorrowSheetFocusTarget: Equatable {
    case title
    case primaryAction
}

/// Pure state machine for the half sheet's VoiceOver focus. The view feeds it
/// events and performs the effect it returns; it holds no timers of its own.
struct BorrowSheetFocusSequencer: Equatable {

    enum Phase: Equatable {
        /// The sheet has not appeared yet.
        case notShown
        /// The sheet is up and the book cannot be opened yet.
        case waitingForBook
        /// Read or Listen is shown; waiting for status announcements to end.
        case waitingForAnnouncements
        /// Focus was placed, or the sheet needs no focus move.
        case finished
    }

    enum Event: Equatable {
        case appeared(isWaitingForBook: Bool)
        /// The sheet now shows Read, Listen or a streaming Read button.
        case primaryActionShown
        /// The announcement queue is empty and the last one has finished.
        case announcementsSettled
    }

    enum Effect: Equatable {
        case none
        case focus(BorrowSheetFocusTarget)
        /// Ask the announcement center to report back with `.announcementsSettled`.
        case awaitAnnouncements
    }

    private(set) var phase: Phase = .notShown

    mutating func handle(_ event: Event) -> Effect {
        switch (phase, event) {
        case (.notShown, .appeared(let isWaitingForBook)):
            if isWaitingForBook {
                phase = .waitingForBook
                return .none
            }
            phase = .finished
            return .focus(.title)
        case (.waitingForBook, .primaryActionShown):
            phase = .waitingForAnnouncements
            return .awaitAnnouncements
        case (.waitingForAnnouncements, .announcementsSettled):
            phase = .finished
            return .focus(.primaryAction)
        case (.notShown, .primaryActionShown),
             (.notShown, .announcementsSettled),
             (.waitingForBook, .appeared),
             (.waitingForBook, .announcementsSettled),
             (.waitingForAnnouncements, .appeared),
             (.waitingForAnnouncements, .primaryActionShown),
             (.finished, _):
            return .none
        }
    }

    /// True while the patron is still waiting to be able to open the book:
    /// a borrow or download is running, or the loan still needs its download.
    static func isWaitingForBook(buttonState: BookButtonState, progressCue: HalfSheetProgressCue) -> Bool {
        if progressCue != .idle {
            return true
        }
        switch buttonState {
        case .canBorrow, .downloadNeeded, .downloadInProgress:
            return true
        case .canHold, .holding, .holdingFrontOfQueue, .downloadSuccessful, .used,
             .returning, .managingHold, .downloadFailed, .unsupported:
            return false
        }
    }

    /// The button that opens the book, which takes focus once it is ready.
    static func isPrimaryAction(_ type: BookButtonType) -> Bool {
        switch type {
        case .read, .listen, .readStreaming:
            return true
        case .get, .reserve, .download, .return, .remove, .cancel, .sample,
             .audiobookSample, .retry, .close, .cancelHold, .manageHold, .returning:
            return false
        }
    }
}
