//
//  LoanRenewalServiceTests.swift
//  PalaceTests
//
//  Reliability WS-C — LoanRenewalService.
//
//  INV-5 (auth-error host scoping): a 401 from a host OUTSIDE the current
//  account's auth surface must NOT mark credentials stale. Reuses the
//  AuthErrorClassifierPropertyTests Invariant-8 pattern (host-scoped
//  provider). Also pins renew-URL extraction and the 2xx success path.
//

import XCTest
import PalaceAuth
import PalaceCatalog
@testable import Palace
import PalaceBookModel

@MainActor
final class LoanRenewalServiceTests: XCTestCase {

    // MARK: - Spies / stubs

    private final class StubPoster: RenewalPosting, @unchecked Sendable {
        let status: Int
        let data: Data?
        init(status: Int, data: Data? = nil) { self.status = status; self.data = data }
        func post(to url: URL) async -> (data: Data?, response: HTTPURLResponse?) {
            let response = HTTPURLResponse(url: url, statusCode: status,
                                           httpVersion: nil, headerFields: nil)
            return (data, response)
        }
    }

    /// Poster that fails the transport (nil response) — offline.
    private final class OfflinePoster: RenewalPosting, @unchecked Sendable {
        func post(to url: URL) async -> (data: Data?, response: HTTPURLResponse?) {
            (nil, nil)
        }
    }

    private final class StaleSpy: @unchecked Sendable {
        private let lock = NSLock()
        private var _called = false
        func mark() { lock.lock(); _called = true; lock.unlock() }
        var called: Bool { lock.lock(); defer { lock.unlock() }; return _called }
    }

    // MARK: - Helpers

    private func makeBook(identifier: String, borrowHost: String?) -> TPPBook {
        var acquisitions: [TPPOPDSAcquisition] = []
        if let borrowHost {
            let url = URL(string: "https://\(borrowHost)/borrow/\(identifier)")!
            acquisitions.append(TPPOPDSAcquisition(
                relation: .borrow,
                type: "application/atom+xml",
                hrefURL: url,
                indirectAcquisitions: [],
                availability: TPPOPDSAcquisitionAvailabilityUnlimited()))
        }
        return TPPBook(
            acquisitions: acquisitions,
            authors: [TPPBookAuthor(authorName: "Author", relatedBooksURL: nil)],
            categoryStrings: nil, distributor: nil, identifier: identifier,
            imageURL: nil, imageThumbnailURL: nil, published: nil, publisher: nil,
            subtitle: nil, summary: nil, title: "Title-\(identifier)",
            updated: Date(timeIntervalSince1970: 0), annotationsURL: nil,
            analyticsURL: nil, alternateURL: nil, relatedWorksURL: nil,
            previewLink: nil, seriesURL: nil, revokeURL: nil, reportURL: nil,
            timeTrackingURL: nil, contributors: nil, bookDuration: nil,
            imageCache: MockImageCache())
    }

    private func makeService(
        poster: RenewalPosting,
        accountHosts: Set<String>,
        staleSpy: StaleSpy
    ) -> LoanRenewalService {
        let classifier = AuthErrorClassifier(currentAccountHostsProvider: { accountHosts })
        return LoanRenewalService(
            poster: poster,
            classifier: classifier,
            bookRegistry: TPPBookRegistryMock(),
            markCredentialsStale: { staleSpy.mark() })
    }

    // MARK: - Renew-URL extraction (pure)

    func testRenewURL_extractsBorrowRelAcquisition() {
        let book = makeBook(identifier: "R1", borrowHost: "our.host")
        XCTAssertEqual(
            LoanRenewalService.renewURL(for: book)?.absoluteString,
            "https://our.host/borrow/R1")
    }

    func testRenewURL_noBorrowAcquisition_isNil() {
        let book = makeBook(identifier: "R2", borrowHost: nil)
        XCTAssertNil(LoanRenewalService.renewURL(for: book))
    }

    // MARK: - INV-5: foreign-host 401 does NOT mark credentials stale

