//
//  AudiobookSessionManager+LifecycleDecisions.swift
//  Palace
//
//  Pure decisions the session manager takes on app-lifecycle and registry
//  events. `nonisolated static` over explicit inputs, so they are testable
//  without a live session.
//
//  Copyright (c) 2026 The Palace Project. All rights reserved.
//

import Foundation
import PalaceBookModel

extension AudiobookSessionManager {

    /// Pure guard for `persistActivePositionForLifecycleEvent`: only persist
    /// when there is a fully-bound active session (manager + book + model).
    /// `nonisolated static` so the decision is unit-testable without a live
    /// toolkit session (mirrors `shouldStopPlaybackOnRegistryChange` /
    /// `networkValidationError`).
    nonisolated static func shouldPersistLifecyclePosition(
        hasManager: Bool,
        hasBook: Bool,
        hasModel: Bool
    ) -> Bool {
        hasManager && hasBook && hasModel
    }

    /// Pure decision for `subscribeToBookReturn`: stop only when the book that
    /// changed is the one currently playing AND it has become `.unregistered`
    /// (returned / removed / expired). `nonisolated static` so it is unit-
    /// testable without a live session (mirrors `networkValidationError`).
    nonisolated static func shouldStopPlaybackOnRegistryChange(
        state: TPPBookState,
        changedIdentifier: String,
        currentBookIdentifier: String?
    ) -> Bool {
        state == .unregistered
            && currentBookIdentifier != nil
            && currentBookIdentifier == changedIdentifier
    }

    /// Pure decision for the library-reset subscription: stop when the reset
    /// library is the one the open book belongs to.
    nonisolated static func shouldStopPlaybackOnAccountReset(
        resetAccountID: String,
        playingAccountID: String?
    ) -> Bool {
        playingAccountID != nil && playingAccountID == resetAccountID
    }

    /// The library an open records for its book. A patron open takes the
    /// selected library, the only one the session opens books for. A recovery
    /// re-open of the bound book keeps the library it was opened from, because
    /// playback continues across a library switch.
    nonisolated static func libraryForOpen(
        reopensBoundBook: Bool,
        boundLibrary: String?,
        currentLibrary: String?
    ) -> String? {
        reopensBoundBook ? boundLibrary : currentLibrary
    }
}
