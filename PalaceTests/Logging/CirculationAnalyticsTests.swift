//
//  CirculationAnalyticsTests.swift
//  PalaceTests
//
//  TPPCirculationAnalytics sent through a real TPPNetworkExecutor whose
//  session answers from a local URLProtocol: credentials, caching, offline
//  retry and that opening a book never waits on the event. The 401 path is in
//  TPPNetworkResponderAuthRecoveryOptOutTests.
//
//  Copyright (c) 2026 The Palace Project. All rights reserved.
//

import XCTest
import PalaceCatalog
import PalaceNetwork
@testable import Palace
import PalaceBookModel

@MainActor
final class CirculationAnalyticsTests: XCTestCase {

    private static let otherLibraryID = "analytics-library-b"

    private var runID = ""
    private var libraryAccounts: TPPLibraryAccountMock!
    private var executor: TPPNetworkExecutor!
    private var queue: RecordingOfflineQueue!

    override func setUp() {
        super.setUp()
        runID = UUID().uuidString
        let selected = Self.signedInAccount(token: "token-selected")
        let other = Self.signedInAccount(token: "token-other")
        libraryAccounts = TPPLibraryAccountMock()
        libraryAccounts.userAccountResolver = { id in id == Self.otherLibraryID ? other : selected }
        executor = Self.makeExecutor(caching: .ephemeral, accounts: libraryAccounts)
        queue = RecordingOfflineQueue()
    }

    override func tearDown() {
        executor?.transport.urlSession.invalidateAndCancel()
        AnalyticsStubURLProtocol.forget(runID: runID)
        executor = nil
        libraryAccounts = nil
        queue = nil
        super.tearDown()
    }

    // MARK: - Request shape

