//
//  AudiobookPositionAdapterContractTests.swift
//  PalaceTests
//
//  Contract snapshots for `AudiobookBookmarkBusinessLogic.saveListeningPosition`:
//    1. `registry.setLocation` runs synchronously before the async writer hop, so a
//       local save survives a failed upload;
//    2. `writer.save` follows with `format == .audiobook` and the book's identifier;
//    3. on success, `registry.setLocationDeferringSave` commits the `annotationId`;
//    4. the `isAtBeginning` and `timestampNewerRace` guards suppress that commit.
//  First run records `__Snapshots__/AudiobookPositionAdapterContractTests/<scenario>.json`
//  and fails; set `CONTRACT_SNAPSHOT_RECORD=1` to re-record.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
import Combine
import UIKit
import PalaceCatalog
@testable import Palace
@testable import PalaceAudiobookToolkit
import PalaceReadingPosition
import PalaceBookModel
import PalaceBookRegistry

// MARK: - Spy PositionWriter (records into CallLog)

/// Records `save`/`load`/`cancel` against a shared `CallLog`. The
/// `saveOutcome` controls return shape. The writer is NOT thread-safe in
/// the strictest sense — it relies on the SUT's serial drive of `save`.
private final class CallLogPositionWriter: PositionWriter, @unchecked Sendable {

    enum Outcome {
        case success(ServerPositionID)
        case throttled
        case failure(Error)
    }

    let log: CallLog
    private let lock = NSLock()
    private var _outcome: Outcome = .success("server-stub-id")
    private var _onSave: (() -> Void)?

    init(log: CallLog) {
        self.log = log
    }

    var outcome: Outcome {
        get { lock.lock(); defer { lock.unlock() }; return _outcome }
        set { lock.lock(); defer { lock.unlock() }; _outcome = newValue }
    }

    /// Hook fired synchronously inside `save`, BEFORE the outcome is
    /// returned. Used by the timestamp-race scenario to mutate the
    /// registry between local-save-first and the post-save guard.
    func setOnSave(_ hook: @escaping () -> Void) {
        lock.lock(); defer { lock.unlock() }
        _onSave = hook
    }

    func save(_ snapshot: PositionSnapshot) async throws -> ServerPositionID? {
        let (outcome, hook): (Outcome, (() -> Void)?) = lock.withLock { (_outcome, _onSave) }

        log.record(
            "writer.save",
            args: [
                "bookID": snapshot.bookID,
                "format": snapshot.format.rawValue,
                "payloadIsEmpty": snapshot.payload.isEmpty,
            ]
        )
        hook?()
        switch outcome {
        case .success(let id):
            return id
        case .throttled:
            return nil
        case .failure(let error):
            throw error
        }
    }

    func load(for bookID: String) async throws -> PositionSnapshot? {
        log.record("writer.load", args: ["bookID": bookID])
        return nil
    }

    func cancel(for bookID: String) async {
        log.record("writer.cancel", args: ["bookID": bookID])
    }

    func flush(for bookID: String) async {
        log.record("writer.flush", args: ["bookID": bookID])
    }
}

// MARK: - Recording registry adapter (decorates a real mock)

/// Wraps `TPPBookRegistryMock` to record every location write into a
/// `CallLog` while still updating the underlying mock for the SUT's
/// guards to read from. We don't subclass `TPPBookRegistryMock` because
/// the SUT uses `TPPBookRegistryProvider` directly — we conform to the
/// protocol and forward every call.
private final class RecordingRegistry: NSObject, TPPBookRegistryProvider, @unchecked Sendable {
    let log: CallLog
    let inner: TPPBookRegistryMock

    init(log: CallLog, inner: TPPBookRegistryMock) {
        self.log = log
        self.inner = inner
    }

    // MARK: TPPBookRegistryProvider (recording the location writes the
    // audiobook save path makes, each under its own name)

    func setLocation(_ location: TPPBookLocation?, forIdentifier identifier: String) {
        log.record(
            "registry.setLocation",
            args: [
                "bookID": identifier,
                "hasLocation": location != nil,
                "renderer": location?.renderer ?? "nil",
            ]
        )
        inner.setLocation(location, forIdentifier: identifier)
    }

    func setLocationDeferringSave(_ location: TPPBookLocation?, forIdentifier identifier: String) {
        log.record(
            "registry.setLocationDeferringSave",
            args: [
                "bookID": identifier,
                "hasLocation": location != nil,
                "renderer": location?.renderer ?? "nil",
            ]
        )
        inner.setLocationDeferringSave(location, forIdentifier: identifier)
    }

