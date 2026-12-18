//
//  AudiobookSessionLibraryResetTests.swift
//  PalaceTests
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import AVFoundation
import XCTest
import PalaceBookModel
import PalaceBookRegistry
import PalaceCatalog
import PalaceAudiobookToolkit
@testable import Palace

/// Signing out of a library, or resetting it, removes its books; a book of
/// that library must stop, also while it still loads, and leave the mini
/// player. A book from another library keeps playing, as it does across a
/// library switch.
@MainActor
final class AudiobookSessionLibraryResetTests: AudiobookSessionOpenTestCase {

    private var restoreSwitches: [() -> Void] = []
    /// This test's own folder for silent tracks; removed in tearDown.
    private var trackFolder: URL?

    override func tearDownWithError() throws {
        restoreSwitches.reversed().forEach { $0() }
        restoreSwitches.removeAll()
        if let trackFolder { try? FileManager.default.removeItem(at: trackFolder) }
        trackFolder = nil
        try super.tearDownWithError()
    }

    /// Selects another library, as the patron does from the library list.
    /// `loaded`: its details are loaded and it needs no sign-in, so an open
    /// from it passes the sign-in check.
    private func switchLibrary(to uuid: String, loaded: Bool = false) throws {
        let publication = OPDS2Publication(
            links: [OPDS2Link(href: "https://example.com/\(uuid)/catalog", rel: "http://opds-spec.org/catalog")],
            metadata: OPDS2Publication.Metadata(id: uuid, title: "Library \(uuid)"),
            images: nil
        )
        let library = Account(publication: publication, imageCache: MockImageCache())
        if loaded {
            let doc = try OPDS2AuthenticationDocument.fromData(
                JSONSerialization.data(withJSONObject: ["id": uuid, "title": "No Auth"]))
            library._setState(.detailsLoaded(AccountDetails(authenticationDocument: doc, uuid: uuid,
                                                            defaults: Self.testUserDefaults())))
        }
        restoreSwitches.append(container.accountsManager._seedAccountForTesting(library))
        XCTAssertEqual(container.accountsManager.currentAccountId, uuid, "PRECONDITION: the other library is selected")
    }

    /// Opens `id` and binds its player.
    private func bindPlayer(_ id: String = "book-a") async throws -> TPPBook {
        let book = downloadedBook(id)
        let index = adapters.count
        await startParkedOpen(book)
        adapters[index].complete(with: .success((json: try playableManifest(id: id), decryptor: nil)))
        await awaitConditionAsync { self.sut.manager != nil }
        XCTAssertEqual(sut.currentBook?.identifier, id, "PRECONDITION: the player is bound")
        return book
    }