    func testForeignHost401_doesNotMarkCredentialsStale() async {
        let staleSpy = StaleSpy()
        // The renew URL is on `foreign.host`; the account's surface is
        // `our.host`. A 401 from `foreign.host` is not our session.
        let book = makeBook(identifier: "R3", borrowHost: "foreign.host")
        let service = makeService(
            poster: StubPoster(status: 401),
            accountHosts: ["our.host"],
            staleSpy: staleSpy)

        let outcome = await service.renew(book: book)

        XCTAssertEqual(outcome, .foreignHost401)
        XCTAssertFalse(staleSpy.called,
            "INV-5: a foreign-host 401 must never mark the current account's credentials stale")
    }

    func testAccountHost401_marksCredentialsStale() async {
        let staleSpy = StaleSpy()
        // The renew URL is on the account's own auth-surface host.
        let book = makeBook(identifier: "R4", borrowHost: "our.host")
        let service = makeService(
            poster: StubPoster(status: 401),
            accountHosts: ["our.host"],
            staleSpy: staleSpy)

        let outcome = await service.renew(book: book)

        XCTAssertEqual(outcome, .reauthRequired)
        XCTAssertTrue(staleSpy.called,
            "A 401 from an account-surface host is a real session expiry")
    }

    // MARK: - Success / other outcomes

    func testSuccess2xx_returnsSuccess_doesNotMarkStale() async {
        let staleSpy = StaleSpy()
        let book = makeBook(identifier: "R5", borrowHost: "our.host")
        let service = makeService(
            poster: StubPoster(status: 200),
            accountHosts: ["our.host"],
            staleSpy: staleSpy)

        let outcome = await service.renew(book: book)

        XCTAssertEqual(outcome, .success)
        XCTAssertFalse(staleSpy.called)
    }

    func testNoRenewURL_returnsNoRenewURL() async {
        let staleSpy = StaleSpy()
        let book = makeBook(identifier: "R6", borrowHost: nil)
        let service = makeService(
            poster: StubPoster(status: 200),
            accountHosts: ["our.host"],
            staleSpy: staleSpy)

        let outcome = await service.renew(book: book)
        XCTAssertEqual(outcome, .noRenewURL)
    }

    func testOfflineTransport_returnsNetworkError() async {
        let staleSpy = StaleSpy()
        let book = makeBook(identifier: "R7", borrowHost: "our.host")
        let service = makeService(
            poster: OfflinePoster(),
            accountHosts: ["our.host"],
            staleSpy: staleSpy)

        let outcome = await service.renew(book: book)
        XCTAssertEqual(outcome, .networkError)
        XCTAssertFalse(staleSpy.called)
    }

    func testServerError500_returnsFailed_doesNotMarkStale() async {
        let staleSpy = StaleSpy()
        let book = makeBook(identifier: "R8", borrowHost: "our.host")
        let service = makeService(
            poster: StubPoster(status: 500),
            accountHosts: ["our.host"],
            staleSpy: staleSpy)

        let outcome = await service.renew(book: book)
        XCTAssertEqual(outcome, .failed(status: 500))
        XCTAssertFalse(staleSpy.called)
    }

    // MARK: - #2 production factory is INV-5-safe

    /// The production factory must build a HOST-SCOPED classifier. A
    /// foreign-host 401 through the factory-constructed service classifies
    /// as `.ok` (-> `.foreignHost401`) and never marks credentials stale —
    /// proving the factory binds `currentAccountHostsProvider` rather than
    /// leaving the unsafe `{ nil }` default that re-opens cross-host logout.
    func testProductionFactory_foreignHost401_classifiesOk() async {
        let book = makeBook(identifier: "PF1", borrowHost: "foreign.host")
        let service = LoanRenewalService.production(
            // The factory takes a concrete TPPNetworkExecutor, but this test
            // injects `poster:` so the executor is never used (see production():
            // it only wraps `executor` when `poster == nil`). Use a throwaway
            // ephemeral executor rather than the shared production container, so
            // the test touches no process-wide singleton (TearDownRequiredLint)
            // and needs no teardown.
            executor: TPPNetworkExecutor(credentialsProvider: nil, cachingStrategy: .ephemeral, delegateQueue: nil),
            bookRegistry: TPPBookRegistryMock(),
            poster: StubPoster(status: 401),
            hostsProvider: { ["our.host"] })

        let outcome = await service.renew(book: book)
        XCTAssertEqual(outcome, .foreignHost401,
            "the production-constructed service must host-scope a foreign-host 401 to .ok")
    }

