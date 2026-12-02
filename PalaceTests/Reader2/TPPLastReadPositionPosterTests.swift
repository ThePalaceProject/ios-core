//  TPPLastReadPositionPosterTests.swift
//
//  `TPPLastReadPositionPoster` rejects locators with zero progression and no CSS
//  selector (`shouldStore`), saves the locator via `bookRegistry.setLocation`,
//  and hands a `PositionSnapshot` to the injected `PositionWriter`. Throttling
//  lives in `PositionWriter` (tested in its package); these tests cover the
//  poster's delegation and the snapshot shape.

import XCTest
import ReadiumShared
import PalaceCatalog
import PalaceReadingPosition
@testable import Palace
import PalaceBookModel

// MARK: - Spy PositionWriter

private actor SpyPositionWriter: PositionWriter {
    private(set) var savedSnapshots: [PositionSnapshot] = []
    private(set) var loadedBookIDs: [String] = []
    private(set) var cancelledBookIDs: [String] = []
    /// Saves and flushes in call order, as "save" and "flush:<bookID>".
    private(set) var events: [String] = []
    private var savedThrows: Error?

    func setSaveError(_ error: Error?) { savedThrows = error }

    func save(_ snapshot: PositionSnapshot) async throws -> ServerPositionID? {
        savedSnapshots.append(snapshot)
        events.append("save")
        if let err = savedThrows { throw err }
        return "spy-server-id"
    }

    func load(for bookID: String) async throws -> PositionSnapshot? {
        loadedBookIDs.append(bookID)
        return nil
    }

    func cancel(for bookID: String) async {
        cancelledBookIDs.append(bookID)
    }

    func flush(for bookID: String) async {
        events.append("flush:\(bookID)")
    }
}

/// Holds every `save` until `open()` is called, so a test can act while a post
/// is still running.
private actor PostGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private actor GatedPositionWriter: PositionWriter {
    private let gate: PostGate
    private(set) var savedSnapshots: [PositionSnapshot] = []
    private(set) var events: [String] = []

    init(gate: PostGate) { self.gate = gate }

    func save(_ snapshot: PositionSnapshot) async throws -> ServerPositionID? {
        await gate.wait()
        savedSnapshots.append(snapshot)
        events.append("save")
        return "gated-server-id"
    }

    func load(for bookID: String) async throws -> PositionSnapshot? { nil }

    func cancel(for bookID: String) async {}

    func flush(for bookID: String) async {
        events.append("flush:\(bookID)")
    }
}

// Deliberately NOT @MainActor: the code under test is nonisolated and the
// fixtures (Publication / TPPBook / factory) are non-Sendable — driving them
// from a @MainActor test is a Swift 6 sending error, while from a
// nonisolated test everything stays in one isolation domain. No UI here.
final class TPPLastReadPositionPosterTests: XCTestCase {

    // MARK: - Properties

    private var bookRegistryMock: TPPBookRegistryMock!
    private var testBook: TPPBook!
    private var publication: Publication!
    private var spyWriter: SpyPositionWriter!
    // `nonisolated(unsafe)`: the poster is a plain (nonisolated) class touched only
    // serially across setUp→test→tearDown on the main thread, so awaiting its
    // `awaitPendingWrites()` join seam must not be treated as sending a @MainActor
    // property across an isolation boundary (Swift 6 "sending 'self.poster'" error).
    nonisolated(unsafe) private var poster: TPPLastReadPositionPoster!

    // MARK: - Setup

    // async setUp adopts the class's @MainActor isolation so the @MainActor
    // createTestPublication() result is not returned to a nonisolated context.
    override func setUp() async throws {
        try await super.setUp()

        bookRegistryMock = TPPBookRegistryMock()
        testBook = createTestBook()
        publication = createTestPublication()
        spyWriter = SpyPositionWriter()

        bookRegistryMock.addBook(
            testBook,
            location: nil,
            state: .downloadSuccessful,
            fulfillmentId: nil,
            readiumBookmarks: nil,
            genericBookmarks: nil
        )

        poster = TPPLastReadPositionPoster(
            book: testBook,
            publication: publication,
            bookRegistryProvider: bookRegistryMock,
            positionWriter: spyWriter
        )
    }

