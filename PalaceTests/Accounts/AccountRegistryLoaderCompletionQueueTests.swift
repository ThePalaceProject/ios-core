//
//  AccountRegistryLoaderCompletionQueueTests.swift
//
//  Every completion of `AccountRegistryLoader` must arrive on the main queue,
//  because callers pass closures formed in `@MainActor` contexts (TPPAccountList,
//  DeveloperSettingsViewModel) and Swift 6 traps when one runs off main.
//

import XCTest
import PalaceCatalog
import PalacePreferences
@testable import Palace
import PalaceUtilities
import PalaceAccounts

final class AccountRegistryLoaderCompletionQueueTests: PalaceWiringTestCase {

    private var suiteName: String!
    private var settings: TPPSettings!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // An unpinned `TPPSettings()` writes `UserDefaults.standard` and reaches the
        // live composition root from `settingsAccountIdsList`'s getter.
        suiteName = "RegistryCompletionQueue-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set([String](), forKey: TPPSettings.settingsLibraryAccountsKey)
        settings = TPPSettings(defaults: defaults)
    }

    override func tearDownWithError() throws {
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        settings = nil
        try super.tearDownWithError()
    }

    // MARK: - loadAccountSetsAndAuthDoc

    /// The INV-2 refusal path ran the completion on the caller's background queue,
    /// while the success path delivers on main; a main-isolated caller then trapped.
    func testLoadAccountSets_WhenINV2RefusesWrite_CompletesOnMainQueue() async throws {
        let store = AccountRegistryStore<Account>(currentHash: "h")
        XCTAssertTrue(store.replaceBucket(hash: "h", accounts: makeAccounts(["a", "b", "c"]), isCompleteFeed: true))
        let loader = makeLoader(store: store)
        let lossy = try feedData(uuids: ["intruder"], declaring: 1457)

        let result = await completeFromBackground(loader: loader, data: lossy, hash: "h", isCompleteFeed: false)

        XCTAssertEqual(result.applied, false, "premise: INV-2 must refuse this write")
        XCTAssertEqual(result.success, true)
        XCTAssertTrue(result.onMain, "the refusal path must complete on main, like the success path")
    }

    /// A load that applies its feed asks the current library's listeners to
    /// reload once, on main, after the main-feed URL is updated.
    func testLoadAccountSets_WhenWriteApplies_RequestsOneRefreshOnMain() async throws {
        let store = AccountRegistryStore<Account>(currentHash: "h")
        let refreshes = MainThreadRecorder()
        let loader = makeLoader(store: store, announceCurrentLibraryRefresh: {
            refreshes.record(onMain: Thread.isMainThread)
        })
        let feed = try feedData(uuids: ["a", "b"], declaring: 2)

        let result = await completeFromBackground(loader: loader, data: feed, hash: "h", isCompleteFeed: true)

        XCTAssertEqual(result.applied, true, "premise: the write must apply")
        XCTAssertEqual(refreshes.onMainFlags, [true])
    }

    /// An unparseable feed completed `false` synchronously on the caller's queue.
    func testLoadAccountSets_WhenFeedDoesNotParse_CompletesFalseOnMainQueue() async throws {
        let store = AccountRegistryStore<Account>(currentHash: "h")
        let loader = makeLoader(store: store)

        let result = await completeFromBackground(loader: loader, data: Data("not json".utf8), hash: "h", isCompleteFeed: nil)

        XCTAssertEqual(result.success, false)
        XCTAssertTrue(result.onMain, "the parse-failure path must complete on main, like the success path")
    }

    /// Control for the two tests above: the accepted write already completes on main.
    func testLoadAccountSets_WhenWriteApplied_CompletesOnMainQueue() async throws {
        let store = AccountRegistryStore<Account>(currentHash: "h")
        let loader = makeLoader(store: store)
        let complete = try feedData(uuids: ["a", "b"], declaring: 2)

        let result = await completeFromBackground(loader: loader, data: complete, hash: "h", isCompleteFeed: true)

        XCTAssertEqual(result.applied, true, "premise: INV-2 must accept this write")
        XCTAssertEqual(result.success, true)
        XCTAssertTrue(result.onMain)
    }

    // MARK: - loadCatalogs loading handlers

    /// With no cache and both the crawl and the direct GET failing, the loading
    /// handlers were called `false` from the background fetch Task.
    func testLoadCatalogs_WhenNetworkFailsWithNoCache_CompletesFalseOnMainQueue() async throws {
        let loader = makeLoader(store: AccountRegistryStore<Account>())
        let recorder = CompletionRecorder()

        loader.loadCatalogs { @Sendable success in
            recorder.record(success: success, onMain: Thread.isMainThread)
        }
        await loader._awaitCatalogLoadForTesting()
        await drainMainQueue()

        XCTAssertEqual(recorder.success, false)
        XCTAssertEqual(recorder.onMain, true, "a failed load must complete on main, like a successful one")
    }

    /// No cache, the crawl fails, and the direct GET returns bytes that do not parse:
    /// the handler and the catalog-loaded announcement both came from the fetch
    /// Task, and the `@MainActor` `TPPAccountList` listener trapped.
    func testLoadCatalogs_WhenDirectGETBytesDoNotParse_CompletesAndAnnouncesOnMainQueue() async throws {
        let announcements = MainThreadRecorder()
        let loader = makeLoader(store: AccountRegistryStore<Account>(),
                                networking: ScriptedNetworking(body: Data("<html>".utf8)),
                                announceCatalogLoaded: { announcements.record(onMain: Thread.isMainThread) })
        let recorder = CompletionRecorder()

        loader.loadCatalogs { @Sendable success in
            recorder.record(success: success, onMain: Thread.isMainThread)
        }
        await loader._awaitCatalogLoadForTesting()
        await drainMainQueue()

        XCTAssertEqual(recorder.success, false)
        XCTAssertEqual(recorder.onMain, true)
        XCTAssertGreaterThan(announcements.onMainFlags.count, 0, "premise: the parse failure must announce a catalog load")
        XCTAssertFalse(announcements.onMainFlags.contains(false), "the catalog load must be announced on main")
    }

    /// Disk cache and background refresh both yield bytes that do not parse: the
    /// cache-load announcement ran on the caller's queue and the refresh fallback's
    /// on its Task, matching the second trapping stack.
    func testLoadCatalogs_WhenCachedAndRefreshedBytesDoNotParse_AnnouncesCatalogLoadedOnMainQueue() async throws {
        let garbage = Data("not json".utf8)
        let announcements = MainThreadRecorder()
        let loader = makeLoader(store: AccountRegistryStore<Account>(),
                                cache: FixedRegistryCache(data: garbage),
                                networking: ScriptedNetworking(body: garbage),
                                announceCatalogLoaded: { announcements.record(onMain: Thread.isMainThread) })
        let recorder = CompletionRecorder()
        let box = UncheckedBox(loader)

        // `loadCatalogs` spawns the refresh Task before it returns, so joining after the
        // background call returns guarantees the drain below sees the refresh.
        await runOnBackgroundQueue {
            box.value.loadCatalogs { @Sendable success in
                recorder.record(success: success, onMain: Thread.isMainThread)
            }
        }
        await loader._awaitCatalogLoadForTesting()
        await drainMainQueue()

        XCTAssertEqual(recorder.success, false)
        XCTAssertEqual(recorder.onMain, true)
        XCTAssertGreaterThanOrEqual(announcements.onMainFlags.count, 2, "premise: the cache load and the refresh fallback must both announce")
        XCTAssertFalse(announcements.onMainFlags.contains(false), "every catalog load must be announced on main")
    }

    // MARK: - Helpers

    private struct LoadResult {
        let success: Bool?
        let applied: Bool?
        let onMain: Bool
    }

    /// Calls `loadAccountSetsAndAuthDoc` from a global queue, as the crawl Tasks do,
    /// and records where the completion ran.
    private func completeFromBackground(
        loader: AccountRegistryLoader,
        data: Data,
        hash: String,
        isCompleteFeed: Bool?
    ) async -> LoadResult {
        let recorder = CompletionRecorder()
        let box = UncheckedBox(loader)
        // With no current account the DispatchGroup is empty, so every completion path
        // is enqueued on main (or run inline) before the call returns.
        await runOnBackgroundQueue {
            box.value.loadAccountSetsAndAuthDoc(
                fromCatalogData: data,
                key: hash,
                isCompleteFeed: isCompleteFeed,
                didApplyBucketWrite: { @Sendable applied in recorder.recordApplied(applied) }
            ) { @Sendable success in
                recorder.record(success: success, onMain: Thread.isMainThread)
            }
        }
        await drainMainQueue()
        return LoadResult(success: recorder.success, applied: recorder.applied, onMain: recorder.onMain ?? false)
    }

    /// Runs `body` on a global queue and resumes once it has returned.
    private func runOnBackgroundQueue(_ body: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async {
                body()
                continuation.resume()
            }
        }
    }

    /// Resumes after every block already on the main queue has run. The main queue is
    /// FIFO, so this joins the loader's main-queue deliveries without a deadline; a
    /// busy main queue makes it slower, never red. `MainActor.run` would not hop here
    /// because the class is main-actor isolated.
    private func drainMainQueue() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func makeAccounts(_ uuids: [String]) -> [Account] {
        uuids.map {
            Account(publication: OPDS2Publication(links: [], metadata: .init(id: $0, title: $0), images: nil),
                    imageCache: ImageCache.shared)
        }
    }

    /// Built with the production encoder so the bytes decode through the production parser.
    private func feedData(uuids: [String], declaring: Int) throws -> Data {
        try XCTUnwrap(LibraryCatalogMerger.serializeAsCatalogsFeed(
            publications: uuids.map {
                OPDS2Publication(links: [], metadata: .init(id: $0, title: "Library \($0)"), images: nil)
            },
            metadata: OPDS2CatalogsFeed.Metadata(
                adobe_vendor_id: "ThePalaceProject",
                title: "Libraries",
                numberOfItems: declaring
            )
        ))
    }

    // MARK: - Loading-handler dedupe

    /// A second caller that registers while the first load's handlers are being
    /// called must not be dropped: it is either called or starts its own load.
    @MainActor
    func testCallAndClear_WhenCallerRegistersDuringClear_SecondHandlerRuns() {
        let loader = makeLoader(store: AccountRegistryStore<Account>())
        var calls: [String] = []
        XCTAssertFalse(loader.addLoadingHandler(for: "h") { _ in calls.append("first") })
        var secondStartsLoad: Bool?
        var interleaved = false
        loader._afterLoadingHandlersReadForTesting = {
            guard !interleaved else { return }
            interleaved = true
            secondStartsLoad = !loader.addLoadingHandler(for: "h") { _ in calls.append("second") }
        }

        loader.callAndClearLoadingHandlers(for: "h", true)
        loader._afterLoadingHandlersReadForTesting = nil
        if secondStartsLoad == true {
            loader.callAndClearLoadingHandlers(for: "h", true)
        }

        XCTAssertTrue(interleaved, "premise: the second caller registered during the clear")
        XCTAssertEqual(calls, ["first", "second"])
    }

    /// Two callers that check for a running load at the same moment start one
    /// load, and both handlers run when it finishes.
    @MainActor
    func testAddLoadingHandler_WhenTwoCallersCheckTogether_StartsOneLoadAndKeepsBothHandlers() {
        let loader = makeLoader(store: AccountRegistryStore<Account>())
        var calls: [String] = []
        var secondStartsLoad: Bool?
        var interleaved = false
        loader._afterLoadingHandlersReadForTesting = {
            guard !interleaved else { return }
            interleaved = true
            secondStartsLoad = !loader.addLoadingHandler(for: "h") { _ in calls.append("second") }
        }

        let firstStartsLoad = !loader.addLoadingHandler(for: "h") { _ in calls.append("first") }
        loader._afterLoadingHandlersReadForTesting = nil
        loader.callAndClearLoadingHandlers(for: "h", true)

        XCTAssertEqual([firstStartsLoad, secondStartsLoad], [true, false], "exactly one caller starts the load")
        XCTAssertEqual(Set(calls), ["first", "second"])
        XCTAssertEqual(calls.count, 2)
    }

    /// A load cancelled after its first-page request completes its handlers
    /// with false, so a later load for the same feed is not left waiting on it.
    func testLoadCatalogs_WhenCancelledDuringFirstPage_CompletesFalseAndFreesTheFeed() async throws {
        let fetcher = GatedFetcher()
        let loader = makeLoader(store: AccountRegistryStore<Account>())
        loader.crawlerFetcher = fetcher
        let recorder = CompletionRecorder()

        loader.loadCatalogs { @Sendable success in
            recorder.record(success: success, onMain: Thread.isMainThread)
        }
        guard assertLoadStarted(loader) else { return }
        await fetcher.gate.waitUntilEntered()
        loader.cancelBackgroundWork()
        fetcher.gate.open()
        // Cancelled tasks stay in the owned registry until they finish, so this
        // joins the cancelled crawl; the drain then runs its main-queue completion.
        await loader._awaitCatalogLoadForTesting()
        await drainMainQueue()

        XCTAssertEqual(recorder.success, false)
        XCTAssertEqual(recorder.onMain, true)
    }

    /// A load cancelled before its network fetch starts completes its handlers
    /// with false and never fetches.
    func testLoadCatalogs_WhenCancelledBeforeTheFetch_CompletesFalseWithoutFetching() async throws {
        let gate = TestGate()
        let loader = makeLoader(store: AccountRegistryStore<Account>())
        loader.snapshotResourceResolver = GatedSnapshotResolver(gate: gate)
        let recorder = CompletionRecorder()

        loader.loadCatalogs { @Sendable success in
            recorder.record(success: success, onMain: Thread.isMainThread)
        }
        guard assertLoadStarted(loader) else { return }
        await gate.waitUntilEntered()
        loader.cancelBackgroundWork()
        gate.open()
        await loader._awaitCatalogLoadForTesting()
        await drainMainQueue()

        XCTAssertEqual(recorder.success, false)
        XCTAssertEqual(loader.fetchFromNetworkCountForTesting, 0)
    }

    /// A load cancelled while its fallback GET is in flight completes its
    /// handlers with false when the GET returns bytes.
    func testLoadCatalogs_WhenCancelledDuringFallbackGET_CompletesFalse() async throws {
        let recorder = try await runCancelledFallbackGET(failing: false)
        XCTAssertEqual(recorder.success, false)
        XCTAssertEqual(recorder.onMain, true)
    }

    /// The same when the fallback GET throws.
    func testLoadCatalogs_WhenCancelledDuringFailingFallbackGET_CompletesFalse() async throws {
        let recorder = try await runCancelledFallbackGET(failing: true)
        XCTAssertEqual(recorder.success, false)
        XCTAssertEqual(recorder.onMain, true)
    }

    /// The first-page crawl fails at once, so the load falls back to a direct
    /// GET; the GET is held until the load is cancelled.
    private func runCancelledFallbackGET(failing: Bool) async throws -> CompletionRecorder {
        let gate = TestGate()
        let loader = makeLoader(store: AccountRegistryStore<Account>(),
                                networking: GatedNetworking(gate: gate, failing: failing))
        let recorder = CompletionRecorder()

        loader.loadCatalogs { @Sendable success in
            recorder.record(success: success, onMain: Thread.isMainThread)
        }
        guard assertLoadStarted(loader) else { return recorder }
        await gate.waitUntilEntered()
        loader.cancelBackgroundWork()
        gate.open()
        await loader._awaitCatalogLoadForTesting()
        await drainMainQueue()
        return recorder
    }

    /// A load that never starts would leave the gated waits below waiting.
    private func assertLoadStarted(_ loader: AccountRegistryLoader,
                                   file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let started = loader._ownedCrawlTaskCountForTesting > 0
        XCTAssertTrue(started, "premise: the load started a crawl task", file: file, line: line)
        return started
    }

    private func makeLoader(
        store: AccountRegistryStore<Account>,
        cache: any AccountRegistryCaching = FixedRegistryCache(data: nil),
        networking: any AccountNetworking = ScriptedNetworking(body: nil),
        announceCurrentLibraryRefresh: @escaping () -> Void = {},
        announceCatalogLoaded: @escaping () -> Void = {}
    ) -> AccountRegistryLoader {
        let loader = AccountRegistryLoader(
            registryCache: cache,
            registryStore: store,
            crawlScheduler: .production,
            settings: settings,
            imageCache: ImageCache.shared,
            accountStateStore: AccountStateStore(),
            ageCheck: TPPAgeCheck(ageCheckChoiceStorage: settings, presentAgeVerification: { _ in }),
            networkExecutorProvider: { networking },
            currentAccountProvider: { nil },
            currentAccountIdProvider: { nil },
            accountsForKeyProvider: { store.accounts(forKey: $0) },
            accountProvider: { store.account($0) },
            currentUserAccountProvider: { nil },
            driveCurrentAccountAuthDoc: {},
            fetchAuthDocumentWithStateMachine: { _, completion in completion(true) },
            currentLibraryAccountProvider: { nil },
            announceCurrentLibraryRefresh: announceCurrentLibraryRefresh,
            announceCatalogLoaded: announceCatalogLoaded
        )
        loader.snapshotResourceResolver = NoBundledSnapshot()
        loader.crawlerFetcher = FailingFetcher()
        return loader
    }
}