    // MARK: - Production poster: credentials on the first POST

    private static let selectedLibraryToken = "selected-token"

    /// An executor over `TaskRecordingURLProtocol` for a library mock whose
    /// selected library resolves to `account` and any other to `otherLibrary`.
    private func makeExecutor(account: TPPUserAccountMock,
                              otherLibrary: TPPUserAccountMock? = nil) -> (TPPNetworkExecutor, TPPLibraryAccountMock) {
        TaskRecordingURLProtocol.reset()
        let library = TPPLibraryAccountMock()
        let currentID = library.tppAccountUUID
        library.userAccountResolver = { uuid in
            if let otherLibrary, uuid != currentID { return otherLibrary }
            return account
        }
        let executor = TPPNetworkExecutor(cachingStrategy: .ephemeral,
                                          sessionConfiguration: TaskRecordingURLProtocol.configuration(),
                                          accountsManager: library,
                                          delegateQueue: nil)
        return (executor, library)
    }

    /// A host the selected library serves its patron surface from.
    private func libraryHost(of library: TPPLibraryAccountMock) throws -> String {
        try XCTUnwrap(EgressHostClassifier.libraryServiceHosts(of: library.tppAccount).sorted().first,
                      "fixture library has no service host")
    }

    /// Sends one renew through `NetworkExecutorRenewalPoster` and returns what
    /// the server received.
    private func sendRenew(account: TPPUserAccountMock,
                           for libraryID: String? = nil,
                           otherLibrary: TPPUserAccountMock? = nil,
                           host: String? = nil) async throws -> TaskRecordingURLProtocol.Sent {
        let (executor, library) = makeExecutor(account: account, otherLibrary: otherLibrary)
        let resolvedHost = try host ?? libraryHost(of: library)
        let url = URL(string: "https://\(resolvedHost)/\(UUID().uuidString)/borrow")!
        TaskRecordingURLProtocol.respond(to: url, with: .init(status: 200))
        defer { TaskRecordingURLProtocol.reset() }
        let poster = NetworkExecutorRenewalPoster(executor: executor, accountId: libraryID)

        let (_, response) = await poster.post(to: url)

        XCTAssertEqual(response?.statusCode, 200)
        return try XCTUnwrap(TaskRecordingURLProtocol.sent(to: url).first, "the renew POST never reached the server")
    }

    private static func account(auth: AccountDetails.Authentication?,
                                credentials: TPPCredentials?) -> TPPUserAccountMock {
        let account = TPPUserAccountMock()
        account._authDefinition = auth
        account._credentials = credentials
        if credentials != nil { account.markLoggedIn() }
        return account
    }

    private static func authentication(_ type: String) throws -> AccountDetails.Authentication {
        let json = #"{"type":"\#(type)","links":[{"rel":"authenticate","href":"https://token.renew.test/token"}]}"#
        let doc = try JSONDecoder().decode(OPDS2AuthenticationDocument.Authentication.self, from: Data(json.utf8))
        return AccountDetails.Authentication(auth: doc)
    }

    private static let tokenType = "http://thepalaceproject.org/authtype/basic-token"
    private static let basicType = "http://opds-spec.org/auth/basic"

    private static func tokenAccount(_ token: String) throws -> TPPUserAccountMock {
        account(auth: try authentication(tokenType),
                credentials: .token(authToken: token, barcode: "12345", pin: "1234",
                                    expirationDate: Date().addingTimeInterval(3600)))
    }

    private static func basicAccount(barcode: String = "12345") throws -> TPPUserAccountMock {
        account(auth: try authentication(basicType), credentials: .barcodeAndPin(barcode: barcode, pin: "1234"))
    }

    /// A token library's renew authenticates on the first POST instead of
    /// relying on a 401 and a token refresh.
    func testRenewPoster_TokenLibrary_FirstPOSTCarriesBearer() async throws {
        let sent = try await sendRenew(account: try Self.tokenAccount("renew-token"))

        XCTAssertEqual(sent.request.httpMethod, "POST")
        XCTAssertEqual(sent.request.value(forHTTPHeaderField: "Authorization"), "Bearer renew-token")
    }

