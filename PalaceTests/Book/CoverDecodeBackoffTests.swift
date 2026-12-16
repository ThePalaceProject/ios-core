//  CoverDecodeBackoffTests.swift
//
//  What `TPPBookCoverRegistry` does when a cover cannot be decoded. On a device
//  that is low on memory well-formed covers fail one after another, and trying
//  the rest of the feed at full speed ended in a crash inside ImageIO.

import XCTest
@testable import Palace
import PalaceBookModel

final class CoverDecodeBackoffTests: XCTestCase {

    private var registry: TPPBookCoverRegistry!
    private var clock: TestClock!
    /// Set to make well-formed images fail, as they do when memory runs out.
    private var failsToDecode: LockIsolated<Bool>!
    private var decodeCount: LockIsolated<Int>!
    private var mostDecodesAtOnce: LockIsolated<Int>!
    private var imageCache: MockImageCache!
    private var waits: LockIsolated<[TimeInterval]>!
    /// What a request's wait does. By default it returns with the pause still on.
    private var onWait: LockIsolated<@Sendable (TimeInterval) async -> Void>!

    /// A new book loads its thumbnail through this loader and stores the result in
    /// the cache the test reads, so the app's own loader must not answer.
    private var previousLoader: (() -> ImageLoading)?

    override func setUp() {
        super.setUp()
        ScriptedCoverURLProtocol.reset()
        previousLoader = TPPBookImageContext.imageLoaderProvider
        let silent = MockImageLoader()
        TPPBookImageContext.imageLoaderProvider = { silent }
        let clock = TestClock()
        let failsToDecode = LockIsolated(false)
        let decodeCount = LockIsolated(0)
        let waits = LockIsolated<[TimeInterval]>([])
        let onWait = LockIsolated<@Sendable (TimeInterval) async -> Void>({ _ in })
        let decodesNow = LockIsolated(0)
        let mostDecodesAtOnce = LockIsolated(0)
        self.mostDecodesAtOnce = mostDecodesAtOnce
        imageCache = MockImageCache()
        self.waits = waits
        self.onWait = onWait
        self.clock = clock
        self.failsToDecode = failsToDecode
        self.decodeCount = decodeCount
        registry = TPPBookCoverRegistry(
            imageCache: imageCache,
            urlSession: ScriptedCoverURLProtocol.makeSession(),
            now: { clock.now() },
            sleep: { seconds in
                waits.withValue { $0.append(seconds) }
                await onWait.value(seconds)
            },
            downsample: { data, maxDimension in
                decodeCount.withValue { $0 += 1 }
                let running = decodesNow.withValue { $0 += 1; return $0 }
                mostDecodesAtOnce.withValue { $0 = max($0, running) }
                defer { decodesNow.withValue { $0 -= 1 } }
                return failsToDecode.value ? nil : TPPBookCoverRegistry.downsampleImage(data: data, maxDimension: maxDimension)
            }
        )
    }

    override func tearDown() {
        TPPBookImageContext.imageLoaderProvider = previousLoader
        previousLoader = nil
        ScriptedCoverURLProtocol.reset()
        registry = nil
        clock = nil
        failsToDecode = nil
        decodeCount = nil
        imageCache = nil
        waits = nil
        onWait = nil
        mostDecodesAtOnce = nil
        super.tearDown()
    }

    // MARK: - One cover

    func testCoverThatFailsToDecode_isNotDecodedAgainUntilTheRetryInterval() async throws {
        let url = try scriptedCover("one")
        failsToDecode.withValue { $0 = true }
        for _ in 0..<5 {
            let image = await fetch(url)
            XCTAssertNil(image)
        }
        XCTAssertEqual(decodeCount.value, 1)

        failsToDecode.withValue { $0 = false }
        clock.advance(TPPBookCoverRegistry.badResponseRetryInterval + 1)
        let recovered = await fetch(url)

        XCTAssertNotNil(recovered)
        XCTAssertEqual(ScriptedCoverURLProtocol.requestCount(for: url), 1, "the downloaded bytes are kept")
    }

