//
//  AudiobookBookmarkBusinessLogic.swift
//  Palace
//
//  Created by Maurice Carrier on 4/12/23.
//  Copyright © 2023 The Palace Project. All rights reserved.
//

import Foundation
import os
import PalaceLogging
import PalaceReadingPosition
import PalaceBookRegistry
@preconcurrency import PalaceAudiobookToolkit
import PalaceBookModel
import PalaceUtilities

// `@unchecked Sendable` invariant: injected dependencies are immutable `let`s,
// and all mutable sync state is accessed only through `onStateQueue` (or, for
// `debounceWorkItem`, on the serial work `queue`).
@objc public class AudiobookBookmarkBusinessLogic: NSObject, @unchecked Sendable {
    public let book: TPPBook
    private let registry: TPPBookRegistryProvider
    /// The library the book was opened from; nil means the selected library at
    /// each write. Local position writes go to its shelf.
    private let accountId: String?
    private let annotationsManager: AnnotationsManager
    private let positionWriter: PositionWriter
    private let queue = DispatchQueue(label: "com.palace.audiobookBookmarkBusinessLogic")
    /// Identifies execution already on `queue` so `onStateQueue` runs inline
    /// instead of a nested `queue.sync` (which would deadlock).
    private let queueKey = DispatchSpecificKey<Void>()
    /// Collapses a burst of bookmark taps into one write. `nil` runs the write
    /// on the work queue with no timer, which is how a test reaches it without
    /// a wall-clock wait; production always takes the default. Optional rather
    /// than a sentinel interval, so there is no boundary to get wrong.
    private let debounceInterval: TimeInterval?
    private var debounceWorkItem: DispatchWorkItem?  // Access only on `queue`

    // MARK: - Write-task handles
    // The most recent `saveListeningPosition` write `Task`. Closing the player
    // waits for it before flushing, and tests join it instead of polling a
    // deadline. Access is confined to `queue`.
    private var lastPositionWriteTask: Task<Void, Never>?
    /// Sibling of the above for `saveBookmark`, whose write also runs in a
    /// detached `Task`. Access is confined to `queue`.
    private var _bookmarkWriteTaskForTesting: Task<Void, Never>?

    // MARK: - Serialized sync state
    // `isSyncing`, `completionHandlersQueue`, and `deletedBookmarkIds` are
    // touched from the UI thread, URLSession completions and the work `queue`.
    // Concurrent mutation corrupted the collections' buffers (Crashlytics
    // abfef568), so all access goes through `onStateQueue`.
    private var isSyncing: Bool = false
    // Boxed so the drained handlers can be captured by the `@Sendable`
    // `DispatchQueue.main.async` closure in `finalizeSync` without crossing a
    // non-Sendable boundary (each element wraps a `([AudioBookmark]) -> Void`).
    private var completionHandlersQueue: [AudioBookmarkListCompletionBox] = []
    private var deletedBookmarkIds = Set<String>()

    @objc convenience init(book: TPPBook) {
        self.init(book: book, positionTrace: nil)
    }

    /// Production entry point that also wires the position trace.
    convenience init(book: TPPBook, positionTrace: AudiobookPositionTraceRecorder?) {
        let container = AppContainer.production()
        self.init(
            book: book,
            positionTrace: positionTrace,
            registry: container.bookRegistry,
            accountsManager: container.accountsManager
        )
    }

    /// The book opens from the selected library. Pinning that library here
    /// keeps its annotations and its local position there
    /// after the patron selects another library while it plays.
    convenience init(
        book: TPPBook,
        positionTrace: AudiobookPositionTraceRecorder?,
        registry: TPPBookRegistryProvider,
        accountsManager: TPPLibraryAccountsProvider,
        debounceInterval: TimeInterval? = 1.0
    ) {
        self.init(
            book: book,
            positionTrace: positionTrace,
            registry: registry,
            accountId: accountsManager.currentAccountId,
            debounceInterval: debounceInterval
        )
    }

    /// Pins the given library for the book's annotations and local position.
    /// The audiobook session passes the library it opened the book from, the
    /// same value it stops on when that library is signed out.
    convenience init(
        book: TPPBook,
        positionTrace: AudiobookPositionTraceRecorder?,
        registry: TPPBookRegistryProvider,
        accountId: String?,
        debounceInterval: TimeInterval? = 1.0
    ) {
        self.init(
            book: book,
            registry: registry,
            annotationsManager: TPPAnnotationsWrapper(accountId: accountId),
            positionWriter: nil,
            positionTrace: positionTrace,
            debounceInterval: debounceInterval,
            accountId: accountId
        )
    }

    init(
        book: TPPBook,
        registry: TPPBookRegistryProvider,
        annotationsManager: AnnotationsManager,
        positionWriter: PositionWriter? = nil,
        positionTrace: AudiobookPositionTraceRecorder? = nil,
        debounceInterval: TimeInterval? = 1.0,
        accountId: String? = nil
    ) {
        self.accountId = accountId
        self.debounceInterval = debounceInterval
        self.positionTrace = positionTrace
        self.book = book
        self.registry = registry
        self.annotationsManager = annotationsManager
        // Default wraps the same `AnnotationsManager` the rest of this class uses.
        self.positionWriter = positionWriter ?? Self.makeRemotePositionWriter(annotations: annotationsManager)
        super.init()
        queue.setSpecific(key: queueKey, value: ())
    }

    /// Seconds between periodic listening-position posts. The local save
    /// keeps the toolkit's 15 s cadence; pause, chapter end, background and
    /// close post at once through `flush`.
    static let remotePositionPostInterval: TimeInterval = 60

    /// The writer that sends this book's listening position to the server.
    static func makeRemotePositionWriter(
        annotations: AnnotationsManager,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) -> RemotePositionWriter {
        RemotePositionWriter(
            network: AudiobookPositionAdapter(annotations: annotations),
            throttle: remotePositionPostInterval,
            clock: clock
        )
    }