    /// One second of silence in a file of this test's own folder.
    private func silentTrack(_ name: String) throws -> URL {
        let folder = trackFolder ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("library-reset-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        trackFolder = folder
        let url = folder.appendingPathComponent("\(name).caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000))
        buffer.frameLength = 8_000
        try file.write(from: buffer)
        return url
    }

    private func playableManifest(id: String) throws -> [String: Any] {
        [
            "@context": ["https://readium.org/webpub-manifest/context.jsonld"],
            "id": id,
            "metadata": [
                "@type": "http://schema.org/Audiobook",
                "identifier": id,
                "title": "Library Reset Fixture",
                "duration": 300
            ],
            "readingOrder": [
                // Local silent files: binding the player loads its tracks, and must not
                // reach a server for them.
                ["title": "One", "href": try silentTrack("one").absoluteString, "duration": 100, "type": "audio/x-caf"],
                ["title": "Two", "href": try silentTrack("two").absoluteString, "duration": 200, "type": "audio/x-caf"]
            ]
        ]
    }

    // MARK: - Decisions

    func testShouldStop_WhenThePlayingBooksLibraryIsReset() {
        XCTAssertTrue(AudiobookSessionManager.shouldStopPlaybackOnAccountReset(
            resetAccountID: "lib-a", playingAccountID: "lib-a"))
    }

    func testShouldNotStop_WhenAnotherLibraryIsReset() {
        XCTAssertFalse(AudiobookSessionManager.shouldStopPlaybackOnAccountReset(
            resetAccountID: "lib-b", playingAccountID: "lib-a"))
    }

    func testShouldNotStop_WhenNothingIsPlaying() {
        XCTAssertFalse(AudiobookSessionManager.shouldStopPlaybackOnAccountReset(
            resetAccountID: "lib-a", playingAccountID: nil))
    }

    func testLibraryForOpen_ARecoveryReopenOfTheBoundBook_KeepsItsLibrary() {
        XCTAssertEqual(AudiobookSessionManager.libraryForOpen(
            reopensBoundBook: true, boundLibrary: "lib-a", currentLibrary: "lib-b"), "lib-a")
    }

    func testLibraryForOpen_AnyOtherOpen_TakesTheSelectedLibrary() {
        XCTAssertEqual(AudiobookSessionManager.libraryForOpen(
            reopensBoundBook: false, boundLibrary: "lib-a", currentLibrary: "lib-b"), "lib-b")
    }

    // MARK: - Wiring

    func testLibraryReset_WhileItsBookLoads_StopsTheSession() async {
        await startParkedOpen(downloadedBook("book-a"))
        XCTAssertEqual(sut.currentBook?.identifier, "book-a", "PRECONDITION: the book is open")

        registry.simulateAccountReset(account.uuid)

        await awaitConditionAsync(timeout: 5) { self.sut.currentBook == nil && self.sut.state == .idle }
        await finishOpens()
    }

    func testLibraryReset_AfterALibrarySwitch_StopsTheEarlierLibrarysBook() async throws {
        await startParkedOpen(downloadedBook("book-a"))
        try switchLibrary(to: "lib-b-\(UUID().uuidString)")

        registry.simulateAccountReset(account.uuid)

        await awaitConditionAsync(timeout: 5) { self.sut.currentBook == nil }
        await finishOpens()
    }

    func testLibraryReset_OfTheNewlySelectedLibrary_KeepsTheEarlierLibrarysBook() async throws {
        await startParkedOpen(downloadedBook("book-a"))
        let other = "lib-b-\(UUID().uuidString)"
        try switchLibrary(to: other)

        registry.simulateAccountReset(other)
        await drainMainQueueAsync()

        XCTAssertEqual(sut.currentBook?.identifier, "book-a")
        await finishOpens()
    }

    func testLibraryReset_AfterARecoveryReopenInTheNewLibrary_StillStopsTheBook() async throws {
        let book = downloadedBook("book-a")
        await startParkedOpen(book)
        try switchLibrary(to: "lib-b-\(UUID().uuidString)", loaded: true)
        let index = adapters.count
        Task { _ = await self.sut.reopen(book, because: .recovery) }
        await awaitConditionAsync { self.adapters.count > index && self.adapters[index].resolveCallCount == 1 }

        registry.simulateAccountReset(account.uuid)

        await awaitConditionAsync(timeout: 5) { self.sut.currentBook == nil }
        await finishOpens()
    }

    func testLibraryReset_WithABoundPlayer_StopsTheSession() async throws {
        _ = try await bindPlayer()

        registry.simulateAccountReset(account.uuid)

        await awaitConditionAsync(timeout: 5) { self.sut.manager == nil && self.sut.currentBook == nil }
        await finishOpens()
    }

    func testBookReturn_OfTheBoundBook_StopsTheSession() async throws {
        let book = try await bindPlayer()

        registry.setState(.unregistered, for: book.identifier)

        await awaitConditionAsync(timeout: 5) { self.sut.manager == nil && self.sut.currentBook == nil }
        await finishOpens()
    }

    /// The patron opens the book again from the newly selected library: it now
    /// belongs to that library, and that library's sign-out stops it.
    func testPatronOpen_OfTheBoundBookAfterASwitch_BelongsToTheNewLibrary() async throws {
        let book = try await bindPlayer()
        let other = "lib-b-\(UUID().uuidString)"
        try switchLibrary(to: other, loaded: true)
        let index = adapters.count
        startOpen(book)
        await awaitConditionAsync { self.adapters.count > index && self.adapters[index].resolveCallCount == 1 }

        registry.simulateAccountReset(other)

        await awaitConditionAsync(timeout: 5) { self.sut.currentBook == nil }
        await finishOpens()
    }

    /// The patron switches library while the book still loads: the player
    /// built when the load ends writes under the library the open read, not
    /// under the library selected by then.
    func testLibrarySwitchDuringTheLoad_PlayerKeepsTheLibraryTheOpenRead() async throws {
        let book = downloadedBook("book-a")
        let index = adapters.count
        await startParkedOpen(book)
        try switchLibrary(to: "lib-b-\(UUID().uuidString)")
        adapters[index].complete(with: .success((json: try playableManifest(id: "book-a"), decryptor: nil)))
        await awaitConditionAsync { self.sut.manager != nil }

        let logic = try XCTUnwrap(sut.manager?.bookmarkDelegate as? AudiobookBookmarkBusinessLogic)
        let pinned = Mirror(reflecting: logic).children.first { $0.label == "accountId" }?.value as? String?

        XCTAssertEqual(pinned, .some(account.uuid))
        await finishOpens()
    }

    /// The player built at open gets the library the session read for that
    /// open, so its positions and annotations go to that library also after a
    /// later switch (the bookmark logic keeps it for its lifetime).
    func testPlayerBuiltAtOpen_KeepsTheLibraryTheSessionOpenedFrom() async throws {
        _ = try await bindPlayer()

        let logic = try XCTUnwrap(sut.manager?.bookmarkDelegate as? AudiobookBookmarkBusinessLogic)
        let pinned = Mirror(reflecting: logic).children.first { $0.label == "accountId" }?.value as? String?

        XCTAssertEqual(pinned, .some(account.uuid))
        await finishOpens()
    }

    func testLibraryReset_WithNothingOpen_LeavesTheSessionIdle() async {
        registry.simulateAccountReset(account.uuid)
        await drainMainQueueAsync()

        XCTAssertNil(sut.currentBook)
        XCTAssertEqual(sut.state, .idle)
    }
}