    /// The event goes to `<analyticsURL>/<event>` as a GET carrying the bearer
    /// token of the library named by the caller, sent for that library, past
    /// the response cache and with the short timeout.
    func testPostEvent_sendsGETForTheNamedLibrary() async throws {
        let target = eventURL()
        AnalyticsStubURLProtocol.answer(target, with: .status(200))
        let network = CompletionObservingNetwork(base: executor)
        let analytics = TPPCirculationAnalytics(network: network, offlineQueue: queue)

        analytics.postEvent("open_book", for: Self.book(analyticsURL: analyticsURL()),
                            libraryAccountID: Self.otherLibraryID)
        await analytics._awaitPendingSendsForTesting()

        let sent = try XCTUnwrap(AnalyticsStubURLProtocol.requests(to: target).first)
        XCTAssertEqual(sent.httpMethod, "GET")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Authorization"), "Bearer token-other")
        XCTAssertEqual(sent.timeoutInterval, TPPCirculationAnalytics.requestTimeout)
        XCTAssertEqual(sent.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(network.sentAccountIDs, [Self.otherLibraryID],
                       "the send names the book's library, so its task is stamped for it")
        XCTAssertTrue(queue.entries.isEmpty, "a delivered event is not queued")
    }

    /// Building the request reads the credential store, so it runs off the
    /// main thread that is opening the book.
    func testPostEvent_buildsTheRequestOffTheMainThread() async {
        let network = RecordingNetwork()
        let analytics = TPPCirculationAnalytics(network: network, offlineQueue: queue)

        analytics.postEvent("open_book", for: Self.book(analyticsURL: analyticsURL()),
                            libraryAccountID: Self.otherLibraryID)
        await analytics._awaitPendingSendsForTesting()

        XCTAssertEqual(network.builtOnMain, [false])
        XCTAssertEqual(network.sentCount, 1)
    }

    /// A network layer that delivers a completion twice must not resume the
    /// send's continuation twice, which would trap the app.
    func testPostEvent_whenCompletionArrivesTwice_finishesOnce() async {
        let network = RecordingNetwork(completionsPerSend: 2)
        let analytics = TPPCirculationAnalytics(network: network, offlineQueue: queue)

        analytics.postEvent("open_book", for: Self.book(analyticsURL: analyticsURL()),
                            libraryAccountID: Self.otherLibraryID)
        await analytics._awaitPendingSendsForTesting()

        XCTAssertEqual(network.sentCount, 1)
        XCTAssertTrue(queue.entries.isEmpty)
    }

    // MARK: - Nothing to send

    /// A book without an analytics link produces no request and no queue entry.
    func testPostEvent_withoutAnalyticsURL_sendsNothing() async {
        let network = RecordingNetwork()
        let analytics = TPPCirculationAnalytics(network: network, offlineQueue: queue)

        analytics.postEvent("open_book", for: TPPBookMocker.mockBook(distributorType: .EpubZip),
                            libraryAccountID: Self.otherLibraryID)
        await analytics._awaitPendingSendsForTesting()

        XCTAssertEqual(network.builtOnMain.count, 0)
        XCTAssertEqual(network.sentCount, 0)
        XCTAssertTrue(queue.entries.isEmpty)
    }

    /// With no library there are no credentials to send and no library to
    /// queue under, so the event is dropped rather than sent as someone else.
    func testPostEvent_withoutLibrary_sendsNothing() async {
        let network = RecordingNetwork()
        let analytics = TPPCirculationAnalytics(network: network, offlineQueue: queue)

        analytics.postEvent("open_book", for: Self.book(analyticsURL: analyticsURL()),
                            libraryAccountID: nil)
        await analytics._awaitPendingSendsForTesting()

        XCTAssertEqual(network.builtOnMain.count, 0)
        XCTAssertEqual(network.sentCount, 0)
    }

    // MARK: - Failures

    /// Offline, the event is queued once for retry as a GET of the event URL,
    /// under the book's library and with that library's credentials.
    func testPostEvent_whenOffline_queuesTheEventOnceForItsLibrary() async {
        let target = eventURL()
        AnalyticsStubURLProtocol.answer(target, with: .fail(NSURLErrorNotConnectedToInternet))
        let network = CompletionObservingNetwork(base: executor)
        let analytics = TPPCirculationAnalytics(network: network, offlineQueue: queue)

        analytics.postEvent("open_book", for: Self.book(analyticsURL: analyticsURL()),
                            libraryAccountID: Self.otherLibraryID)
        await analytics._awaitPendingSendsForTesting()

        XCTAssertEqual(queue.entries.count, 1)
        let entry = queue.entries.first
        XCTAssertEqual(entry?.libraryID, Self.otherLibraryID)
        XCTAssertEqual(entry?.url, target)
        XCTAssertEqual(entry?.method, .GET)
        XCTAssertNil(entry?.updateID)
        XCTAssertNil(entry?.parameters)
        XCTAssertEqual(entry?.headers?["Authorization"], "Bearer token-other")
    }

    /// A timeout may follow delivery; retrying it could count the open twice.
    func testPostEvent_whenTimedOut_doesNotQueue() async {
        AnalyticsStubURLProtocol.answer(eventURL(), with: .fail(NSURLErrorTimedOut))
        let network = CompletionObservingNetwork(base: executor)
        let analytics = TPPCirculationAnalytics(network: network, offlineQueue: queue)

        analytics.postEvent("open_book", for: Self.book(analyticsURL: analyticsURL()),
                            libraryAccountID: Self.otherLibraryID)
        await analytics._awaitPendingSendsForTesting()

        XCTAssertEqual(network.completedCount, 1)
        XCTAssertTrue(queue.entries.isEmpty)
    }

    /// Server refusals are not connectivity failures; a retry would be refused again.
    func testPostEvent_whenServerRefuses_doesNotQueue() async {
        for status in [401, 500] {
            let target = eventURL(suffix: "\(status)")
            AnalyticsStubURLProtocol.answer(target, with: .status(status))
            let network = CompletionObservingNetwork(base: executor)
            let analytics = TPPCirculationAnalytics(network: network, offlineQueue: queue)

            analytics.postEvent("open_book", for: Self.book(analyticsURL: analyticsURL(suffix: "\(status)")),
                                libraryAccountID: Self.otherLibraryID)
            await analytics._awaitPendingSendsForTesting()

            XCTAssertEqual(network.lastStatus, status, "precondition: the server answered \(status)")
            XCTAssertEqual(AnalyticsStubURLProtocol.requests(to: target).count, 1, "\(status) is not retried")
        }
        XCTAssertTrue(queue.entries.isEmpty)
    }

    /// The retry rule: only a failure with no response whose NSURLError code
    /// shows the request did not leave the device.
    func testShouldQueueForRetry_table() {
        let url = { (code: Int) in NSError(domain: NSURLErrorDomain, code: code) }
        let cases: [(String, Int?, Error?, Bool)] = [
            ("not connected", nil, url(NSURLErrorNotConnectedToInternet), true),
            ("cannot find host", nil, url(NSURLErrorCannotFindHost), true),
            ("cannot connect", nil, url(NSURLErrorCannotConnectToHost), true),
            ("DNS lookup failed", nil, url(NSURLErrorDNSLookupFailed), true),
            ("roaming off", nil, url(NSURLErrorInternationalRoamingOff), true),
            ("call active", nil, url(NSURLErrorCallIsActive), true),
            ("data not allowed", nil, url(NSURLErrorDataNotAllowed), true),
            ("timed out", nil, url(NSURLErrorTimedOut), false),
            ("connection lost", nil, url(NSURLErrorNetworkConnectionLost), false),
            ("TLS failure", nil, url(NSURLErrorSecureConnectionFailed), false),
            ("cancelled", nil, url(NSURLErrorCancelled), false),
            ("bad server response", nil, url(NSURLErrorBadServerResponse), false),
            ("same code, other domain", nil, NSError(domain: "Other", code: NSURLErrorNotConnectedToInternet), false),
            ("connectivity code with a status", 503, url(NSURLErrorNotConnectedToInternet), false),
            ("no error", nil, nil, false)
        ]
        for (name, status, error, expected) in cases {
            XCTAssertEqual(TPPCirculationAnalytics.shouldQueueForRetry(statusCode: status, error: error),
                           expected, name)
        }
    }

    // MARK: - Not blocking the open

    /// `postEvent` returns while the server is still holding the request.
    func testPostEvent_returnsBeforeTheServerAnswers() async throws {
        let target = eventURL()
        let gate = DispatchSemaphore(value: 0)
        AnalyticsStubURLProtocol.answer(target, with: .gated(gate))
        let network = CompletionObservingNetwork(base: executor)
        let analytics = TPPCirculationAnalytics(network: network, offlineQueue: queue)

        let start = Date()
        analytics.postEvent("open_book", for: Self.book(analyticsURL: analyticsURL()),
                            libraryAccountID: Self.otherLibraryID)
        let elapsed = Date().timeIntervalSince(start)
        let completedWhenReturned = network.completedCount

        XCTAssertLessThan(elapsed, 0.5, "postEvent returned without waiting on the request")
        XCTAssertEqual(completedWhenReturned, 0)
        let reached = try await AnalyticsStubURLProtocol.waitForRequest(to: target)
        XCTAssertTrue(reached, "precondition: the request reached the server")
        XCTAssertEqual(network.completedCount, 0, "the server is holding the request")

        gate.signal()
        await analytics._awaitPendingSendsForTesting()
        XCTAssertEqual(network.lastStatus, 200)
    }

    // MARK: - Fixtures

    private nonisolated static func makeExecutor(caching: NYPLCachingStrategy,
                                                 accounts: TPPLibraryAccountMock) -> TPPNetworkExecutor {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AnalyticsStubURLProtocol.self]
        return TPPNetworkExecutor(cachingStrategy: caching,
                                  sessionConfiguration: config,
                                  accountsManager: accounts,
                                  delegateQueue: nil)
    }