    /// An error page sent with status 200 was kept as the cover's bytes, so the
    /// real cover could not appear until the next launch.
    func testUnreadableBody_isRequestedAgainAfterTheRetryInterval() async throws {
        let url = try XCTUnwrap(URL(string: "https://covers.test/page.jpg"))
        ScriptedCoverURLProtocol.script(url, status: 200, body: Data("<html>Not found</html>".utf8))
        for _ in 0..<3 {
            let image = await fetch(url)
            XCTAssertNil(image)
        }
        XCTAssertEqual(decodeCount.value, 1)
        XCTAssertEqual(ScriptedCoverURLProtocol.requestCount(for: url), 1)

        ScriptedCoverURLProtocol.script(url, status: 200, body: try validJPEG())
        clock.advance(TPPBookCoverRegistry.badResponseRetryInterval + 1)
        let recovered = await fetch(url)

        XCTAssertNotNil(recovered)
        XCTAssertEqual(ScriptedCoverURLProtocol.requestCount(for: url), 2)
    }

    /// The wait doubles on a second failure in a row, for a 200 answer as for an error status.
    func testUnreadableBody_secondFailure_waitsTwiceAsLong() async throws {
        let url = try XCTUnwrap(URL(string: "https://covers.test/page-twice.jpg"))
        ScriptedCoverURLProtocol.script(url, status: 200, body: Data("<html></html>".utf8))
        _ = await fetch(url)
        clock.advance(TPPBookCoverRegistry.badResponseRetryInterval + 1)
        _ = await fetch(url)

        clock.advance(TPPBookCoverRegistry.badResponseRetryInterval + 1)
        _ = await fetch(url)
        XCTAssertEqual(ScriptedCoverURLProtocol.requestCount(for: url), 2)

        clock.advance(TPPBookCoverRegistry.badResponseRetryInterval)
        _ = await fetch(url)
        XCTAssertEqual(ScriptedCoverURLProtocol.requestCount(for: url), 3)
    }

    /// A cover that came back starts again from the first wait if it fails later.
    func testDecodedCover_forgetsItsEarlierFailures() async throws {
        let url = try scriptedCover("recovers")
        failsToDecode.withValue { $0 = true }
        _ = await fetch(url)
        clock.advance(TPPBookCoverRegistry.badResponseRetryInterval + 1)
        failsToDecode.withValue { $0 = false }
        _ = await fetch(url)
        failsToDecode.withValue { $0 = true }
        _ = await fetch(url, identifier: "other-size")

        failsToDecode.withValue { $0 = false }
        clock.advance(TPPBookCoverRegistry.badResponseRetryInterval + 1)
        let image = await fetch(url, identifier: "other-size")
        XCTAssertNotNil(image)
    }

    // MARK: - The rest of the feed

    func testSeveralRealImagesFail_pausesDownloadsAndDecodes_thenResumes() async throws {
        try await failCovers(CoverDecodeGate.failureThreshold)
        failsToDecode.withValue { $0 = false }
        let next = try scriptedCover("next")

        clock.advance(CoverDecodeGate.pauseInterval - 1)
        let paused = await fetch(next)
        XCTAssertNil(paused)
        XCTAssertEqual(ScriptedCoverURLProtocol.requestCount(for: next), 0)
        XCTAssertEqual(decodeCount.value, CoverDecodeGate.failureThreshold)

        clock.advance(1)
        let resumed = await fetch(next)
        XCTAssertNotNil(resumed)
    }

    func testFewerFailuresThanTheLimit_doNotPause() async throws {
        try await failCovers(CoverDecodeGate.failureThreshold - 1)
        failsToDecode.withValue { $0 = false }

        let next = await fetch(try scriptedCover("next"))
        XCTAssertNotNil(next)
    }

    func testOneFailureAfterAPause_pausesAgain() async throws {
        try await failCovers(CoverDecodeGate.failureThreshold)
        clock.advance(CoverDecodeGate.pauseInterval)
        try await failCovers(1, prefix: "after")
        failsToDecode.withValue { $0 = false }

        let next = await fetch(try scriptedCover("next"))
        XCTAssertNil(next)
    }

