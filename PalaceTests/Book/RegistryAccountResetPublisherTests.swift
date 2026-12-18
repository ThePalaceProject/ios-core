//
//  RegistryAccountResetPublisherTests.swift
//  PalaceTests
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
import Combine
@testable import Palace
import PalaceBookRegistry

/// Every sign-out and library reset goes through `reset(_:)`. The audiobook
/// player stops on this event, so it must name the library, come once per
/// reset, and arrive on main also when the reset runs on another queue.
@MainActor
final class RegistryAccountResetPublisherTests: PalaceWiringTestCase {

    private func makeRegistry() -> TPPBookRegistry {
        TPPBookRegistry(accountsManager: makeFreshAccountsManager(), imageLoader: MockImageLoader())
    }

    func testReset_FromAnotherQueue_SendsTheLibraryIDOnceOnMain() async {
        let registry = makeRegistry()
        let recorder = ResetRecorder()
        let delivered = expectation(description: "reset event")
        registry.accountResetPublisher
            .sink { accountID in
                recorder.append(accountID, onMain: Thread.isMainThread)
                delivered.fulfill()
            }
            .store(in: &cancellables)

        let resetDone = expectation(description: "reset returned")
        DispatchQueue.global().async {
            registry.reset("lib-a")
            resetDone.fulfill()
        }

        await fulfillment(of: [resetDone, delivered], timeout: 5) // STARVE-001-OK: one background reset and the main-queue delivery it submits
        await drainMainQueueAsync()
        XCTAssertEqual(recorder.accountIDs, ["lib-a"])
        XCTAssertEqual(recorder.mainThreadFlags, [true])
    }
}

private final class ResetRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [String] = []
    private var flags: [Bool] = []
    var accountIDs: [String] { lock.withLock { ids } }
    var mainThreadFlags: [Bool] { lock.withLock { flags } }
    func append(_ accountID: String, onMain: Bool) {
        lock.withLock {
            ids.append(accountID)
            flags.append(onMain)
        }
    }
}