    private func analyticsURL(suffix: String = "") -> URL {
        URL(string: "https://\(AnalyticsStubURLProtocol.host)/\(runID)/works/book-1\(suffix)/analytics")!
    }

    private func eventURL(suffix: String = "") -> URL {
        analyticsURL(suffix: suffix).appendingPathComponent("open_book")
    }

    private static func signedInAccount(token: String) -> TPPUserAccountMock {
        let account = TPPUserAccountMock()
        account._credentials = .token(authToken: token, barcode: nil, pin: nil,
                                      expirationDate: Date().addingTimeInterval(3600))
        account.markLoggedIn()
        return account
    }

    static func book(analyticsURL: URL) -> TPPBook {
        let acquisition = TPPOPDSAcquisition(
            relation: .generic,
            type: "application/epub+zip",
            hrefURL: URL(string: "https://example.com/book")!,
            indirectAcquisitions: [],
            availability: TPPOPDSAcquisitionAvailabilityUnlimited()
        )
        return TPPBook(
            acquisitions: [acquisition], authors: nil, categoryStrings: nil, distributor: nil,
            identifier: "analytics-test-book", imageURL: nil, imageThumbnailURL: nil, published: nil,
            publisher: nil, subtitle: nil, summary: nil, title: "Analytics Test Book", updated: Date(),
            annotationsURL: nil, analyticsURL: analyticsURL, alternateURL: nil, relatedWorksURL: nil,
            previewLink: nil, seriesURL: nil, revokeURL: nil, reportURL: nil, timeTrackingURL: nil,
            contributors: nil, bookDuration: nil, imageCache: MockImageCache())
    }
}

// MARK: - Doubles