    func testADecodedCover_resetsTheFailureCount() async throws {
        try await failCovers(CoverDecodeGate.failureThreshold - 1)
        failsToDecode.withValue { $0 = false }
        _ = await fetch(try scriptedCover("good"))
        try await failCovers(CoverDecodeGate.failureThreshold - 1, prefix: "later")
        failsToDecode.withValue { $0 = false }

        let next = await fetch(try scriptedCover("next"))
        XCTAssertNotNil(next)
    }

    func testCoversFailingTogether_stopAtTheLimit() async throws {
        let covers = try (0..<12).map { try scriptedCover("together-\($0)") }
        failsToDecode.withValue { $0 = true }
        let registry = registry!

        let requests = covers.map { url in
            Task { await registry.fetchImageByURL(url, identifier: url.lastPathComponent, isCover: true) != nil }
        }

        for request in requests {
            let loaded = await request.value
            XCTAssertFalse(loaded)
        }
        XCTAssertEqual(decodeCount.value, CoverDecodeGate.failureThreshold)
    }

    // MARK: - Book detail and player covers

    func testBookDetailCover_waitsForItsRetryInterval_thenIsStored() async throws {
        let book = try makeBook()
        try await assertRetriesAndStores(book, keySuffix: "px") { await $0.coverImage(for: $1, displayPoints: 280) }
    }

    func testPlayerCover_waitsForItsRetryInterval_thenIsStored() async throws {
        let book = try makeBook()
        try await assertRetriesAndStores(book, keySuffix: "_player") { await $0.playerCoverImage(for: $1) }
    }

    /// The first request decodes the cover and then the thumbnail; later ones
    /// decode neither until the retry interval has passed.
    private func assertRetriesAndStores(
        _ book: TPPBook, keySuffix: String,
        load: (TPPBookCoverRegistry, TPPBook) async -> UIImage?
    ) async throws {
        failsToDecode.withValue { $0 = true }
        for _ in 0..<4 {
            let image = await load(registry, book)
            XCTAssertEqual(image?.isGeneratedCoverPlaceholder, true)
        }
        XCTAssertEqual(decodeCount.value, 2)
        XCTAssertFalse(imageCache.setKeys.contains { $0.hasSuffix(keySuffix) })

        failsToDecode.withValue { $0 = false }
        clock.advance(TPPBookCoverRegistry.badResponseRetryInterval + 1)
        let recovered = await load(registry, book)
        XCTAssertEqual(recovered?.isGeneratedCoverPlaceholder, false)
        XCTAssertTrue(imageCache.setKeys.contains { $0.hasSuffix(keySuffix) })
        XCTAssertTrue(imageCache.setKeys.contains(book.identifier), "other sizes use it while they load")
    }

    /// A library whose image host sends error pages must not hold back covers that can decode.
    func testUnreadableBodies_doNotPauseOtherCovers() async throws {
        for index in 0...CoverDecodeGate.failureThreshold {
            let url = try XCTUnwrap(URL(string: "https://covers.test/page-\(index).jpg"))
            ScriptedCoverURLProtocol.script(url, status: 200, body: Data("<html></html>".utf8))
            _ = await fetch(url)
        }

        let next = await fetch(try scriptedCover("next"))
        XCTAssertNotNil(next)
    }

    // MARK: - Requests made during a pause

    /// A view asks for its cover only when it appears, so a cover on screen
    /// during a pause must load without being asked for again.
    func testCoverAskedForDuringAPause_loadsWhenThePauseEnds() async throws {
        try await failCovers(CoverDecodeGate.failureThreshold)
        failsToDecode.withValue { $0 = false }
        let clock = clock!
        onWait.value = { clock.advance($0) }
        clock.advance(4)

        let cover = await fetch(try scriptedCover("on-screen"))

        XCTAssertNotNil(cover)
        XCTAssertEqual(waits.value.count, 1)
        XCTAssertEqual(try XCTUnwrap(waits.value.first), CoverDecodeGate.pauseInterval - 4, accuracy: 0.2)
    }

