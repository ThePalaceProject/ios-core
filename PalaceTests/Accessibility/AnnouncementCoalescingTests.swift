//
//  AnnouncementCoalescingTests.swift
//  PalaceTests
//
//  Pins how the announcement center skips stale status messages for a book
//  and reports when speech has settled, using a manual clock.
//

import UIKit
import XCTest
@testable import Palace

@MainActor
final class AnnouncementCoalescingTests: XCTestCase {

    private var scheduler: ManualAnnouncementScheduler!
    private var notifications: NotificationCenter!
    private var posted: PostedAnnouncements!
    private var voiceOverRunning = true

    override func setUp() {
        super.setUp()
        scheduler = ManualAnnouncementScheduler()
        notifications = NotificationCenter()
        posted = PostedAnnouncements()
        voiceOverRunning = true
    }

    private func makeCenter() -> TPPAccessibilityAnnouncementCenter {
        let posted = posted!
        let scheduler = scheduler!
        let isRunning = voiceOverRunning
        return TPPAccessibilityAnnouncementCenter(
            postHandler: { _, message in posted.items.append(message) },
            isVoiceOverRunning: { isRunning },
            timeProvider: { Date(timeIntervalSinceReferenceDate: scheduler.now) },
            scheduler: scheduler,
            notificationCenter: notifications,
            transitionSettleDelay: 1.5,
            announcementTimeout: 4.0,
            settleGracePeriod: 0.5
        )
    }

    private func voiceOverFinishedSpeaking() {
        notifications.post(name: UIAccessibility.announcementDidFinishNotification, object: nil)
    }

    // MARK: - Coalescing

    /// A borrow that finishes while the sheet is still opening says only that
    /// the download completed, not every step before it.
    func testFastBorrow_DuringSheetTransition_SpeaksOnlyCompletion() {
        let center = makeCenter()
        center.notifyScreenTransition()

        center.announceBorrowStarted(title: "Dune")
        center.announceBorrowSucceeded(title: "Dune")
        center.announceDownloadStarted(title: "Dune", identifier: "dune")
        center.announceDownloadProgress(title: "Dune", identifier: "dune", progress: 0.45)
        center.announceDownloadCompleted(title: "Dune")
        scheduler.advance(by: 1.5)

        XCTAssertEqual(posted.items, [Strings.DownloadAnnouncements.downloadCompleted("Dune")])
    }

    /// Updates that arrive while one message is spoken collapse to the latest.
    func testUpdatesWhileSpeaking_SkipToLatestForThatBook() {
        let center = makeCenter()
        center.notifyScreenTransition()
        center.announceBorrowStarted(title: "Dune")
        scheduler.advance(by: 1.5)

        center.announceDownloadStarted(title: "Dune", identifier: "dune")
        center.announceDownloadProgress(title: "Dune", identifier: "dune", progress: 0.6)
        center.announceDownloadCompleted(title: "Dune")
        voiceOverFinishedSpeaking()
        scheduler.advance(by: 0.15)

        XCTAssertEqual(posted.items, [
            Strings.DownloadAnnouncements.borrowStarted("Dune"),
            Strings.DownloadAnnouncements.downloadCompleted("Dune")
        ])
    }

    /// Only messages for the same book replace each other; other books and
    /// other kinds of message are all spoken.
    func testCoalescing_KeepsOtherBooksAndOtherMessages() {
        let center = makeCenter()
        center.notifyScreenTransition()

        center.announceBorrowStarted(title: "Dune")
        center.announceMessage("Search finished")
        center.announceBorrowStarted(title: "Emma")
        center.announceBorrowFailed(title: "Dune")
        scheduler.advance(by: 1.5)
        voiceOverFinishedSpeaking()
        scheduler.advance(by: 0.15)
        voiceOverFinishedSpeaking()
        scheduler.advance(by: 0.15)

        XCTAssertEqual(posted.items, [
            "Search finished",
            Strings.DownloadAnnouncements.borrowStarted("Emma"),
            Strings.DownloadAnnouncements.borrowFailed("Dune")
        ])
    }

    /// A finished message's timeout does not post the next queued message
    /// while the one after it is still being spoken.
    func testQueue_FinishedMessageTimeout_DoesNotSkipAhead() {
        let center = makeCenter()
        center.notifyScreenTransition()
        center.announceBorrowStarted(title: "Dune")
        center.announceBorrowStarted(title: "Emma")
        center.announceBorrowStarted(title: "Kim")
        scheduler.advance(by: 1.5)
        scheduler.advance(by: 0.5)
        voiceOverFinishedSpeaking()
        scheduler.advance(by: 0.15)
        XCTAssertEqual(posted.items.count, 2)

        scheduler.advance(by: 3.5)
        XCTAssertEqual(posted.items.count, 2, "the first message's timeout posted the third early")
    }

