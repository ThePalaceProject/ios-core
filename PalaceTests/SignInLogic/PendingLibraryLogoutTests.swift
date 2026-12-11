//
//  PendingLibraryLogoutTests.swift
//  PalaceTests
//
//  A library logout that sign-out could not send while offline is kept and
//  sent again later, so the library session does not stay active.
//

import Combine
import XCTest
import PalaceCatalog
@testable import Palace

/// Keeps the encoded ledger in memory instead of the keychain.
final class InMemoryPendingLibraryLogoutStore: PendingLibraryLogoutStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    func load() -> Data? { lock.withLock { data } }
    func save(_ data: Data?) { lock.withLock { self.data = data } }
}

final class PendingLibraryLogoutLedgerTests: XCTestCase {

    private var ledger: PendingLibraryLogoutLedger!
    private var executor: TPPRequestExecutorMock!
    private let logoutURL = URL(string: "https://cm.example.com/LIB/oidc/logout")!

    private var send: PendingLibraryLogoutLedger.Sender {
        let executor = self.executor!
        return { request, libraryUUID in
            SendableNetworkResult(result: await executor.execute(request, enableTokenRefresh: false,
                                                                 accountId: libraryUUID))
        }
    }

    override func setUp() {
        super.setUp()
        ledger = PendingLibraryLogoutLedger(store: InMemoryPendingLibraryLogoutStore())
        executor = TPPRequestExecutorMock()
    }

    override func tearDown() {
        executor.reset()
        executor = nil
        ledger = nil
        super.tearDown()
    }

