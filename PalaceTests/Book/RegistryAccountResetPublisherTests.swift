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
/// reset, on main, after the books are gone.
@MainActor
final class RegistryAccountResetPublisherTests: PalaceWiringTestCase {

    private func makeRegistry() -> TPPBookRegistry {
        TPPBookRegistry(accountsManager: makeFreshAccountsManager(), imageLoader: MockImageLoader())
    }

    func testReset_SendsTheLibraryIDOnceOnMain_AfterTheBooksAreGone() async {
        let registry = makeRegistry()
        registry.addBook(TPPBookMocker.mockBook(distributorType: .OpenAccessAudiobook), state: .downloadSuccessful)
        var received: [String] = []
        var onMain: [Bool] = []
        var booksLeft: [Int] = []
        let delivered = expectation(description: "reset event")
        registry.accountResetPublisher
            .sink { accountID in
                received.append(accountID)
                onMain.append(Thread.isMainThread)
                booksLeft.append(registry.allBooks.count)
                delivered.fulfill()
            }
            .store(in: &cancellables)

        registry.reset("lib-a")

        await fulfillment(of: [delivered], timeout: 5) // STARVE-001-OK: waits on one main-queue send that reset submits synchronously
        await drainMainQueueAsync()
        XCTAssertEqual(received, ["lib-a"])
        XCTAssertEqual(onMain, [true])
        XCTAssertEqual(booksLeft, [0])
    }
}