/// Forwards to the executor and records the library each send names and the
/// outcome it delivered to the analytics completion.
final class CompletionObservingNetwork: CirculationRequestSending, @unchecked Sendable {
    let base: CirculationRequestSending
    private let state = LockIsolated((status: Int?.none, completions: 0, accountIDs: [String?]()))
    var lastStatus: Int? { state.value.status }
    var completedCount: Int { state.value.completions }
    var sentAccountIDs: [String?] { state.value.accountIDs }

    init(base: CirculationRequestSending) {
        self.base = base
    }

    func authorizedRequest(for url: URL, accountId: String?) -> URLRequest {
        base.authorizedRequest(for: url, accountId: accountId)
    }

    func send(_ request: URLRequest, accountId: String?,
              completion: @escaping @Sendable (Int?, Error?) -> Void) {
        state.withValue { $0.accountIDs.append(accountId) }
        // Recorded before the completion runs: the analytics join returns as
        // soon as the completion does.
        base.send(request, accountId: accountId) { [state] code, error in
            state.withValue {
                $0.status = code
                $0.completions += 1
            }
            completion(code, error)
        }
    }
}

private final class RecordingNetwork: CirculationRequestSending, @unchecked Sendable {
    private let state = LockIsolated((builtOnMain: [Bool](), sent: 0))
    private let completionsPerSend: Int
    var builtOnMain: [Bool] { state.value.builtOnMain }
    var sentCount: Int { state.value.sent }

    init(completionsPerSend: Int = 1) {
        self.completionsPerSend = completionsPerSend
    }

    func authorizedRequest(for url: URL, accountId: String?) -> URLRequest {
        let onMain = Thread.isMainThread
        state.withValue { $0.builtOnMain.append(onMain) }
        return URLRequest(url: url)
    }

    func send(_ request: URLRequest, accountId: String?,
              completion: @escaping @Sendable (Int?, Error?) -> Void) {
        state.withValue { $0.sent += 1 }
        for _ in 0..<completionsPerSend { completion(200, nil) }
    }
}

final class RecordingOfflineQueue: OfflineRequestEnqueuing, @unchecked Sendable {
    struct Entry {
        let libraryID: String
        let updateID: String?
        let url: URL
        let method: HTTPMethod
        let parameters: Data?
        let headers: [String: String]?
    }

    private let recorded = LockIsolated<[Entry]>([])
    var entries: [Entry] { recorded.value }

    func enqueueOfflineRequest(libraryID: String, updateID: String?, url: URL,
                               method: HTTPMethod, parameters: Data?, headers: [String: String]?) {
        recorded.withValue {
            $0.append(Entry(libraryID: libraryID, updateID: updateID, url: url,
                            method: method, parameters: parameters, headers: headers))
        }
    }
}

/// Answers requests to `host` per path; installed only on the test executor's
/// session. Paths carry the test's run ID, so tests never share an answer.
private final class AnalyticsStubURLProtocol: URLProtocol {
    static let host = "analytics.circulation.test"

    enum Answer {
        case status(Int)
        case fail(Int)
        /// Holds the request until the semaphore is signalled, then answers 200.
        case gated(DispatchSemaphore)
    }

    private struct State {
        var answers: [String: Answer] = [:]
        var requests: [URLRequest] = []
    }

    private static let state = LockIsolated(State())

    static func answer(_ url: URL, with answer: Answer) {
        state.withValue { $0.answers[url.path] = answer }
    }

    static func requests(to url: URL) -> [URLRequest] {
        state.value.requests.filter { $0.url?.path == url.path }
    }

    static func waitForRequest(to url: URL, timeout: TimeInterval = 5) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !requests(to: url).isEmpty { return true }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    static func forget(runID: String) {
        state.withValue { s in
            s.answers = s.answers.filter { !$0.key.contains(runID) }
            s.requests.removeAll { $0.url?.path.contains(runID) ?? false }
        }
    }

    override static func canInit(with request: URLRequest) -> Bool {
        request.url?.host == host
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let request = self.request
        let answer = Self.state.withValue { s -> Answer in
            s.requests.append(request)
            return s.answers[request.url?.path ?? ""] ?? .status(200)
        }
        guard let url = request.url else { return }
        switch answer {
        case .status(let code):
            respond(url: url, status: code)
        case .fail(let code):
            client?.urlProtocol(self, didFailWithError: NSError(domain: NSURLErrorDomain, code: code))
        case .gated(let gate):
            _ = gate.wait(timeout: .now() + 5)
            respond(url: url, status: 200)
        }
    }

    private func respond(url: URL, status: Int) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowed)
        client?.urlProtocol(self, didLoad: Data("ok".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
