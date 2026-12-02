//
//  TPPPDFDocumentMetadataCloseTests.swift
//  PalaceTests
//
//  Leaving the PDF reader saves a page the one-second debounce has not saved
//  yet, then asks the position writer to post its queued page now (PP-5595).
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
import PalaceReadingPosition
import PalaceBookModel
@testable import Palace

@MainActor
final class TPPPDFDocumentMetadataCloseTests: XCTestCase {

    private var registry: TPPBookRegistryMock!
    private var writer: CloseRecordingWriter!
    private var sync: SyncSwitch!
    private var book: TPPBook!

    override func setUp() {
        super.setUp()
        registry = TPPBookRegistryMock()
        writer = CloseRecordingWriter()
        sync = SyncSwitch()
        book = TPPBookMocker.snapshotEPUB()
        registry.addBook(book, state: .downloadSuccessful)
    }

    /// Sync stays off during init so the server fetches in init do not run;
    /// tests turn it on afterwards when they need the server path.
    private func makeMetadata() -> TPPPDFDocumentMetadata {
        let sync = self.sync!
        return TPPPDFDocumentMetadata(
            with: book,
            bookRegistry: registry,
            positionWriter: writer,
            syncPermitted: { sync.isOn }
        )
    }

    /// A page turned just before close is posted, then the writer is flushed.
    func testStoreFinalPositionAndFlush_unsavedPageChange_postsItThenFlushes() async {
        let metadata = makeMetadata()
        sync.isOn = true
        await writer.setSaveDelay(nanoseconds: 300_000_000)
        metadata.currentPage = 9

        await metadata.storeFinalPositionAndFlush().value

        let events = await writer.events
        XCTAssertEqual(events, ["save", "flush:\(book.identifier)"])
        XCTAssertEqual(registry.location(forIdentifier: book.identifier)?.pageNumber, 9)
    }

    /// A page already saved is not posted again; close only flushes.
    func testStoreFinalPositionAndFlush_pageAlreadySaved_onlyFlushes() async {
        let metadata = makeMetadata()
        sync.isOn = true

        await metadata.storeFinalPositionAndFlush().value

        let events = await writer.events
        XCTAssertEqual(events, ["flush:\(book.identifier)"])
    }

    /// A page the debounce already saved is not posted again on close.
    func testStoreFinalPositionAndFlush_pageSavedByDebounce_onlyFlushes() async {
        let metadata = makeMetadata()
        sync.isOn = true
        metadata.currentPage = 9
        metadata.setCurrentPage(9)
        // The debounced save posts from its own task; wait until it reached the writer.
        for _ in 0..<200 where await !writer.events.contains("save") {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        await metadata.storeFinalPositionAndFlush().value

        let events = await writer.events
        XCTAssertEqual(events, ["save", "flush:\(book.identifier)"], "close must not post the debounced page again")
    }

    /// The reader hides the tab bar, so it closes before another library can be
    /// selected. A page post is still unanswered when the patron closes the
    /// book in library A and then selects library B. When that answer arrives,
    /// library A keeps the final page and B gets nothing.
    func testLateAnswerToAnEarlierPagePost_afterCloseThenSwitchToB_keepsTheFinalPageInLibraryA() async throws {
        let accountA = "pdf-A-\(UUID().uuidString)"
        let accountB = "pdf-B-\(UUID().uuidString)"
        let fixture = PositionRegistryFixture(account: accountA)
        defer { fixture.removeFiles() }
        await fixture.load(accountA)
        fixture.registry.addBook(book, location: nil, state: .downloadSuccessful, fulfillmentId: nil,
                                 readiumBookmarks: nil, genericBookmarks: nil)
        await fixture.awaitPersistence()
        let heldWriter = HeldFirstAnswerWriter(firstAnswer: "earlier-annotation")
        let sync = self.sync!
        var metadata: TPPPDFDocumentMetadata? = TPPPDFDocumentMetadata(
            with: book, bookRegistry: fixture.registry, positionWriter: heldWriter, syncPermitted: { sync.isOn })
        sync.isOn = true
        let id = book.identifier

        metadata?.setCurrentPage(3)
        await heldWriter.untilFirstSent()
        metadata?.currentPage = 9
        let close = try XCTUnwrap(metadata).storeFinalPositionAndFlush()
        weak var closedMetadata = metadata
        metadata = nil
        XCTAssertNil(closedMetadata, "premise: the page subscription leaves with the reader")
        await close.value
        await fixture.awaitPersistence()
        let eventsAtClose = await heldWriter.events
        XCTAssertEqual(eventsAtClose, ["send:first", "save", "flush:\(id)"],
                       "the close saves the final page, then flushes, before the earlier answer arrives")
        XCTAssertEqual(persistedPage(fixture, accountA), 9, "premise: the close saved the final page in library A")
        let switched = await fixture.select(accountB)
        XCTAssertTrue(switched, "premise: library B loaded")

        await heldWriter.releaseFirstAnswer()
        await heldWriter.untilFirstAnswered()
        await fixture.awaitPersistence()

        let events = await heldWriter.events
        XCTAssertEqual(events, ["send:first", "save", "flush:\(id)", "answer:first"], "a close does not cancel")
        XCTAssertEqual(persistedPage(fixture, accountA), 9, "the earlier answer must not roll library A back on disk")
        XCTAssertNil(fixture.registry.location(forIdentifier: id), "library B's shelf gets no book of A")
        XCTAssertNil(fixture.persistedLocations(accountB)?[id], "library B's file gets no book of A")
        let reselected = await fixture.select(accountA)
        XCTAssertTrue(reselected, "premise: library A loaded again")
        XCTAssertEqual(fixture.registry.location(forIdentifier: id)?.pageNumber, 9,
                       "reopening in library A, offline, starts from the final page")
    }

    private func persistedPage(_ fixture: PositionRegistryFixture, _ account: String) -> Int? {
        guard let string = fixture.persistedLocations(account)?[book.identifier] else { return nil }
        return TPPBookLocation(locationString: string, renderer: "test")?.pageNumber
    }

    /// With sync off the page is saved on the device only, and the flush finds nothing to send.
    func testStoreFinalPositionAndFlush_syncOff_savesLocallyAndPostsNothing() async {
        let metadata = makeMetadata()
        metadata.currentPage = 9

        await metadata.storeFinalPositionAndFlush().value

        let events = await writer.events
        XCTAssertEqual(events, ["flush:\(book.identifier)"])
        XCTAssertEqual(registry.location(forIdentifier: book.identifier)?.pageNumber, 9)
    }
}

private final class SyncSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var isOn: Bool {
        get { lock.lock(); defer { lock.unlock() }; return on }
        set { lock.lock(); defer { lock.unlock() }; on = newValue }
    }
}

/// Records saves (when they return) and flushes in order.
private actor CloseRecordingWriter: PositionWriter {
    private(set) var events: [String] = []
    private var saveDelay: UInt64 = 0

    /// Holds each save open, so a flush that does not wait for it lands first.
    func setSaveDelay(nanoseconds: UInt64) { saveDelay = nanoseconds }

    func save(_ snapshot: PositionSnapshot) async throws -> ServerPositionID? {
        if saveDelay > 0 { try? await Task.sleep(nanoseconds: saveDelay) }
        events.append("save")
        return nil
    }

    func load(for bookID: String) async throws -> PositionSnapshot? { nil }

    func cancel(for bookID: String) async {}

    func flush(for bookID: String) async {
        events.append("flush:\(bookID)")
    }
}
