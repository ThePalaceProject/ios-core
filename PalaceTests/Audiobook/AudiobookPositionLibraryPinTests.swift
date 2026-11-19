//
//  AudiobookPositionLibraryPinTests.swift
//  PalaceTests
//
//  PP-5578: the audiobook session saves its local position to the library it was
//  opened from, so a position saved after the patron selects another library is
//  kept on the device and found when the book is reopened offline.
//

import XCTest
@testable import Palace
@testable import PalaceAudiobookToolkit
import PalaceBookModel
import PalaceReadingPosition
@_spi(Testing) @testable import PalaceBookRegistry

/// The selected library's id only; no library has account details, so the
/// session's annotation posts send nothing.
private final class SelectedLibrary: NSObject, TPPLibraryAccountsProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var selected: String
    private let patron = TPPUserAccountMock()

    init(_ id: String) { selected = id }

    func select(_ id: String) { lock.withLock { selected = id } }

    var currentAccountId: String? { lock.withLock { selected } }
    var tppAccountUUID: String { "" }
    var currentAccount: Account? { nil }
    func account(_ uuid: String) -> Account? { nil }
    func reportSignInProgress(_ progress: SignInProgress) {}
    func userAccount(for libraryUUID: String) -> TPPUserAccount { patron }
    var currentUserAccount: TPPUserAccount { patron }
}