    private func logoutRequest(_ url: URL? = nil, token: String? = "idp-token") -> URLRequest {
        var request = URLRequest(url: url ?? logoutURL)
        if let token { request.addValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }

    private func offline(_ code: Int = NSURLErrorNotConnectedToInternet) -> NYPLResult<Data> {
        .failure(NSError(domain: NSURLErrorDomain, code: code), nil)
    }

    private func httpFailure(_ status: Int) -> NYPLResult<Data> {
        .failure(NSError(domain: "test", code: status),
                 HTTPURLResponse(url: logoutURL, statusCode: status, httpVersion: nil, headerFields: nil))
    }

    // MARK: - Recording

    func testRecord_WhenOffline_KeepsURLAndBearerForLibrary() {
        ledger.recordIfUnreachable(logoutRequest(), libraryUUID: "lib-a", result: offline())

        XCTAssertEqual(ledger.records, [PendingLibraryLogout(libraryUUID: "lib-a", url: logoutURL,
                                                             authorization: "Bearer idp-token")])
    }

    func testRecord_WhenHostUnreachable_Keeps() {
        ledger.recordIfUnreachable(logoutRequest(), libraryUUID: "lib-a", result: offline(NSURLErrorCannotConnectToHost))

        XCTAssertEqual(ledger.records.count, 1)
    }

    func testRecord_WhenLibraryAnswered_KeepsNothing() {
        ledger.recordIfUnreachable(logoutRequest(), libraryUUID: "lib-a", result: httpFailure(401))
        ledger.recordIfUnreachable(logoutRequest(), libraryUUID: "lib-a", result: httpFailure(503))
        ledger.recordIfUnreachable(logoutRequest(), libraryUUID: "lib-a", result: .success(Data(), nil))

        XCTAssertTrue(ledger.records.isEmpty)
    }

    /// The CM ends a successful logout with a redirect to the app's callback
    /// scheme, which URLSession reports as an unsupported URL with no response.
    func testRecord_WhenCallbackRedirect_KeepsNothing() {
        let redirect = NSError(domain: NSURLErrorDomain, code: NSURLErrorUnsupportedURL, userInfo: [
            NSURLErrorFailingURLStringErrorKey: "palace-oidc-callback://org.thepalaceproject.oidc/logout?logout_status=success"])

        ledger.recordIfUnreachable(logoutRequest(), libraryUUID: "lib-a", result: .failure(redirect, nil))

        XCTAssertTrue(ledger.records.isEmpty)
    }

    func testRecord_WithoutBearer_KeepsNothing() {
        ledger.recordIfUnreachable(logoutRequest(token: nil), libraryUUID: "lib-a", result: offline())

        XCTAssertTrue(ledger.records.isEmpty)
    }

    func testRecord_SecondSignOutToSameLibrary_ReplacesFirst() {
        ledger.recordIfUnreachable(logoutRequest(token: "old"), libraryUUID: "lib-a", result: offline())
        ledger.recordIfUnreachable(logoutRequest(token: "new"), libraryUUID: "lib-a", result: offline())

        XCTAssertEqual(ledger.records.map(\.authorization), ["Bearer new"])
    }

    func testRemove_DropsOnlyThatLibrary() {
        ledger.recordIfUnreachable(logoutRequest(), libraryUUID: "lib-a", result: offline())
        ledger.recordIfUnreachable(logoutRequest(), libraryUUID: "lib-b", result: offline())

        ledger.remove(libraryUUID: "lib-a")

        XCTAssertEqual(ledger.records.map(\.libraryUUID), ["lib-b"])
    }

    // MARK: - Sending

    func testSendPending_SendsBearerToLogoutURLForItsLibrary() async {
        ledger.recordIfUnreachable(logoutRequest(), libraryUUID: "lib-a", result: offline())
        let sent = LockIsolated<[URLRequest]>([])
        executor.onExecuteRequest = { request in sent.withValue { $0.append(request) } }

        await ledger.sendPending(using: send)

        XCTAssertEqual(sent.value.map(\.url), [logoutURL])
        XCTAssertEqual(sent.value.first?.value(forHTTPHeaderField: "Authorization"), "Bearer idp-token")
        XCTAssertEqual(sent.value.first?.httpMethod, "GET")
        XCTAssertEqual(executor.executedAccountIds, ["lib-a"])
    }

    func testSendPending_WhenLibraryAnswers_RemovesRecord() async {
        ledger.recordIfUnreachable(logoutRequest(), libraryUUID: "lib-a", result: offline())
        executor.responseBodies[logoutURL] = "{}"

        await ledger.sendPending(using: send)

        XCTAssertTrue(ledger.records.isEmpty)
    }

    func testSendPending_WhenLibraryAnswers401_RemovesRecord() async {
        ledger.recordIfUnreachable(logoutRequest(), libraryUUID: "lib-a", result: offline())
        executor.forceFailureStatusCode = 401

        await ledger.sendPending(using: send)

        XCTAssertTrue(ledger.records.isEmpty)
    }

    func testSendPending_WhenStillOffline_KeepsRecord() async {
        ledger.recordIfUnreachable(logoutRequest(), libraryUUID: "lib-a", result: offline())
        executor.forceTransportError = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)

        await ledger.sendPending(using: send)

        XCTAssertEqual(ledger.records.map(\.libraryUUID), ["lib-a"])
    }

    /// A host that stays unreachable is not called at every launch forever.
    func testSendPending_WhenUnreachableMaxTimes_DropsRecord() async {
        ledger.recordIfUnreachable(logoutRequest(), libraryUUID: "lib-a", result: offline())
        executor.forceTransportError = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost)

        for _ in 1..<PendingLibraryLogoutLedger.maxFailedSends {
            await ledger.sendPending(using: send)
        }
        XCTAssertEqual(ledger.records.map(\.failedSends), [PendingLibraryLogoutLedger.maxFailedSends - 1])

        await ledger.sendPending(using: send)

