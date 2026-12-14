//
//  RegistryTruncationRegressionTests.swift
//
//  HelpSpot 19030 and 19012. Drives the real first-page fast path via
//  `crawlerFetcher` with no usable disk cache, so `loadCatalogs` commits the
//  bundled snapshot and then fetches: page 1 carries part of the registry plus
//  the true total, and later pages fail. Previously page 1 overwrote the whole
//  bucket, so a library outside the 100 most recently modified vanished from
//  the app. Every assertion here fails on `release/3.3.0`.
//

import XCTest
import PalaceCatalog
import PalacePreferences
@testable import Palace
import PalaceUtilities
import PalaceAccounts

// `PalaceWiringTestCase`: this suite mints `AccountRegistryLoader`s that spawn owned
// crawl Tasks, so the base's tearDown cancel is what stops them outliving the test.
final class RegistryTruncationRegressionTests: PalaceWiringTestCase {

    private var tempDir: URL!
    private var suiteName: String!
    private var settings: TPPSettings!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pp5191_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        // Pin settings to a per-suite defaults domain. `settingsAccountIdsList`'s
        // GETTER writes a default list AND reaches `AppContainer.production()` when
        // its key is absent, so an unpinned `TPPSettings()` would both pollute
        // `UserDefaults.standard` and touch the live composition root from a unit
        // test. Seeding the key empty also keeps the catalog preloader a no-op.
        suiteName = "PP5191Regression-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set([String](), forKey: TPPSettings.settingsLibraryAccountsKey)
        settings = TPPSettings(defaults: defaults)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        settings = nil
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    /// Mirrors `AccountRegistryLoader.loadCatalogs`' key derivation
    /// (`AccountRegistryLoader.swift:475-482`).
    private func registryHashForCurrentConfiguration() -> String {
        let targetUrl = TPPConfiguration.customUrl()
            ?? (settings.useBetaLibraries ? TPPConfiguration.betaUrl : TPPConfiguration.prodUrl)
        return targetUrl.absoluteString
            .md5()
            .base64EncodedStringUrlSafe()
            .trimmingCharacters(in: ["="])
    }

    // MARK: - Fixtures

    /// Built with the PRODUCTION encoder, then decorated with pagination links.
    ///
    /// An earlier revision hand-rolled this JSON and it did not decode —
    /// `OPDS2CatalogsFeed.fromData` returned nil, `mergePartialPage` correctly took
    /// its "nothing parseable to overlay onto" path, and the test failed looking
    /// exactly like the production defect it exists to catch. Fixtures go through
    /// the same encoder the app uses, or they test the fixture.
    private func feedData(uuids: [String], declaring: Int?, withNextPage: Bool = false) throws -> Data {
        let encoded = try XCTUnwrap(LibraryCatalogMerger.serializeAsCatalogsFeed(
            publications: uuids.map {
                OPDS2Publication(links: [], metadata: .init(id: $0, title: "Library \($0)"), images: nil)
            },
            metadata: OPDS2CatalogsFeed.Metadata(
                adobe_vendor_id: "ThePalaceProject",
                title: "Libraries",
                numberOfItems: declaring
            )
        ))
        guard withNextPage else { return encoded }
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        root["links"] = [[
            "rel": "next",
            "href": "https://registry.palaceproject.io/libraries/crawlable?offset=100&size=100",
            "type": "application/opds+json"
        ]]
        return try JSONSerialization.data(withJSONObject: root)
    }

    /// Guards the fixture itself: if these bytes stop decoding, every assertion in
    /// this file silently stops testing the thing it names.
    private func assertFixtureDecodes(_ data: Data, expected: Int, file: StaticString = #filePath, line: UInt = #line) throws {
        let feed = try OPDS2CatalogsFeed.fromData(data)
        XCTAssertEqual(feed.catalogs.count, expected,
                       "fixture must decode through the production parser", file: file, line: line)
    }

