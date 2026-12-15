//  CoverDecodeBackoffTests.swift
//
//  What `TPPBookCoverRegistry` does when a cover cannot be decoded. On a device
//  that is low on memory well-formed covers fail one after another, and trying
//  the rest of the feed at full speed ended in a crash inside ImageIO.

import XCTest
@testable import Palace

final class CoverDecodeBackoffTests: XCTestCase {

    private var registry: TPPBookCoverRegistry!
    private var clock: TestClock!
    /// Set to make well-formed images fail, as they do when memory runs out.
    private var failsToDecode: LockIsolated<Bool>!
    private var decodeCount: LockIsolated<Int>!

    override func setUp() {
        super.setUp()
        ScriptedCoverURLProtocol.reset()
        let clock = TestClock()
        let failsToDecode = LockIsolated(false)
        let decodeCount = LockIsolated(0)
        self.clock = clock
        self.failsToDecode = failsToDecode
        self.decodeCount = decodeCount
        registry = TPPBookCoverRegistry(
            imageCache: MockImageCache(),
            urlSession: ScriptedCoverURLProtocol.makeSession(),
            now: { clock.now() },
            downsample: { data, maxDimension in
                decodeCount.withValue { $0 += 1 }
                return failsToDecode.value ? nil : TPPBookCoverRegistry.downsampleImage(data: data, maxDimension: maxDimension)
            }
        )
    }

    override func tearDown() {
        ScriptedCoverURLProtocol.reset()
        registry = nil
        clock = nil
        failsToDecode = nil
        decodeCount = nil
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

    // MARK: - Helpers

    /// Decoded covers are cached by identifier, so another identifier decodes the same URL again.
    private func fetch(_ url: URL, identifier: String? = nil) async -> UIImage? {
        await registry.fetchImageByURL(url, identifier: identifier ?? url.lastPathComponent, isCover: true)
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