    /// Covers that were downloading or queued when the pause starts must not add
    /// downloads, or hold their bytes, while memory is short.
    func testCoverQueuedForADownload_isNotDownloadedUntilThePauseEnds() async throws {
        let onDisk = try (0..<CoverDecodeGate.failureThreshold).map { try scriptedCover("on-disk-\($0)") }
        for url in onDisk { _ = await fetch(url) }
        let downloading = try (0..<8).map { try scriptedCover("downloading-\($0)") }
        downloading.forEach(ScriptedCoverURLProtocol.hold)
        let registry = registry!
        let queued = try scriptedCover("queued")
        let first = downloading.map { url in
            Task { await registry.fetchImageByURL(url, identifier: url.lastPathComponent, isCover: true) != nil }
        }
        await poll("every download slot is in use") {
            downloading.allSatisfy { ScriptedCoverURLProtocol.requestCount(for: $0) == 1 }
        }
        let last = Task { await registry.fetchImageByURL(queued, identifier: "queued", isCover: true) != nil }
        for _ in 0..<20 { await Task.yield() }

        failsToDecode.withValue { $0 = true }
        for url in onDisk { _ = await fetch(url, identifier: "again-\(url.lastPathComponent)") }
        failsToDecode.withValue { $0 = false }
        let parked = LockIsolated<[CheckedContinuation<Void, Never>]>([])
        onWait.value = { _ in
            await withCheckedContinuation { waiter in parked.withValue { $0.append(waiter) } }
        }
        downloading.forEach { ScriptedCoverURLProtocol.release($0) }
        await poll("all nine covers wait") { parked.value.count == 9 }
        XCTAssertEqual(ScriptedCoverURLProtocol.requestCount(for: queued), 0)

        clock.advance(CoverDecodeGate.pauseInterval)
        parked.value.forEach { $0.resume() }
        for request in first + [last] {
            let loaded = await request.value
            XCTAssertTrue(loaded)
        }
        for url in downloading + [queued] {
            XCTAssertEqual(ScriptedCoverURLProtocol.requestCount(for: url), 1, "a finished download is read from disk")
        }
    }

    /// Pauses can follow one another, and a view must not wait through all of them.
    func testCoverCaughtByTwoPauses_isNotTriedAThirdTime() async throws {
        let cover = try scriptedCover("cover")
        let clock = clock!
        let waits = waits!
        onWait.value = { _ in
            if waits.value.count == 1 { ScriptedCoverURLProtocol.hold(cover) }
            clock.advance(CoverDecodeGate.pauseInterval)
        }
        ScriptedCoverURLProtocol.hold(cover)
        let registry = registry!
        let request = Task { await registry.fetchImageByURL(cover, identifier: "cover", isCover: true) != nil }

        for attempt in 1...2 {
            await poll("download \(attempt) runs") { ScriptedCoverURLProtocol.requestCount(for: cover) == attempt }
            failsToDecode.withValue { $0 = false }
            _ = await fetch(try scriptedCover("good-\(attempt)"))
            try await failCovers(CoverDecodeGate.failureThreshold, prefix: "pause-\(attempt)")
            ScriptedCoverURLProtocol.release(cover, failingWith: URLError(.unknown))
        }

        let loaded = await request.value
        XCTAssertFalse(loaded)
        XCTAssertEqual(ScriptedCoverURLProtocol.requestCount(for: cover), 2)
        XCTAssertEqual(waits.value.count, 1)
    }