        XCTAssertTrue(ledger.records.isEmpty)
        XCTAssertEqual(executor.executedRequestURLs.count, PendingLibraryLogoutLedger.maxFailedSends)
    }

    /// Two libraries can share a logout URL and token value; a send for one
    /// must not clear or count against the other.
    func testSendPending_WhenOneLibraryAnswers_LeavesTheOtherLibrarysRecord() async {
        ledger.recordIfUnreachable(logoutRequest(), libraryUUID: "lib-a", result: offline())
        ledger.recordIfUnreachable(logoutRequest(), libraryUUID: "lib-b", result: offline())
        let send: PendingLibraryLogoutLedger.Sender = { _, libraryUUID in
            let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
            return SendableNetworkResult(result: libraryUUID == "lib-a" ? .success(Data(), nil) : .failure(offline, nil))
        }

        await ledger.sendPending(using: send)

        XCTAssertEqual(ledger.records.map(\.libraryUUID), ["lib-b"])
        XCTAssertEqual(ledger.records.map(\.failedSends), [1])
    }

    func testRecord_NewSignOutAfterFailedSends_StartsCountAgain() async {
        ledger.recordIfUnreachable(logoutRequest(token: "old"), libraryUUID: "lib-a", result: offline())
        executor.forceTransportError = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        await ledger.sendPending(using: send)

        ledger.recordIfUnreachable(logoutRequest(token: "new"), libraryUUID: "lib-a", result: offline())

        XCTAssertEqual(ledger.records.map(\.failedSends), [0])
    }

    func testSendPending_WhenNothingRecorded_SendsNothing() async {
        await ledger.sendPending(using: send)

        XCTAssertTrue(executor.executedRequestURLs.isEmpty)
    }

    /// A second send started before the first ends must not send the logout twice.
    func testSendPending_WhileASendRuns_DoesNotSendAgain() async {
        ledger.recordIfUnreachable(logoutRequest(), libraryUUID: "lib-a", result: offline())
        executor.responseBodies[logoutURL] = "{}"

        let ledger = self.ledger!
        let send = self.send
        async let first: Void = ledger.sendPending(using: send)
        async let second: Void = ledger.sendPending(using: send)
        _ = await (first, second)

        XCTAssertEqual(executor.executedRequestURLs, [logoutURL])
    }

    // MARK: - Start sending

    private func eventually(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    func testStartSending_SendsKeptLogoutAtLaunch() async {
        ledger.recordIfUnreachable(logoutRequest(), libraryUUID: "lib-a", result: offline())
        executor.responseBodies[logoutURL] = "{}"

        ledger.startSending(using: send, connectivity: Empty().eraseToAnyPublisher())

        let sent = await eventually { self.ledger.records.isEmpty }
        XCTAssertTrue(sent, "The kept logout was not sent at launch")
        XCTAssertEqual(executor.executedRequestURLs, [logoutURL])
    }

    func testStartSending_WhenDeviceComesOnline_SendsKeptLogout() async {
        let connectivity = PassthroughSubject<Bool, Never>()
        ledger.recordIfUnreachable(logoutRequest(), libraryUUID: "lib-a", result: offline())
        // The first send (at launch) finds no connection; later sends reach the library.
        let attempts = LockIsolated(0)
        let send: PendingLibraryLogoutLedger.Sender = { _, _ in
            let attempt = attempts.withValue { $0 += 1; return $0 }
            let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
            return SendableNetworkResult(result: attempt == 1 ? .failure(offline, nil) : .success(Data(), nil))
        }
        ledger.startSending(using: send, connectivity: connectivity.eraseToAnyPublisher())
        let triedAtLaunch = await eventually { attempts.value == 1 }
        XCTAssertTrue(triedAtLaunch, "Precondition: the launch send ran while offline")
        XCTAssertEqual(ledger.records.count, 1, "Precondition: the offline launch send kept the record")

        // Repeated because an online event that arrives while the launch send
        // is still finishing is skipped by the one-send-at-a-time guard.
        let sent = await eventually {
            connectivity.send(true)
            return self.ledger.records.isEmpty
        }

        XCTAssertTrue(sent, "The kept logout was not sent when the device came online")
    }

    func testStartSending_WhenDeviceGoesOffline_SendsNothing() async {
        let connectivity = PassthroughSubject<Bool, Never>()
        ledger.recordIfUnreachable(logoutRequest(), libraryUUID: "lib-a", result: offline())
        executor.forceTransportError = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        ledger.startSending(using: send, connectivity: connectivity.eraseToAnyPublisher())
        // Wait for the launch send's answer to be counted, not only sent, so
        // the event below rarely meets the one-send-at-a-time guard.
        let triedAtLaunch = await eventually { self.ledger.records.first?.failedSends == 1 }
        XCTAssertTrue(triedAtLaunch, "Precondition: the launch send ran while offline")

        connectivity.send(false)

        let sentAgain = await eventually(timeout: 0.5) { self.executor.executedRequestURLs.count > 1 }
        XCTAssertFalse(sentAgain, "Going offline sent the kept logout")
        XCTAssertEqual(ledger.records.count, 1)
    }
}

