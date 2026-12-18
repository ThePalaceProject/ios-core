//
//  AudiobookSessionManager+RegistryStops.swift
//  Palace
//
//  The two registry events that end the open audiobook: its book is
//  returned, or its library is signed out or reset.
//
//  Copyright (c) 2026 The Palace Project. All rights reserved.
//

import Combine
import Foundation
import PalaceBookModel
import PalaceLogging

extension AudiobookSessionManager {

    /// Subscriptions for the manager's lifetime; the init stores them.
    func registryStopSubscriptions() -> [AnyCancellable] {
        [subscribeToBookReturn(), subscribeToLibraryReset()]
    }

    /// Tear the player down when the CURRENTLY-PLAYING book is returned
    /// (or otherwise removed → `.unregistered`). The return flow
    /// (`BookReturnService`) deletes local content + purges caches but cannot
    /// reach this in-memory session; without this, a returned audiobook keeps
    /// playing from the already-loaded tracks (open file handles survive the
    /// file deletion) until a new book is opened. A sign-out or library reset
    /// sends no per-book state; `subscribeToLibraryReset` covers it.
    private func subscribeToBookReturn() -> AnyCancellable {
        bookRegistry.bookStatePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] identifier, state in
                self?.handleRegistryStateChange(identifier: identifier, state: state)
            }
    }

    /// Tear the player down when the library the open book belongs to is
    /// signed out or reset. A reset removes that library's books without a
    /// per-book state, so the Return subscription does not see it.
    private func subscribeToLibraryReset() -> AnyCancellable {
        bookRegistry.accountResetPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] accountID in
                self?.handleLibraryReset(accountID)
            }
    }

    private func handleRegistryStateChange(identifier: String, state: TPPBookState) {
        guard Self.shouldStopPlaybackOnRegistryChange(
            state: state,
            changedIdentifier: identifier,
            currentBookIdentifier: currentBook?.identifier
        ) else { return }
        Log.info(#file, "📕 Active book \(identifier) was returned/removed from the registry — stopping playback")
        // persistFinalPosition: false — the book is gone; do not write a stale
        // live position back into a (possibly re-borrowed) registry record.
        Task { await stopPlayback(dismissPhoneUI: true, persistFinalPosition: false) }
    }

    private func handleLibraryReset(_ accountID: String) {
        guard Self.shouldStopPlaybackOnAccountReset(
            resetAccountID: accountID,
            playingAccountID: currentBookAccountID
        ) else { return }
        Log.info(#file, "📕 The library of the open audiobook was signed out or reset — stopping playback")
        // persistFinalPosition: false — that library's records are gone and
        // its credentials with them.
        Task { await stopPlayback(dismissPhoneUI: true, persistFinalPosition: false) }
    }
}