    /// Without the wait, the view still got a cover from the fallback, decoded
    /// larger than it needs.
    func testSizedCoverAskedForDuringAPause_isDecodedAtItsOwnSizeAfterIt() async throws {
        let book = try makeBook()
        try await failCovers(CoverDecodeGate.failureThreshold)
        failsToDecode.withValue { $0 = false }
        let clock = clock!
        onWait.value = { _ in clock.advance(CoverDecodeGate.pauseInterval) }
        let height = TPPBookCoverRegistry.smallDisplayThreshold + 100
        let scale = await MainActor.run { UIScreen.main.scale }
        let pixels = TPPBookCoverRegistry.decodePixels(displayPoints: height, scale: scale)

        let cover = await registry.coverImage(for: book, displayPoints: height)

        XCTAssertNotNil(cover)
        let key = TPPBookCoverRegistry.sizedCoverKey(identifier: book.identifier, pixels: pixels)
        XCTAssertIdentical(imageCache.get(for: key), cover)
        XCTAssertEqual(waits.value.count, 1)
    }

    func testThumbnailAskedForDuringAPause_doesNotWait() async throws {
        try await failCovers(CoverDecodeGate.failureThreshold)
        let thumbnail = try scriptedCover("thumbnail")

        let image = await registry.fetchImageByURL(thumbnail, identifier: "row", isCover: false)

        XCTAssertNil(image)
        XCTAssertEqual(waits.value, [])
        XCTAssertEqual(ScriptedCoverURLProtocol.requestCount(for: thumbnail), 0)
    }

    /// A screen of covers can be waiting when a pause ends. They decode one at a
    /// time, so when memory is still short only the first one is tried.
    func testManyCoversWaiting_whenMemoryIsStillShort_onlyOneIsDecoded() async throws {
        let covers = try (0..<12).map { try scriptedCover("waiting-\($0)") }
        try await failCovers(CoverDecodeGate.failureThreshold)

        let loaded = await fetchAfterWaitingTogether(covers)

        XCTAssertEqual(loaded, 0)
        XCTAssertEqual(decodeCount.value, CoverDecodeGate.failureThreshold + 1)
    }

    func testManyCoversWaiting_whenMemoryIsBack_allLoadOneAtATime() async throws {
        let covers = try (0..<12).map { try scriptedCover("waiting-\($0)") }
        try await failCovers(CoverDecodeGate.failureThreshold)
        failsToDecode.withValue { $0 = false }

        let loaded = await fetchAfterWaitingTogether(covers)

        XCTAssertEqual(loaded, covers.count)
        XCTAssertEqual(mostDecodesAtOnce.value, 1)
    }

    /// When memory is still short after a pause, a view gets its fallback at once.
    func testCoverAskedForDuringASecondPause_doesNotWait() async throws {
        try await failCovers(CoverDecodeGate.failureThreshold)
        clock.advance(CoverDecodeGate.pauseInterval)
        try await failCovers(1, prefix: "after")

        let cover = await fetch(try scriptedCover("next"))

        XCTAssertNil(cover)
        XCTAssertEqual(waits.value, [])
    }

    func testCoverThatJustFailed_doesNotWaitForThePause() async throws {
        try await failCovers(CoverDecodeGate.failureThreshold)

        let cover = await fetch(try scriptedCover("failing-0"))

        XCTAssertNil(cover)
        XCTAssertEqual(waits.value, [])
    }

    func testClockSetBack_endsThePauseAndTheRetryInterval() async throws {
        try await failCovers(CoverDecodeGate.failureThreshold)
        failsToDecode.withValue { $0 = false }

        clock.advance(-3600)

        let next = await fetch(try scriptedCover("next"))
        XCTAssertNotNil(next)
        let failedBefore = await fetch(try scriptedCover("failing-0"))
        XCTAssertNotNil(failedBefore)
    }