/// Sign-out and sign-in record and drop the kept logout.
@MainActor
final class PendingLibraryLogoutSignOutTests: XCTestCase {

    private var businessLogic: TPPSignInBusinessLogic?
    private var libraryMock: TPPLibraryAccountMock!
    private var drmAuthorizer: TPPDRMAuthorizingMock!
    private var networkExecutor: TPPRequestExecutorMock!
    private var ledger: PendingLibraryLogoutLedger!

    override func setUp() {
        super.setUp()
        TPPUserAccountMock.resetShared()
        libraryMock = TPPLibraryAccountMock()
        drmAuthorizer = TPPDRMAuthorizingMock()
        networkExecutor = TPPRequestExecutorMock()
        ledger = PendingLibraryLogoutLedger(store: InMemoryPendingLibraryLogoutStore())
        let logic = TPPSignInBusinessLogic(
            libraryAccountID: libraryMock.tppAccountUUID,
            libraryAccountsProvider: libraryMock,
            urlSettingsProvider: TPPURLSettingsProviderMock(),
            bookRegistry: TPPBookRegistryMock(),
            bookDownloadsCenter: TPPMyBooksDownloadsCenterMock(),
            userAccountProvider: TPPUserAccountMock.self,
            networkExecutor: networkExecutor,
            uiDelegate: TPPSignInOutBusinessLogicUIDelegateMock(),
            drmAuthorizer: drmAuthorizer,
            appNetwork: SignInAppNetworkSpy()
        )
        logic.pendingLibraryLogouts = ledger
        logic.adobePendingReleases = AdobePendingReleaseLedger(defaults: UserDefaults(suiteName: "PendingLibraryLogoutSignOutTests")!)
        businessLogic = logic
    }

    override func tearDown() {
        networkExecutor.reset()
        drmAuthorizer.reset()
        businessLogic?.userAccount.removeAll()
        UserDefaults().removePersistentDomain(forName: "PendingLibraryLogoutSignOutTests")
        businessLogic = nil
        libraryMock = nil
        drmAuthorizer = nil
        networkExecutor = nil
        ledger = nil
        super.tearDown()
    }

    private func authentication(type: String, logoutHref: String) throws -> AccountDetails.Authentication {
        let json = """
        {"id": "https://cm.example.com/LIB/authentication_document", "title": "Library",
         "authentication": [{"type": "\(type)", "description": "SSO",
           "links": [{"rel": "authenticate", "href": "https://cm.example.com/LIB/authenticate"},
                     {"rel": "logout", "href": "\(logoutHref)"}]}]}
        """
        let doc = try OPDS2AuthenticationDocument.fromData(try XCTUnwrap(json.data(using: .utf8)))
        return AccountDetails.Authentication(auth: try XCTUnwrap(doc.authentication?.first))
    }

    private func oidc() throws -> AccountDetails.Authentication {
        try authentication(type: "http://palaceproject.io/authtype/OpenIDConnect",
                           logoutHref: "https://cm.example.com/LIB/oidc/logout")
    }