/// Fires once with the server id a save's completion received; `value()`
/// returns it, waiting for the completion if it has not run yet.
private final class CompletionSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var result: String??
    private var waiters: [CheckedContinuation<String?, Never>] = []

    func fire(_ serverID: String?) {
        let pending = lock.withLock { () -> [CheckedContinuation<String?, Never>] in
            result = .some(serverID)
            defer { waiters.removeAll() }
            return waiters
        }
        pending.forEach { $0.resume(returning: serverID) }
    }

    func value() async -> String? {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock { () -> String?? in
                if result == nil { waiters.append(continuation) }
                return result
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

@MainActor
final class AudiobookPositionLibraryPinTests: XCTestCase {

    private let accountA = "pin-A-\(UUID().uuidString)"
    private let accountB = "pin-B-\(UUID().uuidString)"
    private let bookID = "pin-audiobook"
    private var fixture: PositionRegistryFixture!
    private var libraries: SelectedLibrary!
    private var tracks: Tracks!
    private var book: TPPBook!

    override func setUp() async throws {
        try await super.setUp()
        libraries = SelectedLibrary(accountA)
        TPPAnnotations.accountsManagerOverride = libraries
        AnnotationDevice.accountsManagerOverride = libraries
        // A patron who has just signed in to library A: an empty shelf, then a borrow.
        fixture = PositionRegistryFixture(account: accountA)
        await fixture.load(accountA)
        XCTAssertNil(fixture.persistedLocations(accountA), "premise: no registry file before the first borrow")
        book = TPPBookMocker.mockBook(identifier: bookID, title: "Pinned", distributorType: .OpenAccessAudiobook)
        fixture.registry.addBook(book, location: nil, state: .downloadSuccessful, fulfillmentId: nil,
                                 readiumBookmarks: nil, genericBookmarks: nil)
        await fixture.registry._awaitPendingPersistenceForTesting()
        let manifest = try Manifest.from(jsonFileName: ManifestJSON.snowcrash.rawValue, bundle: Bundle(for: type(of: self)))
        tracks = Tracks(manifest: manifest, audiobookID: bookID, token: nil)
    }

    override func tearDown() async throws {
        await fixture.registry._awaitPendingPersistenceForTesting()
        fixture.removeFiles()
        fixture = nil
        TPPAnnotations.accountsManagerOverride = nil
        AnnotationDevice.accountsManagerOverride = nil
        libraries = nil
        tracks = nil
        book = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private var registry: TPPBookRegistry { fixture.registry }

    /// Built the way the audiobook session builds it while library A is selected.
    private func openSession() -> AudiobookBookmarkBusinessLogic {
        AudiobookBookmarkBusinessLogic(book: book, positionTrace: nil, registry: registry,
                                       accountsManager: libraries, debounceInterval: nil)
    }

    /// The session as `openSession` builds it, with a writer the test controls.
    private func openSession(writer: PositionWriter) -> AudiobookBookmarkBusinessLogic {
        AudiobookBookmarkBusinessLogic(book: book, registry: registry, annotationsManager: TPPAnnotationMock(),
                                       positionWriter: writer, debounceInterval: nil,
                                       accountId: libraries.currentAccountId)
    }

    private func position(seconds: Double) -> TrackPosition {
        TrackPosition(track: tracks.tracks[1], timestamp: seconds, tracks: tracks)
    }

    private func select(_ account: String) async {
        libraries.select(account)
        fixture.scope.switchTo(account)
        var loaded = false
        for _ in 0..<1000 {
            if registry.loadedAccountID == account { loaded = true; break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(loaded, "premise: \(account) loaded")
        await registry._awaitPendingPersistenceForTesting()
    }

    private func offsetMilliseconds(in location: TPPBookLocation?) throws -> Int? {
        let dict = try XCTUnwrap(location?.locationStringDictionary())
        return try XCTUnwrap(AudioBookmark.create(locatorData: dict)).readingOrderItemOffsetMilliseconds
    }

    private func persistedOffsetInLibraryA() throws -> Int? {
        let string = try XCTUnwrap(fixture.persistedLocations(accountA)?[bookID])
        return try offsetMilliseconds(in: TPPBookLocation(locationString: string, renderer: "test"))
    }

    private func persistedBookmarkInLibraryA() throws -> AudioBookmark {
        let string = try XCTUnwrap(fixture.persistedLocations(accountA)?[bookID])
        let dict = try XCTUnwrap(TPPBookLocation(locationString: string, renderer: "test")?.locationStringDictionary())
        return try XCTUnwrap(AudioBookmark.create(locatorData: dict))
    }

    /// Restamps library A's saved position an hour ahead, so it is newer than
    /// any answer to a save made during the test whatever second each one
    /// lands in.
    private func stampLibraryAPositionAnHourAhead() async throws {
        let bookmark = try persistedBookmarkInLibraryA()
        let ahead = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
        bookmark.lastSavedTimeStamp = ahead
        registry.setLocation(bookmark.toTPPBookLocation(), forIdentifier: bookID, account: accountA)
        await registry._awaitPendingPersistenceForTesting()
        XCTAssertEqual(try persistedBookmarkInLibraryA().lastSavedTimeStamp, ahead,
                       "premise: library A's position carries the later stamp")
    }

    /// Saves `earlier` and holds the server's answer; closes the player as a
    /// close does, after `switchToB` if set; then releases the late answer.
    /// Returns the server id the earlier save's completion received.
    private func closeWhileAnEarlierAnswerIsHeld(
        writer: HeldFirstAnswerWriter, earlier: TrackPosition, final: TrackPosition, switchToB: Bool
    ) async throws -> String? {
        let session = openSession(writer: writer)
        let answered = CompletionSignal()
        session.saveListeningPosition(at: earlier) { id in answered.fire(id) }
        await writer.untilFirstSent()
        if switchToB { await select(accountB) }

        let flush = await AudiobookSessionManager.settleRemotePosition(logic: session, persistFinalPosition: true) {
            session.saveListeningPosition(at: final, completion: nil)
        }
        await flush?.value
        await registry._awaitPendingPersistenceForTesting()
        let eventsAtClose = await writer.events
        XCTAssertEqual(eventsAtClose, ["send:first", "save", "flush:\(bookID)"],
                       "the close saves the final position, then flushes, before the earlier answer arrives")
        XCTAssertEqual(try persistedOffsetInLibraryA(), 95_000, "the close saved the final position in library A")
        try await stampLibraryAPositionAnHourAhead()

        await writer.releaseFirstAnswer()
        let serverID = await answered.value()
        await registry._awaitPendingPersistenceForTesting()
        return serverID
    }

    // MARK: - Tests

    func testSaveListeningPosition_OpenedInLibraryAThenSwitchedToB_IsReadBackInLibraryA() async throws {
        let session = openSession()
        await select(accountB)

        session.saveListeningPosition(at: position(seconds: 42), completion: nil)
        await session._awaitPositionWriteForTesting()
        await registry._awaitPendingPersistenceForTesting()

        XCTAssertEqual(try persistedOffsetInLibraryA(), 42_000)
        XCTAssertNil(fixture.persistedLocations(accountB)?[bookID], "library B's file gets no book of A")
        await select(accountA)
        XCTAssertEqual(try offsetMilliseconds(in: registry.location(forIdentifier: bookID)), 42_000,
                       "reopening in library A, offline, starts from the position saved after the switch")
    }

    func testSaveListeningPositionSync_OpenedInLibraryAThenSwitchedToB_IsOnDiskInLibraryA() async throws {
        let session = openSession()
        await select(accountB)

        session.saveListeningPositionSync(at: position(seconds: 73))

        XCTAssertEqual(try persistedOffsetInLibraryA(), 73_000)
    }

    /// Opened in library A, an earlier save still waits for the server, and the
    /// patron selects library B while it plays. The close saves the final
    /// position in A and flushes it. The earlier save's answer then arrives:
    /// library A keeps the final position, and B gets nothing of the book.
    func testLateAnswerToAnEarlierSave_afterSwitchToBThenClose_keepsTheFinalPositionInLibraryA() async throws {
        let writer = HeldFirstAnswerWriter(firstAnswer: "earlier-annotation")

        let serverID = try await closeWhileAnEarlierAnswerIsHeld(
            writer: writer, earlier: position(seconds: 20), final: position(seconds: 95), switchToB: true)

        XCTAssertEqual(serverID, "earlier-annotation", "premise: the earlier answer reached its conflict check")
        let events = await writer.events
        XCTAssertEqual(events, ["send:first", "save", "flush:\(bookID)", "answer:first"], "a close does not cancel")
        XCTAssertEqual(try persistedOffsetInLibraryA(), 95_000, "the earlier answer must not roll A back on disk")
        XCTAssertNotEqual(try persistedBookmarkInLibraryA().annotationId, "earlier-annotation")
        XCTAssertNil(registry.location(forIdentifier: bookID), "library B's shelf gets no book of A")
        XCTAssertNil(fixture.persistedLocations(accountB)?[bookID], "library B's file gets no book of A")
        await select(accountA)
        XCTAssertEqual(try offsetMilliseconds(in: registry.location(forIdentifier: bookID)), 95_000,
                       "reopening in library A, offline, starts from the final position")
    }

    /// Control: the same schedule without a library switch. The later stamp
    /// makes A's position the newer one, so the earlier answer is not committed.
    func testLateAnswerToAnEarlierSave_libraryAStillSelected_keepsTheFinalPosition() async throws {
        let writer = HeldFirstAnswerWriter(firstAnswer: "earlier-annotation")

        let serverID = try await closeWhileAnEarlierAnswerIsHeld(
            writer: writer, earlier: position(seconds: 20), final: position(seconds: 95), switchToB: false)

        XCTAssertEqual(serverID, "earlier-annotation", "premise: the earlier answer reached its conflict check")
        XCTAssertEqual(try offsetMilliseconds(in: registry.location(forIdentifier: bookID)), 95_000,
                       "the earlier answer must not roll A back in memory")
        XCTAssertEqual(try persistedOffsetInLibraryA(), 95_000, "the earlier answer must not roll A back on disk")
    }

    func testSaveListeningPosition_LibraryAStillSelected_IsStoredInLibraryA() async throws {
        let session = openSession()

        session.saveListeningPosition(at: position(seconds: 17), completion: nil)
        await session._awaitPositionWriteForTesting()
        await registry._awaitPendingPersistenceForTesting()

        XCTAssertEqual(try offsetMilliseconds(in: registry.location(forIdentifier: bookID)), 17_000)
        XCTAssertEqual(try persistedOffsetInLibraryA(), 17_000)
    }
}
