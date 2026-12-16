import Foundation
import PalaceLogging
import PalaceNetwork
import PalaceCatalog
import PalaceAccounts

// MARK: - Progress

/// Progress information reported during a crawl.
struct CrawlProgress {
    let pagesProcessed: Int
    let totalItems: Int?
    let publicationsProcessed: Int
    let isIncremental: Bool
}

// MARK: - Network Protocol

/// Abstraction for fetching data from a URL. Allows mocking in tests.
/// Returns the response alongside data so callers can inspect headers
/// (e.g. Cache-Control max-age).
protocol CrawlerNetworkFetching {
    func fetchData(from url: URL) async throws -> (Data, HTTPURLResponse?)
}

/// Default fetcher using URLSession directly — no auth tokens, no custom
/// cache policies. Registry crawling is a public unauthenticated endpoint,
/// so requests carry the app User-Agent and never credentials.
struct URLSessionCrawlerFetcher: CrawlerNetworkFetching {
    var session: URLSession = .shared
    var clientIdentity: ClientIdentity = .app

    func fetchData(from url: URL) async throws -> (Data, HTTPURLResponse?) {
        var request = URLRequest.withoutHTTP3Assumption(url: url)
        request.applyCustomUserAgent(clientIdentity)
        let (data, response) = try await session.data(for: request)
        return (data, response as? HTTPURLResponse)
    }
}

/// Documented carrier for the non-Sendable `CrawlerNetworkFetching`
/// existential so it can be captured into `withThrowingTaskGroup` child
/// tasks. `@unchecked Sendable` invariant: the production fetcher
/// (`URLSessionCrawlerFetcher`) is a stateless struct over `URLSession.shared`;
/// concurrent `fetchData` calls are safe.
private struct CrawlerFetcherBox: @unchecked Sendable {
    let fetcher: CrawlerNetworkFetching
}

// Note: HTTPURLResponse.cacheControlMaxAge is defined in Palace/Network/TPPCaching.swift

// MARK: - Delegate

protocol LibraryRegistryCrawlerDelegate: AnyObject {
    func crawler(_ crawler: LibraryRegistryCrawler, didUpdateProgress progress: CrawlProgress)
}

// MARK: - Crawler

/// Fetches libraries from the registry's paginated crawlable endpoint,
/// supporting both incremental and full crawls.
///
/// **Incremental crawl**: Uses `order=modified` facet to fetch only
/// recently-changed libraries. Stops paginating when encountering a
/// library whose `updated` date is at or before the last crawl date.
/// Never deletes libraries.
///
/// **Full crawl**: Paginates through all pages. When complete (no
/// `rel="next"` link), libraries not present in the crawl are deleted.
/// `@unchecked Sendable`: exists so a `@MainActor` caller (production
/// `AccountsManager` crawl `Task`, and the `@MainActor` XCTest cases) can
/// `await crawler.crawl(...)` without sending a non-`Sendable` value across the
/// actor boundary. Every stored member is safe to reference across concurrency
/// domains:
/// - `fetcher` is the non-`Sendable` `CrawlerNetworkFetching` existential, but
///   its production conformer (`URLSessionCrawlerFetcher`) is a stateless struct
///   over `URLSession.shared`, and it is already carried into the parallel
///   task-group children via the documented `CrawlerFetcherBox` — so concurrent
///   `fetchData` is already assumed safe by this type.
/// - `hash` / `stateDirectory` / `currentAppVersion` are immutable `Sendable`
///   `let`s.
/// - `nowProvider` is now `@Sendable` (below).
/// - `delegate` is a `weak var`, but it is only ever WRITTEN from the main
///   thread (production never sets it; tests set it synchronously before
///   `crawl` on the `@MainActor`) and only READ during a single crawl. No two
///   crawls share an instance and no concurrent write races the read.
final class LibraryRegistryCrawler: @unchecked Sendable {

    enum CrawlResult {
        case success(Data)   // Merged OPDS2CatalogsFeed JSON
        case noChanges       // Nothing newer since last crawl
        case failure(Error)
    }

    /// Result from crawlFirstPage — includes the parsed page so callers
    /// can check nextPageURL without re-parsing serialized data (which
    /// drops pagination links).
    enum FirstPageResult {
        case success(data: Data, page: OPDS2CatalogsFeed)
        case noChanges
        case failure(Error)
    }

    private let fetcher: CrawlerNetworkFetching
    private let hash: String
    private let stateDirectory: URL
    private let currentAppVersion: String?
    private let nowProvider: @Sendable () -> Date
    private let maxPages: Int