    private func saml() throws -> AccountDetails.Authentication {
        try authentication(type: "http://librarysimplified.org/authtype/SAML-2.0",
                           logoutHref: "https://cm.example.com/LIB/saml/logout?provider=SAML")
    }

    private func signIn(_ logic: TPPSignInBusinessLogic, with auth: AccountDetails.Authentication) {
        logic.selectedAuthentication = auth
        logic.updateUserAccount(forDRMAuthorization: true, withBarcode: nil, pin: nil,
                                authToken: "idp-token", expirationDate: Date().addingTimeInterval(3600),
                                patron: nil, cookies: nil)
    }

    private func eventually(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    private func signOut(with auth: AccountDetails.Authentication, failingWith error: NSError?,
                         status: Int? = nil) async throws -> TPPSignInBusinessLogic {
        let logic = try XCTUnwrap(businessLogic)
        signIn(logic, with: auth)
        networkExecutor.forceTransportError = error
        networkExecutor.forceFailureStatusCode = status
        await logic.performLogOut()
        let finished = await eventually { !logic.isSignOutInProgressForTests }
        XCTAssertTrue(finished, "Sign-out did not finish")
        return logic
    }

    func testOIDCSignOut_WhenOffline_KeepsLogoutWithToken() async throws {
        _ = try await signOut(with: try oidc(),
                              failingWith: NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))

        let kept = await eventually { !self.ledger.records.isEmpty }
        XCTAssertTrue(kept, "The library logout was dropped while offline")
        XCTAssertEqual(ledger.records.first?.url.absoluteString, "https://cm.example.com/LIB/oidc/logout")
        XCTAssertEqual(ledger.records.first?.authorization, "Bearer idp-token")
        XCTAssertEqual(ledger.records.first?.libraryUUID, libraryMock.tppAccountUUID)
    }

    func testSAMLSignOut_WhenOffline_KeepsLogoutWithToken() async throws {
        _ = try await signOut(with: try saml(),
                              failingWith: NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))

        let kept = await eventually { !self.ledger.records.isEmpty }
        XCTAssertTrue(kept, "The library logout was dropped while offline")
        XCTAssertEqual(ledger.records.first?.url.absoluteString.hasPrefix("https://cm.example.com/LIB/saml/logout"), true)
        XCTAssertEqual(ledger.records.first?.authorization, "Bearer idp-token")
    }

    func testOIDCSignOut_WhenLibraryAnswers401_KeepsNothing() async throws {
        _ = try await signOut(with: try oidc(), failingWith: nil, status: 401)

        XCTAssertTrue(ledger.records.isEmpty)
    }

    /// The business logic can be released while Adobe answers; the logout it
    /// sends then must still be kept when offline.
    func testSignOut_WhenBusinessLogicReleasedAndOffline_KeepsLogout() async throws {
        drmAuthorizer.shouldDeferDeauthorize = true
        networkExecutor.forceTransportError = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        weak var released: TPPSignInBusinessLogic?
        do {
            let logic = try XCTUnwrap(businessLogic)
            signIn(logic, with: try oidc())
            logic.userAccount.setUserID("test-adobe-user")
            logic.userAccount.setDeviceID("test-adobe-device")
            logic.userAccount.setLicensor(["vendor": "test-vendor", "clientToken": "test-user|test-password"])
            await logic.performLogOut()
            released = logic
        }
        businessLogic = nil
        XCTAssertNil(released, "Precondition: the business logic must be released for this case")

        drmAuthorizer.completeDeferredDeauthorize()

        let kept = await eventually { !self.ledger.records.isEmpty }
        XCTAssertTrue(kept, "The library logout was dropped while offline")
        XCTAssertEqual(ledger.records.first?.authorization, "Bearer idp-token")
    }

    func testSavingNewCredentials_ForLibraryWithKeptLogout_DropsIt() throws {
        let logic = try XCTUnwrap(businessLogic)
        var request = URLRequest(url: URL(string: "https://cm.example.com/LIB/oidc/logout")!)
        request.addValue("Bearer old-token", forHTTPHeaderField: "Authorization")
        ledger.recordIfUnreachable(request, libraryUUID: libraryMock.tppAccountUUID,
                                   result: .failure(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet), nil))
        ledger.recordIfUnreachable(request, libraryUUID: "another-library",
                                   result: .failure(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet), nil))

        signIn(logic, with: try oidc())

        XCTAssertEqual(ledger.records.map(\.libraryUUID), ["another-library"],
                       "A kept logout would end the new session")
    }

    /// A failed Adobe activation keeps the patron's earlier credentials, so the
    /// kept logout for that library must stay too.
    func testSignIn_WhenDRMActivationFails_KeepsTheKeptLogout() throws {
        let logic = try XCTUnwrap(businessLogic)
        var request = URLRequest(url: URL(string: "https://cm.example.com/LIB/oidc/logout")!)
        request.addValue("Bearer old-token", forHTTPHeaderField: "Authorization")
        ledger.recordIfUnreachable(request, libraryUUID: libraryMock.tppAccountUUID,
                                   result: .failure(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet), nil))
        logic.selectedAuthentication = try oidc()

        logic.updateUserAccount(forDRMAuthorization: false, withBarcode: nil, pin: nil,
                                authToken: "new-token", expirationDate: Date().addingTimeInterval(3600),
                                patron: nil, cookies: nil)

        XCTAssertEqual(ledger.records.map(\.libraryUUID), [libraryMock.tppAccountUUID])
    }
}