    /// Serializes access to the mutable sync state (`isSyncing`,
    /// `completionHandlersQueue`, `deletedBookmarkIds`) through the work `queue`.
    /// Reentrancy-safe: runs inline when already on `queue`, otherwise blocks on
    /// `queue.sync`. Critical sections must stay O(1)/O(n) — never await network
    /// inside `work`.
    @discardableResult
    private func onStateQueue<T>(_ work: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return work()
        } else {
            return queue.sync(execute: work)
        }
    }

    /// Position trace, notified on every local position write (a
    /// successful save leaves no other record).
    ///
    /// A `let` so the `@unchecked Sendable` invariant holds, and held strongly
    /// here because this object lives for the whole session (via
    /// `AudiobookManager.bookmarkDelegate`); held elsewhere, the recorder
    /// deallocated seconds after playback began.
    private let positionTrace: AudiobookPositionTraceRecorder?

    // MARK: - Remote-write cancellation (3.2.3 Cause 2)

    /// Cancels any pending throttled remote listening-position write for this
    /// book so a queued snapshot can't flush AFTER session teardown / return
    /// cleanup and resurrect a stale server position.
    /// Idempotent; a no-op when the writer has nothing queued for this book.
    func cancelPendingRemotePositionWrite() async {
        await positionWriter.cancel(for: book.identifier)
    }

    /// Posts this book's queued listening position now instead of when the
    /// writer's throttle window ends. Called when the player closes.
    /// Waits for the last `saveListeningPosition` write first, so the final
    /// position is queued before the flush. The writer runs the post in a
    /// background task.
    func flushPendingRemotePositionWrite() async {
        let lastWrite = onStateQueue { self.lastPositionWriteTask }
        await lastWrite?.value
        await positionWriter.flush(for: book.identifier)
    }

    // MARK: - Bookmark Management

    public func saveListeningPosition(at position: TrackPosition, completion: ((String?) -> Void)?) {
        let audioBookmark = position.toAudioBookmark()
        audioBookmark.lastSavedTimeStamp = Date().iso8601

        // Save to the local registry before any async work, so a crash or
        // background mid-flight never loses position state.
        guard let tppLocation = audioBookmark.toTPPBookLocation() else {
            // This exit precedes the registry write, so the position is kept
            // neither locally nor on the server. The track and offset identify
            // the reading-order entry that would not encode.
            //
            // Unreachable today: `AudioBookmark.encode(to:)` writes only String
            // and Int, so `JSONEncoder` cannot throw. A Double field would make
            // it reachable, and on the 15-second autosave path.
            Log.error(#file, "Could not encode the listening position for \(self.book.identifier) into a stored location; the position was kept neither locally nor on the server: track=\(position.track.key), index=\(position.track.index), time=\(position.timestamp), offsetMilliseconds=\(audioBookmark.readingOrderItemOffsetMilliseconds?.description ?? "nil")")
            completion?(nil)
            return
        }
        registry.setLocation(tppLocation, forIdentifier: self.book.identifier, account: accountId)
        Log.debug(#file, "💾 Immediately saved position locally: track=\(position.track.key), time=\(position.timestamp)")
        // The LOCAL write is what decides whether the patron keeps
        // their place, so the trace is notified here rather than after the
        // annotation post below (whose failures are a separate defect).
        positionTrace?.noteSave(at: Date())

        // Throttling, queueing and background-task lifetime live in the
        // PositionWriter; this method keeps audiobook-specific conflict resolution.
        let sentTimestamp = audioBookmark.lastSavedTimeStamp ?? ""
        let sentTrackKey = position.track.key
        let sentTrackIndex = position.track.index
        let sentPlaybackTime = position.timestamp

        let snapshot = PositionSnapshot(
            bookID: self.book.identifier,
            format: .audiobook,
            payload: Data(tppLocation.locationString.utf8),
            timestamp: Date(),
            device: AnnotationDevice.currentID()
        )

        // Box the non-Sendable completion and bookmark for the `@Sendable` Task;
        // the bookmark is owned exclusively by that Task from here on.
        let completionBox = StringCompletionBox(completion)
        let audioBookmarkBox = AudioBookmarkBox(audioBookmark)
        // This Task runs off the main actor, and the caller (the toolkit's
        // `@MainActor` AudiobookManager) expects its closure on main, as with
        // every other bookmark-delegate completion here.
        let complete: @Sendable (String?) async -> Void = { serverID in
            await MainActor.run { completionBox.call?(serverID) }
        }

        let writeTask = Task { [weak self] in
            guard let self else { return }
            let audioBookmark = audioBookmarkBox.bookmark
            do {
                guard let serverID = try await self.positionWriter.save(snapshot) else {
                    // Throttled or queued — local position is already saved,
                    // and the writer will flush later. Nothing else to do here.
                    await complete(nil)
                    return
                }

                // Conflict resolution: the timestamp-newer check and the
                // strict-zero isAtBeginning guard keep a valid local position
                // from being overwritten by an older upload result.
                //
                // The tolerance must be 0. `isDate` computes `d1 + delay > d2`,
                // and `lastSavedTimeStamp` has second granularity, so any positive
                // delay makes every same-second pair a tie that discards the
                // just-saved position. Do not change `isDate` itself: its other
                // callers use the delay deliberately as a grace window.
                if let currentLocal = self.registry.location(forIdentifier: self.book.identifier),
                   let currentDict = currentLocal.locationStringDictionary(),
                   let currentBookmark = AudioBookmark.create(locatorData: currentDict) {

                    let currentLocalTimestamp = currentBookmark.lastSavedTimeStamp ?? ""

                    if !currentLocalTimestamp.isEmpty && !sentTimestamp.isEmpty,
                       String.isDate(currentLocalTimestamp, moreRecentThan: sentTimestamp, with: 0) {
                        Log.warn(#file, "⚠️ Race condition detected: Local position is newer. Keeping local.")
                        Log.warn(#file, "  Sent: track=\(sentTrackKey), time=\(sentPlaybackTime), timestamp=\(sentTimestamp)")
                        Log.warn(#file, "  Current local: track=\(currentBookmark.chapter ?? "?"), timestamp=\(currentLocalTimestamp)")
                        await complete(serverID)
                        return
                    }

                    // Strict zero (see AudiobookPositionPolicy.swift): a grace
                    // window would discard real pauses early in chapter 1.
                    let isAtBeginning = BeginningPositionPolicy.isAtBeginning(
                        trackIndex: sentTrackIndex,
                        playbackTime: sentPlaybackTime
                    )
                    if isAtBeginning {
                        if let currentChapter = currentBookmark.chapter,
                           let currentTrackIndex = Int(currentChapter.split(separator: "-").last ?? ""),
                           currentTrackIndex > 0 {
                            Log.warn(#file, "⚠️ Prevented 'beginning' position from overwriting progress!")
                            Log.warn(#file, "  Attempting to save: track 0, time \(sentPlaybackTime)")
                            Log.warn(#file, "  Current position: track \(currentTrackIndex)")
                            await complete(serverID)
                            return
                        }
                    }
                }

                // Commit the server-assigned annotationId to the local
                // registry so subsequent reads carry the server linkage. The
                // position itself was persisted before the post, so this adds
                // no registry save of its own; the id reaches disk
                // with the next save.
                audioBookmark.annotationId = serverID

                self.registry.setLocationDeferringSave(audioBookmark.toTPPBookLocation(), forIdentifier: self.book.identifier, account: self.accountId)
                Log.debug(#file, "☁️ Synced position to server: track=\(sentTrackKey), annotationId=\(audioBookmark.annotationId)")
                await complete(serverID)
            } catch {
                // Deliberately not `.error`: `postReadingPosition` reports a
                // deferred write, a sync-disabled account and a refusal through
                // one content-free error, and the 15-second autosave interval
                // would turn a persisted line per deferral into the "Error posting annotation"
                // volume again. A refusal is persisted with the book and
                // motivation by `TPPAnnotations.postAnnotation`.
                Log.warn(#file, "⚠️ Server sync failed, but local position was already saved: \(error)")
                await complete(nil)
            }
        }
        onStateQueue { self.lastPositionWriteTask = writeTask }
    }

    /// Test-only join seam: awaits the most recent `saveListeningPosition` write
    /// `Task`, including its conflict resolution and completion. No-op if no
    /// write is in flight.
    func _awaitPositionWriteForTesting() async {
        let handle = onStateQueue { self.lastPositionWriteTask }
        await handle?.value
    }

    public func saveBookmark(at position: TrackPosition, completion: ((_ position: TrackPosition?) -> Void)? = nil) {
        // Boxed for the `@Sendable` debounce Task; invoked only on the main queue.
        let completionBox = TrackPositionCompletionBox(completion)
        debounce { [weak self] in
            let writeTask = Task { [weak self] in
                guard let self else { return }
                let location = position.toAudioBookmark()
                // A position restored from the server carries the listening
                // position's annotation ID. A new bookmark has none until its
                // own post succeeds.
                location.annotationId = ""
                var updatedPosition = position

                defer {
                    updatedPosition.lastSavedTimeStamp = location.lastSavedTimeStamp ?? Date().iso8601
                    updatedPosition.annotationId = location.annotationId
                    if let updatedLocation = updatedPosition.toAudioBookmark().toTPPBookLocation() {
                        self.registry.addOrReplaceGenericBookmark(updatedLocation, forIdentifier: self.book.identifier)
                    }
                    // Swift 6 `complete`: snapshot the mutated `var updatedPosition`
                    // to a `let` before the `@Sendable` `DispatchQueue.main.async`
                    // closure so it captures an immutable value, not the captured var.
                    let finalPosition = updatedPosition
                    DispatchQueue.main.async { completionBox.call?(finalPosition) }
                }

                guard let data = location.toData(), let locationString = String(data: data, encoding: .utf8) else {
                    Log.error(#file, "Failed to encode location data for bookmark.")
                    DispatchQueue.main.async { completionBox.call?(nil) }
                    return
                }

                do {
                    if let annotationResponse = try await self.annotationsManager.postAudiobookBookmark(forBook: self.book.identifier, selectorValue: locationString) {
                        location.annotationId = annotationResponse.serverId ?? ""
                        location.lastSavedTimeStamp = annotationResponse.timeStamp ?? ""
                    }
                } catch {
                    // The `defer` above stores the bookmark locally either way.
                    //
                    // Below `.error`, so it does not reach the log a patron
                    // exports: `postAudiobookBookmark` throws one content-free
                    // error whether the server refused the post, the post was
                    // queued for delivery while offline, or sync is off, and a
                    // refusal is already persisted with the book and motivation
                    // by `TPPAnnotations.postAnnotation`. Reporting a queued
                    // write as a failure was the bulk of the "Error posting annotation" volume.
                    Log.warn(#file, "Bookmark post returned no server id for \(self.book.identifier) at \(location.uniqueIdentifier); the bookmark is stored locally and not yet confirmed on the server: \(error)")
                }
            }
            self?.onStateQueue { self?._bookmarkWriteTaskForTesting = writeTask }
        }
    }

    /// Test-only join seam: awaits the most recent `saveBookmark` write `Task`.
    /// Returns false when no write has been scheduled yet, so a caller cannot
    /// mistake "nothing to await" for "the write finished".
    @discardableResult
    func _awaitBookmarkWriteForTesting() async -> Bool {
        guard let handle = onStateQueue({ self._bookmarkWriteTaskForTesting }) else { return false }
        await handle.value
        return true
    }

    public func fetchBookmarks(for tracks: Tracks, toc: [Chapter], completion: @escaping ([TrackPosition]) -> Void) {
        // Boxed for the `@Sendable` closures below; invoked only on the main queue.
        let completionBox = TrackPositionListCompletionBox(completion)
        queue.async { [weak self] in
            guard let self else { return }

            Log.info(#file, "📚 BOOKMARK FETCH START for book: \(self.book.identifier)")

            let localBookmarks: [AudioBookmark] = self.fetchLocalBookmarks()
            Log.info(#file, "📱 LOCAL BOOKMARKS COUNT: \(localBookmarks.count)")

            for (index, bookmark) in localBookmarks.enumerated() {
                Log.info(#file, "📱 Local Bookmark #\(index): version=\(bookmark.version), timestamp=\(bookmark.lastSavedTimeStamp ?? "nil"), annotationId=\(bookmark.annotationId.isEmpty ? "UNSYNCED" : bookmark.annotationId), chapter=\(bookmark.chapter ?? "nil"), readingOrderItem=\(bookmark.readingOrderItem ?? "nil")")
            }

            self.syncBookmarks { syncedBookmarks in
                Log.info(#file, "☁️ SYNCED BOOKMARKS COUNT: \(syncedBookmarks.count)")

                for (index, bookmark) in syncedBookmarks.enumerated() {
                    Log.info(#file, "☁️ Synced Bookmark #\(index): version=\(bookmark.version), timestamp=\(bookmark.lastSavedTimeStamp ?? "nil"), annotationId=\(bookmark.annotationId.isEmpty ? "UNSYNCED" : bookmark.annotationId), chapter=\(bookmark.chapter ?? "nil"), readingOrderItem=\(bookmark.readingOrderItem ?? "nil")")
                }

                let combinedBookmarks = syncedBookmarks.combineAndRemoveDuplicates(with: localBookmarks)
                Log.info(#file, "🔀 COMBINED BOOKMARKS COUNT (after dedup): \(combinedBookmarks.count)")

                let trackPositions = combinedBookmarks.compactMap { TrackPosition(audioBookmark: $0, toc: toc, tracks: tracks) }
                Log.info(#file, "✅ FINAL TRACK POSITIONS COUNT: \(trackPositions.count)")

                if trackPositions.count != combinedBookmarks.count {
                    Log.warn(#file, "⚠️ BOOKMARK CONVERSION ISSUE: \(combinedBookmarks.count - trackPositions.count) bookmarks failed to convert to TrackPosition")
                }

                // See `TrackPositionListBox`.
                let trackPositionsBox = TrackPositionListBox(trackPositions)
                DispatchQueue.main.async {
                    completionBox.call(trackPositionsBox.positions)
                }
            }
        }
    }

    public func deleteBookmark(at position: TrackPosition, completion: ((Bool) -> Void)? = nil) {
        let bookmark = position.toAudioBookmark()
        deleteBookmark(at: bookmark, completion: completion)
    }

    public func deleteBookmark(at bookmark: AudioBookmark, completion: ((Bool) -> Void)? = nil) {
        // Boxed for the `@Sendable` main-queue hops; invoked only on the main queue.
        let completionBox = BoolCompletionBox(completion)
        deleteBookmark(at: bookmark, completion: completionBox)
    }

    private func deleteBookmark(at bookmark: AudioBookmark, completion: BoolCompletionBox) {
        Log.info(#file, "🗑️ DELETE BOOKMARK REQUEST for book: \(self.book.identifier)")
        Log.info(#file, "🗑️ Bookmark Details: version=\(bookmark.version), timestamp=\(bookmark.lastSavedTimeStamp ?? "nil"), annotationId=\(bookmark.annotationId.isEmpty ? "UNSYNCED" : bookmark.annotationId), chapter=\(bookmark.chapter ?? "nil"), readingOrderItem=\(bookmark.readingOrderItem ?? "nil")")

        // Track this bookmark as deleted (prevents it from coming back from server)
        let contentHash = bookmark.uniqueIdentifier
        onStateQueue {
            if !bookmark.annotationId.isEmpty {
                deletedBookmarkIds.insert(bookmark.annotationId)
                Log.info(#file, "🗑️ Tracking deleted annotationId: \(bookmark.annotationId)")
            }
            // Also track by content hash for bookmarks that might have different annotation IDs
            if !contentHash.isEmpty {
                deletedBookmarkIds.insert("content:\(contentHash)")
                Log.info(#file, "🗑️ Tracking deleted by content hash: \(contentHash)")
            }
        }

        // A `let` so the `@Sendable` closures below capture an immutable value.
        let localDeletionSucceeded: Bool
        if let genericLocation = bookmark.toTPPBookLocation() {
            self.registry.deleteGenericBookmark(genericLocation, forIdentifier: self.book.identifier)
            Log.info(#file, "🗑️ ✅ Local bookmark deleted from registry")
            localDeletionSucceeded = true
        } else {
            Log.error(#file, "🗑️ ❌ Failed to convert bookmark to TPPBookLocation for local deletion")
            localDeletionSucceeded = false
        }

        guard !bookmark.isUnsynced else {
            Log.info(#file, "🗑️ Bookmark was unsynced (local only), deletion complete")
            DispatchQueue.main.async { completion.call?(localDeletionSucceeded) }
            return
        }

        Log.info(#file, "🗑️ Attempting server deletion with annotationId: \(bookmark.annotationId)")

        annotationsManager.deleteBookmark(annotationId: bookmark.annotationId) { [weak self] serverSuccess in
            if serverSuccess {
                Log.info(#file, "🗑️ ✅ Server deletion successful for annotationId: \(bookmark.annotationId)")
                DispatchQueue.main.async { completion.call?(localDeletionSucceeded) }
            } else {
                Log.warn(#file, "🗑️ ⚠️ Direct server deletion failed - attempting content-based match")
                self?.deleteBookmarkByContentMatch(bookmark, localDeletionSucceeded: localDeletionSucceeded, completion: completion)
            }
        }
    }

    private func deleteBookmarkByContentMatch(_ bookmark: AudioBookmark, localDeletionSucceeded: Bool, completion: BoolCompletionBox) {
        Log.info(#file, "🔍 CONTENT-BASED DELETE: Fetching server bookmarks to find match")

        // Temporarily remove from deleted tracking to allow fetching
        let tempAnnotationId = bookmark.annotationId
        let tempContentHash = bookmark.uniqueIdentifier
        onStateQueue {
            deletedBookmarkIds.remove(tempAnnotationId)
            if !tempContentHash.isEmpty {
                deletedBookmarkIds.remove("content:\(tempContentHash)")
            }
        }

        fetchServerBookmarks { [weak self] serverBookmarks in
            guard let self = self else {
                DispatchQueue.main.async { completion.call?(localDeletionSucceeded) }
                return
            }

            // Find matching bookmark by content (same position/time)
            if let matchingServerBookmark = serverBookmarks.first(where: { $0.isSimilar(to: bookmark) }) {
                Log.info(#file, "🔍 ✅ Found matching server bookmark by content!")
                Log.info(#file, "🔍 Original annotationId: \(tempAnnotationId)")
                Log.info(#file, "🔍 Server annotationId: \(matchingServerBookmark.annotationId)")

                // Update tracking with correct server annotation ID
                self.onStateQueue { self.deletedBookmarkIds.insert(matchingServerBookmark.annotationId) }

                // Delete using the correct server annotation ID
                self.annotationsManager.deleteBookmark(annotationId: matchingServerBookmark.annotationId) { success in
                    if success {
                        Log.info(#file, "🔍 ✅ Content-matched bookmark deleted from server!")
                    } else {
                        Log.error(#file, "🔍 ❌ Content-matched deletion also failed - blocking bookmark from reappearing anyway")
                    }
                    DispatchQueue.main.async { completion.call?(localDeletionSucceeded) }
                }
            } else {
                Log.warn(#file, "🔍 ⚠️ No matching bookmark found on server - may have already been deleted")
                // Re-add to tracking
                self.onStateQueue {
                    self.deletedBookmarkIds.insert(tempAnnotationId)
                    if !tempContentHash.isEmpty {
                        self.deletedBookmarkIds.insert("content:\(tempContentHash)")
                    }
                }
                DispatchQueue.main.async { completion.call?(localDeletionSucceeded) }
            }
        }
    }

    // MARK: - Sync Logic

    func syncBookmarks(completion: (([AudioBookmark]) -> Void)? = nil) {
        // Boxed for the `@Sendable` Task; only touched on the main queue.
        let completionBox = AudioBookmarkListCompletionBox(completion)
        // Atomically test-and-set `isSyncing`. If a sync is already in flight we
        // enqueue this completion under the same lock that `finalizeSync` drains
        // — without serialization the append raced the drain (CoW corruption).
        let shouldStartSync = onStateQueue { () -> Bool in
            if isSyncing {
                if completionBox.call != nil {
                    completionHandlersQueue.append(completionBox)
                }
                return false
            }
            isSyncing = true
            return true
        }
        guard shouldStartSync else { return }

        Task { [weak self] in
            guard let self else { return }
            // Fetch before uploading, so a stored unsynced copy of a bookmark
            // the server already holds takes the server's ID instead of being
            // posted again.
            let remoteBookmarks = await fetchServerBookmarks()
            await uploadUnsyncedBookmarks(serverBookmarks: remoteBookmarks)

            updateLocalBookmarks(with: remoteBookmarks) { updatedBookmarks in
                self.finalizeSync(with: updatedBookmarks, completion: completionBox)
            }
        }
    }

    private func fetchServerBookmarks() async -> [AudioBookmark] {
        let box: AudioBookmarkListBox = await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            fetchServerBookmarks { bookmarks in
                // A second completion is ignored; a continuation resumes once.
                guard resumed.withLock({ wasResumed in
                    defer { wasResumed = true }
                    return !wasResumed
                }) else { return }
                continuation.resume(returning: AudioBookmarkListBox(bookmarks))
            }
        }
        return box.bookmarks
    }

    private func fetchLocalBookmarks() -> [AudioBookmark] {
        fetchStoredBookmarks().map(\.bookmark)
    }

    private func fetchStoredBookmarks() -> [StoredAudioBookmark] {
        let allBookmarks: [StoredAudioBookmark] = registry.genericBookmarksForIdentifier(book.identifier).compactMap { record -> StoredAudioBookmark? in
            guard let dictionary = record.locationStringDictionary(),
                  let localBookmark = AudioBookmark.create(locatorData: dictionary) else {
                return nil
            }
            return StoredAudioBookmark(record: record, bookmark: localBookmark)
        }

        // Filter out bookmarks that user has deleted (belt and suspenders approach).
        // Snapshot the deleted-id set under the lock so the filter reads a stable
        // copy instead of racing concurrent inserts/removes on the live Set.
        let deletedIds = onStateQueue { deletedBookmarkIds }
        let filteredBookmarks = allBookmarks.filter { stored in
            let bookmark = stored.bookmark
            let isDeletedById = deletedIds.contains(bookmark.annotationId)
            let contentHash = bookmark.uniqueIdentifier
            let isDeletedByContent = !contentHash.isEmpty && deletedIds.contains("content:\(contentHash)")

            if isDeletedById || isDeletedByContent {
                Log.info(#file, "🗑️ Filtering out deleted bookmark from local fetch: \(bookmark.annotationId)")
                return false
            }
            return true
        }

        if filteredBookmarks.count < allBookmarks.count {
            Log.info(#file, "🗑️ Filtered \(allBookmarks.count - filteredBookmarks.count) deleted bookmark(s) from local storage")
        }

        return filteredBookmarks
    }

    private func fetchServerBookmarks(completion: @escaping ([AudioBookmark]) -> Void) {
        Log.info(#file, "☁️ FETCHING SERVER BOOKMARKS for book: \(self.book.identifier)")
        Log.info(#file, "☁️ Annotations URL: \(self.book.annotationsURL?.absoluteString ?? "nil")")

        annotationsManager.getServerBookmarks(forBook: book, atURL: self.book.annotationsURL, motivation: .bookmark) { serverBookmarks in
            Log.info(#file, "☁️ SERVER RESPONSE: Received \(serverBookmarks?.count ?? 0) bookmarks")

            guard let audioBookmarks = serverBookmarks as? [AudioBookmark] else {
                if let bookmarks = serverBookmarks {
                    Log.warn(#file, "☁️ SERVER BOOKMARKS TYPE MISMATCH: Expected [AudioBookmark] but got \(type(of: bookmarks))")
                    Log.warn(#file, "☁️ Bookmark types: \(bookmarks.map { type(of: $0) })")
                } else {
                    Log.info(#file, "☁️ No server bookmarks found (nil response)")
                }
                completion([])
                return
            }

            Log.info(#file, "☁️ Successfully parsed \(audioBookmarks.count) audio bookmarks from server")
            for (index, bookmark) in audioBookmarks.enumerated() {
                Log.info(#file, "☁️ Server Bookmark #\(index): version=\(bookmark.version), timestamp=\(bookmark.lastSavedTimeStamp ?? "nil"), annotationId=\(bookmark.annotationId), chapter=\(bookmark.chapter ?? "nil"), readingOrderItem=\(bookmark.readingOrderItem ?? "nil")")
            }

            completion(audioBookmarks)
        }
    }

    /// Uploads each stored unsynced bookmark.
    ///
    /// Before uploads matched stored records by identity, an upload appended a
    /// synced copy beside the unsynced original. Such an original, at the
    /// position of a synced record by `AudioBookmark.isSimilar`, is that same
    /// bookmark, so it is removed instead of posted again. An unsynced bookmark
    /// with no synced twin is always uploaded, never removed.
    ///
    /// An unsynced bookmark at the position of a bookmark the server holds
    /// takes that annotation's ID instead of being posted: earlier versions
    /// stored fetched bookmarks without their server IDs.
    private func uploadUnsyncedBookmarks(serverBookmarks: [AudioBookmark]) async {
        let syncedOnServer = annotationsManager.syncIsPossibleAndPermitted
            ? serverBookmarks.filter { !$0.isUnsynced }
            : []
        for candidate in fetchStoredBookmarks() where candidate.bookmark.isUnsynced {
            // Re-read each time: an upload earlier in this loop may have synced a
            // record at the same position, or the patron may have deleted this one.
            let current = fetchStoredBookmarks()
            guard current.contains(where: { $0.record.isSameRecord(as: candidate.record) }) else { continue }

            if current.contains(where: { !$0.bookmark.isUnsynced && $0.bookmark.isSimilar(to: candidate.bookmark) }) {
                Log.info(#file, "Removing unsynced copy of an already-synced bookmark: \(candidate.bookmark.uniqueIdentifier)")
                registry.deleteGenericBookmark(identicalTo: candidate.record, forIdentifier: book.identifier)
                continue
            }

            if let serverCopy = syncedOnServer.first(where: { $0.isSimilar(to: candidate.bookmark) }) {
                Log.info(#file, "Unsynced bookmark is already on the server; storing its annotation ID: \(candidate.bookmark.uniqueIdentifier)")
                updateLocalBookmark(candidate, with: AnnotationResponse(serverId: serverCopy.annotationId, timeStamp: nil))
                continue
            }

            do {
                try await uploadBookmark(candidate)
            } catch {
                // Left at `.debug`, the one level `Log` does not forward to the
                // crash reporter. This loop re-posts every stored unsynced
                // bookmark on each sync pass, and a library that does not offer
                // sync leaves them all unsynced, so any higher level lets one
                // patron's bookmarks evict the rolling breadcrumb buffer. A
                // refusal here is persisted with the book and motivation by
                // `TPPAnnotations.postAnnotation`.
                Log.debug(#file, "Failed to save annotation with error: \(error.localizedDescription)")
            }
        }
    }

    private func uploadBookmark(_ stored: StoredAudioBookmark) async throws {
        guard let data = stored.bookmark.toData(),
              let locationString = String(data: data, encoding: .utf8) else { return }

        guard let annotationResponse = try await annotationsManager.postAudiobookBookmark(forBook: self.book.identifier, selectorValue: locationString) else {
            return
        }

        updateLocalBookmark(stored, with: annotationResponse)
    }

    /// Writes the server's annotation ID, and its time when it sent one, into
    /// the stored record, leaving the record's other fields as stored. A
    /// response without an ID is not a sync: the record stays unsynced so the
    /// next sync uploads it again.
    private func updateLocalBookmark(_ stored: StoredAudioBookmark, with annotationResponse: AnnotationResponse) {
        guard let serverId = annotationResponse.serverId, !serverId.isEmpty else {
            Log.warn(#file, "Bookmark upload response carried no annotation ID; keeping the bookmark unsynced")
            return
        }
        guard var fields = stored.record.locationStringDictionary() else { return }
        fields[AudioBookmark.CodingKeys.annotationId.rawValue] = serverId
        if let timeStamp = annotationResponse.timeStamp, !timeStamp.isEmpty {
            fields[AudioBookmark.CodingKeys.timeStamp.rawValue] = timeStamp
        }
        guard JSONSerialization.isValidJSONObject(fields),
              let data = try? JSONSerialization.data(withJSONObject: fields),
              let locationString = String(data: data, encoding: .utf8),
              let updated = TPPBookLocation(locationString: locationString, renderer: stored.record.renderer) else {
            return
        }
        registry.replaceGenericBookmark(stored.record, with: updated, forIdentifier: book.identifier)
    }

    private func updateLocalBookmarks(with remoteBookmarks: [AudioBookmark], completion: @escaping ([AudioBookmark]) -> Void) {
        Log.info(#file, "🔄 UPDATE LOCAL BOOKMARKS: Merging remote bookmarks with local")

        let localBookmarks = fetchLocalBookmarks()
        Log.info(#file, "🔄 Current local bookmarks: \(localBookmarks.count)")

        guard annotationsManager.syncIsPossibleAndPermitted else {
            Log.info(#file, "🔄 Sync not possible or not permitted, returning local bookmarks only")
            completion(localBookmarks)
            return
        }

        // Filter out bookmarks that user has deleted (even if server still returns them).
        // Snapshot under the lock — see `fetchLocalBookmarks`.
        let deletedIds = onStateQueue { deletedBookmarkIds }
        let filteredRemoteBookmarks = remoteBookmarks.filter { remoteBookmark in
            let isDeletedById = deletedIds.contains(remoteBookmark.annotationId)
            let contentHash = remoteBookmark.uniqueIdentifier
            let isDeletedByContent = !contentHash.isEmpty && deletedIds.contains("content:\(contentHash)")

            if isDeletedById || isDeletedByContent {
                Log.info(#file, "🗑️ BLOCKING deleted bookmark from re-appearing: annotationId=\(remoteBookmark.annotationId), timestamp=\(remoteBookmark.lastSavedTimeStamp ?? "nil")")
                return false
            }
            return true
        }

        if filteredRemoteBookmarks.count < remoteBookmarks.count {
            Log.info(#file, "🗑️ Blocked \(remoteBookmarks.count - filteredRemoteBookmarks.count) previously-deleted bookmark(s) from server")
        }

        var updatedLocalBookmarks = localBookmarks

        let newRemoteBookmarks = filteredRemoteBookmarks.filter { remoteBookmark in
            let isSimilar = localBookmarks.contains { $0.isSimilar(to: remoteBookmark) }
            if isSimilar {
                Log.debug(#file, "🔄 Remote bookmark already exists locally: chapter=\(remoteBookmark.chapter ?? "nil"), timestamp=\(remoteBookmark.lastSavedTimeStamp ?? "nil")")
            }
            return !isSimilar
        }

        Log.info(#file, "🔄 NEW REMOTE BOOKMARKS to add locally: \(newRemoteBookmarks.count)")
        for (index, bookmark) in newRemoteBookmarks.enumerated() {
            Log.info(#file, "🔄 New Remote #\(index): version=\(bookmark.version), timestamp=\(bookmark.lastSavedTimeStamp ?? "nil"), annotationId=\(bookmark.annotationId), chapter=\(bookmark.chapter ?? "nil"), readingOrderItem=\(bookmark.readingOrderItem ?? "nil")")
        }

        addNewBookmarksToLocalStore(newRemoteBookmarks)

        updatedLocalBookmarks = fetchLocalBookmarks()
        Log.info(#file, "🔄 FINAL LOCAL BOOKMARKS after merge: \(updatedLocalBookmarks.count)")

        completion(updatedLocalBookmarks)
    }

    private func addNewBookmarksToLocalStore(_ bookmarks: [AudioBookmark]) {
        Log.info(#file, "💾 Adding \(bookmarks.count) server bookmarks to local store")
        bookmarks.forEach { bookmark in
            Log.info(#file, "💾 Storing server bookmark: version=\(bookmark.version), timestamp=\(bookmark.lastSavedTimeStamp ?? "nil"), serverAnnotationId=\(bookmark.annotationId)")
            if let location = bookmark.toTPPBookLocation() {
                registry.addOrReplaceGenericBookmark(location, forIdentifier: book.identifier)
            }
        }
    }

    private func deleteBookmarks(_ bookmarks: [AudioBookmark]) {
        bookmarks.forEach { bookmark in
            deleteBookmark(at: bookmark)
            annotationsManager.deleteBookmark(annotationId: bookmark.annotationId) { _ in }
        }
    }

    private func finalizeSync(with bookmarks: [AudioBookmark], completion: AudioBookmarkListCompletionBox?) {
        // Swift 6 `complete`: box the `[AudioBookmark]` result so it — and the
        // already-boxed queued handlers — cross the `@Sendable`
        // `DispatchQueue.main.async` boundary as Sendable carriers.
        let bookmarksBox = AudioBookmarkListBox(bookmarks)
        // Reset `isSyncing` and drain the queued handlers atomically, then fire
        // them off-lock on main. Draining inside the lock prevents a handler
        // enqueued by a concurrent `syncBookmarks` from being lost or
        // double-invoked while the array is being iterated/cleared.
        let queuedHandlers: [AudioBookmarkListCompletionBox] = onStateQueue {
            isSyncing = false
            let drained = completionHandlersQueue
            completionHandlersQueue.removeAll()
            return drained
        }
        DispatchQueue.main.async {
            completion?.call?(bookmarksBox.bookmarks)
            queuedHandlers.forEach { $0.call?(bookmarksBox.bookmarks) }
        }
    }

    // MARK: - Helpers

    /// Immediately flushes any pending debounced operations
    /// Call this on app lifecycle events (willTerminate, didEnterBackground) to ensure no data loss
    public func flushPendingOperations() {
        queue.sync {
            guard let workItem = debounceWorkItem else { return }
            Log.debug(#file, "Flushing pending operations immediately")
            workItem.cancel()
            workItem.perform()
            debounceWorkItem = nil
        }
    }

    public func saveListeningPositionSync(at position: TrackPosition) {
        let audioBookmark = position.toAudioBookmark()
        audioBookmark.lastSavedTimeStamp = Date().iso8601

        guard let tppLocation = audioBookmark.toTPPBookLocation() else { return }

        if let registryWithSync = registry as? TPPBookRegistry {
            registryWithSync.setLocationSync(tppLocation, forIdentifier: self.book.identifier, account: accountId)
            Log.debug(#file, "🔒 SYNC: Saved position for termination: track=\(position.track.key), time=\(position.timestamp)")
        } else {
            registry.setLocation(tppLocation, forIdentifier: self.book.identifier, account: accountId)
            Log.warn(#file, "⚠️ Registry doesn't support sync save, using async fallback")
        }
        // The termination path is a save like any other, and leaving
        // it out would make a session that only ever saved on termination look
        // as though it had never saved at all.
        positionTrace?.noteSave(at: Date())
    }

    // `action` is `@Sendable` because `DispatchWorkItem(block:)` requires it.
    private func debounce(action: @escaping @Sendable () -> Void) {
        guard let debounceInterval else {
            // `onStateQueue`, not a bare `queue.sync`: this runs inline when
            // already on `queue`, which a nested `sync` would deadlock on.
            onStateQueue {
                debounceWorkItem?.cancel()
                debounceWorkItem = nil
                action()
            }
            return
        }
        queue.async { [weak self] in
            guard let self else { return }
            self.debounceWorkItem?.cancel()

            let workItem = DispatchWorkItem(block: action)
            self.debounceWorkItem = workItem
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + debounceInterval,
                execute: workItem
            )
        }
    }
}

/// A bookmark parsed from the registry, with the exact record it was read from.
/// The record is the bookmark's identity: parsing normalizes fields (a missing
/// `chapter` becomes "0"), so the parsed bookmark re-encoded need not match it.
private struct StoredAudioBookmark {
    let record: TPPBookLocation
    let bookmark: AudioBookmark
}

private extension Array where Element == AudioBookmark {
    func combineAndRemoveDuplicates(with otherArray: [AudioBookmark]) -> [AudioBookmark] {
        var uniqueArray: [AudioBookmark] = []

        for location in (self + otherArray) where !uniqueArray.contains(where: { $0.isSimilar(to: location) }) {
            uniqueArray.append(location)
        }

        return uniqueArray
    }
}

private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}

extension AudiobookBookmarkBusinessLogic: AudiobookBookmarkDelegate {}

// MARK: - Sendable carrier for `saveBookmark`'s @Sendable-closure capture

/// Sendable carrier for `saveBookmark`'s completion, so `@Sendable` does not
/// ripple onto the public signature. Invariant: invoked only on the main queue.
private final class TrackPositionCompletionBox: @unchecked Sendable {
    let call: ((TrackPosition?) -> Void)?
    init(_ call: ((TrackPosition?) -> Void)?) { self.call = call }
}

// MARK: - Sendable carriers for the bookmark-sync @Sendable-closure captures

/// Sendable carrier for a non-Sendable `[TrackPosition]` completion closure
/// captured by the `@Sendable` work-`queue` / `DispatchQueue.main.async` chain
/// in `fetchBookmarks`. Invariant: invoked only on the main queue.
private final class TrackPositionListCompletionBox: @unchecked Sendable {
    let call: ([TrackPosition]) -> Void
    init(_ call: @escaping ([TrackPosition]) -> Void) { self.call = call }
}

/// Sendable carrier for a non-Sendable `[AudioBookmark]` completion closure
/// captured by the `@Sendable` `Task` in `syncBookmarks` and the
/// `DispatchQueue.main.async` drain in `finalizeSync`. Invariant: invoked only
/// on the main queue.
private final class AudioBookmarkListCompletionBox: @unchecked Sendable {
    let call: (([AudioBookmark]) -> Void)?
    init(_ call: (([AudioBookmark]) -> Void)?) { self.call = call }
}

/// Sendable carrier for a non-Sendable `[AudioBookmark]` value crossing a
/// `@Sendable` `Task` / `DispatchQueue.main.async` boundary (the sync input in
/// `syncBookmarks`, the result in `finalizeSync`). The wrapped array and its
/// `AudioBookmark` elements are only produced, merged and consumed on the
/// serial work `queue` or the main queue, never concurrently.
private final class AudioBookmarkListBox: @unchecked Sendable {
    let bookmarks: [AudioBookmark]
    init(_ bookmarks: [AudioBookmark]) { self.bookmarks = bookmarks }
}

/// Sendable carrier for a non-Sendable `[TrackPosition]` value crossing the
/// `@Sendable` `DispatchQueue.main.async` boundary in `fetchBookmarks`.
/// `@preconcurrency import` covers `TrackPosition`'s conformance but region
/// isolation still flags sending the array. Invariant: produced on the work
/// `queue`, consumed exactly once on the main queue.
private final class TrackPositionListBox: @unchecked Sendable {
    let positions: [TrackPosition]
    init(_ positions: [TrackPosition]) { self.positions = positions }
}

/// Sendable carrier for a single non-Sendable `AudioBookmark` handed off to the
/// `@Sendable` `Task` in `saveListeningPosition`. Invariant: created immediately
/// before the Task and owned exclusively by it.
private final class AudioBookmarkBox: @unchecked Sendable {
    let bookmark: AudioBookmark
    init(_ bookmark: AudioBookmark) { self.bookmark = bookmark }
}

/// Sendable carrier for a non-Sendable `String?` completion closure captured by
/// the `@Sendable` `Task` in `saveListeningPosition`. Invariant: invoked only
/// on the main actor, through that Task's `MainActor.run` hop.
private final class StringCompletionBox: @unchecked Sendable {
    let call: ((String?) -> Void)?
    init(_ call: ((String?) -> Void)?) { self.call = call }
}

/// Sendable carrier for a non-Sendable `Bool` completion closure captured by the
/// `@Sendable` `DispatchQueue.main.async` blocks in `deleteBookmark` /
/// `deleteBookmarkByContentMatch`. Invariant: invoked only on the main queue,
/// exactly once per delete request.
private final class BoolCompletionBox: @unchecked Sendable {
    let call: ((Bool) -> Void)?
    init(_ call: ((Bool) -> Void)?) { self.call = call }
}
