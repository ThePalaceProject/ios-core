//
//  TPPAnnotationsPositionCadenceTests.swift
//  PalaceTests
//
//  The listening-position post as the audiobook writer sends it: "Error
//  posting annotation" (902) once per failure episode, one recovery record,
//  and a failed final post kept in the offline queue and retried after a
//  delay even when connectivity does not change.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
@testable import Palace

/// Executor whose POST answers inline with a scripted response, one per call.
private final class ScriptedPOSTExecutor: TPPNetworkExecutor, @unchecked Sendable {
    var responses: [(Data?, URLResponse?, Error?)] = []
    private(set) var postCount = 0

    convenience init() {
        self.init(credentialsProvider: nil, cachingStrategy: .ephemeral)
    }

    override func request(for url: URL, useTokenIfAvailable: Bool = true) -> URLRequest {
        URLRequest(url: url)
    }

    override func POST(_ request: URLRequest,
                       useTokenIfAvailable: Bool,
                       completion: ((Data?, URLResponse?, Error?) -> Void)?) -> URLSessionDataTask? {
        postCount += 1
        let response = responses.isEmpty ? (nil, nil, nil) : responses.removeFirst()
        completion?(response.0, response.1, response.2)
        return nil
    }
}

/// Records scheduled offline retries; the test runs them.
private final class ManualRetryScheduler: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(delay: TimeInterval, work: @Sendable () -> Void)] = []
    var delays: [TimeInterval] { lock.withLock { items.map(\.delay) } }

    var schedule: @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void {
        { [self] delay, work in lock.withLock { items.append((delay, work)) } }
    }

    func fireAll() {
        let work = lock.withLock { () -> [@Sendable () -> Void] in
            defer { items = [] }
            return items.map(\.work)
        }
        work.forEach { $0() }
    }
}

private final class EpisodeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 10_000)
    var now: @Sendable () -> Date { { [self] in lock.withLock { current } } }
    func advance(by seconds: TimeInterval) { lock.withLock { current += seconds } }
}

private final class ResponseBox: @unchecked Sendable {
    var value: AnnotationResponse?
}

private final class OutcomeBox: @unchecked Sendable {
    var value: ReadingPositionPostOutcome?
}

@MainActor
final class TPPAnnotationsPositionCadenceTests: XCTestCase {

    private let url = URL(string: "https://test.library.org/annotations/")!
    private let bookID = "urn:uuid:cadence-book"
    private var executor: ScriptedPOSTExecutor!
    private var logger: ErrorLoggerSpy!
    private var queue: OfflineQueueSpy!
    private var retries: ManualRetryScheduler!
    private var clock: EpisodeClock!
    private var episodes: AnnotationPostFailureEpisodes!
    private var syncPermissionRestore: (() -> Void)?

    override func setUp() {
        super.setUp()
        executor = ScriptedPOSTExecutor()
        logger = ErrorLoggerSpy()
        queue = OfflineQueueSpy()
        retries = ManualRetryScheduler()
        clock = EpisodeClock()
        episodes = AnnotationPostFailureEpisodes(clock: clock.now)
        TPPAnnotations.executorOverride = executor
        TPPAnnotations.errorLoggerOverride = logger
        TPPAnnotations.offlineQueueOverride = queue
        TPPAnnotations.offlineRetrySchedulerOverride = retries.schedule
        TPPAnnotations.annotationsURLOverride = url

        // Open the sync gate; without it every post returns before the network.
        let provider = TPPLibraryAccountMock()
        let patron = TPPUserAccountMock()
        patron._credentials = .token(authToken: "tok", barcode: "12345", pin: "1234",
                                     expirationDate: Date().addingTimeInterval(3600))
        provider.userAccountResolver = { _ in patron }
        // Sync permission lives in the account's dictionary in its defaults;
        // put the whole entry back, or remove it if it was absent.
        if let details = provider.currentAccount?.details {
            let stored = details.defaults.object(forKey: details.uuid)
            syncPermissionRestore = {
                if let stored {
                    details.defaults.set(stored, forKey: details.uuid)
                } else {
                    details.defaults.removeObject(forKey: details.uuid)
                }
            }
        }
        provider.currentAccount?.details?.syncPermissionGranted = true
        TPPAnnotations.accountsManagerOverride = provider
    }