    /// A barcode-and-PIN library's renew sends HTTP Basic on the first POST.
    func testRenewPoster_BasicAuthLibrary_FirstPOSTCarriesBasicCredentials() async throws {
        let sent = try await sendRenew(account: try Self.basicAccount())

        let expected = "Basic " + Data("12345:1234".utf8).base64EncodedString()
        XCTAssertEqual(sent.request.value(forHTTPHeaderField: "Authorization"), expected)
    }

    /// The card goes only to the library's own hosts; a renew link on any
    /// other host is left to the server's challenge.
    func testRenewPoster_BasicAuthLibraryForeignHost_SendsNoBasicCredentials() async throws {
        let sent = try await sendRenew(account: try Self.basicAccount(), host: "foreign.renew.test")

        XCTAssertNil(sent.request.value(forHTTPHeaderField: "Authorization"))
    }

    /// The renew is authorized and dispatched as the library it names, not
    /// the selected one.
    func testRenewPoster_NamedLibrary_UsesThatLibrarysTokenAndDispatch() async throws {
        let sent = try await sendRenew(account: try Self.tokenAccount(Self.selectedLibraryToken),
                                       for: "named-library",
                                       otherLibrary: try Self.tokenAccount("named-token"))

        XCTAssertEqual(sent.request.value(forHTTPHeaderField: "Authorization"), "Bearer named-token")
        XCTAssertEqual(sent.accountId, "named-library")
    }

    /// Without a named library the renew is dispatched for the selected one.
    func testRenewPoster_NoNamedLibrary_DispatchesForTheSelectedLibrary() async throws {
        let sent = try await sendRenew(account: try Self.tokenAccount(Self.selectedLibraryToken))

        XCTAssertEqual(sent.accountId, TPPLibraryAccountMock().tppAccountUUID)
    }

    /// Basic credentials go only to a basic-auth library: a token library
    /// signed out of its token does not fall back to sending its card.
    func testRenewPoster_TokenLibraryWithoutToken_SendsNoBasicCredentials() async throws {
        let account = Self.account(auth: try Self.authentication(Self.tokenType),
                                   credentials: .barcodeAndPin(barcode: "12345", pin: "1234"))

        let sent = try await sendRenew(account: account)

        XCTAssertNil(sent.request.value(forHTTPHeaderField: "Authorization"))
    }

    /// A basic-auth library with no stored card sends no Authorization.
    func testRenewPoster_BasicAuthLibrarySignedOut_SendsNoAuthorization() async throws {
        let account = Self.account(auth: try Self.authentication(Self.basicType), credentials: nil)

        let sent = try await sendRenew(account: account)

        XCTAssertNil(sent.request.value(forHTTPHeaderField: "Authorization"))
    }

    /// An empty barcode is not a credential.
    func testRenewPoster_BasicAuthLibraryEmptyBarcode_SendsNoAuthorization() async throws {
        let sent = try await sendRenew(account: try Self.basicAccount(barcode: ""))

        XCTAssertNil(sent.request.value(forHTTPHeaderField: "Authorization"))
    }

    // MARK: - Production service end to end

    /// Renews through `LoanRenewalService.production` with `status` and `body`
    /// answered by the server.
    private func renewThroughProduction(account: TPPUserAccountMock,
                                        accountId: String? = nil,
                                        otherLibrary: TPPUserAccountMock? = nil,
                                        status: Int,
                                        body: Data = Data(),
                                        staleSpy: StaleSpy?) async throws
        -> (outcome: LoanRenewalService.RenewOutcome, sent: TaskRecordingURLProtocol.Sent?) {
        let (executor, library) = makeExecutor(account: account, otherLibrary: otherLibrary)
        let host = try libraryHost(of: library)
        let book = makeBook(identifier: UUID().uuidString, borrowHost: host)
        let url = try XCTUnwrap(LoanRenewalService.renewURL(for: book))
        TaskRecordingURLProtocol.respond(to: url, with: .init(
            status: status, headers: ["Content-Type": "application/api-problem+json"], body: body))
        defer { TaskRecordingURLProtocol.reset() }
        var markStale: (@Sendable () -> Void)?
        if let staleSpy {
            markStale = { staleSpy.mark() }
        }
        let service = LoanRenewalService.production(executor: executor,
                                                    bookRegistry: TPPBookRegistryMock(),
                                                    accountId: accountId,
                                                    hostsProvider: { [host] },
                                                    markCredentialsStale: markStale)

        let outcome = await service.renew(book: book)

        return (outcome, TaskRecordingURLProtocol.sent(to: url).first)
    }