    private func makeLoader(
        store: AccountRegistryStore<Account>,
        cache: InMemoryRegistryCache,
        bundledURL: URL?,
        fetcher: CrawlerNetworkFetching
    ) -> AccountRegistryLoader {
        let loader = AccountRegistryLoader(
            registryCache: cache,
            registryStore: store,
            crawlScheduler: .production,
            settings: settings,
            imageCache: ImageCache.shared,
            accountStateStore: AccountStateStore(),
            ageCheck: TPPAgeCheck(ageCheckChoiceStorage: settings, presentAgeVerification: { _ in }),
            networkExecutorProvider: { InertNetworking() },
            currentAccountProvider: { nil },
            currentAccountIdProvider: { nil },
            accountsForKeyProvider: { store.accounts(forKey: $0) },
            accountProvider: { store.account($0) },
            currentUserAccountProvider: { nil },
            driveCurrentAccountAuthDoc: {},
            fetchAuthDocumentWithStateMachine: { _, completion in completion(true) },
            currentLibraryAccountProvider: { nil },
            announceCurrentLibraryRefresh: {},
            announceCatalogLoaded: {}
        )
        loader.snapshotResourceResolver = StubBundleResolver(url: bundledURL)
        loader.crawlerFetcher = fetcher
        loader.crawlStateDirectory = tempDir
        return loader
    }

    private func readCrawlState(hash: String) throws -> CrawlState {
        let url = tempDir.appendingPathComponent("crawl_state_\(hash).json")
        return try JSONDecoder().decode(CrawlState.self, from: Data(contentsOf: url))
    }

    private func writeCrawlState(_ state: CrawlState, hash: String) throws {
        let url = tempDir.appendingPathComponent("crawl_state_\(hash).json")
        try JSONEncoder().encode(state).write(to: url)
    }

    // MARK: - The regression

    func testFirstPage_doesNotDestroyTheBundledRegistry_whenPaginationFails() async throws {
        // The bundled snapshot: a COMPLETE registry of three libraries. In the
        // field this is 1142 and it is written by `loadCatalogs` path 3 moments
        // before the network call below.
        let bundled = try feedData(uuids: ["bundled-a", "bundled-b", "patron-library"], declaring: 3)
        try assertFixtureDecodes(bundled, expected: 3)
        let bundledURL = tempDir.appendingPathComponent("bundled_registry.json")
        try bundled.write(to: bundledURL)

        // Page 1: one library, honestly declaring a much larger registry, with a
        // next link. `patron-library` is NOT on it — it is the page-7 case.
        let page1 = try feedData(uuids: ["freshly-modified"], declaring: 1457, withNextPage: true)
        try assertFixtureDecodes(page1, expected: 1)

        let store = AccountRegistryStore<Account>()
        let cache = InMemoryRegistryCache()
        let fetcher = ScriptedFetcher(firstPage: page1)   // every later page throws
        let loader = makeLoader(store: store, cache: cache, bundledURL: bundledURL, fetcher: fetcher)

        // Two synchronizers, and each covers something the other does not.
        //
        // The completion is the PRIMARY one, not a backstop: `loadCatalogs` returns as
        // soon as it SPAWNS, so any join seam called immediately after can snapshot an
        // empty task set and return having awaited nothing. Deleting this wait made the
        // test fail on its own premise (`networkWrites.first?.count` was nil, not 4).
        //
        // `_awaitCatalogLoadForTesting()` — NOT `_awaitAllCrawlTasksForTesting()`. The
        // latter is documented NARROW: it joins only `_trackedFirstRunTasks`, and the
        // sole `firstRun: true` spawn is the outer path-3 task, which calls the
        // synchronous `fetchFromNetwork` and returns WITHOUT the inner fetch task or the
        // pagination task. Using it here left the pagination write-back unsynchronized,
        // so a run where pagination had not finished would have passed vacuously.
        let done = expectation(description: "loadCatalogs completed")
        loader.loadCatalogs { _ in done.fulfill() }
        await fulfillment(of: [done], timeout: 20)  // STARVE-001-OK: primary synchronizer for a completion invoked inside an owned task, drained on the next line // FLAKE-003-OK: the ceiling only bounds a hang; the completion fires within milliseconds against in-memory doubles
        await loader._awaitCatalogLoadForTesting()

        // Diagnostic trace — makes a setup failure legible instead of looking
        // like the production defect.
        // Deterministic premise. An earlier revision asserted
        // `fetcher.failedPageRequests > 0` to prove pagination had failed — but that
        // depends on a BACKGROUND task having started, and it flapped: it passed on
        // one run and failed on the next with no code change. A premise that flaps is
        // worse than none, because a spurious pass hides the thing it guards.
        //
        // The cache write trace is recorded synchronously inside the first-page
        // branch, so it is ordered with respect to this assertion. It also pins the
        // defect directly: the bundled snapshot commits 3, and the page write that
        // follows must carry 4 (3 + the page's own), never 1.
        let networkWrites = cache.writes.filter { !$0.isBundled }
        XCTAssertEqual(cache.writes.first?.count, 3,
                       "Premise: the bundled snapshot must have committed 3 libraries first")
        XCTAssertEqual(networkWrites.first?.count, 4,
                       "The page-1 write must carry the MERGED registry (3 bundled + 1 fresh). A count of 1 here is the defect verbatim: page 1 written over the whole registry.")

        XCTAssertNotNil(store.account("patron-library"),
                        "The patron's library is committed from the bundled snapshot and must survive a partial page-1 write. Discarding it sends `currentAccount` nil — no library name, no Settings row, and a sign-in prompt for a signed-in patron.")
        XCTAssertNotNil(store.account("bundled-a"))
        XCTAssertNotNil(store.account("bundled-b"))
        XCTAssertNotNil(store.account("freshly-modified"),
                        "the page's own library must still be merged IN — the fix must not discard the fresh data either")
    }