    func location(forIdentifier identifier: String) -> TPPBookLocation? {
        // Reads are observed via the SUT's behavior, not recorded into
        // the contract — recording every read would noise-up the snapshot
        // (the SUT does multiple read passes through the guards).
        return inner.location(forIdentifier: identifier)
    }

    // MARK: Forward-only — not part of the contract surface

    var registryPublisher: AnyPublisher<[String: TPPBookRegistryRecord], Never> { inner.registryPublisher }
    var bookStatePublisher: AnyPublisher<(String, TPPBookState), Never> { inner.bookStatePublisher }
    var accountResetPublisher: AnyPublisher<String, Never> { inner.accountResetPublisher }
    var registryState: TPPBookRegistry.RegistryState { inner.registryState }
    var syncEventPublisher: AnyPublisher<RegistrySyncEvent, Never> { inner.syncEventPublisher }
    var registryDidChangePublisher: AnyPublisher<Void, Never> { inner.registryDidChangePublisher }
    var bookProcessingPublisher: AnyPublisher<BookProcessingChange, Never> { inner.bookProcessingPublisher }
    func reportSyncFailure(errorDocument: [AnyHashable: Any]?) { inner.reportSyncFailure(errorDocument: errorDocument) }
    func reportSyncEnded() { inner.reportSyncEnded() }
    func notifyRegistryChanged() { inner.notifyRegistryChanged() }
    var registryStatePublisher: AnyPublisher<TPPBookRegistry.RegistryState, Never> { inner.registryStatePublisher }
    var holdsDidChangePublisher: AnyPublisher<Void, Never> { inner.holdsDidChangePublisher }
    func notifyHoldsChanged() { inner.notifyHoldsChanged() }
    var heldBooks: [TPPBook] { inner.heldBooks }
    var myBooks: [TPPBook] { inner.myBooks }
    var isSyncing: Bool { inner.isSyncing }
    var state: TPPBookRegistry.RegistryState { inner.state }
    func sync(completion: ((_ errorDocument: [AnyHashable: Any]?, _ newBooks: Bool) -> Void)?) { inner.sync(completion: completion) }
    func sync() { inner.sync() }
    func load() { inner.load() }
    func addBook(_ book: TPPBook, location: TPPBookLocation?, state: TPPBookState, fulfillmentId: String?, readiumBookmarks: [TPPReadiumBookmark]?, genericBookmarks: [TPPBookLocation]?) {
        inner.addBook(book, location: location, state: state, fulfillmentId: fulfillmentId, readiumBookmarks: readiumBookmarks, genericBookmarks: genericBookmarks)
    }
    func coverImage(for book: TPPBook, handler: @escaping (UIImage?) -> Void) { inner.coverImage(for: book, handler: handler) }
    func setProcessing(_ processing: Bool, for bookIdentifier: String) { inner.setProcessing(processing, for: bookIdentifier) }
    func processing(forIdentifier bookIdentifier: String) -> Bool { inner.processing(forIdentifier: bookIdentifier) }
    func state(for bookIdentifier: String?) -> TPPBookState { inner.state(for: bookIdentifier) }
    func readiumBookmarks(forIdentifier identifier: String) -> [TPPReadiumBookmark] { inner.readiumBookmarks(forIdentifier: identifier) }
    func add(_ bookmark: TPPReadiumBookmark, forIdentifier identifier: String) { inner.add(bookmark, forIdentifier: identifier) }
    func delete(_ bookmark: TPPReadiumBookmark, forIdentifier identifier: String) { inner.delete(bookmark, forIdentifier: identifier) }
    func replace(_ oldBookmark: TPPReadiumBookmark, with newBookmark: TPPReadiumBookmark, forIdentifier identifier: String) { inner.replace(oldBookmark, with: newBookmark, forIdentifier: identifier) }
    func genericBookmarksForIdentifier(_ bookIdentifier: String) -> [TPPBookLocation] { inner.genericBookmarksForIdentifier(bookIdentifier) }
    func addOrReplaceGenericBookmark(_ location: TPPBookLocation, forIdentifier bookIdentifier: String) { inner.addOrReplaceGenericBookmark(location, forIdentifier: bookIdentifier) }
    func preloadData(bookIdentifier: String, locations: [TPPBookLocation]) { inner.preloadData(bookIdentifier: bookIdentifier, locations: locations) }
    func addGenericBookmark(_ location: TPPBookLocation, forIdentifier bookIdentifier: String) { inner.addGenericBookmark(location, forIdentifier: bookIdentifier) }
    func deleteGenericBookmark(_ location: TPPBookLocation, forIdentifier bookIdentifier: String) { inner.deleteGenericBookmark(location, forIdentifier: bookIdentifier) }
    func deleteGenericBookmark(identicalTo location: TPPBookLocation, forIdentifier bookIdentifier: String) { inner.deleteGenericBookmark(identicalTo: location, forIdentifier: bookIdentifier) }
    func replaceGenericBookmark(_ oldLocation: TPPBookLocation, with newLocation: TPPBookLocation, forIdentifier bookIdentifier: String) { inner.replaceGenericBookmark(oldLocation, with: newLocation, forIdentifier: bookIdentifier) }
    func removeBook(forIdentifier bookIdentifier: String) { inner.removeBook(forIdentifier: bookIdentifier) }
    func updateAndRemoveBook(_ book: TPPBook) { inner.updateAndRemoveBook(book) }
    func setState(_ state: TPPBookState, for bookIdentifier: String) { inner.setState(state, for: bookIdentifier) }
    func book(forIdentifier bookIdentifier: String?) -> TPPBook? { inner.book(forIdentifier: bookIdentifier) }
    func fulfillmentId(forIdentifier bookIdentifier: String?) -> String? { inner.fulfillmentId(forIdentifier: bookIdentifier) }
    func setFulfillmentId(_ fulfillmentId: String, for bookIdentifier: String) { inner.setFulfillmentId(fulfillmentId, for: bookIdentifier) }
    func with(account: String, perform block: (_ registry: TPPBookRegistry) -> Void) { inner.with(account: account, perform: block) }
    func cachedThumbnailImage(for book: TPPBook) -> UIImage? { inner.cachedThumbnailImage(for: book) }
    func thumbnailImage(for book: TPPBook?, handler: @escaping (UIImage?) -> Void) { inner.thumbnailImage(for: book, handler: handler) }
    func thumbnailImages(forBooks books: Set<TPPBook>, handler: @escaping ([String: UIImage]) -> Void) { inner.thumbnailImages(forBooks: books, handler: handler) }
    func updatedBookMetadata(_ book: TPPBook) -> TPPBook? { inner.updatedBookMetadata(book) }
}