    /// The thumbnail shown while covers cannot decode was stored as the cover, so
    /// the sharp one did not load until the stored copy expired.
    func testThumbnailShownDuringAPause_isReplacedByTheCoverAfterIt() async throws {
        let book = try makeBook()
        let thumbnail = UIImage()
        imageCache.set(thumbnail, for: "\(book.identifier)_thumbnail", expiresIn: nil)
        let loader = ImageLoader(registry: registry)
        try await failCovers(CoverDecodeGate.failureThreshold)
        failsToDecode.withValue { $0 = false }

        let duringPause = await loadCover(of: book, with: loader)
        XCTAssertIdentical(duringPause, thumbnail)
        XCTAssertEqual(duringPause?.isThumbnailFallback, true)

        clock.advance(CoverDecodeGate.pauseInterval)
        let afterPause = await loadCover(of: book, with: loader)
        XCTAssertNotNil(afterPause?.cgImage, "the stored thumbnail has no bitmap; a decoded cover does")
        XCTAssertEqual(afterPause?.isGeneratedCoverPlaceholder, false)
        XCTAssertEqual(afterPause?.isThumbnailFallback, false)
    }

    // MARK: - Helpers

    private func poll(_ description: String, until condition: @Sendable () -> Bool) async {
        for _ in 0..<2000 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("timed out: \(description)")
    }

    private func loadCover(of book: TPPBook, with loader: ImageLoader) async -> UIImage? {
        await withCheckedContinuation { continuation in
            loader.coverImage(for: book) { continuation.resume(returning: $0) }
        }
    }

    private func makeBook() throws -> TPPBook {
        TPPBook(
            acquisitions: [], authors: [], categoryStrings: [], distributor: "",
            identifier: "paused-\(UUID().uuidString)",
            imageURL: try scriptedCover("full"),
            imageThumbnailURL: try scriptedCover("thumbnail"),
            published: nil, publisher: "", subtitle: "", summary: "", title: "Paused",
            updated: Date(), annotationsURL: nil, analyticsURL: nil, alternateURL: nil,
            relatedWorksURL: nil, previewLink: nil, seriesURL: nil, revokeURL: nil,
            reportURL: nil, timeTrackingURL: nil, contributors: [:], bookDuration: nil,
            imageCache: imageCache
        )
    }

    /// Decoded covers are cached by identifier, so another identifier decodes the same URL again.
    private func fetch(_ url: URL, identifier: String? = nil) async -> UIImage? {
        await registry.fetchImageByURL(url, identifier: identifier ?? url.lastPathComponent, isCover: true)
    }

    /// Asks for every cover during a pause, ends the pause once all of them are
    /// waiting, and returns how many load.
    private func fetchAfterWaitingTogether(_ urls: [URL]) async -> Int {
        let parked = LockIsolated<[CheckedContinuation<Void, Never>]>([])
        let clock = clock!
        onWait.value = { _ in
            await withCheckedContinuation { waiter in
                let waiters = parked.withValue { $0.append(waiter); return $0 }
                guard waiters.count == urls.count else { return }
                clock.advance(CoverDecodeGate.pauseInterval)
                waiters.forEach { $0.resume() }
            }
        }
        let registry = registry!
        let requests = urls.map { url in
            Task { await registry.fetchImageByURL(url, identifier: url.lastPathComponent, isCover: true) != nil }
        }

        var loaded = 0
        for request in requests where await request.value {
            loaded += 1
        }
        return loaded
    }

    private func failCovers(_ count: Int, prefix: String = "failing") async throws {
        failsToDecode.withValue { $0 = true }
        for index in 0..<count {
            _ = await fetch(try scriptedCover("\(prefix)-\(index)"))
        }
    }

    private func scriptedCover(_ name: String) throws -> URL {
        let url = try XCTUnwrap(URL(string: "https://covers.test/\(name).jpg"))
        ScriptedCoverURLProtocol.script(url, status: 200, body: try validJPEG())
        return url
    }

    private func validJPEG() throws -> Data {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
        }
        return try XCTUnwrap(image.jpegData(compressionQuality: 0.8))
    }
}

/// A My Books row keeps its buttons disabled while its thumbnail request runs.
@MainActor
final class CoverPauseMyBooksRowTests: XCTestCase {

    private final class LoaderBackedRegistry: TPPBookRegistryMock, @unchecked Sendable {
        var loader: ImageLoader?
        var asked = 0

        override func thumbnailImage(for book: TPPBook?, handler: @escaping (UIImage?) -> Void) {
            guard let book, let loader else { return handler(nil) }
            asked += 1
            loader.thumbnailImage(for: book, completion: handler)
        }
    }

