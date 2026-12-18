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

    func testLibraryReset_WithNothingOpen_LeavesTheSessionIdle() async {
        registry.simulateAccountReset(account.uuid)
        await drainMainQueueAsync()

        XCTAssertNil(sut.currentBook)
        XCTAssertEqual(sut.state, .idle)
    }
}
