//
//  AudiobookPositionCadenceTests.swift
//  PalaceTests
//
//  When the listening position goes to the server. Playing, paused and
//  backgrounded sessions differ only in which event arrives:
//
//    event          | what the server post does
//    tick (15 s)    | periodic: at most one per 60 s, none while one is in flight
//    pause          | final: `.playbackStopped` flushes now
//    chapter end    | final: `.playbackCompleted` flushes now
//    background     | final: save the live position, then flush now
//    close          | final: `settleRemotePosition` (AudiobookBookmarkBusinessLogicPositionWriteTests)
//    5xx / timeout  | periodic posts back off 60/120/240/300 s (RemotePositionWriterCadenceTests)
//
//  Not driven here: `handleManagerState` and the background observer
//  themselves (reaching them needs the auth-gated open flow); they call the
//  static decisions pinned below.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
@testable import Palace
@testable import PalaceAudiobookToolkit
import PalaceReadingPosition
import PalaceBookModel

// MARK: - Doubles

/// Answers the episode-aware post with a scripted outcome and records each call.
private final class ScriptedAnnotations: AnnotationsManager, @unchecked Sendable {
    struct Call {
        let bookID: String
        let isFinal: Bool
        let episodes: AnnotationPostFailureEpisodes
    }

    private let lock = NSLock()
    private var outcomes: [ReadingPositionPostOutcome]
    private var _calls: [Call] = []

    init(outcomes: [ReadingPositionPostOutcome]) {
        self.outcomes = outcomes
    }

    var calls: [Call] { lock.withLock { _calls } }

    var syncIsPossibleAndPermitted: Bool { true }

    func postListeningPosition(forBook bookID: String, selectorValue: String, completion: ((AnnotationResponse?) -> Void)?) {
        XCTFail("the audiobook adapter must use the episode-aware post")
        completion?(nil)
    }

    func postListeningPosition(forBook bookID: String,
                               selectorValue: String,
                               isFinal: Bool,
                               failureEpisodes: AnnotationPostFailureEpisodes,
                               completion: @escaping @Sendable (ReadingPositionPostOutcome) -> Void) {
        let outcome = lock.withLock { () -> ReadingPositionPostOutcome in
            _calls.append(Call(bookID: bookID, isFinal: isFinal, episodes: failureEpisodes))
            return outcomes.isEmpty ? .succeeded(AnnotationResponse(serverId: "ok", timeStamp: nil)) : outcomes.removeFirst()
        }
        completion(outcome)
    }

    func postAudiobookBookmark(forBook bookID: String, selectorValue: String) async throws -> AnnotationResponse? { nil }
    func getServerBookmarks(forBook book: TPPBook?, atURL annotationURL: URL?, motivation: TPPBookmarkSpec.Motivation,
                            completion: @escaping ([Bookmark]?) -> Void) { completion(nil) }
    func deleteBookmark(annotationId: String, completionHandler: @escaping (Bool) -> Void) { completionHandler(false) }
    func deleteAllBookmarks(forBook book: TPPBook, completion: @escaping () -> Void) { completion() }
}

/// Records saves and flushes, in order, as "save" and "flush".
private final class EventWriter: PositionWriter, @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [String] = []
    var events: [String] { lock.withLock { _events } }

    func save(_ snapshot: PositionSnapshot) async throws -> ServerPositionID? {
        lock.withLock { _events.append("save") }
        return nil
    }
    func load(for bookID: String) async throws -> PositionSnapshot? { nil }
    func cancel(for bookID: String) async { lock.withLock { _events.append("cancel") } }
    func flush(for bookID: String) async { lock.withLock { _events.append("flush") } }
}

private final class CadenceClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_000)
    var now: @Sendable () -> Date { { [self] in lock.withLock { current } } }
    func advance(by seconds: TimeInterval) { lock.withLock { current += seconds } }
}

// MARK: - Tests

@MainActor
final class AudiobookPositionCadenceTests: XCTestCase {

