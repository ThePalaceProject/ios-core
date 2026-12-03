//
//  TPPCirculationAnalyticsRequestShapeContractTests.swift
//  PalaceTests
//
//  Pins the offline-retry enqueue SHAPE of `TPPCirculationAnalytics`, relocated
//  from `Palace/Logging/` to `Palace/OPDS2/Service/` to break the Logging↔Network
//  folder cycle (docs/architecture/god-class-decomposition-plan.md §3b cycle 3).
//  `addToOfflineAnalyticsQueue` takes its dependencies as injected protocols, so
//  spies stand in for them. The live send is covered by CirculationAnalyticsTests.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
@testable import Palace
import PalaceNetwork

@MainActor
final class TPPCirculationAnalyticsRequestShapeContractTests: XCTestCase {

    // The two tests inject both seams as local spies and never touch a
    // singleton or the production container. There is no global/spy state that
    // outlives a test; this tearDown is the explicit no-shared-state contract
    // for the bundle.
    override func tearDown() {
        super.tearDown()
    }

    /// CONTRACT: no library → libraryID pinned to "" (not nil, not a
    /// crash), request-provider consulted exactly once for the event URL, and
    /// the enqueue is a GET of that URL with the provider's auth headers and
    /// nil updateID/parameters.
    func testOfflineEnqueue_noAccount_pinnedShape_GET_emptyLibraryID() {
        let log = CallLog()
        let url = URL(string: "https://analytics.example.org/events/open_book")!

        TPPCirculationAnalytics.addToOfflineAnalyticsQueue(
            "open_book", url,
            libraryAccountID: nil,
            requestProvider: SpyRequestProvider(log: log),
            offlineQueue: SpyOfflineQueue(log: log)
        )

        // Inline CallLog equality (not file-based ContractSnapshot) so the test is
        // GREEN on first CI run — no external __Snapshots__ baseline to record.
        let snap = log.snapshot()
        XCTAssertEqual(
            snap.map(\.method),
            ["requestProvider.authorizedRequest", "offlineQueue.enqueueOfflineRequest"],
            "consult the request-provider once for the event URL, then enqueue once"
        )
        let enqueue = snap.first { $0.method == "offlineQueue.enqueueOfflineRequest" }
        XCTAssertEqual(enqueue?.args["libraryID"], "", "no library → libraryID pinned to empty string, not nil/crash")
        XCTAssertEqual(enqueue?.args["method"], "GET", "offline analytics enqueue is a GET")
        XCTAssertEqual(enqueue?.args["url"], url.absoluteString, "enqueues the event URL")
        XCTAssertEqual(enqueue?.args["headers"], "Authorization=Bearer contract-test-token",
                       "enqueue must carry the request-provider's auth headers (kills a headers:nil mutant)")
        XCTAssertEqual(enqueue?.args["updateID"], "nil", "no updateID")
        XCTAssertEqual(enqueue?.args["parameters"], "nil", "no body parameters")
    }

    /// CONTRACT: for a named library, the queue entry belongs to that library
    /// and carries the headers built for it, so the retry authenticates as the
    /// library that owns the book.
    func testOfflineEnqueue_withLibrary_usesThatLibraryForIDAndHeaders() {
        let log = CallLog()
        let url = URL(string: "https://analytics.example.org/events/open_book")!

        TPPCirculationAnalytics.addToOfflineAnalyticsQueue(
            "open_book", url,
            libraryAccountID: "library-b",
            requestProvider: SpyRequestProvider(log: log),
            offlineQueue: SpyOfflineQueue(log: log)
        )

        let snap = log.snapshot()
        XCTAssertEqual(
            snap.map(\.method),
            ["requestProvider.authorizedRequest", "offlineQueue.enqueueOfflineRequest"],
            "consult the request-provider once, then enqueue once"
        )
        XCTAssertEqual(snap.first?.args["accountId"], "library-b", "headers are built for the named library")
        let enqueue = snap.first { $0.method == "offlineQueue.enqueueOfflineRequest" }
        XCTAssertEqual(enqueue?.args["libraryID"], "library-b")
        XCTAssertEqual(enqueue?.args["method"], "GET")
        XCTAssertEqual(enqueue?.args["url"], url.absoluteString)
    }
}

// MARK: - Spies

private final class SpyRequestProvider: AuthorizedRequestProviding, @unchecked Sendable {
    let log: CallLog
    init(log: CallLog) { self.log = log }
    func authorizedRequest(for url: URL, accountId: String?) -> URLRequest {
        log.record("requestProvider.authorizedRequest", args: ["url": url.absoluteString,
                                                                "accountId": accountId ?? "nil"])
        var request = URLRequest(url: url)
        request.setValue("Bearer contract-test-token", forHTTPHeaderField: "Authorization")
        return request
    }
}

private final class SpyOfflineQueue: OfflineRequestEnqueuing, @unchecked Sendable {
    let log: CallLog
    init(log: CallLog) { self.log = log }
    func enqueueOfflineRequest(libraryID: String, updateID: String?, url: URL,
                               method: HTTPMethod, parameters: Data?, headers: [String: String]?) {
        log.record("offlineQueue.enqueueOfflineRequest", args: [
            "libraryID": libraryID,
            "updateID": updateID ?? "nil",
            "url": url.absoluteString,
            "method": method.rawValue,
            "parameters": parameters.map { "\($0.count)B" } ?? "nil",
            "headers": (headers ?? [:]).sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }.joined(separator: ";")
        ])
    }
}