// MARK: - Test doubles

private struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

private final class MainThreadRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var flags: [Bool] = []
    func record(onMain: Bool) { lock.withLock { flags.append(onMain) } }
    var onMainFlags: [Bool] { lock.withLock { flags } }
}

private final class CompletionRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _success: Bool?
    private var _applied: Bool?
    private var _onMain: Bool?

    func record(success: Bool, onMain: Bool) {
        lock.withLock { _success = success; _onMain = onMain }
    }
    func recordApplied(_ applied: Bool) { lock.withLock { _applied = applied } }

    var success: Bool? { lock.withLock { _success } }
    var applied: Bool? { lock.withLock { _applied } }
    var onMain: Bool? { lock.withLock { _onMain } }
}

private struct NoBundledSnapshot: BundleResourceResolving {
    func resourceURL(forName name: String, extension ext: String) -> URL? { nil }
}

private struct FailingFetcher: CrawlerNetworkFetching {
    func fetchData(from url: URL) async throws -> (Data, HTTPURLResponse?) {
        throw URLError(.notConnectedToInternet)
    }
}

/// A one-shot gate: the code under test enters and waits; the test waits for
/// the entry, then opens it. Every access to the stored state holds `lock`.
private final class TestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []
    private let blocked = DispatchSemaphore(value: 0)

    private func markEntered() {
        let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            entered = true
            defer { enteredWaiters.removeAll() }
            return enteredWaiters
        }
        waiters.forEach { $0.resume() }
    }

    func pass() async {
        markEntered()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow: Bool = lock.withLock {
                if isOpen { return true }
                gateWaiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    /// For synchronous callers; `open()` signals the semaphore.
    func passBlocking() {
        markEntered()
        let open = lock.withLock { isOpen }
        if !open { blocked.wait() }
    }

    func waitUntilEntered() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow: Bool = lock.withLock {
                if entered { return true }
                enteredWaiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func open() {
        let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            isOpen = true
            defer { gateWaiters.removeAll() }
            return gateWaiters
        }
        waiters.forEach { $0.resume() }
        blocked.signal()
    }
}

/// Holds the first-page request until the test opens the gate, then fails it.
private final class GatedFetcher: CrawlerNetworkFetching, @unchecked Sendable {
    let gate = TestGate()

    func fetchData(from url: URL) async throws -> (Data, HTTPURLResponse?) {
        await gate.pass()
        throw URLError(.notConnectedToInternet)
    }
}

/// Holds the bundled-snapshot lookup until the test opens the gate; no snapshot.
private struct GatedSnapshotResolver: BundleResourceResolving {
    let gate: TestGate
    func resourceURL(forName name: String, extension ext: String) -> URL? {
        gate.passBlocking()
        return nil
    }
}

/// Holds every GET until the test opens the gate, then returns bytes or throws.
private final class GatedNetworking: AccountNetworking, @unchecked Sendable {
    private let gate: TestGate
    private let failing: Bool
    init(gate: TestGate, failing: Bool) {
        self.gate = gate
        self.failing = failing
    }
    func cancelNonEssentialTasks() {}
    func clearCache() {}
    func GET(_ reqURL: URL, useTokenIfAvailable: Bool) async throws -> (Data, URLResponse?) {
        await gate.pass()
        if failing { throw URLError(.notConnectedToInternet) }
        return (Data("{}".utf8), nil)
    }
}

/// Returns `body` for every GET, or throws when it is nil.
private final class ScriptedNetworking: AccountNetworking, @unchecked Sendable {
    private let body: Data?
    init(body: Data?) { self.body = body }
    func cancelNonEssentialTasks() {}
    func clearCache() {}
    func GET(_ reqURL: URL, useTokenIfAvailable: Bool) async throws -> (Data, URLResponse?) {
        guard let body else { throw URLError(.notConnectedToInternet) }
        return (body, nil)
    }
}

/// Serves `data` as fresh cached bytes for every hash; nil means no cache.
private final class FixedRegistryCache: AccountRegistryCaching, @unchecked Sendable {
    private let data: Data?
    init(data: Data?) { self.data = data }
    func writeCatalogData(_ data: Data, hash: String, isBundled: Bool) {}
    func readCatalogData(hash: String) -> Data? { data }
    func hasFreshCatalogData(hash: String) -> Bool { data != nil }
    func isCatalogStale(hash: String) -> Bool { true }
    func slimSnapshotURL(hash: String) -> URL? { nil }
    func clearFileCaches() {}
}