    /// A new book loads its thumbnail through this loader, and the app's own one
    /// would use the network.
    private var previousLoader: (() -> ImageLoading)?

    override func setUp() {
        super.setUp()
        previousLoader = TPPBookImageContext.imageLoaderProvider
        let silent = MockImageLoader()
        TPPBookImageContext.imageLoaderProvider = { silent }
    }

    override func tearDown() {
        TPPBookImageContext.imageLoaderProvider = previousLoader
        previousLoader = nil
        ScriptedCoverURLProtocol.reset()
        super.tearDown()
    }

    func testRowWithoutACachedThumbnail_keepsItsButtonsUsableDuringAPause() async throws {
        ScriptedCoverURLProtocol.reset()
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).image { _ in }
        let urls = try (0...CoverDecodeGate.failureThreshold).map {
            try XCTUnwrap(URL(string: "https://covers.test/row-\($0).jpg"))
        }
        let body = try XCTUnwrap(image.jpegData(compressionQuality: 0.8))
        urls.forEach { ScriptedCoverURLProtocol.script($0, status: 200, body: body) }
        let parked = LockIsolated<[CheckedContinuation<Void, Never>]>([])
        // The clock stands still, so the pause lasts as long as the test.
        let clock = TestClock()
        let covers = TPPBookCoverRegistry(
            imageCache: MockImageCache(),
            urlSession: ScriptedCoverURLProtocol.makeSession(),
            now: { clock.now() },
            sleep: { _ in await withCheckedContinuation { waiter in parked.withValue { $0.append(waiter) } } },
            downsample: { _, _ in nil }
        )
        for url in urls.dropLast() {
            _ = await covers.fetchImageByURL(url, identifier: url.lastPathComponent, isCover: true)
        }
        let registry = LoaderBackedRegistry()
        registry.loader = ImageLoader(registry: covers)
        let book = makeBook(thumbnailURL: urls.last)
        registry.addBook(book, state: .downloadSuccessful)
        // The mock replays its last event, and one for this book would enable the
        // buttons on its own. The app's registry does not replay.
        registry.addBook(makeBook(thumbnailURL: nil), state: .downloadSuccessful)

        let row = makeRow(for: book, registry: registry)

        XCTAssertEqual(registry.asked, 1)
        XCTAssertTrue(row.isProcessing(for: .read), "precondition: the request disables the buttons")
        await awaitConditionAsync { !row.isProcessing(for: .read) }
        XCTAssertFalse(row.isProcessing(for: .read))
        XCTAssertFalse(row.isProcessing(for: .return))
        parked.value.forEach { $0.resume() }
    }

    private func makeRow(for book: TPPBook, registry: TPPBookRegistryMock) -> BookCellModel {
        let container = makeTestAppContainer()
        return BookCellModel(
            book: book,
            imageCache: MockImageCache(),
            bookRegistry: registry,
            downloadCenter: container.downloadCenter,
            accountsManager: container.accountsManager,
            samplePreviewManager: container.samplePreviewManager,
            readerService: container.readerService,
            reachability: MockReachability(initiallyConnected: true),
            bookOpenDependencies: .testDouble()
        )
    }

    private func makeBook(thumbnailURL: URL?) -> TPPBook {
        TPPBook(
            acquisitions: [TPPFake.genericAcquisition], authors: [], categoryStrings: [], distributor: "",
            identifier: "row-\(UUID().uuidString)", imageURL: nil, imageThumbnailURL: thumbnailURL,
            published: nil, publisher: "", subtitle: "", summary: "", title: "Row",
            updated: Date(), annotationsURL: nil, analyticsURL: nil, alternateURL: nil,
            relatedWorksURL: nil, previewLink: nil, seriesURL: nil, revokeURL: nil,
            reportURL: nil, timeTrackingURL: nil, contributors: [:], bookDuration: nil,
            imageCache: MockImageCache()
        )
    }
}