    // MARK: - Which registry the bundled snapshot may seed

    /// The bundled snapshot is a copy of the public registry. Seeding it under the
    /// hidden-libraries registry replaced that list with the public one, so hidden
    /// libraries vanished until a full crawl ran.
    func testHiddenLibrariesOn_coldLoad_doesNotSeedTheBundledPublicSnapshot() async throws {
        UserDefaults(suiteName: suiteName)!.set(true, forKey: "NYPLUseBetaLibrariesKey")
        let hash = registryHashForCurrentConfiguration()
        XCTAssertEqual(hash, TPPConfiguration.betaUrlHash, "premise: the hidden-libraries registry is selected")

        let bundled = try feedData(uuids: ["public-a", "public-b"], declaring: 2)
        let bundledURL = tempDir.appendingPathComponent("bundled_registry.json")
        try bundled.write(to: bundledURL)
        let hiddenRegistry = try feedData(uuids: ["hidden-test-library", "public-a"], declaring: 2)
        try assertFixtureDecodes(hiddenRegistry, expected: 2)

        let store = AccountRegistryStore<Account>(currentHash: hash)
        let cache = InMemoryRegistryCache()
        let loader = makeLoader(store: store, cache: cache, bundledURL: bundledURL,
                                fetcher: SequencedFetcher(pages: [hiddenRegistry], emptyPage: hiddenRegistry))

        let done = expectation(description: "loadCatalogs completed")
        loader.loadCatalogs { _ in done.fulfill() }
        await fulfillment(of: [done], timeout: 20)  // STARVE-001-OK: primary synchronizer for a completion invoked inside an owned task, drained on the next line // FLAKE-003-OK: the ceiling only bounds a hang; the completion fires within milliseconds against in-memory doubles
        await loader._awaitCatalogLoadForTesting()

        XCTAssertNotNil(store.account("hidden-test-library"),
                        "premise: the hidden-libraries registry loaded from the network")
        XCTAssertFalse(cache.writes.contains { $0.isBundled },
                       "the public snapshot must not be written under the hidden-libraries registry")
        XCTAssertNil(store.account("public-b"),
                     "a library only the bundled public snapshot carries must not enter the hidden-libraries list")
    }