// MARK: - Tests

@MainActor
final class AudiobookPositionAdapterContractTests: XCTestCase {

    private let bookIdentifier = "contract-audiobook-1"
    private let manifestJSON: ManifestJSON = .snowcrash

    private var book: TPPBook!
    private var innerRegistry: TPPBookRegistryMock!
    private var registry: RecordingRegistry!
    private var annotations: TPPAnnotationMock!
    private var writer: CallLogPositionWriter!
    private var sut: AudiobookBookmarkBusinessLogic!
    private var tracks: Tracks!
    private var log: CallLog!

    override func setUpWithError() throws {
        try super.setUpWithError()
        log = CallLog()

        let url = URL(string: "https://test.example.com/book")!
        let acq = TPPOPDSAcquisition(
            relation: .generic,
            type: "application/epub+zip",
            hrefURL: url,
            indirectAcquisitions: [],
            availability: TPPOPDSAcquisitionAvailabilityUnlimited()
        )
        book = TPPBook(
            acquisitions: [acq],
            authors: [],
            categoryStrings: [],
            distributor: "",
            identifier: bookIdentifier,
            imageURL: nil,
            imageThumbnailURL: nil,
            published: Date(),
            publisher: "",
            subtitle: "",
            summary: "",
            title: "",
            updated: Date(),
            annotationsURL: nil,
            analyticsURL: nil,
            alternateURL: nil,
            relatedWorksURL: nil,
            previewLink: nil,
            seriesURL: nil,
            revokeURL: nil,
            reportURL: nil,
            timeTrackingURL: nil,
            contributors: [:],
            bookDuration: nil,
            imageCache: MockImageCache()
        )

        innerRegistry = TPPBookRegistryMock()
        innerRegistry.addBook(book, state: .downloadSuccessful)
        registry = RecordingRegistry(log: log, inner: innerRegistry)
        annotations = TPPAnnotationMock()
        writer = CallLogPositionWriter(log: log)

        sut = AudiobookBookmarkBusinessLogic(
            book: book,
            registry: registry,
            annotationsManager: annotations,
            positionWriter: writer
        )

        let manifest = try Manifest.from(jsonFileName: manifestJSON.rawValue, bundle: Bundle(for: type(of: self)))
        tracks = Tracks(manifest: manifest, audiobookID: bookIdentifier, token: nil)
    }