    weak var delegate: LibraryRegistryCrawlerDelegate?

    /// The app version a crawl is recorded under; a change forces one full crawl.
    static var defaultAppVersion: String? {
        appVersion(from: Bundle.main.infoDictionary)
    }

    /// Version and build, so a new build of the same version also crawls in full
    /// once and rebuilds a registry cache an earlier build left short.
    static func appVersion(from info: [String: Any]?) -> String? {
        guard let version = info?["CFBundleShortVersionString"] as? String else { return nil }
        guard let build = info?["CFBundleVersion"] as? String else { return version }
        return "\(version) (\(build))"
    }

    init(
        fetcher: CrawlerNetworkFetching,
        hash: String,
        stateDirectory: URL? = nil,
        currentAppVersion: String? = LibraryRegistryCrawler.defaultAppVersion,
        now: @escaping @Sendable () -> Date = Date.init,
        maxPages: Int = CrawlPaginationGuard.defaultMaxPages
    ) {
        self.fetcher = fetcher
        self.maxPages = maxPages
        self.hash = hash
        self.stateDirectory = stateDirectory ?? {
            (try? FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )) ?? FileManager.default.temporaryDirectory
        }()
        self.currentAppVersion = currentAppVersion
        self.nowProvider = now
    }

    /// Main entry point. Determines crawl strategy and returns merged
    /// catalog data ready for caching.
    func crawl(
        baseURL: URL,
        existingPublications: [OPDS2Publication],
        feedMetadata: OPDS2CatalogsFeed.Metadata?
    ) async -> CrawlResult {
        var state = loadCrawlState()
        let crawlableURL = Self.crawlableURL(from: baseURL)

        // Determine starting URL: use stored facet URL for incremental,
        // or the plain crawlable URL for full crawls. The version + 7-day
        // periodic checks force a full crawl so deletions reconcile.
        let canIncremental = !state.needsFullCrawl(
            currentAppVersion: currentAppVersion,
            now: nowProvider()
        )
        let startURL = canIncremental ? (state.orderModifiedFacetURL ?? crawlableURL) : crawlableURL

        do {
            // Fetch first page — registry uses OPDS2CatalogsFeed format
            // (items under "catalogs" key, not "publications")
            let (firstPageData, firstResponse) = try await fetcher.fetchData(from: startURL)
            // Cooperative cancellation: if this crawl's Task was cancelled while
            // the fetch was in flight, short-circuit to a CancellationError-mapped
            // .failure now instead of continuing to paginate. Only ever true under
            // the DEBUG/XCTest test-boundary drain (`cancelBackgroundWork()`);
            // production runs on a GCD queue with no surrounding Task, so
            // `Task.isCancelled` is always false and this never throws.
            try Task.checkCancellation()
            let firstPage = try OPDS2CatalogsFeed.fromData(firstPageData)

            // Extract server cache policy for future TTL tuning
            if let maxAge = firstResponse?.cacheControlMaxAge {
                state.serverMaxAge = maxAge
            }

            // Detect order=modified facet
            let facetURL = CrawlableFeedAnalysis.orderModifiedFacetURL(from: firstPage)
            let facetActive = CrawlableFeedAnalysis.isOrderModifiedActive(in: firstPage)

            // Update state with discovered facet URL
            if let facetURL = facetURL {
                state.orderModifiedFacetURL = facetURL
            }

            // Decide crawl mode
            let isIncremental: Bool
            if canIncremental && facetActive && facetURL != nil {
                isIncremental = true
            } else {
                isIncremental = false
            }

            // Collect publications across pages.
            // `allPublications` carries only entries that should propagate
            // through the merge (newer-than-cutoff in incremental mode,
            // every entry in full mode).
            // `rawCatalogs` carries every entry we've seen so far. When an
            // incremental walk reaches end-of-feed we promote that snapshot
            // to a full crawl and reconcile deletions opportunistically.
            var allPublications = [OPDS2Publication]()
            var rawCatalogs = [OPDS2Publication]()
            var currentPage = firstPage
            var pageCount = 0
            var reachedEnd = false
            var pagination = CrawlPaginationGuard(maxPages: maxPages, startURL: startURL)

            while true {
                // Cooperative cancellation checkpoint at the top of every page
                // iteration so a cancelled crawl stops promptly rather than
                // walking to end-of-feed. Test-only in effect (see note above).
                try Task.checkCancellation()
                pageCount += 1
                let catalogs = currentPage.catalogs
                rawCatalogs.append(contentsOf: catalogs)

                if isIncremental, let lastCrawl = state.lastSuccessfulCrawlDate {
                    // Filter to only newer publications
                    let newer = CrawlableFeedAnalysis.publicationsNewerThan(
                        lastCrawlDate: lastCrawl,
                        in: catalogs
                    )
                    allPublications.append(contentsOf: newer)

                    // Report progress
                    delegate?.crawler(self, didUpdateProgress: CrawlProgress(
                        pagesProcessed: pageCount,
                        totalItems: nil, // OPDS2CatalogsFeed.Metadata doesn't carry numberOfItems
                        publicationsProcessed: allPublications.count,
                        isIncremental: true
                    ))

                    // Stop if we hit old content. If this page also has no
                    // rel=next link, the walk has reached end-of-feed via
                    // the early-stop path — mark it so the deletion-
                    // reconciliation promotion below still fires.
                    if CrawlableFeedAnalysis.shouldStopIncrementalCrawl(
                        publications: catalogs,
                        lastCrawlDate: lastCrawl
                    ) {
                        if currentPage.nextPageURL == nil {
                            reachedEnd = true
                        }
                        break
                    }
                } else {
                    allPublications.append(contentsOf: catalogs)

                    delegate?.crawler(self, didUpdateProgress: CrawlProgress(
                        pagesProcessed: pageCount,
                        totalItems: nil,
                        publicationsProcessed: allPublications.count,
                        isIncremental: false
                    ))
                }

                // Check for next page
                guard let nextURL = currentPage.nextPageURL else {
                    reachedEnd = true
                    break
                }

                try pagination.admit(nextURL)
                let (nextData, _) = try await fetcher.fetchData(from: nextURL)
                try Task.checkCancellation()
                currentPage = try OPDS2CatalogsFeed.fromData(nextData)
            }

            // Opportunistic deletion reconciliation: an incremental walk
            // that reached end-of-feed has implicitly seen the entire
            // current registry, so we treat it as a full crawl.
            let endOfFeedFullCrawl = isIncremental && reachedEnd
            let isFullCrawl = (!isIncremental && reachedEnd) || endOfFeedFullCrawl
            let mergeUpdates = endOfFeedFullCrawl ? rawCatalogs : allPublications

            // If incremental, did NOT reach end-of-feed, and saw no new
            // publications, nothing changed.
            if isIncremental && !reachedEnd && allPublications.isEmpty {
                state.lastSuccessfulCrawlDate = nowProvider()
                state.lastCrawlAppVersion = currentAppVersion
                saveCrawlState(state)
                return .noChanges
            }

            // Merge
            let mergeResult = LibraryCatalogMerger.merge(
                existing: existingPublications,
                updates: mergeUpdates,
                isFullCrawl: isFullCrawl
            )

            // Serialize
            // Rule: `numberOfItems` is NEVER carried forward from cache — it
            // always comes from the response just fetched. `feedMetadata` here is the
            // CACHED feed's metadata, so inheriting it would republish a stale total.
            // On the deletion-reconcile path that is fatal in the quiet direction: a
            // genuine 1457 -> 1400 shrink would emit count 1400 against a declared
            // 1457, read as PARTIAL, and be refused by INV-2 forever — deletions never
            // reconciling, and rendering as "there were no deletions".
            let meta = OPDS2CatalogsFeed.Metadata(
                adobe_vendor_id: feedMetadata?.adobe_vendor_id,
                title: feedMetadata?.title ?? "Palace Library Registry",
                numberOfItems: firstPage.metadata.numberOfItems
            )
            guard let serialized = LibraryCatalogMerger.serializeAsCatalogsFeed(
                publications: mergeResult.publications,
                metadata: meta
            ) else {
                return .failure(CrawlerError.serializationFailed)
            }

            // Update state
            let completedAt = nowProvider()
            state.lastSuccessfulCrawlDate = completedAt
            if isFullCrawl {
                state.lastFullCrawlDate = completedAt
            }
            state.lastCrawlAppVersion = currentAppVersion
            saveCrawlState(state)

            return .success(serialized)

        } catch {
            Log.error(#file, "Crawl failed: \(error.localizedDescription)")
            return .failure(error)
        }
    }

    // MARK: - First-Page Fast Path

    /// Fetches just the first page of the crawlable feed for fast display.
    /// Returns partial data (~20-100 libraries) in ~260ms instead of waiting
    /// for the full 5-second crawl. Call `crawlRemainingPages` afterward to
    /// get the rest in the background.
    func crawlFirstPage(baseURL: URL) async -> FirstPageResult {
        var state = loadCrawlState()
        let crawlableURL = Self.crawlableURL(from: baseURL)

        do {
            let (data, response) = try await fetcher.fetchData(from: crawlableURL)
            let page = try OPDS2CatalogsFeed.fromData(data)

            if let maxAge = response?.cacheControlMaxAge {
                state.serverMaxAge = maxAge
            }

            // Detect and store facet URL for future incremental crawls
            if let facetURL = CrawlableFeedAnalysis.orderModifiedFacetURL(from: page) {
                state.orderModifiedFacetURL = facetURL
            }
            saveCrawlState(state)

            // Serialize first page as a partial catalog for immediate display
            // Carry the declared total so a page-1 feed is identifiable as
            // PARTIAL once it reaches disk. Dropping it here is what made a 100-row
            // page and a 1457-row crawl indistinguishable to every later reader.
            let meta = OPDS2CatalogsFeed.Metadata(
                adobe_vendor_id: page.metadata.adobe_vendor_id,
                title: page.metadata.title,
                numberOfItems: page.metadata.numberOfItems
            )
            guard let serialized = LibraryCatalogMerger.serializeAsCatalogsFeed(
                publications: page.catalogs,
                metadata: meta
            ) else {
                return .failure(CrawlerError.serializationFailed)
            }

            // Return both serialized data (for caching) and parsed page (for pagination links)
            return .success(data: serialized, page: page)
        } catch {
            Log.error(#file, "First page crawl failed: \(error.localizedDescription)")
            return .failure(error)
        }
    }

    /// Fetches remaining pages after the first page and merges everything
    /// into a complete catalog. Uses parallel fetching for full crawls.
    func crawlRemainingPages(
        firstPage: OPDS2CatalogsFeed,
        baseURL: URL,
        existingPublications: [OPDS2Publication],
        feedMetadata: OPDS2CatalogsFeed.Metadata?
    ) async -> CrawlResult {
        var state = loadCrawlState()

        guard let nextURL = firstPage.nextPageURL else {
            // Only one page — first page was the complete catalog
            let completedAt = nowProvider()
            state.lastSuccessfulCrawlDate = completedAt
            state.lastFullCrawlDate = completedAt
            state.lastCrawlAppVersion = currentAppVersion
            saveCrawlState(state)

            // Rule: declared total from the freshly-fetched first page, never
            // from the cached `feedMetadata`.
            let meta = OPDS2CatalogsFeed.Metadata(
                adobe_vendor_id: feedMetadata?.adobe_vendor_id,
                title: feedMetadata?.title ?? "Palace Library Registry",
                numberOfItems: firstPage.metadata.numberOfItems
            )
            guard let serialized = LibraryCatalogMerger.serializeAsCatalogsFeed(
                publications: firstPage.catalogs,
                metadata: meta
            ) else {
                return .failure(CrawlerError.serializationFailed)
            }
            return .success(serialized)
        }

        do {
            var allPublications = firstPage.catalogs

            // Try parallel fetching if we know the total count
            if let numberOfItems = firstPage.metadata.numberOfItems,
               numberOfItems > firstPage.catalogs.count {
                let remaining = try await fetchPagesParallel(
                    firstPageURL: nextURL,
                    totalItems: numberOfItems,
                    firstPageCount: firstPage.catalogs.count
                )
                allPublications.append(contentsOf: remaining)
            } else {
                // Fall back to sequential pagination
                var currentNextURL: URL? = nextURL
                var pagination = CrawlPaginationGuard(maxPages: maxPages, startURL: nil)
                while let url = currentNextURL {
                    // Cooperative cancellation at the top of each pagination step
                    // and immediately after the fetch — same DEBUG/XCTest-only
                    // effect as the crawl() checkpoints above.
                    try Task.checkCancellation()
                    try pagination.admit(url)
                    let (data, _) = try await fetcher.fetchData(from: url)
                    try Task.checkCancellation()
                    let page = try OPDS2CatalogsFeed.fromData(data)
                    allPublications.append(contentsOf: page.catalogs)
                    currentNextURL = page.nextPageURL
                }
            }

            // Second way the list can shrink: page offsets are derived from the server's
            // declared `numberOfItems`. If the server UNDER-reports it, too few
            // offsets are computed, no child task throws, and this would merge with
            // `isFullCrawl: true` and stamp `lastFullCrawlDate` — publishing a short
            // list as an authoritative full crawl, under a "pagination complete" log.
            // A crawl that did not reach its own declared total is not a full crawl.
            let declaredTotal = firstPage.metadata.numberOfItems
            let reachedDeclaredTotal = declaredTotal.map { allPublications.count >= $0 } ?? true

            // Merge with existing
            let mergeResult = LibraryCatalogMerger.merge(
                existing: existingPublications,
                updates: allPublications,
                isFullCrawl: reachedDeclaredTotal
            )

            // Rule: declared total from the freshly-fetched first page, never
            // from the cached `feedMetadata`.
            let meta = OPDS2CatalogsFeed.Metadata(
                adobe_vendor_id: feedMetadata?.adobe_vendor_id,
                title: feedMetadata?.title ?? "Palace Library Registry",
                numberOfItems: firstPage.metadata.numberOfItems
            )
            guard let serialized = LibraryCatalogMerger.serializeAsCatalogsFeed(
                publications: mergeResult.publications,
                metadata: meta
            ) else {
                return .failure(CrawlerError.serializationFailed)
            }

            let completedAt = nowProvider()
            state.lastSuccessfulCrawlDate = completedAt
            if reachedDeclaredTotal {
                state.lastFullCrawlDate = completedAt
            } else {
                Log.error(#file, "Pagination ended short of the declared total (\(allPublications.count) of \(declaredTotal.map(String.init) ?? "unknown")) — NOT recording a full crawl, so deletion reconciliation stays pending")
            }
            state.lastCrawlAppVersion = currentAppVersion
            saveCrawlState(state)

            return .success(serialized)
        } catch {
            Log.error(#file, "Remaining pages crawl failed: \(error.localizedDescription)")
            return .failure(error)
        }
    }

    // MARK: - Parallel Page Fetching

    /// Fetches remaining pages in parallel using TaskGroup.
    /// Only used for full crawls where we know the total item count.
    private func fetchPagesParallel(
        firstPageURL: URL,
        totalItems: Int,
        firstPageCount: Int
    ) async throws -> [OPDS2Publication] {
        // Parse the first next-page URL to extract offset/size pattern
        guard let components = URLComponents(url: firstPageURL, resolvingAgainstBaseURL: false) else {
            throw CrawlerError.serializationFailed
        }

        let queryItems = components.queryItems ?? []
        let pageSize = Int(queryItems.first { $0.name == "size" }?.value ?? "") ?? 100
        let firstOffset = Int(queryItems.first { $0.name == "offset" }?.value ?? "") ?? firstPageCount

        // Calculate all page offsets
        var offsets = [Int]()
        var offset = firstOffset
        while offset < totalItems {
            offsets.append(offset)
            offset += pageSize
        }

        guard !offsets.isEmpty else { return [] }

        // Fetch in parallel with max concurrency of 4
        let maxConcurrent = 4
        var allResults = [(offset: Int, catalogs: [OPDS2Publication])]()

        // Carry the non-Sendable `CrawlerNetworkFetching` existential into the
        // task-group child tasks via a documented box (the protocol is not
        // marked `Sendable` because its test mocks are stateful classes). The
        // production conformer (`URLSessionCrawlerFetcher`) is a stateless
        // struct over `URLSession.shared`, safe to use concurrently.
        let fetcherBox = CrawlerFetcherBox(fetcher: fetcher)
        for chunk in offsets.chunked(into: maxConcurrent) {
            let chunkResults = try await withThrowingTaskGroup(
                of: (Int, [OPDS2Publication]).self
            ) { group in
                for pageOffset in chunk {
                    group.addTask { [fetcherBox] in
                        let fetcher = fetcherBox.fetcher
                        var pageComponents = components
                        pageComponents.queryItems = (pageComponents.queryItems ?? []).map { item in
                            if item.name == "offset" {
                                return URLQueryItem(name: "offset", value: "\(pageOffset)")
                            }
                            return item
                        }
                        // Ensure offset is present
                        if !(pageComponents.queryItems ?? []).contains(where: { $0.name == "offset" }) {
                            pageComponents.queryItems = (pageComponents.queryItems ?? []) + [URLQueryItem(name: "offset", value: "\(pageOffset)")]
                        }

                        guard let url = pageComponents.url else {
                            throw CrawlerError.serializationFailed
                        }

                        let (data, _) = try await fetcher.fetchData(from: url)
                        let page = try OPDS2CatalogsFeed.fromData(data)
                        return (pageOffset, page.catalogs)
                    }
                }

                var results = [(Int, [OPDS2Publication])]()
                for try await result in group {
                    results.append(result)
                }
                return results
            }
            allResults.append(contentsOf: chunkResults)
        }

        // Sort by offset to maintain deterministic ordering
        return allResults
            .sorted { $0.offset < $1.offset }
            .flatMap(\.catalogs)
    }

    // MARK: - URL Construction

    /// Converts a base registry URL to the crawlable endpoint URL.
    /// e.g. `.../libraries` → `.../libraries/crawlable`
    ///      `.../libraries/qa` → `.../libraries/crawlable?availability=all`
    static func crawlableURL(from baseURL: URL) -> URL {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        let originalPath = components?.path ?? ""
        let isBeta = originalPath.hasSuffix("/qa")

        // Strip /qa suffix if present, append /crawlable
        var path = originalPath
        if isBeta {
            path = String(path.dropLast(3))
        }
        if !path.hasSuffix("/crawlable") {
            path = path.hasSuffix("/") ? "\(path)crawlable" : "\(path)/crawlable"
        }
        components?.path = path

        // Beta libraries need availability=all to include hidden/testing libraries
        if isBeta {
            var items = components?.queryItems ?? []
            items.append(URLQueryItem(name: "availability", value: "all"))
            components?.queryItems = items
        }

        return components?.url ?? baseURL.appendingPathComponent("crawlable")
    }

    // MARK: - State Persistence

    private var stateFileURL: URL {
        stateDirectory.appendingPathComponent("crawl_state_\(hash).json")
    }

    /// Clear the completed-crawl markers so the NEXT `crawl()` takes the
    /// FULL branch rather than the incremental one.
    ///
    /// Called after a partial page is merged into the cache. Without it the cache
    /// is left as `bundled ∪ page1`, and an incremental refresh PRESERVES what it
    /// finds, so build-time bundled rows (libraries since deleted, catalog URLs
    /// since changed) are promoted into the live cache and survive up to the
    /// 7-day full-crawl interval.
    ///
    /// `orderModifiedFacetURL` is deliberately PRESERVED — it is a discovered
    /// capability of the feed, not a record of work done, and re-discovering it costs
    /// a round trip. Only the two "we have completed a crawl" timestamps are cleared.
    ///
    /// Best-effort: `saveCrawlState` swallows its write error, so a failure here
    /// renders as "no full crawl needed". Accepted — it fails open to today's
    /// behaviour rather than to a worse state.
    func requireFullCrawlOnNextRun() {
        var state = loadCrawlState()
        state.lastSuccessfulCrawlDate = nil
        state.lastFullCrawlDate = nil
        saveCrawlState(state)
    }

    private func loadCrawlState() -> CrawlState {
        guard let data = try? Data(contentsOf: stateFileURL),
              let state = try? JSONDecoder().decode(CrawlState.self, from: data) else {
            return CrawlState()
        }
        return state
    }

    private func saveCrawlState(_ state: CrawlState) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: stateFileURL)
    }

    // MARK: - Errors

    enum CrawlerError: Error, LocalizedError {
        case serializationFailed
        /// The feed's `next` links led back to a page already read, or past
        /// the page budget. The crawl fails and the cached registry is kept.
        case paginationDidNotEnd

        var errorDescription: String? {
            switch self {
            case .serializationFailed:
                return "Failed to serialize merged catalog feed"
            case .paginationDidNotEnd:
                return "Registry feed pagination did not end"
            }
        }
    }
}

/// Stops a `next`-link walk that never ends: a link back to a page already
/// read, or more pages than the registry can hold. Without it a looping feed
/// keeps the crawl fetching for as long as the app runs.
struct CrawlPaginationGuard {
    /// Far above the registry's real page count, so it only ends a runaway walk.
    static let defaultMaxPages = 1_000

    private let maxPages: Int
    private var visited: Set<URL> = []

    init(maxPages: Int, startURL: URL?) {
        self.maxPages = maxPages
        if let startURL { visited.insert(startURL) }
    }

    /// Records `url` as the next page to fetch, or throws when it was already
    /// fetched or the page budget is spent.
    mutating func admit(_ url: URL) throws {
        guard visited.count < maxPages, visited.insert(url).inserted else {
            throw LibraryRegistryCrawler.CrawlerError.paginationDidNotEnd
        }
    }
}

// MARK: - Array Chunking

private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}