    override func tearDown() {
        TPPAnnotations.executorOverride = nil
        TPPAnnotations.errorLoggerOverride = nil
        TPPAnnotations.offlineQueueOverride = nil
        TPPAnnotations.offlineRetrySchedulerOverride = nil
        TPPAnnotations.annotationsURLOverride = nil
        TPPAnnotations.accountsManagerOverride = nil
        syncPermissionRestore?()
        syncPermissionRestore = nil
        executor = nil
        logger = nil
        queue = nil
        retries = nil
        episodes = nil
        clock = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func response(_ code: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil)!
    }

    /// The triple the real stack delivers for a non-2xx answer.
    private func refusal(_ code: Int) -> (Data?, URLResponse?, Error?) {
        (nil, response(code), NSError(domain: "Api call with failure HTTP status",
                                      code: TPPErrorCode.responseFail.rawValue))
    }

    private func success(_ id: String = "srv-1") -> (Data?, URLResponse?, Error?) {
        (Data(#"{"id":"\#(id)"}"#.utf8), response(200), nil)
    }

    private func transport(_ code: Int) -> (Data?, URLResponse?, Error?) {
        (nil, nil, NSError(domain: NSURLErrorDomain, code: code))
    }

    @discardableResult
    private func post(_ answer: (Data?, URLResponse?, Error?), final: Bool = false,
                      book: String? = nil) -> ReadingPositionPostOutcome? {
        executor.responses.append(answer)
        let box = OutcomeBox()
        TPPAnnotations.postListeningPosition(forBook: book ?? bookID, selectorValue: #"{"k":"v"}"#,
                                             accountId: nil, isFinal: final,
                                             failureEpisodes: episodes) { box.value = $0 }
        return box.value
    }

    private var postingErrors: Int {
        logger.loggedSummaries.filter { $0 == "Error posting annotation" }.count
    }

    // MARK: - Episodes

    /// An outage of three periodic 504s reports 902 once.
    func testPeriodicPosts_ThreeServerErrors_ReportOnce() {
        post(refusal(504))
        post(refusal(504))
        post(refusal(504))

        XCTAssertEqual(executor.postCount, 3, "guard against a closed sync gate")
        XCTAssertEqual(postingErrors, 1)
        XCTAssertEqual(logger.loggedCodes.first, .apiCall)
    }

    /// The first success after an outage reports one recovery with the failure count and duration.
    func testPeriodicPosts_SuccessAfterFailures_ReportsNoErrorForTheRecovery() {
        post(refusal(504))
        clock.advance(by: 60)
        post(refusal(503))
        clock.advance(by: 120)
        let outcome = post(success())

        XCTAssertEqual(logger.loggedSummaries, ["Error posting annotation"], "a recovery is not an error")
        XCTAssertEqual(outcome?.response?.serverId, "srv-1")
    }

    /// The episode a success closes carries its failure count and duration.
    func testEpisodes_SuccessAfterFailures_ReturnsCountAndDuration() {
        _ = episodes.recordFailure(forBook: bookID)
        clock.advance(by: 60)
        _ = episodes.recordFailure(forBook: bookID)
        clock.advance(by: 120)

        XCTAssertEqual(episodes.recordSuccess(forBook: bookID), .init(failureCount: 2, duration: 180))
        XCTAssertNil(episodes.recordSuccess(forBook: bookID), "the episode closed")
    }

    // MARK: - The queued final post never overtakes a newer position

    /// A direct success after a pause whose post was queued drops the book's
    /// queued row, so a later drain cannot send the older position.
    func testDirectSuccess_AfterQueuedFinalPost_RemovesTheBooksQueuedRow() throws {
        post(refusal(504), final: true)
        let row = try XCTUnwrap(queue.enqueued.first)

        post(success())

        XCTAssertEqual(queue.removed.map(\.updateID), [bookID])
        XCTAssertEqual(queue.removed.map(\.libraryID), [row.libraryID])
    }

    /// The row is dropped even after a drain that failed left it in place.
    func testDirectSuccess_AfterAFailedDrain_StillRemovesTheRow() {
        post(refusal(504), final: true)
        retries.fireAll()
        post(refusal(504))

        post(success())

        XCTAssertEqual(queue.removed.map(\.updateID), [bookID])
    }

    /// A direct success before the 60 s retry fires cancels that retry, so an
    /// older queued position cannot land after the newer one.
    func testDirectSuccess_BeforeTheRowRetryFires_SkipsTheRetry() {
        post(refusal(504), final: true)
        post(success())

        retries.fireAll()

        XCTAssertEqual(queue.retried.count, 0)
    }

    /// A retry scheduled after the last success still runs.
    func testRowRetry_WithNoLaterSuccess_Runs() {
        post(success())
        post(refusal(504), final: true)

        retries.fireAll()

        XCTAssertEqual(queue.retried.map(\.updateID), [bookID])
    }

    /// A failed direct post removes nothing.
    func testDirectFailure_RemovesNothing() {
        post(refusal(504), final: true)
        post(refusal(504))

        XCTAssertEqual(queue.removed.count, 0)
    }

    /// A final post refused with a 4xx is not queued: retrying it cannot succeed.
    func testFinalPost_ClientError_IsNotQueued() {
        for status in [400, 401, 403, 404] {
            post(refusal(status), final: true)
        }

        XCTAssertEqual(queue.count, 0)
        XCTAssertEqual(retries.delays, [])
    }

    /// A success with no open episode reports nothing.
    func testPeriodicPost_SuccessWithoutOutage_ReportsNothing() {
        post(success())
        post(success())

        XCTAssertEqual(logger.loggedSummaries, [])
    }

    /// After a recovery, the next failure opens a new episode and reports again.
    func testPeriodicPosts_FailureAfterRecovery_ReportsAgain() {
        post(refusal(504))
        post(success())
        post(refusal(504))

        XCTAssertEqual(postingErrors, 2)
    }

    /// Two books have separate episodes.
    func testPeriodicPosts_TwoBooks_EachReportsItsFirstFailure() {
        post(refusal(504))
        post(refusal(504), book: "urn:uuid:other-book")
        post(refusal(504))

        XCTAssertEqual(postingErrors, 2)
    }

    /// A periodic 504 is not queued: the next snapshot replaces it.
    func testPeriodicPost_ServerError_IsNotQueued() {
        let outcome = post(refusal(504))

        XCTAssertEqual(queue.count, 0)
        XCTAssertEqual(retries.delays, [])
        guard case .failed(let status) = outcome else { return XCTFail("expected .failed, got \(String(describing: outcome))") }
        XCTAssertEqual(status, 504)
    }

    /// A periodic timeout goes to the offline queue as before, reports nothing, and schedules no extra drain.
    func testPeriodicPost_Timeout_QueuesSilentlyWithoutExtraRetry() {
        let outcome = post(transport(NSURLErrorTimedOut))

        XCTAssertEqual(queue.count, 1)
        XCTAssertEqual(logger.loggedSummaries, [])
        XCTAssertEqual(retries.delays, [])
        guard case .queuedForRetry(let timedOut) = outcome else { return XCTFail("expected .queuedForRetry") }
        XCTAssertTrue(timedOut)
    }

    // MARK: - Final posts

    /// A final 504 is reported even inside an open episode, kept in the offline
    /// queue, and drained once after 60 s without a connectivity change.
    func testFinalPost_ServerErrorDuringOutage_ReportsQueuesAndRetriesAfterSixtySeconds() {
        post(refusal(504))
        post(refusal(504), final: true)

        XCTAssertEqual(postingErrors, 2, "a failed final post always reports")
        XCTAssertEqual(queue.count, 1)
        XCTAssertEqual(queue.updateIDs, [bookID], "keyed on the book so a newer position replaces it")
        XCTAssertEqual(retries.delays, [60])
        XCTAssertEqual(queue.retried.count, 0)

        retries.fireAll()
        XCTAssertEqual(queue.retried.map(\.updateID), [bookID], "only this book's row is sent again")
    }

    /// A final timeout is reported and drained once after 60 s.
    func testFinalPost_Timeout_ReportsAndRetriesAfterSixtySeconds() {
        post(transport(NSURLErrorTimedOut), final: true)

        XCTAssertEqual(postingErrors, 1)
        XCTAssertEqual(queue.count, 1)
        XCTAssertEqual(retries.delays, [60])
    }

    /// A final post that succeeds queues nothing and schedules nothing.
    func testFinalPost_Success_QueuesNothing() {
        post(success(), final: true)

        XCTAssertEqual(queue.count, 0)
        XCTAssertEqual(retries.delays, [])
    }

    /// A final post whose transport failed without a response is still kept and retried.
    func testFinalPost_TransportErrorWithoutResponse_QueuesAndRetries() {
        post(transport(NSURLErrorCannotDecodeContentData), final: true)

        XCTAssertEqual(queue.count, 1)
        XCTAssertEqual(retries.delays, [60])
    }

    /// A final post that never reached the network (no error, no response) is not queued.
    func testFinalPost_NothingSent_IsNotQueued() {
        post((nil, nil, nil), final: true)

        XCTAssertEqual(executor.postCount, 1)
        XCTAssertEqual(queue.count, 0)
        XCTAssertEqual(retries.delays, [])
    }

    /// Episode reports say whether the failed post was final.
    func testEpisodeReports_CarryTheFinalFlag() {
        post(refusal(504))
        post(refusal(504), final: true)

        XCTAssertEqual(logger.loggedMetadata.map { $0["final"] as? Bool }, [false, true])
    }

    /// With sync off nothing is sent and the outcome says so.
    func testPost_SyncOff_ReportsNotSent() {
        TPPAnnotations.accountsManagerOverride?.currentAccount?.details?.syncPermissionGranted = false

        let outcome = post(success())

        XCTAssertEqual(executor.postCount, 0)
        guard case .notSent = outcome else { return XCTFail("expected .notSent, got \(String(describing: outcome))") }
    }

    /// With no annotations URL nothing is sent and the outcome says so.
    func testPost_NoAnnotationsURL_ReportsNotSent() {
        TPPAnnotations.annotationsURLOverride = .some(nil)

        let outcome = post(success())

        XCTAssertEqual(executor.postCount, 0)
        guard case .notSent = outcome else { return XCTFail("expected .notSent, got \(String(describing: outcome))") }
    }

    /// The legacy completion still receives the server's response.
    func testLegacyPost_Success_PassesTheServerResponse() {
        executor.responses.append(success("srv-9"))
        let box = ResponseBox()
        TPPAnnotations.postReadingPosition(forBook: bookID, selectorValue: "{}", motivation: .readingProgress) {
            box.value = $0
        }

        XCTAssertEqual(box.value?.serverId, "srv-9")
    }

    /// A manager with only the legacy post answers the episode-aware call through it.
    func testLegacyOnlyManager_EpisodeAwarePost_BridgesToTheLegacyPost() {
        let box = OutcomeBox()
        TPPAnnotationMock().postListeningPosition(forBook: bookID, selectorValue: "{}", isFinal: false,
                                                  failureEpisodes: episodes) { box.value = $0 }

        XCTAssertNotNil(box.value?.response?.serverId)
    }

    /// The legacy reading-position post still reports every failure.
    func testLegacyPost_ReportsEveryFailure() {
        for _ in 0..<2 {
            executor.responses.append(refusal(504))
            TPPAnnotations.postReadingPosition(forBook: bookID, selectorValue: "{}", motivation: .readingProgress)
        }

        XCTAssertEqual(postingErrors, 2)
    }
}