    override func tearDown() {
        sut = nil
        writer = nil
        annotations = nil
        registry = nil
        innerRegistry = nil
        book = nil
        tracks = nil
        log = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func position(trackIndex: Int, time: Double) -> TrackPosition {
        TrackPosition(track: tracks.tracks[trackIndex], timestamp: time, tracks: tracks)
    }

    /// Drive `saveListeningPosition`, wait for its completion, and require that
    /// the completion ran on the main thread: the toolkit's `@MainActor`
    /// `AudiobookManager` supplies it, like every other bookmark-delegate completion.
    @discardableResult
    private func saveAndWait(
        position: TrackPosition,
        timeout: TimeInterval = 2.0,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> String? {
        let exp = expectation(description: "saveListeningPosition completes")
        var serverID: String?
        var deliveredOnMain = false
        sut.saveListeningPosition(at: position) { id in
            serverID = id
            deliveredOnMain = Thread.isMainThread
            exp.fulfill()
        }
        wait(for: [exp], timeout: timeout)
        XCTAssertTrue(deliveredOnMain, "saveListeningPosition completion ran off the main thread", file: file, line: line)
        return serverID
    }

    // MARK: - 1. Local-first → writer.save → annotation-id commit

    /// Pins the canonical happy-path call order:
    ///   1. `registry.setLocation(localBookmark)` (synchronous, before the
    ///      async hop)
    ///   2. `writer.save(snapshot)` with `format == .audiobook`
    ///   3. `registry.setLocationDeferringSave(serverEnrichedBookmark)` after
    ///      `.success`, so the autosave writes the registry once
    ///
    /// Regression caught: swapping #1 and #2 (a refactor that defers the
    /// local save into the async Task) deletes line #1 from the snapshot
    /// and a failed upload would then lose the patron's position. A #3 that
    /// goes back to `setLocation` shows here as a second save.
    func test_audiobookSave_localFirstThenWriter() {
        writer.outcome = .success("server-canonical-id")
        let p = position(trackIndex: 1, time: 100.0)

        saveAndWait(position: p)

        ContractSnapshot.assert(log, named: "audiobookSave_localFirstThenWriter")
    }

    // MARK: - Completion delivery on the writer's nil and error exits

    func test_audiobookSave_whenWriterThrottles_completesOnMainWithNoServerID() {
        writer.outcome = .throttled

        let serverID = saveAndWait(position: position(trackIndex: 1, time: 100.0))

        XCTAssertNil(serverID)
    }

    func test_audiobookSave_whenUploadFails_completesOnMainWithNoServerID() {
        writer.outcome = .failure(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))

        let serverID = saveAndWait(position: position(trackIndex: 1, time: 100.0))

        XCTAssertNil(serverID)
    }

    func test_audiobookSave_whenUploadSucceeds_completesOnMainWithTheServerID() {
        writer.outcome = .success("server-delivered-id")

        let serverID = saveAndWait(position: position(trackIndex: 1, time: 100.0))

        XCTAssertEqual(serverID, "server-delivered-id")
    }

    // MARK: - 2. isAtBeginning guard — annotation-id commit is suppressed

    /// Pins the `isAtBeginning` guard predicate:
    ///   When (incoming trackIndex == 0 AND playbackTime == 0) AND the
    ///   current local bookmark is in a LATER track, the post-save commit
    ///   MUST be suppressed — the snapshot shows ONE `registry.setLocation`
    ///   (the initial local save) and ONE `writer.save`, with NO follow-up
    ///   `registry.setLocationDeferringSave`.
    ///
    /// The predicate is STRICT ZERO (`BeginningPositionPolicy.isAtBeginning`
    /// returns true iff `trackIndex == 0 && playbackTime == 0`); the 30s grace
    /// was removed because it discarded real 0:25-of-chapter-1 pauses. This
    /// test used to drive `time: 5.0`, which under strict zero does NOT reach
    /// the guard at all — it passed only because a separate defect (the
    /// timestamp-tie in `AudiobookBookmarkBusinessLogic`, since fixed) happened
    /// to suppress the same commit. It was green for the wrong reason and would
    /// not have caught the inversion it claims to catch.
    ///
    /// Regression caught: if the predicate inverts (e.g. `trackIndex == 0`
    /// → `trackIndex != 0`) the snapshot grows a
    /// `registry.setLocationDeferringSave` line — the user's later-chapter position
    /// gets clobbered by a stale beginning-of-book save.
    func test_audiobookSave_preservesIsAtBeginningGuard() throws {
        // Pre-seed a later-track bookmark. The guard reads the chapter
        // string and parses the trailing integer ("chapter-3" → 3 > 0).
        let later = AudioBookmark(
            type: .locatorAudioBookTime,
            version: 1,
            timeStamp: "2025-12-31T23:59:59Z",
            annotationId: "ann-later",
            readingOrderItem: "track-3",
            readingOrderItemOffsetMilliseconds: 60_000,
            chapter: "chapter-3",
            title: "Chapter 3",
            part: nil,
            time: 60
        )
        let laterLoc = try XCTUnwrap(later.toTPPBookLocation())

        // Seed the later position DURING the save, not before it. Seeding
        // beforehand cannot reach the guard: `saveListeningPosition` writes the
        // INCOMING position to the registry first (the crash-safety net), so by
        // the time the post-save guard reads `currentLocal` it would see track 0
        // — its own write — and `currentTrackIndex > 0` could never hold. The
        // guard is only reachable when a DIFFERENT writer moves the position
        // mid-flight, which is exactly what this hook simulates (and what the
        // timestamp-race test above does for its own predicate).
        writer.outcome = .success("server-beginning-id")
        writer.setOnSave { [weak self] in
            guard let self else { return }
            self.innerRegistry.setLocation(laterLoc, forIdentifier: self.bookIdentifier)
        }
        let p = position(trackIndex: 0, time: 0)  // strict zero → guard fires
        XCTAssertEqual(saveAndWait(position: p), "server-beginning-id")

        ContractSnapshot.assert(log, named: "audiobookSave_preservesIsAtBeginningGuard")
    }

    // MARK: - 3. Timestamp-newer race-check — annotation-id commit suppressed

    /// Pins the timestamp-newer race check:
    ///   When the post-save guard reads the current local bookmark and
    ///   finds its timestamp is newer than the sent timestamp by more
    ///   than the 1.0s grace window, the post-save commit MUST be
    ///   suppressed. The snapshot records ONE initial `registry.setLocation`
    ///   (the local-first invariant), ONE `writer.save`, and NO follow-up
    ///   `registry.setLocationDeferringSave`.
    ///
    /// We trigger the race by mutating the registry inside the spy
    /// writer's `save` hook — between the SUT's synchronous local save
    /// and the post-save guard.
    func test_audiobookSave_preservesTimestampNewerRace() throws {
        // Build a "fresh local" bookmark with a timestamp 1 hour in the
        // future — well outside the 1.0s grace window that the SUT's
        // `String.isDate(_:moreRecentThan:with:1.0)` check uses.
        let freshTimestamp = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
        let fresh = AudioBookmark(
            type: .locatorAudioBookTime,
            version: 1,
            timeStamp: freshTimestamp,
            annotationId: "ann-fresh-local",
            readingOrderItem: "track-2",
            readingOrderItemOffsetMilliseconds: 30_000,
            chapter: "chapter-2",
            title: "Chapter 2",
            part: nil,
            time: 30
        )
        let freshLoc = try XCTUnwrap(fresh.toTPPBookLocation())

        // Race window: the SUT's synchronous local save commits the new
        // "track 0, t=5s" bookmark. Inside writer.save, we overwrite that
        // with the fresh-local bookmark. The SUT's post-save guard reads
        // the registry NOW and sees the fresh timestamp → suppresses the
        // post-save commit.
        writer.outcome = .success("server-stale-id")
        writer.setOnSave { [weak self] in
            // Mutate via INNER so the contract snapshot doesn't grow a
            // synthetic registry.setLocation. The point is to make the
            // SUT's read-side guard see the fresh state.
            self?.innerRegistry.setLocation(freshLoc, forIdentifier: self?.bookIdentifier ?? "")
        }

        let p = position(trackIndex: 0, time: 5.0)
        XCTAssertEqual(saveAndWait(position: p), "server-stale-id")

        ContractSnapshot.assert(log, named: "audiobookSave_preservesTimestampNewerRace")
    }
}
