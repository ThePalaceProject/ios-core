//
//  EgressConformanceTests.swift
//  PalaceTests
//
//  Drives outbound operations through their production entry points, checks
//  what reached the wire against `EgressPolicy`, and snapshots method, host
//  role and header names (values are not recorded). Every operation must meet
//  every rule.
//

import XCTest
import PalaceAuth
import PalaceCatalog
import PalaceNetwork
import PalaceBookModel
@testable import Palace

@MainActor
final class EgressConformanceTests: XCTestCase {

    private nonisolated static let libraryHost = "cm.egress.test"
    /// Not in the classifier: stands for a CDN or vendor host.
    private nonisolated static let cdnHost = "cdn.egress.test"

    /// Path prefix per test, so a late request from another test cannot match.
    private let runID = UUID().uuidString
    private let classifier = EgressHostClassifier { [EgressConformanceTests.libraryHost] }
    private var userAccount: TPPUserAccountMock!
    private var libraryAccount: TPPLibraryAccountMock!

    private lazy var tokenURL = url("oauth/token")

    override func setUp() async throws {
        try await super.setUp()
        EgressRecorder.install()
        TPPUserAccountMock.resetShared()

        userAccount = TPPUserAccountMock()
        userAccount._authDefinition = try Self.tokenAuth(tokenURL: tokenURL)
        userAccount._credentials = .token(authToken: "egress-token",
                                          barcode: "user-12345",
                                          pin: "1234",
                                          expirationDate: Date().addingTimeInterval(3600))
        userAccount.markLoggedIn()
        libraryAccount = EgressLibraryAccountMock(libraryHost: Self.libraryHost)
        let resolved: TPPUserAccountMock = userAccount
        libraryAccount.userAccountResolver = { _ in resolved }
    }

    override func tearDown() async throws {
        EgressRecorder.uninstall()
        userAccount = nil
        libraryAccount = nil
        try await super.tearDown()
    }

    // MARK: - Operations

    /// The open_book analytics event, built off the main thread and sent
    /// through the executor for the book's library.
    func testOpenBookAnalytics() async throws {
        let executor = makeExecutor()
        let analytics = TPPCirculationAnalytics(network: executor, offlineQueue: DiscardingOfflineQueue())
        let book = Self.book(analyticsURL: url("analytics/book-1"), acquisitionURL: url("borrow"))

        analytics.postEvent("open_book", for: book, libraryAccountID: libraryAccount.tppAccountUUID)
        // The send runs on a detached utility task; join it rather than poll
        // against a deadline that a loaded runner can miss.
        await analytics._awaitPendingSendsForTesting()

        let target = EgressRecorder.key(for: url("analytics/book-1/open_book"))
        let sent = try XCTUnwrap(
            EgressRecorder.recorded.first { EgressRecorder.key(for: $0.url) == target },
            "no request to \(target); recorded: \(EgressRecorder.recorded.compactMap { $0.url?.absoluteString })")
        assertConforms(sent, operation: "open_book", authenticated: true)
        withExtendedLifetime(executor) {}
    }

    /// The fetch `MyBooksDownloadCenter`'s borrow closure makes.
    func testBorrowFetch() async throws {
        let executor = makeExecutor()
        let service = OPDSFeedService(executorProvider: { executor })
        let acquisition = url("borrow")

        _ = try? await service.fetchBook(from: acquisition, resetCache: true, useToken: true)

        let sent = try await EgressRecorder.waitForRequest(to: acquisition)
        assertConforms(sent, operation: "borrow", authenticated: true)
    }

    /// The loans sync fetch.
    func testLoansFetch() async throws {
        let executor = makeExecutor()
        let service = OPDSFeedService(executorProvider: { executor })

        _ = try? await service.fetchFeed(from: url("loans"), resetCache: true)

        let sent = try await EgressRecorder.waitForRequest(to: url("loans"))
        assertConforms(sent, operation: "loans", authenticated: true)
    }

    /// The executor call borrow and loans share, with a signed-in account.
    func testAuthenticatedFeedGET() async throws {
        let executor = makeExecutor()
        let target = url("feed")

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            _ = executor.GET(target, cachePolicy: .reloadIgnoringLocalCacheData, useTokenIfAvailable: true) { _, _, _ in
                done.resume()
            }
        }