/// A keychain item that keeps a cache over a shared backing value, as
/// `TPPKeychainVariable` does over the keychain.
private final class FakeKeychainItem: PendingLibraryLogoutKeychainItem {
    final class Backing { var value: Data? }
    let backing: Backing
    private var cached: Data??

    init(backing: Backing) { self.backing = backing }

    func read() -> Data? {
        if let cached { return cached }
        cached = .some(backing.value)
        return backing.value
    }

    func write(_ newValue: Data?) {
        backing.value = newValue
        cached = .some(newValue)
    }

    func invalidateCache() { cached = nil }
}

final class KeychainPendingLibraryLogoutStoreTests: XCTestCase {

    func testSave_WritesTheItem() {
        let backing = FakeKeychainItem.Backing()
        let store = KeychainPendingLibraryLogoutStore(item: FakeKeychainItem(backing: backing))

        store.save(Data("records".utf8))

        XCTAssertEqual(backing.value, Data("records".utf8))
    }

    func testSaveNil_RemovesTheItem() {
        let backing = FakeKeychainItem.Backing()
        backing.value = Data("records".utf8)
        let store = KeychainPendingLibraryLogoutStore(item: FakeKeychainItem(backing: backing))

        store.save(nil)

        XCTAssertNil(backing.value)
    }

    /// Two stores can share the item (the app's and the one tests reset), so a
    /// load must not return what this store cached before the other wrote.
    func testLoad_AfterAnotherStoreWrote_ReturnsTheNewValue() {
        let backing = FakeKeychainItem.Backing()
        let store = KeychainPendingLibraryLogoutStore(item: FakeKeychainItem(backing: backing))
        let other = KeychainPendingLibraryLogoutStore(item: FakeKeychainItem(backing: backing))
        store.save(Data("old".utf8))

        other.save(nil)

        XCTAssertNil(store.load())
    }
}

/// The app's sender goes through the real executor: the kept bearer reaches
/// the library unchanged, and a 401 is an answer, not a sign-in prompt.
@MainActor
final class PendingLibraryLogoutSenderTests: XCTestCase {

    private var executor: TPPNetworkExecutor!
    private let logoutURL = URL(string: "https://cm.example.invalid/LIB/oidc/logout")!
    private let tokenURL = URL(string: "https://cm.example.invalid/LIB/token")!
    private let signInPrompts = LockIsolated(0)
    private let tokenRequests = LockIsolated(0)