    /// Seeding the snapshot replaces the cached registry, so the crawl record must stop
    /// claiming the cache is current. Otherwise the next refresh is incremental and
    /// libraries missing from the snapshot stay missing for up to seven days.
    func testBundledSeed_whenTheNetworkFails_requiresAFullCrawlNext() async throws {
        let hash = registryHashForCurrentConfiguration()
        XCTAssertEqual(hash, TPPConfiguration.prodUrlHash, "premise: the public registry is selected")
        let now = Date()
        try writeCrawlState(CrawlState(
            lastSuccessfulCrawlDate: now,
            orderModifiedFacetURL: URL(string: "https://registry.palaceproject.io/libraries/crawlable?order=modified"),
            lastFullCrawlDate: now,
            lastCrawlAppVersion: LibraryRegistryCrawler.defaultAppVersion
        ), hash: hash)
        XCTAssertFalse(try readCrawlState(hash: hash).needsFullCrawl(currentAppVersion: LibraryRegistryCrawler.defaultAppVersion, now: now),
                       "premise: before the seed, the next crawl would be incremental")

        let bundled = try feedData(uuids: ["public-a"], declaring: 1)
        let bundledURL = tempDir.appendingPathComponent("bundled_registry.json")
        try bundled.write(to: bundledURL)

        let store = AccountRegistryStore<Account>(currentHash: hash)
        let cache = InMemoryRegistryCache()
        let loader = makeLoader(store: store, cache: cache, bundledURL: bundledURL,
                                fetcher: ScriptedFetcher(firstPage: Data()))

        let done = expectation(description: "loadCatalogs completed")
        loader.loadCatalogs { _ in done.fulfill() }
        await fulfillment(of: [done], timeout: 20)  // STARVE-001-OK: primary synchronizer for a completion invoked inside an owned task, drained on the next line // FLAKE-003-OK: the ceiling only bounds a hang; the completion fires within milliseconds against in-memory doubles
        await loader._awaitCatalogLoadForTesting()

        XCTAssertEqual(cache.writes.first?.isBundled, true, "premise: the bundled snapshot was seeded")
        XCTAssertTrue(try readCrawlState(hash: hash).needsFullCrawl(currentAppVersion: LibraryRegistryCrawler.defaultAppVersion, now: now),
                      "after the seed the next crawl must be a full one")
    }

    /// An expired hidden-libraries cache and a failed network load must leave the hidden
    /// list in place. The public snapshot replaced it here before, and the patron's hidden
    /// library disappeared.
    func testHiddenLibrariesOn_expiredCacheAndNetworkFails_keepsTheHiddenList() async throws {
        UserDefaults(suiteName: suiteName)!.set(true, forKey: "NYPLUseBetaLibrariesKey")
        let hash = registryHashForCurrentConfiguration()
        XCTAssertEqual(hash, TPPConfiguration.betaUrlHash, "premise: the hidden-libraries registry is selected")

        let bundled = try feedData(uuids: ["public-a", "public-b"], declaring: 2)
        let bundledURL = tempDir.appendingPathComponent("bundled_registry.json")
        try bundled.write(to: bundledURL)
        let cachedHidden = try feedData(uuids: ["hidden-test-library", "public-a"], declaring: 2)
        try assertFixtureDecodes(cachedHidden, expected: 2)

        let store = AccountRegistryStore<Account>(currentHash: hash)
        let cache = InMemoryRegistryCache()
        cache.seed(cachedHidden, hash: hash)
        let loader = makeLoader(store: store, cache: cache, bundledURL: bundledURL,
                                fetcher: ScriptedFetcher(firstPage: Data()))

        let done = expectation(description: "loadCatalogs completed")
        loader.loadCatalogs { _ in done.fulfill() }
        await fulfillment(of: [done], timeout: 20)  // STARVE-001-OK: primary synchronizer for a completion invoked inside an owned task, drained on the next line // FLAKE-003-OK: the ceiling only bounds a hang; the completion fires within milliseconds against in-memory doubles
        await loader._awaitCatalogLoadForTesting()

        XCTAssertNotNil(store.account("hidden-test-library"),
                        "the cached hidden library must still be listed after the network failure")
        XCTAssertNil(store.account("public-b"),
                     "the bundled public snapshot must not replace the cached hidden-libraries list")
        XCTAssertFalse(cache.writes.contains { $0.isBundled })
    }

    /// A custom registry is a different list from the public one, so the bundled public
    /// snapshot must not stand in for it.
    func testCustomRegistry_coldLoad_doesNotSeedTheBundledPublicSnapshot() async throws {
        let standard = UserDefaults.standard
        let savedCustom = standard.object(forKey: TPPSettings.customLibraryRegistryKey)
        standard.set("registry.example.test", forKey: TPPSettings.customLibraryRegistryKey)
        defer {
            if let savedCustom { standard.set(savedCustom, forKey: TPPSettings.customLibraryRegistryKey) }
            else { standard.removeObject(forKey: TPPSettings.customLibraryRegistryKey) }
        }
        let hash = registryHashForCurrentConfiguration()
        XCTAssertNotEqual(hash, TPPConfiguration.prodUrlHash, "premise: a custom registry is selected")
        XCTAssertNotEqual(hash, TPPConfiguration.betaUrlHash, "premise: a custom registry is selected")

        let bundled = try feedData(uuids: ["public-a"], declaring: 1)
        let bundledURL = tempDir.appendingPathComponent("bundled_registry.json")
        try bundled.write(to: bundledURL)

        let store = AccountRegistryStore<Account>(currentHash: hash)
        let cache = InMemoryRegistryCache()
        let loader = makeLoader(store: store, cache: cache, bundledURL: bundledURL,
                                fetcher: ScriptedFetcher(firstPage: Data()))

        let done = expectation(description: "loadCatalogs completed")
        loader.loadCatalogs { _ in done.fulfill() }
        await fulfillment(of: [done], timeout: 20)  // STARVE-001-OK: primary synchronizer for a completion invoked inside an owned task, drained on the next line // FLAKE-003-OK: the ceiling only bounds a hang; the completion fires within milliseconds against in-memory doubles
        await loader._awaitCatalogLoadForTesting()

        XCTAssertFalse(cache.writes.contains { $0.isBundled },
                       "the public snapshot must not be written under a custom registry")
        XCTAssertNil(store.account("public-a"))
    }

