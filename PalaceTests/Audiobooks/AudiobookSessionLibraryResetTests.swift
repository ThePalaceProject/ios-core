//
//  AudiobookSessionLibraryResetTests.swift
//  PalaceTests
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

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

    override func tearDownWithError() throws {
        restoreSwitches.reversed().forEach { $0() }
        restoreSwitches.removeAll()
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
        adapters[index].complete(with: .success((json: Self.playableManifest(id: id), decryptor: nil)))
        await awaitConditionAsync { self.sut.manager != nil }
        XCTAssertEqual(sut.currentBook?.identifier, id, "PRECONDITION: the player is bound")
        return book
    }

    private static func playableManifest(id: String) -> [String: Any] {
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
                ["title": "One", "href": "https://example.com/one.mp3", "duration": 100, "type": "audio/mpeg"],
                ["title": "Two", "href": "https://example.com/two.mp3", "duration": 200, "type": "audio/mpeg"]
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

    /// The bound player's bookmark logic keeps the library the book was opened
    /// from after a switch, so its position and annotations stay there.
    func testBoundBook_AfterALibrarySwitch_KeepsItsLibraryForPositions() async throws {
        _ = try await bindPlayer()
        try switchLibrary(to: "lib-b-\(UUID().uuidString)")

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