    /// Download progress for a book is announced as a percentage.
    func testDownloadProgress_OutsideTransition_IsPosted() {
        let center = makeCenter()

        center.announceDownloadProgress(title: "Dune", identifier: "dune", progress: 0.42)
        scheduler.advance(by: 0)

        XCTAssertEqual(posted.items, [Strings.DownloadAnnouncements.downloadProgress("Dune", 42)])
    }

    /// Outside a screen transition each message is posted at once, as before.
    func testOutsideTransition_EveryMessageIsPosted() {
        let center = makeCenter()

        center.announceBorrowStarted(title: "Dune")
        center.announceDownloadCompleted(title: "Dune")
        scheduler.advance(by: 0)

        XCTAssertEqual(posted.items, [
            Strings.DownloadAnnouncements.borrowStarted("Dune"),
            Strings.DownloadAnnouncements.downloadCompleted("Dune")
        ])
    }

    // MARK: - Settling

    /// Focus may move only after the queued status message has been spoken.
    func testWhenAnnouncementsSettle_QueuedMessage_RunsAfterItFinishes() {
        let center = makeCenter()
        let settled = SettleFlag()
        center.notifyScreenTransition()
        center.announceDownloadCompleted(title: "Dune")

        center.whenAnnouncementsSettle { settled.value = true }
        scheduler.advance(by: 1.5)
        XCTAssertEqual(posted.items.count, 1)
        XCTAssertFalse(settled.value, "settled while the completion was still being spoken")

        voiceOverFinishedSpeaking()
        scheduler.advance(by: 0.15)
        XCTAssertTrue(settled.value)
    }

    /// A message posted at once also holds the focus move until it ends.
    func testWhenAnnouncementsSettle_ImmediateMessage_RunsAfterItFinishes() {
        let center = makeCenter()
        let settled = SettleFlag()
        center.announceDownloadCompleted(title: "Dune")

        center.whenAnnouncementsSettle { settled.value = true }
        scheduler.advance(by: 0)
        XCTAssertEqual(posted.items, [Strings.DownloadAnnouncements.downloadCompleted("Dune")])
        XCTAssertFalse(settled.value)

        voiceOverFinishedSpeaking()
        XCTAssertTrue(settled.value)
    }

    /// When VoiceOver never reports the end of a message, the timeout releases the wait.
    func testWhenAnnouncementsSettle_NoFinishReported_RunsAtTimeout() {
        let center = makeCenter()
        let settled = SettleFlag()
        center.announceDownloadCompleted(title: "Dune")
        center.whenAnnouncementsSettle { settled.value = true }

        scheduler.advance(by: 3.9)
        XCTAssertFalse(settled.value)
        scheduler.advance(by: 0.1)
        XCTAssertTrue(settled.value)
    }

    /// The queue's own timeout also ends the wait when no finish is reported.
    func testWhenAnnouncementsSettle_QueuedMessageWithoutFinish_RunsAtTimeout() {
        let center = makeCenter()
        let settled = SettleFlag()
        center.notifyScreenTransition()
        center.announceDownloadCompleted(title: "Dune")
        center.whenAnnouncementsSettle { settled.value = true }

        scheduler.advance(by: 1.5 + 3.9)
        XCTAssertFalse(settled.value)
        scheduler.advance(by: 0.1)
        XCTAssertTrue(settled.value)
    }

    /// A settle action runs once; a later settle cycle does not run it again.
    func testWhenAnnouncementsSettle_RunsEachActionOnce() {
        let center = makeCenter()
        let first = SettleCount()
        center.announceDownloadCompleted(title: "Dune")
        center.whenAnnouncementsSettle { first.value += 1 }
        scheduler.advance(by: 0)
        voiceOverFinishedSpeaking()

        center.announceDownloadCompleted(title: "Emma")
        center.whenAnnouncementsSettle {}
        scheduler.advance(by: 0)
        voiceOverFinishedSpeaking()

        XCTAssertEqual(first.value, 1)
    }