    // MARK: - S-1: what the disk gate is, and what it is NOT
    //
    // There is deliberately no test here asserting "a refused first-page write leaves
    // the cache untouched", because INV-2 cannot refuse at that call site **while the
    // bundled cache write succeeds.** That qualifier is load-bearing: `mergePartialPage`
    // reads its base from DISK (`AccountRegistryLoader.swift:570`), not from the store,
    // so a failed or cleared cache write (disk full, sandbox error, `clearFileCaches()`
    // racing a library switch) yields a bare page and INV-2 does refuse. Two structural
    // facts make it unreachable on the healthy path:
    //
    //   1. `loadCatalogs` returns at path 1 (`AccountRegistryLoader.swift:486`) when
    //      the bucket is non-empty, so reaching `fetchFromNetwork` REQUIRES an empty
    //      bucket — and an empty resident set is INV-2's always-accept cell.
    //   2. If the bundled snapshot populates the bucket within the same run, the
    //      merged page-1 feed is a SUPERSET of it, which removes nothing and is
    //      likewise accepted.
    //
    // Fixtures that look like they reach it do not: a 3-library bundle plus a
    // 1-library page merges to a superset, and seeding the bucket directly sends
    // `loadCatalogs` down path 1 so nothing runs.
    //
    // The gate is still correct to keep — it is live whenever the cache write fails,
    // and it becomes live generally the moment any future caller reaches that write
    // with a populated bucket. It is NOT dead code. But it
    // is documented here as unreachable rather than covered by a test that cannot
    // fail. What IS reachable and IS tested below: the `didApplyBucketWrite` signal
    // that the gate consumes.