    /// The library account holds a refreshable token, so a 401 sent with auth
    /// recovery would request a new token; the sender must not.
    override func setUp() async throws {
        try await super.setUp()
        HTTPStubURLProtocol.reset()
        TPPUserAccountMock.resetShared()
        let userAccount = TPPUserAccountMock()
        userAccount._authDefinition = try Self.tokenAuth(tokenURL: tokenURL)
        userAccount._credentials = .token(authToken: "current-token", barcode: "user-12345", pin: "1234",
                                          expirationDate: Date().addingTimeInterval(3600))
        userAccount.markLoggedIn()
        let library = TPPLibraryAccountMock()
        library.userAccountResolver = { @Sendable _ in userAccount }

        let tokenRequests = self.tokenRequests
        HTTPStubURLProtocol.register { @Sendable [tokenURL] request in
            guard request.url == tokenURL else { return nil }
            tokenRequests.withValue { $0 += 1 }
            return .init(statusCode: 401, headers: nil, body: Data("denied".utf8))
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HTTPStubURLProtocol.self]
        executor = TPPNetworkExecutor(credentialsProvider: nil, cachingStrategy: .ephemeral,
                                      sessionConfiguration: config,
                                      accountsManager: library, delegateQueue: nil)
        let prompts = signInPrompts
        executor.presentSignInAfterRefusedRefresh = { prompts.withValue { $0 += 1 } }
    }

    override func tearDown() {
        HTTPStubURLProtocol.reset()
        executor = nil
        super.tearDown()
    }

    private static func tokenAuth(tokenURL: URL) throws -> AccountDetails.Authentication {
        let json = """
        {"type": "http://thepalaceproject.org/authtype/basic-token",
         "links": [{"rel": "authenticate", "href": "\(tokenURL.absoluteString)"}]}
        """
        let auth = try JSONDecoder().decode(OPDS2AuthenticationDocument.Authentication.self, from: Data(json.utf8))
        return AccountDetails.Authentication(auth: auth)
    }

    private func keptRequest() -> URLRequest {
        PendingLibraryLogout(libraryUUID: "lib-a", url: logoutURL, authorization: "Bearer idp-token").request
    }

    private func stub(status: Int) -> LockIsolated<[URLRequest]> {
        let seen = LockIsolated<[URLRequest]>([])
        let url = logoutURL
        HTTPStubURLProtocol.register { @Sendable request in
            guard request.url == url else { return nil }
            seen.withValue { $0.append(request) }
            return .init(statusCode: status, headers: nil, body: Data("{}".utf8))
        }
        return seen
    }

    func testSender_SendsKeptBearerToLogoutURL() async {
        let seen = stub(status: 200)

        let sent = await PendingLibraryLogoutLedger.sender(executor)(keptRequest(), "lib-a")

        XCTAssertFalse(PendingLibraryLogoutLedger.needsRetry(sent.result))
        XCTAssertEqual(seen.value.map(\.url), [logoutURL])
        XCTAssertEqual(seen.value.first?.value(forHTTPHeaderField: "Authorization"), "Bearer idp-token")
    }

    func testSender_When401_ReturnsAnswerWithoutRetryOrSignInPrompt() async {
        let seen = stub(status: 401)

        let sent = await PendingLibraryLogoutLedger.sender(executor)(keptRequest(), "lib-a")

        XCTAssertFalse(PendingLibraryLogoutLedger.needsRetry(sent.result), "A 401 is the library's answer")
        XCTAssertEqual(seen.value.count, 1, "A 401 was retried")
        XCTAssertEqual(tokenRequests.value, 0, "A 401 on a background logout started a token refresh")
        XCTAssertEqual(signInPrompts.value, 0, "A background logout showed a sign-in prompt")
    }
}
