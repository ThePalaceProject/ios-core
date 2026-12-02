//
//  AudiobookSessionRemotePositionPostTests.swift
//  PalaceTests
//
//  A bound session sends the listening position at once after a pause, a
//  chapter end and a move to the background, through its real handlers.
//

import XCTest
@testable import Palace
@testable import PalaceAudiobookToolkit
import PalaceReadingPosition
import PalaceBookModel

/// Records saves and flushes, in order.
private final class FlushRecordingWriter: PositionWriter, @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [String] = []
    var events: [String] { lock.withLock { _events } }
    var flushCount: Int { events.filter { $0 == "flush" }.count }

    func save(_ snapshot: PositionSnapshot) async throws -> ServerPositionID? {
        lock.withLock { _events.append("save") }
        return nil
    }
    func load(for bookID: String) async throws -> PositionSnapshot? { nil }
    func cancel(for bookID: String) async { lock.withLock { _events.append("cancel") } }
    func flush(for bookID: String) async { lock.withLock { _events.append("flush") } }
}

@MainActor
final class AudiobookSessionRemotePositionPostTests: AudiobookSessionOpenTestCase {

    private var writer: FlushRecordingWriter!

    override func tearDownWithError() throws {
        writer = nil
        try super.tearDownWithError()
    }

    /// Opens `id`, binds its player, and routes its bookmark logic to a
    /// recording writer for the book named by `logicBookId`.
    private func bindSession(_ id: String = "book-a", logicBookId: String? = nil) async throws -> TrackPosition {
        let book = downloadedBook(id)
        await startParkedOpen(book)
        adapters[0].complete(with: .success((json: Self.playableManifest(id: id), decryptor: nil)))
        await awaitConditionAsync { self.sut.manager != nil }
        let live = try XCTUnwrap(sut.manager as? DefaultAudiobookManager, "Setup: the open must bind a player")
        writer = FlushRecordingWriter()
        let logicBook = logicBookId.map { TPPBookMocker.mockBook(identifier: $0, title: $0) } ?? book
        live.bookmarkDelegate = AudiobookBookmarkBusinessLogic(
            book: logicBook, registry: TPPBookRegistryMock(),
            annotationsManager: TPPAnnotationMock(), positionWriter: writer)
        let tracks = try XCTUnwrap(sut.audiobook?.tableOfContents.tracks)
        return TrackPosition(track: tracks.tracks[0], timestamp: 12, tracks: tracks)
    }

    /// A pause sends the saved position now, not at the next 60 s post.
    func testPause_WithABoundSession_FlushesThePosition() async throws {
        let position = try await bindSession()

        sut.handleManagerState(.playbackStopped(position))

        await awaitConditionAsync { self.writer.flushCount == 1 }
        XCTAssertEqual(writer.flushCount, 1)
        await finishOpens()
    }

    /// A chapter end sends the saved position now.
    func testChapterEnd_WithABoundSession_FlushesThePosition() async throws {
        let position = try await bindSession()

        sut.handleManagerState(.playbackCompleted(position))

        await awaitConditionAsync { self.writer.flushCount == 1 }
        XCTAssertEqual(writer.flushCount, 1)
        await finishOpens()
    }

    /// Playback starting does not post; the pause after it posts once.
    func testPlaybackBegan_DoesNotFlush_ThePauseAfterItFlushesOnce() async throws {
        let position = try await bindSession()

        sut.handleManagerState(.playbackBegan(position))
        sut.handleManagerState(.playbackStopped(position))

        await awaitConditionAsync { self.writer.flushCount >= 1 }
        await Task.yield()
        XCTAssertEqual(writer.flushCount, 1)
        await finishOpens()
    }

    /// A pause flushes only the logic of the bound book.
    func testPause_WhenTheBookmarkLogicIsForAnotherBook_DoesNotFlush() async throws {
        let position = try await bindSession(logicBookId: "other-book")

        sut.handleManagerState(.playbackStopped(position))
        sut.persistActivePositionForLifecycleEvent()

        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(writer.flushCount, 0)
        await finishOpens()
    }

    /// Going to the background saves the live position, then sends it.
    func testLifecycleEvent_WithABoundSession_FlushesThePosition() async throws {
        _ = try await bindSession()

        sut.persistActivePositionForLifecycleEvent()

        await awaitConditionAsync { self.writer.flushCount == 1 }
        XCTAssertEqual(writer.flushCount, 1)
        await finishOpens()
    }

    private static func playableManifest(id: String) -> [String: Any] {
        [
            "@context": ["https://readium.org/webpub-manifest/context.jsonld"],
            "id": id,
            "metadata": [
                "@type": "http://schema.org/Audiobook",
                "identifier": id,
                "title": "Position Post Fixture",
                "duration": 300
            ],
            "readingOrder": [
                ["title": "One", "href": "https://example.com/one.mp3", "duration": 100, "type": "audio/mpeg"],
                ["title": "Two", "href": "https://example.com/two.mp3", "duration": 200, "type": "audio/mpeg"]
            ]
        ]
    }
}