    /// The background pagination used to undo the merge it was
    /// meant to complete: its merge base was page 1 rather than the cache we had just
    /// written, its cache write was unconditional, and it passed no completeness — so
    /// the `= true` default licensed INV-2 to delete. Seconds after the merge saved
    /// 1242 libraries, a walk that ended short wrote back only what it saw.
    ///
    /// `reachedDeclaredTotal` already DETECTED that case and declined to record a full
    /// crawl — but nothing consumed the verdict for the bucket write. A guard whose
    /// refusal renders as success, in post-condition form.
    func testShortBackgroundCrawl_cannotDeleteTheLibrariesItNeverSaw() async throws {
        let bundled = try feedData(uuids: ["bundled-a", "bundled-b", "patron-library"], declaring: 3)
        try assertFixtureDecodes(bundled, expected: 3)
        let bundledURL = tempDir.appendingPathComponent("bundled_registry.json")
        try bundled.write(to: bundledURL)

        // Page 1 declares a far larger registry and links onward, so pagination runs;
        // page 2 returns a SHORT list that knows nothing of the bundled libraries.
        let page1 = try feedData(uuids: ["fresh-1"], declaring: 900, withNextPage: true)
        let page2 = try feedData(uuids: ["fresh-2"], declaring: 900)
        let emptyPage = try feedData(uuids: [], declaring: 900)

        let store = AccountRegistryStore<Account>()
        let cache = InMemoryRegistryCache()
        let loader = makeLoader(store: store, cache: cache, bundledURL: bundledURL,
                                fetcher: SequencedFetcher(pages: [page1, page2], emptyPage: emptyPage))

        // Two synchronizers, and each covers something the other does not.
        //
        // The completion is the PRIMARY one, not a backstop: `loadCatalogs` returns as
        // soon as it SPAWNS, so any join seam called immediately after can snapshot an
        // empty task set and return having awaited nothing. Deleting this wait made the
        // test fail on its own premise (`networkWrites.first?.count` was nil, not 4).
        //
        // `_awaitCatalogLoadForTesting()` — NOT `_awaitAllCrawlTasksForTesting()`. The
        // latter is documented NARROW: it joins only `_trackedFirstRunTasks`, and the
        // sole `firstRun: true` spawn is the outer path-3 task, which calls the
        // synchronous `fetchFromNetwork` and returns WITHOUT the inner fetch task or the
        // pagination task. Using it here left the pagination write-back unsynchronized,
        // so a run where pagination had not finished would have passed vacuously.
        let done = expectation(description: "loadCatalogs completed")
        loader.loadCatalogs { _ in done.fulfill() }
        await fulfillment(of: [done], timeout: 20)  // STARVE-001-OK: primary synchronizer for a completion invoked inside an owned task, drained on the next line // FLAKE-003-OK: the ceiling only bounds a hang; the completion fires within milliseconds against in-memory doubles
        await loader._awaitCatalogLoadForTesting()

        XCTAssertNotNil(store.account("fresh-2"),
                        "PREMISE: the pagination write-back must actually have run. Without this, every assertion below is already true from the page-1 merge, and a run where pagination had not finished would pass vacuously — the guard for finding A would stop guarding without turning red.")

        XCTAssertNotNil(store.account("patron-library"),
                        "A crawl that ended at 2 of a declared 900 must not delete the libraries it never reached. A write-back that takes the `isCompleteFeed: true` default removes them seconds after the merge saved them.")
        XCTAssertNotNil(store.account("bundled-a"))
        XCTAssertNotNil(store.account("bundled-b"))

        if let onDisk = cache.lastWrittenData {
            let ids = Set(try OPDS2CatalogsFeed.fromData(onDisk).catalogs.map(\.metadata.id))
            XCTAssertTrue(ids.contains("patron-library"),
                          "and the bytes a future launch will hydrate must not be short either")
        }
    }

    /// The `?? feedIsPositivelyComplete(feed)` default in `loadAccountSetsAndAuthDoc`
    /// is the guard for six of the eight entry points; a `?? true` default there
    /// would let a partial feed delete libraries. `palace_mutate` has no `??`
    /// operator, so this test deliberately passes NO `isCompleteFeed` argument: it
    /// exercises the default path a caller gets by forgetting.
    func testDerivedCompleteness_aCallerThatPassesNothing_cannotDelete() async throws {
        let hash = registryHashForCurrentConfiguration()
        let store = AccountRegistryStore<Account>(currentHash: hash)
        let resident = ["a", "b", "c"].map {
            Account(publication: OPDS2Publication(links: [], metadata: .init(id: $0, title: $0), images: nil),
                    imageCache: ImageCache.shared)
        }
        XCTAssertTrue(store.replaceBucket(hash: hash, accounts: resident, isCompleteFeed: true))

        let loader = makeLoader(store: store, cache: InMemoryRegistryCache(), bundledURL: nil,
                                fetcher: ScriptedFetcher(firstPage: Data()))

        // No `numberOfItems` at all — the shape the direct-GET `/libraries` fallback
        // returns (measured: 1457 catalogs, no declared total). It removes two
        // libraries, so it may only be applied against POSITIVE completeness.
        let lossy = try feedData(uuids: ["a"], declaring: nil)
        var applied: Bool?
        let done = expectation(description: "load finished")
        loader.loadAccountSetsAndAuthDoc(
            fromCatalogData: lossy,
            key: hash,
            didApplyBucketWrite: { applied = $0 }
        ) { _ in done.fulfill() }
        // The completion is a DispatchGroup.notify whose only enter/leave is the
        // injected auth-doc fetch, and this suite injects one that completes
        // synchronously — a bounded dependency, not fire-and-forget async work, so
        // there is no Task to join. The marker has to sit ON the matched line
        // (lint-test-quality.py:194); on a preceding line it is silently ignored.
        await fulfillment(of: [done], timeout: 10)  // STARVE-001-OK: bounded DispatchGroup.notify, no Task to join

        XCTAssertEqual(applied, false,
                       "A caller that passes no completeness must NOT get delete authority by default. With `?? true` this feed — which declares nothing and drops two libraries — would be applied, and the registry would shrink to one on the code path that runs when the network is already misbehaving.")
        XCTAssertEqual(store.accounts(forKey: hash).count, 3)
        XCTAssertNotNil(store.account("c"))
    }