    override func tearDownWithError() throws {
        poster = nil
        publication = nil
        testBook = nil
        bookRegistryMock?.registry = [:]
        bookRegistryMock = nil
        spyWriter = nil
        try super.tearDownWithError()
    }

    // MARK: - Throttling Interval Sentinel

    /// `TPPLastReadPositionPoster.throttlingInterval` is the shared 15s
    /// contract value pinned at `PalaceTests/Reader/EPUBPositionTests:114`.
    /// If this constant drifts, the SPM-side `RemotePositionWriter` default
    /// drifts with it — both are 15.0 by contract.
    func testThrottlingInterval_isLockedAtFifteenSeconds() {
        XCTAssertEqual(TPPLastReadPositionPoster.throttlingInterval, 15.0,
                       "Throttle window is contract-locked at 15s")
    }

    // MARK: - Store: shouldStore predicate

    func testStoreReadPosition_zeroProgressionNoCssSelector_doesNotStore() async throws {
        let locator = createLocator(
            href: "/chapter1.xhtml",
            progression: nil,
            totalProgression: 0
        )

        bookRegistryMock.setLocation(nil, forIdentifier: testBook.identifier)
        poster.storeReadPosition(locator: locator)

        // Join the actual write path deterministically. `shouldStore` rejects
        // this locator so no Task is spawned; awaiting the (nil) pending task
        // is a correct no-op that still asserts nothing was persisted.
        for task in poster.pendingWriteTasksForTesting() { await task.value }

        XCTAssertNil(bookRegistryMock.location(forIdentifier: testBook.identifier),
                     "Zero progression + no CSS selector must not persist locally")
        let saved = await spyWriter.savedSnapshots
        XCTAssertTrue(saved.isEmpty,
                      "Zero progression + no CSS selector must not delegate to writer")
    }

    func testStoreReadPosition_zeroProgressionWithCssSelector_storesLocally_andDelegates() async throws {
        let locations = Locator.Locations(
            totalProgression: 0,
            otherLocations: ["cssSelector": "#heading"]
        )
        let locator = Locator(
            href: AnyURL(string: "/chapter1.xhtml")!,
            mediaType: .xhtml,
            locations: locations
        )

        poster.storeReadPosition(locator: locator)
        for task in poster.pendingWriteTasksForTesting() { await task.value }

        XCTAssertNotNil(bookRegistryMock.location(forIdentifier: testBook.identifier))
        let saved = await spyWriter.savedSnapshots
        XCTAssertEqual(saved.count, 1, "CSS-selector locator must reach the writer")
        XCTAssertEqual(saved.first?.bookID, testBook.identifier)
        XCTAssertEqual(saved.first?.format, .epubLocator)
    }

    // MARK: - Store: happy path

    func testStoreReadPosition_validLocator_savesLocally_andDelegatesToWriter() async throws {
        let locator = createLocator(
            href: "/chapter1.xhtml",
            progression: 0.5,
            totalProgression: 0.25
        )

        poster.storeReadPosition(locator: locator)
        for task in poster.pendingWriteTasksForTesting() { await task.value }

        // Local registry write
        XCTAssertNotNil(bookRegistryMock.location(forIdentifier: testBook.identifier))

        // Writer delegation
        let saved = await spyWriter.savedSnapshots
        XCTAssertEqual(saved.count, 1)
        let snapshot = try XCTUnwrap(saved.first)
        XCTAssertEqual(snapshot.bookID, testBook.identifier)
        XCTAssertEqual(snapshot.format, .epubLocator)
        let payloadString = String(data: snapshot.payload, encoding: .utf8) ?? ""
        XCTAssertTrue(payloadString.contains("/chapter1.xhtml"),
                      "Payload must carry the locator JSON; got \(payloadString)")
    }