    private var tracks: Tracks!
    private var book: TPPBook!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let manifest = try Manifest.from(jsonFileName: ManifestJSON.snowcrash.rawValue, bundle: Bundle(for: type(of: self)))
        tracks = Tracks(manifest: manifest, audiobookID: "cadence-book", token: nil)
        book = TPPBookMocker.mockBook(identifier: "cadence-book", title: "Cadence")
    }

    override func tearDown() {
        tracks = nil
        book = nil
        super.tearDown()
    }

    private func position(_ time: Double) -> TrackPosition {
        TrackPosition(track: tracks.tracks[0], timestamp: time, tracks: tracks)
    }

    private func snapshot(_ payload: String = "{}") -> PositionSnapshot {
        PositionSnapshot(bookID: "cadence-book", format: .audiobook, payload: Data(payload.utf8),
                         timestamp: Date(), device: "device-1")
    }

    private func logic(writer: PositionWriter) -> AudiobookBookmarkBusinessLogic {
        AudiobookBookmarkBusinessLogic(book: book, registry: TPPBookRegistryMock(),
                                       annotationsManager: TPPAnnotationMock(), positionWriter: writer)
    }

    /// Posts through the adapter and returns the error it threw, if any.
    private func postError(_ outcome: ReadingPositionPostOutcome, final: Bool = false) async -> PositionWriterError? {
        let adapter = AudiobookPositionAdapter(annotations: ScriptedAnnotations(outcomes: [outcome]))
        do {
            _ = try await adapter.post(snapshot(), final: final)
            return nil
        } catch {
            return error as? PositionWriterError
        }
    }

    // MARK: - Adapter: outcome to writer error

    /// A 504 reaches the writer with its status code, so the writer can back off.
    func testAdapter_ServerError_ThrowsItsStatusCode() async {
        let error = await postError(.failed(statusCode: 504))
        XCTAssertEqual(error, .serverError(statusCode: 504, body: nil))
    }

    /// A timed-out post that went to the offline queue is reported as a timeout.
    func testAdapter_QueuedAfterTimeout_ThrowsTimedOut() async {
        let error = await postError(.queuedForRetry(timedOut: true))
        XCTAssertEqual(error, .timedOut)
    }

    /// A post queued because the device is offline is not a server outage.
    func testAdapter_QueuedWhileOffline_ThrowsNetworkUnavailable() async {
        let error = await postError(.queuedForRetry(timedOut: false))
        XCTAssertEqual(error, .networkUnavailable)
    }

    /// Nothing sent (sync off) keeps the old error, which does not back off.
    func testAdapter_NotSent_ThrowsServerErrorWithoutStatus() async {
        let error = await postError(.notSent)
        XCTAssertEqual(error, .serverError(statusCode: -1, body: nil))
    }

    /// A success returns the server's annotation ID.
    func testAdapter_Success_ReturnsServerID() async throws {
        let adapter = AudiobookPositionAdapter(annotations: ScriptedAnnotations(outcomes: [
            .succeeded(AnnotationResponse(serverId: "srv-1", timeStamp: nil)),
        ]))
        let id = try await adapter.post(snapshot(), final: false)
        XCTAssertEqual(id, "srv-1")
    }

    /// The final flag and one episode tracker reach every post of a book.
    func testAdapter_PassesFinalFlagAndOneEpisodeTrackerPerBook() async throws {
        let annotations = ScriptedAnnotations(outcomes: [])
        let adapter = AudiobookPositionAdapter(annotations: annotations)

        _ = try await adapter.post(snapshot(), final: false)
        _ = try await adapter.post(snapshot(), final: true)

        let calls = annotations.calls
        XCTAssertEqual(calls.map(\.isFinal), [false, true])
        XCTAssertEqual(calls.count, 2)
        XCTAssertTrue(calls[0].episodes === calls[1].episodes, "an episode spans the book's posts")
    }

    // MARK: - The production writer: 60 s cadence

    /// While playing, a save 30 s after a post waits; one 60 s after posts.
    func testProductionWriter_PostsAtMostOncePerSixtySeconds() async throws {
        let annotations = ScriptedAnnotations(outcomes: [])
        let clock = CadenceClock()
        let writer = AudiobookBookmarkBusinessLogic.makeRemotePositionWriter(annotations: annotations, clock: clock.now)

        _ = try await writer.save(snapshot("t0"))
        clock.advance(by: 30)
        let queued = try await writer.save(snapshot("t30"))
        await writer.cancel(for: "cadence-book")
        clock.advance(by: 30)
        let posted = try await writer.save(snapshot("t60"))

        XCTAssertNil(queued, "30 s after a post the position waits")
        XCTAssertEqual(posted, "ok")
        XCTAssertEqual(annotations.calls.count, 2)
    }

    // MARK: - Session events that post now

    /// Pause and chapter end send the position at once; every other manager state does not.
    func testPostsRemotePositionNow_PauseAndChapterEndOnly() {
        let now: [AudiobookManagerState] = [.playbackStopped(position(90)), .playbackCompleted(position(120))]
        let later: [AudiobookManagerState] = [
            .playbackBegan(position(1)),
            .positionUpdated(position(2)),
            .positionUpdated(nil),
            .playbackFailed(position(3), nil),
            .playbackUnloaded,
            .refreshRequested,
            .locationPosted(nil),
            .bookmarkSaved(nil, nil),
            .bookmarksFetched([]),
            .bookmarkDeleted(true),
            .overallDownloadProgress(0.5),
            .error(nil, nil),
        ]
        for state in now {
            XCTAssertTrue(AudiobookSessionManager.postsRemotePositionNow(after: state), "\(state) should post now")
        }
        for state in later {
            XCTAssertFalse(AudiobookSessionManager.postsRemotePositionNow(after: state), "\(state) should wait for the cadence")
        }
    }

    /// Pausing flushes the writer after the toolkit's save of the paused position.
    func testPostRemotePositionNow_FlushesAfterTheLastSave() async {
        let writer = EventWriter()
        let sut = logic(writer: writer)
        sut.saveListeningPosition(at: position(90), completion: nil)

        let task = AudiobookSessionManager.postRemotePositionNow(logic: sut)
        await task?.value

        XCTAssertNotNil(task)
        XCTAssertEqual(writer.events, ["save", "flush"])
    }

    /// With no bookmark logic bound there is nothing to post.
    func testPostRemotePositionNow_NoLogic_DoesNothing() {
        XCTAssertNil(AudiobookSessionManager.postRemotePositionNow(logic: nil))
    }

    /// Entering the background saves the live position, then sends it now.
    func testPersistAndPostLifecyclePosition_SavesThenFlushes() async {
        let writer = EventWriter()
        let sut = logic(writer: writer)

        let task = AudiobookSessionManager.persistAndPostLifecyclePosition(logic: sut) {
            sut.saveListeningPosition(at: position(45), completion: nil)
        }
        await task?.value

        XCTAssertEqual(writer.events, ["save", "flush"])
    }

    /// Two books keep separate writers: flushing one leaves the other alone.
    func testPostRemotePositionNow_TwoBooks_FlushesOnlyTheGivenBook() async {
        let writerA = EventWriter()
        let writerB = EventWriter()
        let logicA = logic(writer: writerA)
        _ = logic(writer: writerB)

        await AudiobookSessionManager.postRemotePositionNow(logic: logicA)?.value

        XCTAssertEqual(writerA.events, ["flush"])
        XCTAssertEqual(writerB.events, [])
    }
}