    // MARK: - S-3: a refusal must refuse COMPLETELY

    func testRefusedWrite_leavesNoOrphanStateAndPostsNoAccountChange() async throws {
        let store = AccountRegistryStore<Account>(currentHash: "h")
        // `Account._setState` writes `AccountStateStore.shared` (Account+State.swift:204);
        // the injected store is only READ by the loader. Asserting on a fresh injected
        // store therefore could not fail — it is `.notLoaded` no matter what production
        // does. Assert the singleton, with a unique uuid so no other suite can collide.
        let stateStore = AccountStateStore.shared
        let intruderUUID = "pp5191-intruder-\(UUID().uuidString)"
        let resident = ["a", "b", "c"].map {
            Account(publication: OPDS2Publication(links: [], metadata: .init(id: $0, title: $0), images: nil),
                    imageCache: ImageCache.shared)
        }
        XCTAssertTrue(store.replaceBucket(hash: "h", accounts: resident, isCompleteFeed: true))

        let refreshRequests = RefreshRequestCounter()
        let loader = AccountRegistryLoader(
            registryCache: InMemoryRegistryCache(),
            registryStore: store,
            crawlScheduler: .production,
            settings: settings,
            imageCache: ImageCache.shared,
            accountStateStore: stateStore,
            ageCheck: TPPAgeCheck(ageCheckChoiceStorage: settings, presentAgeVerification: { _ in }),
            networkExecutorProvider: { InertNetworking() },
            currentAccountProvider: { nil },
            currentAccountIdProvider: { nil },
            accountsForKeyProvider: { store.accounts(forKey: $0) },
            accountProvider: { store.account($0) },
            currentUserAccountProvider: { nil },
            driveCurrentAccountAuthDoc: {},
            fetchAuthDocumentWithStateMachine: { _, completion in completion(true) },
            currentLibraryAccountProvider: { nil },
            announceCurrentLibraryRefresh: { refreshRequests.increment() },
            announceCatalogLoaded: {}
        )

        // A lossy partial write: one library, declaring far more, over a resident three.
        let lossy = try feedData(uuids: [intruderUUID], declaring: 1457)
        var appliedSignal: Bool?
        let done = expectation(description: "load finished")
        loader.loadAccountSetsAndAuthDoc(
            fromCatalogData: lossy,
            key: "h",
            isCompleteFeed: false,
            didApplyBucketWrite: { appliedSignal = $0 }
        ) { _ in done.fulfill() }
        // The completion is a DispatchGroup.notify whose only enter/leave is the
        // injected auth-doc fetch, and this suite injects one that completes
        // synchronously — a bounded dependency, not fire-and-forget async work, so
        // there is no Task to join. The marker has to sit ON the matched line
        // (lint-test-quality.py:194); on a preceding line it is silently ignored.
        await fulfillment(of: [done], timeout: 10)  // STARVE-001-OK: bounded DispatchGroup.notify, no Task to join

        XCTAssertEqual(appliedSignal, false,
                       "INV-2 must have refused this write, and must SAY so through `didApplyBucketWrite`. This signal is what the cache-write gate consumes; if it stopped being delivered, the disk and the bucket would silently disagree.")
        XCTAssertNotNil(appliedSignal,
                        "the signal must actually fire — an unfired callback and a `false` one are not the same thing, and only one of them gates anything")
        XCTAssertEqual(store.accounts(forKey: "h").count, 3, "the resident registry stands")
        XCTAssertNil(store.account(intruderUUID))

        if case .notLoaded = stateStore.state(for: intruderUUID) {
            // expected: no state was ever recorded for a uuid that never entered the bucket
        } else {
            XCTFail("A refused write must not drive the state machine for accounts that never entered the bucket — `AccountStateStore` would then hold .basicInfoLoaded for a uuid `account(_:)` cannot resolve, which reads from every consumer's side exactly like a successful load.")
        }
        XCTAssertEqual(refreshRequests.count, 0,
                       "…and it must not ask listeners to reload for a change that did not happen")
    }
}

// MARK: - Test doubles

private final class RefreshRequestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

