//  NowPlayingEngineReadingPlayerTests.swift
//
//  The code 403 event measures player movement from `bookOffset`, so the
//  reading must take its offset from the start of the book, not the chapter.

import Combine
import XCTest
@testable import Palace
@testable import PalaceAudiobookToolkit

@MainActor
final class NowPlayingEngineReadingPlayerTests: XCTestCase {

    private func loadTracks() throws -> (AudiobookTableOfContents, Tracks) {
        let manifest = try Manifest.from(
            jsonFileName: "dune_oversubdivided_manifest",
            bundle: Bundle(for: type(of: self)))
        let tracks = Tracks(manifest: manifest, audiobookID: "NowPlayingEngineReading", token: nil)
        return (AudiobookTableOfContents(manifest: manifest, tracks: tracks), tracks)
    }

    func testReading_FromPlayerOnSecondTrack_MeasuresOffsetFromBookStart() throws {
        let (toc, tracks) = try loadTracks()
        guard tracks.tracks.count >= 2 else { return XCTFail("fixture needs two tracks") }
        let player = try XCTUnwrap(StubPlayer(tableOfContents: toc))
        player.isPlaying = true
        player.isWaitingForData = true
        player.currentTrackPosition = TrackPosition(track: tracks.tracks[1], timestamp: 20, tracks: tracks)

        let reading = NowPlayingEngineReading(player: player)

        XCTAssertTrue(reading.isPlaying)
        XCTAssertTrue(reading.isWaitingForData)
        XCTAssertEqual(reading.bookOffset ?? -1, tracks.tracks[0].duration + 20, accuracy: 0.001)
    }

    func testReading_FromStoppedPlayerWithoutPosition_HasNoOffset() throws {
        let (toc, _) = try loadTracks()
        let player = try XCTUnwrap(StubPlayer(tableOfContents: toc))

        let reading = NowPlayingEngineReading(player: player)

        XCTAssertFalse(reading.isPlaying)
        XCTAssertFalse(reading.isWaitingForData)
        XCTAssertNil(reading.bookOffset)
    }
}

/// Answers only the three properties the reading uses; every command is inert.
@MainActor
private final class StubPlayer: NSObject, Player {
    var isPlaying = false
    var isWaitingForData = false
    var currentTrackPosition: TrackPosition?

    let tableOfContents: AudiobookTableOfContents
    var queuesEvents: Bool { false }
    var isDrmOk = true
    var currentOffset: Double { 0 }
    var currentChapter: Chapter? { nil }
    var playbackRate: PlaybackRate = .normalTime
    var isLoaded: Bool { true }
    let playbackStatePublisher = PassthroughSubject<PlaybackState, Never>()
    var positionPublisher: AnyPublisher<TrackPosition, Never> { Empty().eraseToAnyPublisher() }

    required init?(tableOfContents: AudiobookTableOfContents) {
        self.tableOfContents = tableOfContents
        super.init()
    }

    func play() {}
    func pause() {}
    func unload() {}
    func skipPlayhead(_ timeInterval: TimeInterval) async -> TrackPosition? { nil }
    func play(at position: TrackPosition) async throws {}
    func move(to value: Double) async -> TrackPosition? { nil }
}