    /// PP-5138: the payload handed to the writer becomes the annotation's
    /// `selector.value` verbatim, so it must be a spec `LocatorHrefProgression`.
    /// It used to be `locator.jsonString()` — the Readium shape, which carries
    /// neither `@type` nor `progressWithinChapter`, and which the Android
    /// client parses as a legacy CFI locator and then discards for EPUBs.
    func testStoreReadPosition_postedPayloadIsASpecLocatorHrefProgression() async throws {
        let locator = createLocator(
            href: "/chapter1.xhtml",
            progression: 0.5,
            totalProgression: 0.25
        )

        poster.storeReadPosition(locator: locator)
        for task in poster.pendingWriteTasksForTesting() { await task.value }

        let saved = await spyWriter.savedSnapshots
        let snapshot = try XCTUnwrap(saved.first)
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: snapshot.payload) as? [String: Any],
            "the posted payload must be a JSON object"
        )

        XCTAssertEqual(json["@type"] as? String, "LocatorHrefProgression",
                       "an untyped locator is read as LocatorLegacyCFI and dropped by the Android EPUB reader")
        XCTAssertEqual(json["href"] as? String, "/chapter1.xhtml")
        XCTAssertEqual(json["progressWithinChapter"] as? Double, 0.5,
                       "progressWithinChapter is required by the spec schema")
        XCTAssertNil(json["locations"],
                     "`locations` is the Readium shape and must not reach the wire")
    }

    /// The bytes posted to the server and the bytes written to the local
    /// registry must be the same position. They were two different dialects,
    /// which is what made the sync prompt unable to settle.
    func testStoreReadPosition_postedPayloadMatchesLocalRegistryBytes() async throws {
        let locator = createLocator(
            href: "/chapter1.xhtml",
            progression: 0.5,
            totalProgression: 0.25
        )

        poster.storeReadPosition(locator: locator)
        for task in poster.pendingWriteTasksForTesting() { await task.value }

        let saved = await spyWriter.savedSnapshots
        let snapshot = try XCTUnwrap(saved.first)
        let posted = String(data: snapshot.payload, encoding: .utf8)
        let stored = bookRegistryMock.location(forIdentifier: testBook.identifier)?.locationString

        XCTAssertEqual(posted, stored,
                       "the position posted to the server must be the position stored locally")
    }

    func testStoreReadPosition_writerThrows_doesNotCrash_localStateUnaffected() async throws {
        await spyWriter.setSaveError(PositionWriterError.networkUnavailable)
        let locator = createLocator(
            href: "/chapter2.xhtml",
            progression: 0.75,
            totalProgression: 0.5
        )

        poster.storeReadPosition(locator: locator)
        for task in poster.pendingWriteTasksForTesting() { await task.value }

        XCTAssertNotNil(bookRegistryMock.location(forIdentifier: testBook.identifier),
                        "Writer failures must not roll back the local registry write")
    }

    // MARK: - Multiple calls

    func testStoreReadPosition_multipleCalls_eachDelegatesToWriter() async throws {
        let locator1 = createLocator(href: "/chapter1.xhtml", progression: 0.25, totalProgression: 0.1)
        let locator2 = createLocator(href: "/chapter2.xhtml", progression: 0.5, totalProgression: 0.3)

        poster.storeReadPosition(locator: locator1)
        poster.storeReadPosition(locator: locator2)
        // Both spawned tasks are retained; drain BOTH before reading the spy.
        for task in poster.pendingWriteTasksForTesting() { await task.value }

        let saved = await spyWriter.savedSnapshots
        XCTAssertEqual(saved.count, 2,
                       "Poster always delegates to writer; throttling is the writer's job")
        XCTAssertTrue(saved.allSatisfy { $0.bookID == testBook.identifier })
    }

    // MARK: - Write-task ownership (PP-5554)

    /// Each finished post must leave the poster's task set; before PP-5554 the
    /// poster kept one handle per accepted page turn for the whole session.
    func testStoreReadPosition_manyAcceptedLocators_keepsNoFinishedWriteTasks() async throws {
        let turns = 50
        for index in 1...turns {
            let fraction = Double(index) / Double(turns + 1)
            poster.storeReadPosition(locator: createLocator(
                href: "/chapter1.xhtml",
                progression: fraction,
                totalProgression: fraction
            ))
        }

        for task in poster.pendingWriteTasksForTesting() { await task.value }

        let saved = await spyWriter.savedSnapshots
        XCTAssertEqual(saved.count, turns, "every accepted locator must still reach the writer")
        XCTAssertEqual(poster.liveWriteTaskCountForTesting, 0,
                       "finished posts must not stay in the poster's task set")
    }

    /// Closing the reader while a post is still running saves the final position
    /// locally and keeps the running post joinable until it finishes.
    func testStoreFinalPositionAndFlush_whilePostIsRunning_keepsPostJoinableUntilItFinishes() async throws {
        let gate = PostGate()
        let gatedWriter = GatedPositionWriter(gate: gate)
        let gatedPoster = TPPLastReadPositionPoster(
            book: testBook,
            publication: publication,
            bookRegistryProvider: bookRegistryMock,
            positionWriter: gatedWriter
        )

        gatedPoster.storeReadPosition(locator: createLocator(
            href: "/chapter1.xhtml", progression: 0.5, totalProgression: 0.25))
        gatedPoster.storeFinalPositionAndFlush(locator: createLocator(
            href: "/chapter2.xhtml", progression: 0.5, totalProgression: 0.6))

        XCTAssertEqual(gatedPoster.liveWriteTaskCountForTesting, 3,
                       "the two posts and the close flush must stay owned and joinable")
        let stored = bookRegistryMock.location(forIdentifier: testBook.identifier)?.locationString ?? ""
        XCTAssertTrue(stored.contains("/chapter2.xhtml"),
                      "close must save the final position locally without waiting for the server")

        await gate.open()
        for task in gatedPoster.pendingWriteTasksForTesting() { await task.value }

        let saved = await gatedWriter.savedSnapshots
        XCTAssertEqual(saved.count, 2, "both posts must complete after the reader closes")
        XCTAssertEqual(gatedPoster.liveWriteTaskCountForTesting, 0,
                       "each post must leave the task set once it finishes")
    }

    // MARK: - Send the last position on close (PP-5595)

    /// Close hands the final position to the writer, then asks it to send what it queued.
    func testStoreFinalPositionAndFlush_savesFinalPositionThenFlushesTheWriter() async throws {
        poster.storeFinalPositionAndFlush(locator: createLocator(
            href: "/chapter2.xhtml", progression: 0.5, totalProgression: 0.6))

        for task in poster.pendingWriteTasksForTesting() { await task.value }

        let events = await spyWriter.events
        XCTAssertEqual(events, ["save", "flush:\(testBook.identifier)"])
    }

    /// The flush waits for running saves, so a save still deciding cannot queue after it.
    func testStoreFinalPositionAndFlush_whileSavesAreHeld_flushesOnlyAfterTheyFinish() async throws {
        let gate = PostGate()
        let gatedWriter = GatedPositionWriter(gate: gate)
        let gatedPoster = TPPLastReadPositionPoster(
            book: testBook,
            publication: publication,
            bookRegistryProvider: bookRegistryMock,
            positionWriter: gatedWriter
        )

        gatedPoster.storeReadPosition(locator: createLocator(
            href: "/chapter1.xhtml", progression: 0.5, totalProgression: 0.25))
        gatedPoster.storeFinalPositionAndFlush(locator: createLocator(
            href: "/chapter2.xhtml", progression: 0.5, totalProgression: 0.6))

        await gate.open()
        for task in gatedPoster.pendingWriteTasksForTesting() { await task.value }

        let events = await gatedWriter.events
        XCTAssertEqual(events, ["save", "save", "flush:\(testBook.identifier)"])
    }

    // MARK: - A late server answer after a library switch

    /// The reader hides the tab bar, so it closes before another library can be
    /// selected. A post made while reading is still unanswered when the patron
    /// closes the book in library A and then selects library B. When that
    /// answer arrives, library A keeps the final position and B gets nothing.
    func testLateAnswerToAnEarlierPost_afterCloseThenSwitchToB_keepsTheFinalPositionInLibraryA() async throws {
        let accountA = "epub-A-\(UUID().uuidString)"
        let accountB = "epub-B-\(UUID().uuidString)"
        let fixture = PositionRegistryFixture(account: accountA)
        defer { fixture.removeFiles() }
        await fixture.load(accountA)
        fixture.registry.addBook(testBook, location: nil, state: .downloadSuccessful, fulfillmentId: nil,
                                 readiumBookmarks: nil, genericBookmarks: nil)
        await fixture.awaitPersistence()
        let writer = HeldFirstAnswerWriter(firstAnswer: "earlier-annotation")
        let poster = TPPLastReadPositionPoster(
            book: testBook,
            publication: publication,
            bookRegistryProvider: fixture.registry,
            positionWriter: writer
        )
        let id = testBook.identifier

        poster.storeReadPosition(locator: createLocator(
            href: "/chapter1.xhtml", progression: 0.5, totalProgression: 0.25))
        await writer.untilFirstSent()
        poster.storeFinalPositionAndFlush(locator: createLocator(
            href: "/chapter3.xhtml", progression: 0.5, totalProgression: 0.9))
        await fixture.awaitPersistence()
        XCTAssertTrue(fixture.persistedLocations(accountA)?[id]?.contains("chapter3.xhtml") == true,
                      "premise: the close saved the final position in library A")
        let switched = await fixture.select(accountB)
        XCTAssertTrue(switched, "premise: library B loaded")

        await writer.releaseFirstAnswer()
        for task in poster.pendingWriteTasksForTesting() { await task.value }
        await fixture.awaitPersistence()

        let events = await writer.events
        XCTAssertEqual(events.sorted(), ["answer:first", "flush:\(id)", "save", "send:first"],
                       "both posts and one flush, and a close does not cancel")
        XCTAssertEqual(events.last, "flush:\(id)", "the flush waits for the earlier post")
        XCTAssertTrue(fixture.persistedLocations(accountA)?[id]?.contains("chapter3.xhtml") == true,
                      "the earlier answer must not roll library A back on disk")
        XCTAssertNil(fixture.registry.location(forIdentifier: id), "library B's shelf gets no book of A")
        XCTAssertNil(fixture.persistedLocations(accountB)?[id], "library B's file gets no book of A")
        let reselected = await fixture.select(accountA)
        XCTAssertTrue(reselected, "premise: library A loaded again")
        XCTAssertTrue(fixture.registry.location(forIdentifier: id)?.locationString.contains("chapter3.xhtml") == true,
                      "reopening in library A, offline, starts from the final position")
    }

    /// A close with no usable locator still sends the position queued earlier.
    func testStoreFinalPositionAndFlush_withoutLocator_stillFlushesTheWriter() async throws {
        poster.storeFinalPositionAndFlush(locator: nil)

        for task in poster.pendingWriteTasksForTesting() { await task.value }

        let events = await spyWriter.events
        XCTAssertEqual(events, ["flush:\(testBook.identifier)"])
    }

    // MARK: - shouldStore Predicate Boundary Tests (P0 #1)
    //
    // The shouldStore predicate is the gate between "the WKWebView fired a
    // locator-change event" and "we persist that position to the registry +
    // post it as the last-read-position annotation". Two real bugs we are
    // closing here:
    //
    //   * Pre-render junk persistence — Readium fires an initial
    //     locator-change with `totalProgression == nil` *before* the
    //     WKWebView has laid out the document. The old predicate
    //     `progression > 0 ?? 0` treated nil as 0, so the cssSelector
    //     escape-hatch alone was enough to persist garbage, blowing away
    //     the user's real last-read position.
    //
    //   * Zero-progression chapter-start persistence — at exactly the
    //     first paint of a chapter `totalProgression == 0.0`. The old
    //     predicate rejected that (good) but accepted it the moment ANY
    //     cssSelector was attached, even if the locator hadn't actually
    //     rendered. We now require BOTH: `totalProgression != nil` AND
    //     either non-zero total progression OR a position OR a cssSelector.

    func testShouldStore_progressionNil_doesNotStore() {
        // totalProgression == nil indicates the WKWebView has not rendered
        // — the locator is pre-paint junk. Even with a cssSelector, we
        // must NOT persist this, or we wipe the patron's real position.
        let locations = Locator.Locations(
            otherLocations: ["cssSelector": "#heading"]
        )
        let locator = Locator(
            href: AnyURL(string: "/chapter1.xhtml")!,
            mediaType: .xhtml,
            locations: locations
        )

        bookRegistryMock.setLocation(nil, forIdentifier: testBook.identifier)
        poster.storeReadPosition(locator: locator)

        XCTAssertNil(bookRegistryMock.location(forIdentifier: testBook.identifier),
                     "nil totalProgression (pre-render) must not persist a position, even with a cssSelector")
    }

    func testShouldStore_progressionExactlyZero_doesNotStore() {
        // totalProgression == 0.0 with no other anchor is the "user opened
        // the book and the very first paint completed" state. Persisting
        // here would overwrite their real saved position with chapter-1
        // start. Reject.
        let locator = createLocator(
            href: "/chapter1.xhtml",
            progression: nil,
            totalProgression: 0
        )

        bookRegistryMock.setLocation(nil, forIdentifier: testBook.identifier)
        poster.storeReadPosition(locator: locator)

        XCTAssertNil(bookRegistryMock.location(forIdentifier: testBook.identifier),
                     "totalProgression == 0 with no cssSelector / position must not persist")
    }

    func testShouldStore_meaningfulProgression_stores() {
        // Regression guard: a legitimate mid-book position must persist.
        let locator = createLocator(
            href: "/chapter2.xhtml",
            progression: 0.5,
            totalProgression: 0.45
        )

        bookRegistryMock.setLocation(nil, forIdentifier: testBook.identifier)
        poster.storeReadPosition(locator: locator)

        XCTAssertNotNil(bookRegistryMock.location(forIdentifier: testBook.identifier),
                        "Meaningful totalProgression (0.45) must persist")
    }

    func testShouldStore_cssSelectorWithRenderedZeroProgression_stores() {
        // CONTRACT DECISION: when totalProgression is non-nil (the WKWebView
        // has rendered) AND a cssSelector is present, we trust the
        // selector — even if total progression is exactly 0.0. This
        // covers the legitimate "first paragraph of chapter, scrolled to
        // a specific element" case.
        let locations = Locator.Locations(
            totalProgression: 0,
            otherLocations: ["cssSelector": "#para-7"]
        )
        let locator = Locator(
            href: AnyURL(string: "/chapter1.xhtml")!,
            mediaType: .xhtml,
            locations: locations
        )

        bookRegistryMock.setLocation(nil, forIdentifier: testBook.identifier)
        poster.storeReadPosition(locator: locator)

        XCTAssertNotNil(bookRegistryMock.location(forIdentifier: testBook.identifier),
                        "Rendered-zero progression WITH cssSelector must persist (CFI anchor)")
    }

    func testShouldStore_positionGreaterThanZero_stores() {
        // PDF / fixed-layout EPUB carry a page `position` instead of
        // continuous progression. A position > 0 must be sufficient
        // to persist even when totalProgression is exactly 0 and there
        // is no cssSelector — otherwise PDF readers can't restore
        // their saved page.
        //
        // Critical: keep totalProgression at 0 AND no cssSelector so
        // the position-branch is the ONLY accepting path. This catches
        // `position > 0 → return true` being changed to `return false`.
        let locations = Locator.Locations(
            totalProgression: 0,
            position: 7
        )
        let locator = Locator(
            href: AnyURL(string: "/chapter1.xhtml")!,
            mediaType: .xhtml,
            locations: locations
        )

        bookRegistryMock.setLocation(nil, forIdentifier: testBook.identifier)
        poster.storeReadPosition(locator: locator)

        XCTAssertNotNil(bookRegistryMock.location(forIdentifier: testBook.identifier),
                        "Locator with explicit position > 0 must persist (even with zero totalProgression and no selector)")
    }

    func testShouldStore_positionZero_doesNotStore() {
        // Boundary guard against the `position > 0 → position >= 0`
        // regression. A locator with `position == 0` and no other anchor
        // must NOT persist — position 0 is the equivalent of "before
        // page 1".
        let locations = Locator.Locations(
            totalProgression: 0,
            position: 0
        )
        let locator = Locator(
            href: AnyURL(string: "/chapter1.xhtml")!,
            mediaType: .xhtml,
            locations: locations
        )

        bookRegistryMock.setLocation(nil, forIdentifier: testBook.identifier)
        poster.storeReadPosition(locator: locator)

        XCTAssertNil(bookRegistryMock.location(forIdentifier: testBook.identifier),
                     "position == 0 with no other anchor must NOT persist")
    }

    func testShouldStore_progressionPositiveButTinyAndRendered_stores() {
        // Boundary guard: any positive totalProgression on a rendered page
        // is enough. The previous predicate also accepted this; the new
        // one keeps the behavior so a regression mutating `> 0` into
        // `>= 0` or similar surfaces in the zero-tests above.
        let locator = createLocator(
            href: "/chapter1.xhtml",
            progression: 0.001,
            totalProgression: 0.001
        )

        bookRegistryMock.setLocation(nil, forIdentifier: testBook.identifier)
        poster.storeReadPosition(locator: locator)

        XCTAssertNotNil(bookRegistryMock.location(forIdentifier: testBook.identifier),
                        "Small but positive totalProgression must persist")
    }

    // MARK: - Helper Methods

    private func createTestBook() -> TPPBook {
        let placeholderUrl = URL(string: "https://test.example.com/book")!
        let acquisition = TPPOPDSAcquisition(
            relation: .generic,
            type: "application/epub+zip",
            hrefURL: placeholderUrl,
            indirectAcquisitions: [],
            availability: TPPOPDSAcquisitionAvailabilityUnlimited()
        )

        return TPPBook(
            acquisitions: [acquisition],
            authors: [TPPBookAuthor(authorName: "Test Author", relatedBooksURL: nil)],
            categoryStrings: [],
            distributor: "",
            identifier: "position-poster-test-book",
            imageURL: nil,
            imageThumbnailURL: nil,
            published: Date(),
            publisher: "",
            subtitle: "",
            summary: "",
            title: "Test Book",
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
    }

    private func createTestPublication() -> Publication {
        let metadata = Metadata(
            title: "Test Book",
            languages: ["en"]
        )

        let readingOrder = [
            Link(href: "/chapter1.xhtml", mediaType: .xhtml),
            Link(href: "/chapter2.xhtml", mediaType: .xhtml),
            Link(href: "/chapter3.xhtml", mediaType: .xhtml)
        ]

        let manifest = Manifest(
            metadata: metadata,
            readingOrder: readingOrder
        )

        return Publication(manifest: manifest)
    }

    private func createLocator(
        href: String,
        progression: Double?,
        totalProgression: Double
    ) -> Locator {
        return Locator(
            href: AnyURL(string: href)!,
            mediaType: .xhtml,
            locations: Locator.Locations(
                progression: progression,
                totalProgression: totalProgression
            )
        )
    }
}