private final class StubBundleResolver: BundleResourceResolving {
    private let url: URL?
    init(url: URL?) { self.url = url }
    /// `nil` models a build with no bundled snapshot, so `loadCatalogs` path 3 goes
    /// straight to the network fetch with whatever the cache already holds.
    func resourceURL(forName name: String, extension ext: String) -> URL? { url }
}

/// Serves page 1 once, then fails — the interrupted-pagination field scenario.
private final class ScriptedFetcher: CrawlerNetworkFetching, @unchecked Sendable {
    private let firstPage: Data
    private let lock = NSLock()
    private var served = false

    init(firstPage: Data) { self.firstPage = firstPage }

    /// `NSLock.lock()/unlock()` are unavailable from async contexts under Swift 6;
    /// the scoped `withLock` form is the async-safe equivalent and keeps the
    /// claim-once decision atomic against the parallel page fetches.
    private func claimFirstPage() -> Bool {
        lock.withLock {
            let isFirst = !served
            if isFirst { served = true }
            return isFirst
        }
    }

    func fetchData(from url: URL) async throws -> (Data, HTTPURLResponse?) {
        if claimFirstPage() { return (firstPage, nil) }
        throw URLError(.networkConnectionLost)
    }
}

/// Serves a scripted sequence of pages, then keeps returning a VALID EMPTY page.
///
/// Throwing on exhaustion was wrong and made the clobber test vacuous: a throw
/// inside `fetchPagesParallel` makes `crawlRemainingPages` return `.failure`, so the
/// write-back branch under test never executes at all and the test passed with the
/// defect fully reintroduced. The defect needs the crawl to SUCCEED while falling
/// short of its declared total — the server under-reporting — so exhaustion has to
/// look like an empty page, not a network error.
private final class SequencedFetcher: CrawlerNetworkFetching, @unchecked Sendable {
    private let pages: [Data]
    private let emptyPage: Data
    private let lock = NSLock()
    private var index = 0
    init(pages: [Data], emptyPage: Data) {
        self.pages = pages
        self.emptyPage = emptyPage
    }

    func fetchData(from url: URL) async throws -> (Data, HTTPURLResponse?) {
        let page = lock.withLock { () -> Data in
            guard index < pages.count else { return emptyPage }
            defer { index += 1 }
            return pages[index]
        }
        return (page, nil)
    }
}

private final class InMemoryRegistryCache: AccountRegistryCaching, @unchecked Sendable {
    private let lock = NSLock()
    private var blobs: [String: Data] = [:]
    private(set) var lastWrittenData: Data?
    /// Diagnostic: (hash, catalogCount, isBundled) per write, in order.
    private var _writes: [(hash: String, count: Int, isBundled: Bool)] = []
    var writes: [(hash: String, count: Int, isBundled: Bool)] { lock.lock(); defer { lock.unlock() }; return _writes }
    private var _reads: [(hash: String, hit: Bool)] = []
    var reads: [(hash: String, hit: Bool)] { lock.lock(); defer { lock.unlock() }; return _reads }

    /// Pre-populate without counting it as a production write.
    func seed(_ data: Data, hash: String) {
        lock.lock(); defer { lock.unlock() }
        blobs[hash] = data
    }

    func writeCatalogData(_ data: Data, hash: String, isBundled: Bool) {
        let n = (try? OPDS2CatalogsFeed.fromData(data))?.catalogs.count ?? -1
        lock.lock(); defer { lock.unlock() }
        blobs[hash] = data
        lastWrittenData = data
        _writes.append((hash, n, isBundled))
    }
    func readCatalogData(hash: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        let d = blobs[hash]
        _reads.append((hash, d != nil))
        return d
    }
    // False so `loadCatalogs` takes path 3 (bundled + network) — the cold / >24h /
    // metadata-lost entry condition this defect needs.
    func hasFreshCatalogData(hash: String) -> Bool { false }
    func isCatalogStale(hash: String) -> Bool { true }
    func slimSnapshotURL(hash: String) -> URL? { nil }
    func clearFileCaches() { lock.lock(); defer { lock.unlock() }; blobs.removeAll() }
}

private final class InertNetworking: AccountNetworking, @unchecked Sendable {
    func cancelNonEssentialTasks() {}
    func clearCache() {}
    func GET(_ reqURL: URL, useTokenIfAvailable: Bool) async throws -> (Data, URLResponse?) {
        throw URLError(.networkConnectionLost)
    }
}
