//
//  AudiobookSessionManager+RemotePosition.swift
//  Palace
//
//  When the listening position goes to the server outside the periodic post:
//  pause, chapter end, background, close and loan return. Split out of
//  AudiobookSessionManager.swift to keep that file under its size cap.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import PalaceAudiobookToolkit

extension AudiobookSessionManager {

    /// Force-persists the current playback position IF a session is active.
    /// Called from the background / terminate observers wired in
    /// `subscribeToAppLifecyclePositionPersistence`. Best-effort and
    /// non-destructive: when no session is bound it is a pure no-op, so a
    /// background/terminate during a cold launch (nothing playing) never
    /// writes a stale position.
    func persistActivePositionForLifecycleEvent() {
        guard Self.shouldPersistLifecyclePosition(
            hasManager: manager != nil,
            hasBook: currentBook != nil,
            hasModel: playbackModel != nil
        ) else { return }
        // `persistLocation()` force-saves the model's current location,
        // bypassing the autosave suppression window — identical to the path
        // the deleted toolkit keeper invoked on background/terminate. The
        // server then gets it now rather than at the next 60 s post.
        Self.persistAndPostLifecyclePosition(
            logic: Self.positionLogic(manager?.bookmarkDelegate, bookId: currentBook?.identifier)
        ) {
            playbackModel?.persistLocation()
        }
    }

    /// After a pause or a chapter end, sends the position the toolkit just
    /// saved instead of waiting for the next periodic post.
    func postRemotePositionIfSettled(after managerState: AudiobookManagerState, bookId: String) {
        guard Self.postsRemotePositionNow(after: managerState) else { return }
        Self.postRemotePositionNow(logic: Self.positionLogic(manager?.bookmarkDelegate, bookId: bookId))
    }

    /// Cancels any pending throttled remote
    /// listening-position write for `bookId` by routing to the live bookmark
    /// delegate (`AudiobookBookmarkBusinessLogic`) that owns the
    /// `RemotePositionWriter`. Only cancels when `bookId` is the active
    /// session's book (a queued write can only exist for the book whose
    /// delegate is currently bound); a no-op otherwise. Used by the
    /// `BookReturnService` return path (via the `AudiobookSessionManaging`
    /// protocol on `AppContainer.audiobookSession`); `stopPlayback` goes
    /// through `settleRemotePosition`.
    @MainActor
    func cancelPendingRemotePositionWrite(forBookId bookId: String) async {
        await Self.positionLogic(manager?.bookmarkDelegate, bookId: bookId)?.cancelPendingRemotePositionWrite()
    }

    /// The bookmark logic that owns the remote position writer, when it is
    /// bound to `bookId`. A queued write can exist only for that book.
    static func positionLogic(_ delegate: AudiobookBookmarkDelegate?, bookId: String?) -> AudiobookBookmarkBusinessLogic? {
        guard let logic = delegate as? AudiobookBookmarkBusinessLogic,
              let bookId, logic.book.identifier == bookId else {
            return nil
        }
        return logic
    }

    /// What stopping playback does to the remote listening position.
    ///
    /// - Keeping the final position (a close): run `saveFinalPosition`, then
    ///   post the queued position now instead of when the writer's throttle
    ///   window ends (PP-5595). The returned Task keeps the logic and its
    ///   writer alive past teardown; the post runs in a background task.
    /// - Not keeping it (a return): cancel the queued write first, so a stale
    ///   snapshot cannot flush after teardown and resurrect an old server
    ///   position (3.2.3 Cause 2). `saveFinalPosition` does not run.
    @discardableResult
    static func settleRemotePosition(
        logic: AudiobookBookmarkBusinessLogic?,
        persistFinalPosition: Bool,
        saveFinalPosition: () -> Void
    ) async -> Task<Void, Never>? {
        guard persistFinalPosition else {
            await logic?.cancelPendingRemotePositionWrite()
            return nil
        }
        saveFinalPosition()
        guard let logic else { return nil }
        return Task { await logic.flushPendingRemotePositionWrite() }
    }

    /// Manager states after which the listening position goes to the server
    /// at once: a pause and a chapter end. The toolkit saves the position
    /// before it publishes either state.
    static func postsRemotePositionNow(after managerState: AudiobookManagerState) -> Bool {
        switch managerState {
        case .playbackStopped, .playbackCompleted:
            return true
        default:
            return false
        }
    }

    /// Sends the book's newest listening position now instead of at the next
    /// periodic post. The returned Task keeps the logic and its writer alive;
    /// the post runs in a background task.
    @discardableResult
    static func postRemotePositionNow(logic: AudiobookBookmarkBusinessLogic?) -> Task<Void, Never>? {
        guard let logic else { return nil }
        return Task { await logic.flushPendingRemotePositionWrite() }
    }

    /// Entering the background: save the live position, then send it now.
    @discardableResult
    static func persistAndPostLifecyclePosition(
        logic: AudiobookBookmarkBusinessLogic?,
        persist: () -> Void
    ) -> Task<Void, Never>? {
        persist()
        return postRemotePositionNow(logic: logic)
    }
}
