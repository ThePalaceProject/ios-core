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
            announcementTimeout: 4.0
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

    /// With nothing pending the work runs on the next turn, not synchronously.
    func testWhenAnnouncementsSettle_NothingPending_RunsOnNextTurn() {
        let center = makeCenter()
        let settled = SettleFlag()

        center.whenAnnouncementsSettle { settled.value = true }
        XCTAssertFalse(settled.value)
        scheduler.advance(by: 0)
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
        scheduler.advance(by: 0)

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
