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
    private func switchLibrary(to uuid: String) {
        let publication = OPDS2Publication(
            links: [OPDS2Link(href: "https://example.com/\(uuid)/catalog", rel: "http://opds-spec.org/catalog")],
            metadata: OPDS2Publication.Metadata(id: uuid, title: "Library \(uuid)"),
            images: nil
        )
        restoreSwitches.append(
            container.accountsManager._seedAccountForTesting(Account(publication: publication, imageCache: MockImageCache()))
        )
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

    func testLibraryReset_AfterALibrarySwitch_StopsTheEarlierLibrarysBook() async {
        await startParkedOpen(downloadedBook("book-a"))
        switchLibrary(to: "lib-b-\(UUID().uuidString)")

        registry.simulateAccountReset(account.uuid)

        await awaitConditionAsync(timeout: 5) { self.sut.currentBook == nil }
        await finishOpens()
    }

    func testLibraryReset_OfTheNewlySelectedLibrary_KeepsTheEarlierLibrarysBook() async {
        await startParkedOpen(downloadedBook("book-a"))
        let other = "lib-b-\(UUID().uuidString)"
        switchLibrary(to: other)

        registry.simulateAccountReset(other)
        await drainMainQueueAsync()

        XCTAssertEqual(sut.currentBook?.identifier, "book-a")
        await finishOpens()
    }

    func testLibraryReset_AfterARecoveryReopenInTheNewLibrary_StillStopsTheBook() async {
        let book = downloadedBook("book-a")
        await startParkedOpen(book)
        switchLibrary(to: "lib-b-\(UUID().uuidString)")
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
