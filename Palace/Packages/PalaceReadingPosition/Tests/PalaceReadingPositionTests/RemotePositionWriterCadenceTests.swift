//
//  RemotePositionWriterCadenceTests.swift
//  PalaceReadingPositionTests
//
//  The server-post cadence: one post per window, one post in flight per book,
//  backoff after a 5xx or timeout, and final posts (flush) that skip the
//  window and the backoff. Uses the doubles from
//  RemotePositionWriterOwnershipTests; every wait is bounded.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
@testable import PalaceReadingPosition

final class RemotePositionWriterCadenceTests: XCTestCase {

    private var clock: FrozenClock!
    private var scheduler: ManualFlushScheduler!
    private var adapter: GatedAdapter!
    private var background: FakeBackgroundTasks!
    private var writer: RemotePositionWriter!

    override func setUp() {
        super.setUp()
        clock = FrozenClock(start: Date(timeIntervalSince1970: 1_000))
        scheduler = ManualFlushScheduler()
        adapter = GatedAdapter()
        background = FakeBackgroundTasks()
        writer = RemotePositionWriter(
            network: adapter,
            throttle: 60,
            clock: clock.now,
            scheduleFlush: scheduler.schedule,
            backgroundTasks: background.hooks
        )
    }

    override func tearDown() {
        adapter.releaseAll()
        writer = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func snapshot(_ bookID: String, _ payload: String) -> PositionSnapshot {
        PositionSnapshot(bookID: bookID, format: .audiobook, payload: Data(payload.utf8),
                         timestamp: Date(), device: "device-1")
    }

    private func startSave(_ payload: String, book: String = "book-A") -> Task<ServerPositionID?, Error> {
        let writer = self.writer!
        let snapshot = self.snapshot(book, payload)
        return Task { try await writer.save(snapshot) }
    }

    private func save(_ payload: String, book: String = "book-A", line: UInt = #line) async throws -> ServerPositionID? {
        let task = startSave(payload, book: book)
        return try await bounded("save \(payload)", line: line) { try await task.value }
    }

    private func waitPosts(_ count: Int, line: UInt = #line) async throws {
        let adapter = self.adapter!
        try await bounded("\(count) posts reaching the adapter", line: line) { await adapter.waitForPosts(count) }
    }

    /// Waits until every post has returned and the writer has recorded how it ended.
    private func settle(line: UInt = #line) async throws {
        let adapter = self.adapter!
        let writer = self.writer!
        try await bounded("posts settling", line: line) {
            await adapter.waitForAllCallsToReturn()
            for task in await writer.ownedFlushTasks() { await task.value }
            await writer.waitForQueue()
        }
    }

    /// Returns once a flush has asked for a final post behind the one in flight.
    private func waitForFinalRequest(_ bookID: String = "book-A", line: UInt = #line) async throws {
        let writer = self.writer!
        try await bounded("the final post being requested", line: line) { await writer.waitForFinalRequest(for: bookID) }
    }

    private func startFlush(_ bookID: String = "book-A") -> Task<Void, Never> {
        let writer = self.writer!
        return Task { await writer.flush(for: bookID) }
    }

    /// Fails the post a save started after `seconds` and checks the save throws.
    private func failSavePost(_ save: Task<ServerPositionID?, Error>, with error: PositionWriterError,
                              after seconds: TimeInterval, line: UInt = #line) async throws {
        clock.advance(by: seconds)
        adapter.failNext(error)
        do {
            _ = try await bounded("the failing save", line: line) { try await save.value }
            XCTFail("the save should throw \(error)", line: line)
        } catch let thrown as PositionWriterError {
            XCTAssertEqual(thrown, error, line: line)
        }
    }

    /// The first save posts at once and fails with `error` 30 s later (a
    /// CloudFront 504 arrives after ~30 s); then a save 1 s later queues.
    /// Returns the delay of the timer that save scheduled.
    private func firstPostFailsThenSaveQueues(_ error: PositionWriterError) async throws -> TimeInterval? {
        let first = startSave("p0")
        try await waitPosts(1)
        try await failSavePost(first, with: error, after: 30)
        clock.advance(by: 1)
        let id = try await save("q1")
        XCTAssertNil(id, "a save during the wait queues")
        return scheduler.delays.last
    }

    /// Fires the queued post's timer, fails that post 30 s later, and queues
    /// a new save 1 s after. Returns the new timer's delay.
    private func timerPostFailsThenSaveQueues(_ error: PositionWriterError, posts: Int, next: String) async throws -> TimeInterval? {
        clock.advance(by: scheduler.delays.last ?? 0)
        scheduler.fireAll()
        try await waitPosts(posts)
        clock.advance(by: 30)
        adapter.failNext(error)
        try await settle()
        clock.advance(by: 1)
        let id = try await save(next)
        XCTAssertNil(id, "a save during the wait queues")
        return scheduler.delays.last
    }

    // MARK: - Periodic cadence

    /// Saves every 15 s inside one 60 s window post once more, with the newest position.
    func testSave_EveryFifteenSecondsInsideTheWindow_PostsOnceWithTheNewest() async throws {
        let first = startSave("t0")
        try await waitPosts(1)
        adapter.releaseNext()
        _ = try await bounded("first save") { try await first.value }

        for payload in ["t15", "t30", "t45"] {
            clock.advance(by: 15)
            let id = try await save(payload)
            XCTAssertNil(id)
        }
        XCTAssertEqual(scheduler.delays, [45], "one timer, for the end of the window")

        scheduler.fireAll()
        try await waitPosts(2)
        XCTAssertEqual(adapter.postedPayloads, ["t0", "t45"])
        XCTAssertEqual(adapter.postedFinals, [false, false], "periodic posts are not final")
    }

    /// A save after the window ends queues behind a post still in flight, so two never overlap.
    func testSave_AfterWindowWhilePostInFlight_QueuesInsteadOfOverlapping() async throws {
        let slow = startSave("slow")
        try await waitPosts(1)
        clock.advance(by: 61)

        let id = try await save("next")

        XCTAssertNil(id, "the save queues while the slow post is in flight")
        XCTAssertEqual(adapter.postCount, 1)

        adapter.releaseNext()
        _ = try await bounded("the slow save") { try await slow.value }
        await writer.waitForQueue()
        XCTAssertEqual(scheduler.delays, [0], "the queued position posts as soon as the slow post ends")

        scheduler.fireAll()
        try await waitPosts(2)
        XCTAssertEqual(adapter.postedPayloads, ["slow", "next"])
    }

    // MARK: - Backoff

    /// Consecutive 5xx failures wait 60, 120, 240, then 300 s after each failed post ends.
    func testPeriodicPost_RepeatedServerErrors_BacksOffSixtyThenOneTwentyThenTwoFortyThenThreeHundred() async throws {
        let error = PositionWriterError.serverError(statusCode: 504, body: nil)
        var delays: [TimeInterval?] = [try await firstPostFailsThenSaveQueues(error)]
        for (index, next) in ["q2", "q3", "q4", "q5"].enumerated() {
            delays.append(try await timerPostFailsThenSaveQueues(error, posts: index + 2, next: next))
        }

        XCTAssertEqual(delays, [59, 119, 239, 299, 299])
    }

    /// A timed-out post backs off like a 5xx.
    func testPeriodicPost_TimedOut_BacksOffSixtySeconds() async throws {
        let delay = try await firstPostFailsThenSaveQueues(.timedOut)

        XCTAssertEqual(delay, 59, "60 s after the post ended, not 60 s after it started")
    }

    /// A 4xx is not a server outage: the next post waits only for the window.
    func testPeriodicPost_ClientError_DoesNotBackOff() async throws {
        let delay = try await firstPostFailsThenSaveQueues(.serverError(statusCode: 400, body: nil))

        XCTAssertEqual(delay, 29, "the window ends 60 s after the post started")
    }

    /// A success ends the episode: the next failure waits 60 s again, not 240.
    func testPeriodicPost_SuccessAfterFailures_ResetsTheBackoff() async throws {
        let error = PositionWriterError.serverError(statusCode: 503, body: nil)
        _ = try await firstPostFailsThenSaveQueues(error)
        _ = try await timerPostFailsThenSaveQueues(error, posts: 2, next: "q2")

        clock.advance(by: scheduler.delays.last ?? 0)
        scheduler.fireAll()
        try await waitPosts(3)
        clock.advance(by: 30)
        adapter.releaseNext()
        try await settle()

        clock.advance(by: 31)
        let fresh = startSave("fresh")
        try await waitPosts(4)
        try await failSavePost(fresh, with: error, after: 30)
        clock.advance(by: 1)
        _ = try await save("after-reset")

        XCTAssertEqual(scheduler.delays.last, 59)
    }

    /// A failed periodic post is not sent again; the next save replaces it.
    func testPeriodicPost_Fails_IsNotResent() async throws {
        let first = startSave("p0")
        try await waitPosts(1)
        try await failSavePost(first, with: .serverError(statusCode: 504, body: nil), after: 30)

        clock.advance(by: 400)
        scheduler.fireAll()
        try await settle()

        XCTAssertEqual(adapter.postCount, 1)
        XCTAssertEqual(scheduler.pendingCount, 0)
    }

    // MARK: - Final posts (flush)

    /// Pausing after a failed periodic post sends that position again as a final post.
    func testFlush_AfterFailedPeriodicPost_ResendsItAsFinal() async throws {
        let first = startSave("p0")
        try await waitPosts(1)
        try await failSavePost(first, with: .serverError(statusCode: 504, body: nil), after: 30)

        let flush = startFlush()
        try await waitPosts(2)
        adapter.releaseNext()
        try await bounded("flush") { await flush.value }

        XCTAssertEqual(adapter.postedPayloads, ["p0", "p0"])
        XCTAssertEqual(adapter.postedFinals, [false, true])
    }

    /// A final post skips the backoff: pausing during an outage sends the position at once.
    func testFlush_DuringBackoff_PostsTheQueuedSnapshotAtOnceAsFinal() async throws {
        _ = try await firstPostFailsThenSaveQueues(.serverError(statusCode: 504, body: nil))

        let flush = startFlush()
        try await waitPosts(2)
        adapter.releaseNext()
        try await bounded("flush") { await flush.value }

        XCTAssertEqual(adapter.postedPayloads, ["p0", "q1"])
        XCTAssertEqual(adapter.postedFinals, [false, true])
    }

    /// A pause while a periodic post is in flight waits for it, then sends the newer position as final.
    func testFlush_WhilePeriodicPostInFlight_WaitsThenPostsTheNewerSnapshotAsFinal() async throws {
        let slow = startSave("p0")
        try await waitPosts(1)
        clock.advance(by: 5)
        _ = try await save("newer")

        let flush = startFlush()
        try await waitForFinalRequest()
        XCTAssertEqual(adapter.postCount, 1, "the final post waits for the post in flight")

        adapter.releaseNext()
        _ = try await bounded("the slow save") { try await slow.value }
        try await waitPosts(2)
        adapter.releaseNext()
        try await bounded("flush") { await flush.value }

        XCTAssertEqual(adapter.postedPayloads, ["p0", "newer"])
        XCTAssertEqual(adapter.postedFinals, [false, true])
    }

    /// A pause while the latest position is in flight sends nothing more when that post succeeds.
    func testFlush_WhileLatestPostInFlightSucceeds_PostsNothingMore() async throws {
        let only = startSave("p0")
        try await waitPosts(1)

        let flush = startFlush()
        try await waitForFinalRequest()
        adapter.releaseNext()
        _ = try await bounded("the save") { try await only.value }
        try await bounded("flush") { await flush.value }

        XCTAssertEqual(adapter.postCount, 1)
    }

    /// A pause while the latest position is in flight resends it as final when that post fails.
    func testFlush_WhileLatestPostInFlightFails_ResendsItAsFinal() async throws {
        let only = startSave("p0")
        try await waitPosts(1)

        let flush = startFlush()
        try await waitForFinalRequest()
        try await failSavePost(only, with: .serverError(statusCode: 504, body: nil), after: 30)
        try await waitPosts(2)
        adapter.releaseNext()
        try await bounded("flush") { await flush.value }

        XCTAssertEqual(adapter.postedPayloads, ["p0", "p0"])
        XCTAssertEqual(adapter.postedFinals, [false, true])
    }

    /// Losing the connection is not a server outage: the next post waits only for the window.
    func testPeriodicPost_NetworkUnavailable_DoesNotBackOff() async throws {
        let delay = try await firstPostFailsThenSaveQueues(.networkUnavailable)

        XCTAssertEqual(delay, 29)
    }

    /// A final post that succeeds during the backoff ends it: periodic posts resume at the window.
    func testFlush_SucceedsDuringBackoff_PeriodicPostsResumeAtTheWindow() async throws {
        let error = PositionWriterError.serverError(statusCode: 504, body: nil)
        _ = try await firstPostFailsThenSaveQueues(error)
        _ = try await timerPostFailsThenSaveQueues(error, posts: 2, next: "q2")

        let flush = startFlush()
        try await waitPosts(3)
        adapter.releaseNext()
        try await bounded("flush") { await flush.value }

        clock.advance(by: 61)
        let fresh = startSave("fresh")
        try await waitPosts(4)
        adapter.releaseNext("fresh-id")
        let id = try await bounded("fresh save") { try await fresh.value }
        XCTAssertEqual(id, "fresh-id", "the 120 s backoff ended with the final post's success")
    }

    /// A second pause after a resend that succeeded sends nothing more.
    func testFlush_TwiceAfterFailedPeriodicPost_ResendsOnce() async throws {
        let first = startSave("p0")
        try await waitPosts(1)
        try await failSavePost(first, with: .serverError(statusCode: 504, body: nil), after: 30)
        let flush = startFlush()
        try await waitPosts(2)
        adapter.releaseNext()
        try await bounded("flush") { await flush.value }

        try await bounded("second flush") { [writer] in await writer!.flush(for: "book-A") }

        XCTAssertEqual(adapter.postCount, 2)
    }

    /// A save during a final post waits for the window; it is not sent as another final post.
    func testFinalPost_SaveDuringIt_QueuesForTheWindow() async throws {
        let first = startSave("p0")
        try await waitPosts(1)
        let flush = startFlush()
        try await waitForFinalRequest()
        try await failSavePost(first, with: .serverError(statusCode: 504, body: nil), after: 30)
        try await waitPosts(2)

        clock.advance(by: 1)
        _ = try await save("newer")
        adapter.releaseNext()
        try await bounded("flush") { await flush.value }
        try await settle()

        XCTAssertEqual(adapter.postedFinals, [false, true])
        XCTAssertEqual(scheduler.pendingCount, 1, "the newer position waits on a timer")
    }

    /// A pause never resends an older failed position after a newer one reached the server.
    func testFlush_AfterNewerPostSucceeded_DoesNotResendTheOlderFailedPosition() async throws {
        let first = startSave("p0")
        try await waitPosts(1)
        try await failSavePost(first, with: .serverError(statusCode: 504, body: nil), after: 30)
        clock.advance(by: 61)
        let newer = startSave("p1")
        try await waitPosts(2)
        adapter.releaseNext()
        _ = try await bounded("newer save") { try await newer.value }

        try await bounded("flush") { [writer] in await writer!.flush(for: "book-A") }

        XCTAssertEqual(adapter.postedPayloads, ["p0", "p1"])
    }

    /// The final post's background task begins before the post in flight ends its own,
    /// so the app is never left without one between the two posts.
    func testFinalPost_BeginsItsBackgroundTaskBeforeThePostInFlightEndsIts() async throws {
        let first = startSave("p0")
        try await waitPosts(1)
        let flush = startFlush()
        try await waitForFinalRequest()
        try await failSavePost(first, with: .serverError(statusCode: 504, body: nil), after: 30)
        try await waitPosts(2)
        adapter.releaseNext()
        try await bounded("flush") { await flush.value }

        XCTAssertEqual(Array(background.events.prefix(3)), ["begin:1", "begin:2", "end:1"])
    }

    /// A final post that fails with a 5xx during the backoff extends it like any other outage.
    func testFinalPost_ServerErrorDuringBackoff_ExtendsTheBackoff() async throws {
        _ = try await firstPostFailsThenSaveQueues(.serverError(statusCode: 504, body: nil))
        let flush = startFlush()
        try await waitPosts(2)
        clock.advance(by: 30)
        adapter.failNext(PositionWriterError.serverError(statusCode: 503, body: nil))
        try await bounded("flush") { await flush.value }

        clock.advance(by: 1)
        _ = try await save("after")

        XCTAssertEqual(scheduler.delays.last, 119, "the second outage waits 120 s")
    }

    /// A second pause while the final post is in flight sends nothing more.
    func testFlush_SecondFlushWhileFinalPostInFlight_PostsNothingMore() async throws {
        _ = try await firstPostFailsThenSaveQueues(.serverError(statusCode: 504, body: nil))
        let firstFlush = startFlush()
        try await waitPosts(2)
        let secondFlush = startFlush()
        try await waitForFinalRequest()

        adapter.releaseNext()
        try await bounded("first flush") { await firstFlush.value }
        try await bounded("second flush") { await secondFlush.value }

        XCTAssertEqual(adapter.postCount, 2)
    }

    /// A pause while a timer-started post is in flight resends it as final when that post fails.
    func testFlush_WhileTimerPostInFlightFails_ResendsItAsFinal() async throws {
        let first = startSave("p0")
        try await waitPosts(1)
        adapter.releaseNext()
        _ = try await bounded("first save") { try await first.value }
        clock.advance(by: 10)
        _ = try await save("timed")
        clock.advance(by: 50)
        scheduler.fireAll()
        try await waitPosts(2)

        let flush = startFlush()
        try await waitForFinalRequest()
        adapter.failNext(PositionWriterError.serverError(statusCode: 504, body: nil))
        try await waitPosts(3)
        adapter.releaseNext()
        try await bounded("flush") { await flush.value }

        XCTAssertEqual(adapter.postedPayloads, ["p0", "timed", "timed"])
        XCTAssertEqual(adapter.postedFinals, [false, false, true])
    }

    /// The production timer runs the work later, on another queue, not inline.
    func testAfterDelay_RunsTheWorkAfterReturning() async throws {
        let ran = expectation(description: "work ran")
        let order = OrderLog()
        RemotePositionWriter.afterDelay(0.05) {
            order.append("work")
            ran.fulfill()
        }
        order.append("returned")
        await fulfillment(of: [ran], timeout: 5)

        XCTAssertEqual(order.entries, ["returned", "work"])
    }

    // MARK: - Two books and cancel

    /// One book's outage does not delay another book's posts.
    func testBackoff_OneBook_DoesNotDelayAnotherBook() async throws {
        let delay = try await firstPostFailsThenSaveQueues(.serverError(statusCode: 504, body: nil))

        let other = startSave("b0", book: "book-B")
        try await waitPosts(2)
        adapter.releaseNext()
        _ = try await bounded("book B's save") { try await other.value }

        XCTAssertEqual(delay, 59)
        XCTAssertEqual(adapter.postedPayloads, ["p0", "b0"])
    }

    /// A post that fails after the book was cancelled leaves no backoff behind.
    func testCancel_ThenInFlightPostFails_NextSavePostsAtOnce() async throws {
        let first = startSave("p0")
        try await waitPosts(1)
        let writer = self.writer!
        try await bounded("cancel") { await writer.cancel(for: "book-A") }
        try await failSavePost(first, with: .serverError(statusCode: 504, body: nil), after: 30)

        clock.advance(by: 1)
        let next = startSave("next")
        try await waitPosts(2)
        adapter.releaseNext("next-id")
        let id = try await bounded("next save") { try await next.value }

        XCTAssertEqual(id, "next-id")
    }
}

/// Thread-safe ordered log for the timer test.
private final class OrderLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _entries: [String] = []
    var entries: [String] { lock.lock(); defer { lock.unlock() }; return _entries }
    func append(_ entry: String) { lock.lock(); _entries.append(entry); lock.unlock() }
}
