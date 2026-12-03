//
//  CrawlerPaginationBoundTests.swift
//  PalaceTests
//
//  A registry feed whose `next` links never end (a link back to a page already
//  read, or an endless run of pages) must not keep the crawl fetching forever.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
import PalaceCatalog
@testable import Palace

final class CrawlerPaginationBoundTests: XCTestCase {

    private var stateDir: URL!
    private let base = URL(string: "https://registry.example.com/libraries")!
    private let loopURL = "https://registry.example.com/libraries/crawlable?offset=2&size=2"

    override func setUpWithError() throws {
        try super.setUpWithError()
        stateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crawl_bound_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: stateDir)
        try super.tearDownWithError()
    }

    private func page(ids: [String], next: String?) throws -> OPDS2CatalogsFeed {
        try OPDS2CatalogsFeed.fromData(pageData(ids: ids, next: next))
    }

    private func pageData(ids: [String], next: String?) throws -> Data {
        let pubs = ids.map { OPDS2Publication(links: [], metadata: .init(id: $0, title: "Library \($0)"), images: nil) }
        let raw = try XCTUnwrap(LibraryCatalogMerger.serializeAsCatalogsFeed(
            publications: pubs, metadata: .init(adobe_vendor_id: "v", title: "Libraries", numberOfItems: nil)))
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        if let next {
            root["links"] = [["rel": "next", "href": next, "type": "application/opds+json"]]
        }
        return try JSONSerialization.data(withJSONObject: root)
    }

    /// Returns the crawl outcome, or nil if the crawl is still fetching after the safety net.
    private func outcome(of crawl: @escaping @Sendable () async -> String) async -> String? {
        await withTaskGroup(of: String?.self) { group in
            group.addTask { await crawl() }
            group.addTask {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private static func describe(_ result: LibraryRegistryCrawler.CrawlResult) -> String {
        switch result {
        case .success: return "success"
        case .noChanges: return "noChanges"
        case .failure: return "failure"
        }
    }

    /// A `next` link back to a page already read fails the crawl instead of fetching forever; the cached registry stays.
    func testCrawlRemainingPages_whenNextLinkLoopsBack_failsInsteadOfFetchingForever() async throws {
        let firstPage = try page(ids: ["a", "b"], next: loopURL)
        let fetcher = FixedPageFetcher(data: try pageData(ids: ["c"], next: loopURL))
        let crawler = LibraryRegistryCrawler(fetcher: fetcher, hash: "h", stateDirectory: stateDir, currentAppVersion: nil)
        let base = self.base

        let result = await outcome {
            Self.describe(await crawler.crawlRemainingPages(firstPage: firstPage, baseURL: base,
                                                            existingPublications: [], feedMetadata: nil))
        }

        XCTAssertEqual(result, "failure", "nil means the crawl was still fetching the looping page")
        XCTAssertLessThanOrEqual(fetcher.fetchCount, 2)
    }
}

/// Returns the same page for every URL and counts the requests.
private final class FixedPageFetcher: CrawlerNetworkFetching, @unchecked Sendable {
    private let data: Data
    private let lock = NSLock()
    private var count = 0
    init(data: Data) { self.data = data }
    var fetchCount: Int { lock.withLock { count } }
    func fetchData(from url: URL) async throws -> (Data, HTTPURLResponse?) {
        lock.withLock { count += 1 }
        return (data, nil)
    }
}
