//
//  MainQueueAnnouncementSchedulerTests.swift
//  PalaceTests
//
//  The production scheduler runs delayed work on the main queue and honours
//  cancel; the announcement queue's drain and timeouts depend on both.
//

import XCTest
@testable import Palace

@MainActor
final class MainQueueAnnouncementSchedulerTests: XCTestCase {

    func testSchedule_WithDelay_RunsOnMainAfterTheDelay() {
        let ran = expectation(description: "delayed work ran")
        let start = Date()
        MainQueueAnnouncementScheduler().schedule(after: 0.2) {
            XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.2)
            ran.fulfill()
        }
        wait(for: [ran], timeout: 5)
    }

    func testSchedule_WithoutDelay_RunsOnMain() {
        let ran = expectation(description: "work ran")
        MainQueueAnnouncementScheduler().schedule(after: 0) { ran.fulfill() }
        wait(for: [ran], timeout: 5)
    }

    func testCancel_BeforeTheDelay_WorkNeverRuns() {
        let neverRan = expectation(description: "cancelled work ran")
        neverRan.isInverted = true
        let cancel = MainQueueAnnouncementScheduler().schedule(after: 0.2) { neverRan.fulfill() }
        cancel()
        wait(for: [neverRan], timeout: 0.6)
    }
}
