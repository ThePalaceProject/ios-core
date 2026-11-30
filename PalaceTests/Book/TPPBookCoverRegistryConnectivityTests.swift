//
//  TPPBookCoverRegistryConnectivityTests.swift
//  PalaceTests
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
@testable import Palace
@testable import PalaceNetwork

/// PP-5473 — a connectivity change clears the cover registry's host circuit
/// breaker, so covers from a host that failed on the old network retry.
final class TPPBookCoverRegistryConnectivityTests: XCTestCase {

    @MainActor
    func testConnectivityChange_ResetsTrippedHosts() async {
        let tracker = HostFailureTracker(cooldownInterval: 300, failureThreshold: 1)
        let host = "covers.example.org"
        let registry = TPPBookCoverRegistry(imageCache: MockImageCache(), hostFailureTracker: tracker)
        await tracker.recordFailure(for: host)
        let trippedBefore = await tracker.isHostFailing(host)
        XCTAssertTrue(trippedBefore, "precondition: one failure at threshold 1 trips the host")

        Reachability().connectivityDidChange(to: true)

        // The stream is process-wide and the test host's own monitor can publish
        // on it right after launch, so this test does not count deliveries. The
        // registry resets from an unstructured Task: wait on the tracker with a
        // deadline, not a count of yields that a loaded run can use up first.
        await awaitConditionAsync(timeout: 5) { await !tracker.isHostFailing(host) }
        withExtendedLifetime(registry) {}
    }
}
