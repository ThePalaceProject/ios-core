//
//  ReaderLocationUpdatesTests.swift
//  PalaceTests
//
//  Two quick page turns must leave the reader showing the second location,
//  even when the first one's positions lookup finishes later.
//

import XCTest
@testable import Palace

@MainActor
final class ReaderLocationUpdatesTests: XCTestCase {

    /// The older change, still awaiting its lookup, is dropped once a newer
    /// change arrives, so it cannot overwrite the newer page label.
    func testSubmit_WhenOlderChangeFinishesLast_AppliesOnlyNewest() async {
        let updates = ReaderLocationUpdates()
        var applied: [String] = []

        updates.submit({ () -> String in
            try? await Task.sleep(nanoseconds: 100_000_000)
            return "first"
        }, apply: { applied.append($0) })
        let first = updates.current
        updates.submit({ "second" }, apply: { applied.append($0) })
        let second = updates.current

        await second?.value
        await first?.value

        XCTAssertEqual(applied, ["second"])
    }

    /// Changes that do not overlap are each applied, in order.
    func testSubmit_WhenChangesDoNotOverlap_AppliesEach() async {
        let updates = ReaderLocationUpdates()
        var applied: [String] = []

        updates.submit({ "first" }, apply: { applied.append($0) })
        await updates.current?.value
        updates.submit({ "second" }, apply: { applied.append($0) })
        await updates.current?.value

        XCTAssertEqual(applied, ["first", "second"])
    }
}