        let sent = try await EgressRecorder.waitForRequest(to: url("feed"))
        assertConforms(sent, operation: "authenticated_feed_get", authenticated: true)
    }

    func testTokenRefresh() async throws {
        let executor = makeExecutor()
        EgressRecorder.respond(to: tokenURL, with: .init(
            body: Data(#"{"access_token":"fresh","token_type":"Bearer","expires_in":3600}"#.utf8)))

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            executor.refreshTokenAndResume(task: nil, accountId: libraryAccount.tppAccountUUID,
                                           presentsSignInOnFailure: false) { _ in done.resume() }
        }

        let sent = try await EgressRecorder.waitForRequest(to: tokenURL)
        assertConforms(sent, operation: "token_refresh", authenticated: true)
    }

    func testRenew() async throws {
        let executor = makeExecutor()
        let book = Self.book(analyticsURL: nil, acquisitionURL: url("renew"))
        let service = LoanRenewalService.production(executor: executor,
                                                    bookRegistry: TPPBookRegistryMock(),
                                                    hostsProvider: { [Self.libraryHost] },
                                                    markCredentialsStale: {})

        _ = await service.renew(book: book)

        let sent = try await EgressRecorder.waitForRequest(to: url("renew"))
        assertConforms(sent, operation: "renew", authenticated: true)
    }

    /// Renew for a library that signs in with barcode and PIN only. The CM
    /// answers an unauthenticated request with a Basic challenge, as Palace
    /// circulation managers do; the first POST carries Basic credentials, so
    /// no challenge is issued and the snapshot records no challenge answer.
    func testRenewWithBasicAuthAccount() async throws {
        let basicAccount = TPPUserAccountMock()
        basicAccount._authDefinition = try Self.basicAuth()
        basicAccount._credentials = .barcodeAndPin(barcode: "user-12345", pin: "1234")
        basicAccount.markLoggedIn()
        libraryAccount.userAccountResolver = { _ in basicAccount }
        EgressRecorder.respond(to: url("renew-basic"), with: .init(challengesBasicAuth: true))
        // The responder holds the provider weakly; the local keeps it alive.
        let executor = makeExecutor(credentialsProvider: basicAccount)
        let book = Self.book(analyticsURL: nil, acquisitionURL: url("renew-basic"))
        let service = LoanRenewalService.production(executor: executor,
                                                    bookRegistry: TPPBookRegistryMock(),
                                                    hostsProvider: { [Self.libraryHost] },
                                                    markCredentialsStale: {})

        let outcome = await service.renew(book: book)

        let sent = try await EgressRecorder.waitForRequest(to: url("renew-basic"))
        let answer = EgressRecorder.challengeAnswer(for: url("renew-basic"))
        XCTAssertEqual(outcome, LoanRenewalService.RenewOutcome.success, "renew outcome; challenge answer: \(String(describing: answer))")
        assertConforms(sent, operation: "renew_basic_auth", authenticated: true, challengeAnswer: answer)
        withExtendedLifetime(basicAccount) {}
    }

    /// A CDN that answers a barcode-and-PIN library's request with a Basic
    /// challenge gets no card: the request carries none, and the challenge
    /// is declined even with a live credentials provider.
    func testBasicChallengeFromThirdPartyHost() async throws {
        let basicAccount = TPPUserAccountMock()
        basicAccount._authDefinition = try Self.basicAuth()
        basicAccount._credentials = .barcodeAndPin(barcode: "user-12345", pin: "1234")
        basicAccount.markLoggedIn()
        libraryAccount.userAccountResolver = { _ in basicAccount }
        let content = cdnURL("challenged.epub")
        EgressRecorder.respond(to: content, with: .init(challengesBasicAuth: true))
        let executor = makeExecutor(credentialsProvider: basicAccount)
        let accountId = libraryAccount.tppAccountUUID

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            executor.executeWithoutAuthRecovery(executor.request(for: content, accountId: accountId),
                                                accountId: accountId) { _ in done.resume() }
        }

        let sent = try await EgressRecorder.waitForRequest(to: content)
        let answer = EgressRecorder.challengeAnswer(for: content)
        XCTAssertEqual(answer, .noCredential, "a CDN's Basic challenge must not be answered with the card")
        assertConforms(sent, operation: "basic_challenge_from_cdn", authenticated: false, challengeAnswer: answer)
        withExtendedLifetime(basicAccount) {}
    }

    /// Cover images come from a CDN on the registry's own session.
    func testCoverImageFetchToThirdPartyHost() async throws {
        let cover = cdnURL("cover.jpg")
        let book = Self.book(analyticsURL: nil, acquisitionURL: url("borrow"), imageURL: cover)
        let registry = TPPBookCoverRegistry(imageCache: MockImageCache())

        _ = await registry.coverImage(for: book)

        let sent = try await EgressRecorder.waitForRequest(to: cover)
        assertConforms(sent, operation: "cover_image", authenticated: false)
    }

    /// A library link that redirects to a CDN, as content and cover links do.
    /// The policy is checked on the request that reaches the CDN.
    func testRedirectFromLibraryToThirdPartyHost() async throws {
        let executor = makeExecutor()
        let start = url("fulfill")
        let content = cdnURL("content.epub")
        EgressRecorder.respond(to: start, with: .init(status: 302, redirectTo: content))

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            _ = executor.GET(start, cachePolicy: .reloadIgnoringLocalCacheData, useTokenIfAvailable: true) { _, _, _ in
                done.resume()
            }
        }

        let sent = try await EgressRecorder.waitForRequest(to: content)
        assertConforms(sent, operation: "redirect_to_cdn", authenticated: true)
    }

    /// A redirect that stays on the library's host keeps the bearer.
    func testRedirectWithinLibraryHost() async throws {
        let executor = makeExecutor()
        let start = url("loans-old")
        let moved = url("loans-new")
        EgressRecorder.respond(to: start, with: .init(status: 301, redirectTo: moved))

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            _ = executor.GET(start, cachePolicy: .reloadIgnoringLocalCacheData, useTokenIfAvailable: true) { _, _, _ in
                done.resume()
            }
        }

        let sent = try await EgressRecorder.waitForRequest(to: moved)
        XCTAssertEqual(sent.header("Authorization"), "Bearer egress-token")
        assertConforms(sent, operation: "redirect_same_host", authenticated: true)
    }

    /// `request(for:)` on a background queue, as token-refresh retries and
    /// download tasks build it.
    func testRequestBuiltOffMainThread() async throws {
        let executor = makeExecutor()
        let target = url("off-main")

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let request = executor.request(for: target)
                _ = executor.executeRequest(request, enableTokenRefresh: false) { _ in done.resume() }
            }
        }

        let sent = try await EgressRecorder.waitForRequest(to: url("off-main"))
        assertConforms(sent, operation: "off_main_request", authenticated: true)
    }

    /// Control for the case above: the same call on the main thread conforms.
    func testRequestBuiltOnMainThread() async throws {
        let executor = makeExecutor()
        let request = executor.request(for: url("on-main"))

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            _ = executor.executeRequest(request, enableTokenRefresh: false) { _ in done.resume() }
        }

        let sent = try await EgressRecorder.waitForRequest(to: url("on-main"))
        assertConforms(sent, operation: "on_main_request", authenticated: true)
    }

    // MARK: - Checking

    /// Asserts every rule separately, so one violation does not hide the others.
    private func assertConforms(_ sent: EgressRecorder.Recorded,
                                operation: String,
                                authenticated: Bool,
                                challengeAnswer: EgressRecorder.ChallengeAnswer? = nil,
                                file: StaticString = #filePath,
                                line: UInt = #line) {
        let violations = EgressPolicy.violations(for: sent.urlRequest,
                                                 classifier: classifier,
                                                 authenticated: authenticated)
        for rule in EgressViolation.allCases {
            XCTAssertFalse(violations.contains(rule),
                           "\(operation) breaks \(rule.rawValue); User-Agent: \(sent.header("User-Agent") ?? "<none>")",
                           file: file, line: line)
        }

        let log = CallLog()
        var args: [String: Any] = [
            "operation": operation,
            "method": sent.method,
            "hostRole": classifier.role(for: sent.url).rawValue,
            "headerNames": sent.headers.keys.sorted().joined(separator: ",")
        ]
        if let challengeAnswer {
            args["basicChallengeAnswer"] = challengeAnswer.rawValue
        }
        log.record("egress", args: args)
        ContractSnapshot.assert(log, named: operation, file: file, line: line)
    }

    // MARK: - Fixtures

    private func url(_ path: String) -> URL {
        URL(string: "https://\(Self.libraryHost)/\(runID)/\(path)")!
    }

    private func cdnURL(_ path: String) -> URL {
        URL(string: "https://\(Self.cdnHost)/\(runID)/\(path)")!
    }

    /// An executor over a production-style session; the recorder reaches it
    /// through the swizzle, and `NoNetworkURLProtocol` catches anything else.
    private func makeExecutor(credentialsProvider: NYPLBasicAuthCredentialsProvider? = nil) -> TPPNetworkExecutor {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NoNetworkURLProtocol.self]
        return TPPNetworkExecutor(credentialsProvider: credentialsProvider,
                                  cachingStrategy: .ephemeral,
                                  sessionConfiguration: config,
                                  accountsManager: libraryAccount,
                                  delegateQueue: nil)
    }

    private static func tokenAuth(tokenURL: URL) throws -> AccountDetails.Authentication {
        let json = """
        {"type":"http://thepalaceproject.org/authtype/basic-token",
         "links":[{"rel":"authenticate","href":"\(tokenURL.absoluteString)"}]}
        """
        let docAuth = try JSONDecoder().decode(OPDS2AuthenticationDocument.Authentication.self,
                                                from: Data(json.utf8))
        return AccountDetails.Authentication(auth: docAuth)
    }

    private static func basicAuth() throws -> AccountDetails.Authentication {
        let json = #"{"type":"http://opds-spec.org/auth/basic","links":[]}"#
        let docAuth = try JSONDecoder().decode(OPDS2AuthenticationDocument.Authentication.self,
                                                from: Data(json.utf8))
        return AccountDetails.Authentication(auth: docAuth)
    }

    private static func book(analyticsURL: URL?, acquisitionURL: URL, imageURL: URL? = nil) -> TPPBook {
        let acquisition = TPPOPDSAcquisition(
            relation: .borrow,
            type: "application/epub+zip",
            hrefURL: acquisitionURL,
            indirectAcquisitions: [],
            availability: TPPOPDSAcquisitionAvailabilityUnlimited())
        return TPPBook(
            acquisitions: [acquisition], authors: nil, categoryStrings: nil, distributor: nil,
            identifier: "egress-book", imageURL: imageURL, imageThumbnailURL: nil, published: nil,
            publisher: nil, subtitle: nil, summary: nil, title: "Egress Book", updated: Date(),
            annotationsURL: nil, analyticsURL: analyticsURL, alternateURL: nil, relatedWorksURL: nil,
            previewLink: nil, seriesURL: nil, revokeURL: nil, reportURL: nil, timeTrackingURL: nil,
            contributors: nil, bookDuration: nil, imageCache: MockImageCache())
    }
}

private struct DiscardingOfflineQueue: OfflineRequestEnqueuing {
    func enqueueOfflineRequest(libraryID: String, updateID: String?, url: URL,
                               method: HTTPMethod, parameters: Data?, headers: [String: String]?) {}
}

/// Serves the library from the recorder's library host, so host checks that
/// read the library's own hosts (Basic on renew, redirect stripping) see it.
private final class EgressLibraryAccountMock: TPPLibraryAccountMock {
    private let library: Account

    init(libraryHost: String) {
        let catalog = OPDS2Link(href: "https://\(libraryHost)/", type: "application/atom+xml;profile=opds-catalog",
                                rel: "http://opds-spec.org/catalog", templated: false,
                                displayNames: nil, descriptions: nil)
        let metadata = OPDS2Publication.Metadata(updated: Date(), description: nil,
                                                 id: "egress-library", title: "Egress Library")
        library = Account(publication: OPDS2Publication(links: [catalog], metadata: metadata, images: nil),
                          imageCache: MockImageCache())
        super.init()
    }

    override func account(_ uuid: String) -> Account? {
        uuid.isEmpty ? nil : library
    }
}