    private static func problem(type: String, status: Int) -> Data {
        Data(#"{"type":"\#(type)","title":"Renew refused","status":\#(status)}"#.utf8)
    }

    /// The factory's `accountId` reaches the request that goes out.
    func testProductionRenew_NamedLibrary_SendsAsThatLibrary() async throws {
        let (outcome, sent) = try await renewThroughProduction(
            account: try Self.tokenAccount(Self.selectedLibraryToken), accountId: "named-library",
            otherLibrary: try Self.tokenAccount("named-token"), status: 200, staleSpy: StaleSpy())

        XCTAssertEqual(outcome, .success)
        XCTAssertEqual(sent?.accountId, "named-library")
        XCTAssertEqual(sent?.request.value(forHTTPHeaderField: "Authorization"), "Bearer named-token")
    }

    /// The default stale mark goes to the library the loan belongs to, not the
    /// selected one, which the renew never authenticated as. A 403 auth problem,
    /// because the responder marks a 401's own library stale itself.
    func testProductionRenew_NamedLibraryAuthProblem_MarksThatLibraryStaleNotTheSelectedOne() async throws {
        let selected = try Self.basicAccount()
        let named = try Self.basicAccount(barcode: "67890")
        let body = Self.problem(type: "http://palaceproject.io/terms/problem/auth/recoverable/token/expired",
                                status: 403)

        let (outcome, _) = try await renewThroughProduction(account: selected, accountId: "named-library",
                                                            otherLibrary: named, status: 403, body: body,
                                                            staleSpy: nil)

        XCTAssertEqual(outcome, .reauthRequired)
        XCTAssertEqual(named.authState, .credentialsStale)
        XCTAssertEqual(selected.authState, .loggedIn, "The selected library's patron stays signed in")
    }

    /// A 401 from the library's host asks for sign-in again and marks the
    /// credentials stale.
    func testProductionRenew_Unauthorized_RequiresReauthAndMarksStale() async throws {
        let staleSpy = StaleSpy()

        let (outcome, _) = try await renewThroughProduction(account: try Self.basicAccount(),
                                                            status: 401, staleSpy: staleSpy)

        XCTAssertEqual(outcome, .reauthRequired)
        XCTAssertTrue(staleSpy.called)
    }

    /// A 403 whose problem document is a recoverable auth error reaches the
    /// classifier, so it asks for sign-in rather than failing outright.
    func testProductionRenew_ForbiddenWithRecoverableAuthProblem_RequiresReauth() async throws {
        let staleSpy = StaleSpy()
        let body = Self.problem(type: "http://palaceproject.io/terms/problem/auth/recoverable/token/expired",
                                status: 403)

        let (outcome, _) = try await renewThroughProduction(account: try Self.basicAccount(),
                                                            status: 403, body: body, staleSpy: staleSpy)

        XCTAssertEqual(outcome, .reauthRequired)
        XCTAssertTrue(staleSpy.called)
    }

    /// Any other 403 is reported with its status and leaves credentials alone.
    func testProductionRenew_ForbiddenOtherProblem_FailsWithStatus() async throws {
        let staleSpy = StaleSpy()
        let body = Self.problem(type: "http://librarysimplified.org/terms/problem/loan-limit-reached", status: 403)

        let (outcome, _) = try await renewThroughProduction(account: try Self.basicAccount(),
                                                            status: 403, body: body, staleSpy: staleSpy)

        XCTAssertEqual(outcome, .failed(status: 403))
        XCTAssertFalse(staleSpy.called)
    }
}