    /// Each new message restarts the in-flight timeout, so an earlier
    /// message's timeout does not end the wait while a later one is spoken.
    func testWhenAnnouncementsSettle_LaterMessages_RestartTheTimeout() {
        let center = makeCenter()
        let settled = SettleFlag()
        center.announceBorrowStarted(title: "Dune")
        center.whenAnnouncementsSettle { settled.value = true }
        scheduler.advance(by: 2)
        center.announceBorrowSucceeded(title: "Dune")
        scheduler.advance(by: 1)
        center.announceDownloadCompleted(title: "Dune")

        scheduler.advance(by: 3.9)
        XCTAssertFalse(settled.value, "an earlier message's timeout ended the wait")
        scheduler.advance(by: 0.1)
        XCTAssertTrue(settled.value)
    }

    /// After a message finishes, its timeout no longer counts against the next one.
    func testWhenAnnouncementsSettle_FinishedMessageTimeout_DoesNotEndNextWait() {
        let center = makeCenter()
        let settled = SettleFlag()
        center.announceBorrowStarted(title: "Dune")
        scheduler.advance(by: 1)
        voiceOverFinishedSpeaking()

        scheduler.advance(by: 1)
        center.announceDownloadCompleted(title: "Dune")
        center.whenAnnouncementsSettle { settled.value = true }
        scheduler.advance(by: 2.5)
        XCTAssertFalse(settled.value, "the first message's timeout ended the second wait")
        scheduler.advance(by: 1.5)
        XCTAssertTrue(settled.value)
    }

    /// With nothing pending the work runs after the grace period.
    func testWhenAnnouncementsSettle_NothingPending_RunsAfterGracePeriod() {
        let center = makeCenter()
        let settled = SettleFlag()

        center.whenAnnouncementsSettle { settled.value = true }
        scheduler.advance(by: 0.4)
        XCTAssertFalse(settled.value)
        scheduler.advance(by: 0.1)
        XCTAssertTrue(settled.value)
    }

    /// A completion posted just after the request (a download callback that
    /// changed state first) is still spoken before the work runs.
    func testWhenAnnouncementsSettle_MessageDuringGracePeriod_WaitsForIt() {
        let center = makeCenter()
        let settled = SettleFlag()
        center.whenAnnouncementsSettle { settled.value = true }

        scheduler.advance(by: 0.2)
        center.announceDownloadCompleted(title: "Dune")
        scheduler.advance(by: 0.3)
        XCTAssertEqual(posted.items, [Strings.DownloadAnnouncements.downloadCompleted("Dune")])
        XCTAssertFalse(settled.value, "settled while the completion was still being spoken")

        voiceOverFinishedSpeaking()
        XCTAssertTrue(settled.value)
    }

    /// With VoiceOver off nothing is spoken, so the work is not held back.
    func testWhenAnnouncementsSettle_VoiceOverOff_RunsWithoutSpeaking() {
        voiceOverRunning = false
        let center = makeCenter()
        let settled = SettleFlag()
        center.notifyScreenTransition()
        center.announceDownloadCompleted(title: "Dune")

        center.whenAnnouncementsSettle { settled.value = true }
        scheduler.advance(by: 0.5)

        XCTAssertTrue(settled.value)
        XCTAssertTrue(posted.items.isEmpty)
    }
}

// MARK: - Test doubles

@MainActor
private final class PostedAnnouncements {
    var items: [String] = []
}

@MainActor
private final class SettleFlag {
    var value = false
}

@MainActor
private final class SettleCount {
    var value = 0
}

/// Runs scheduled work in time order when the test advances the clock.
final class ManualAnnouncementScheduler: AnnouncementScheduling, @unchecked Sendable {
    private struct Item {
        let id: Int
        let due: TimeInterval
        let work: @MainActor @Sendable () -> Void
    }

    private(set) var now: TimeInterval = 0
    private var items: [Item] = []
    private var cancelled: Set<Int> = []
    private var nextID = 0

    @discardableResult
    func schedule(after delay: TimeInterval, _ work: @escaping @MainActor @Sendable () -> Void) -> Cancel {
        let id = nextID
        nextID += 1
        items.append(Item(id: id, due: now + max(0, delay), work: work))
        return { [weak self] in self?.cancelled.insert(id) }
    }

    @MainActor
    func advance(by interval: TimeInterval) {
        let target = now + interval
        while let next = items
            .filter({ $0.due <= target + 1e-9 && !cancelled.contains($0.id) })
            .min(by: { ($0.due, $0.id) < ($1.due, $1.id) }) {
            items.removeAll { $0.id == next.id }
            now = max(now, next.due)
            next.work()
        }
        now = target
    }
}
