//  NetworkResponderAuthChallengeWitnessTests.swift
//
//  PP-4895. URLSession calls an optional delegate method only when the delegate
//  answers `respondsToSelector:`. Under Xcode 26.2 a ClangImporter cache
//  collision with WebKit can leave the network layer's auth-challenge method
//  unmatched and absent from the ObjC runtime, with no error. These tests assert
//  the registration directly. See `DownloadAuthChallengeWitnessTests` for the
//  download-center counterpart and the full write-up.

import XCTest
import PalaceNetwork
import PalaceCatalog
@testable import Palace

@MainActor
final class NetworkResponderAuthChallengeWitnessTests: XCTestCase {

    /// Spelled as a string on purpose — `#selector` would resolve through the
    /// same Swift machinery this test is here to distrust.
    private static let authChallengeSelector = NSSelectorFromString(
        "URLSession:task:didReceiveChallenge:completionHandler:")

    private let barcode = "23456789012345"
    private let pin = "1234"

    /// `TPPNetworkResponder.credentialsProvider` is a `weak var`, so the provider
    /// has to be owned by the test. If it were a local, it would deallocate and
    /// the responder would silently fall back to the current user account —
    /// passing for the wrong reason.
    private var credentialsProvider: MockCredentialsProvider!
    private var responder: TPPNetworkResponder!
    /// The library every challenged task is sent for, and the executor that
    /// reads its hosts. The responder holds the executor weakly.
    private var library: TPPLibraryAccountMock!
    private var executor: TPPNetworkExecutor!
    private var libraryHost: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        library = TPPLibraryAccountMock()
        executor = TPPNetworkExecutor(cachingStrategy: .ephemeral, accountsManager: library, delegateQueue: nil)
        libraryHost = try XCTUnwrap(EgressHostClassifier.libraryServiceHosts(of: library.tppAccount).sorted().first)
        credentialsProvider = MockCredentialsProvider()
        credentialsProvider.username = barcode
        credentialsProvider.pin = pin
        responder = bound(TPPNetworkResponder(credentialsProvider: credentialsProvider,
                                              useFallbackCaching: false))
    }

    override func tearDown() {
        responder = nil
        credentialsProvider = nil
        executor = nil
        library = nil
        super.tearDown()
    }

    /// `responder`, reading library hosts and accounts through `executor`.
    private func bound(_ responder: TPPNetworkResponder) -> TPPNetworkResponder {
        responder.bind(to: executor)
        return responder
    }

    // MARK: - Runtime registration

    func testAuthChallengeCallback_isPresentInTheObjCRuntime() {
        // Asked of the CLASS: `instancesRespond(to:)` reads the same method list
        // `respondsToSelector:` consults, so it answers the question URLSession
        // will ask of any instance.
        XCTAssertTrue(
            TPPNetworkResponder.instancesRespond(to: Self.authChallengeSelector),
            """
            TPPNetworkResponder does not respond to \
            URLSession:task:didReceiveChallenge:completionHandler:. URLSession \
            only invokes optional delegate methods the delegate responds to, so \
            no request routed through the network layer would ever be able to \
            answer a basic-auth challenge. Check the build log for a 'nearly \
            matches optional requirement' warning on this method.
            """)
    }

    /// The redirect callback strips Authorization on cross-host hops; if it is
    /// not registered, URLSession follows redirects with every header kept.
    func testRedirectCallback_isPresentInTheObjCRuntime() {
        let selector = NSSelectorFromString(
            "URLSession:task:willPerformHTTPRedirection:newRequest:completionHandler:")
        XCTAssertTrue(TPPNetworkResponder.instancesRespond(to: selector),
                      "TPPNetworkResponder does not respond to the redirect callback; check for a 'nearly matches optional requirement' warning")
    }

    // MARK: - Credential behaviour, observed through the delegate

    func testBasicAuthChallenge_suppliesTheProviderCredential() async {
        let (disposition, credential) = await respond(to: basicAuthChallenge())

        XCTAssertEqual(disposition, .useCredential)
        XCTAssertEqual(credential?.user, barcode)
        XCTAssertEqual(credential?.password, pin)
    }

    func testBasicAuthChallenge_withNoStoredPIN_cancels() async {
        credentialsProvider.pin = nil

        let (disposition, credential) = await respond(to: basicAuthChallenge())

        XCTAssertEqual(disposition, .cancelAuthenticationChallenge)
        XCTAssertNil(credential)
    }

    func testBasicAuthChallenge_afterAPreviousFailure_cancelsInsteadOfReplaying() async {
        // Replaying credentials the server already rejected is how a patron's
        // card gets locked out.
        let (disposition, credential) = await respond(
            to: basicAuthChallenge(previousFailureCount: 1))

        XCTAssertEqual(disposition, .cancelAuthenticationChallenge)
        XCTAssertNil(credential)
    }

    func testServerTrustChallenge_defersToTheSystem() async {
        let (disposition, credential) = await respond(
            to: challenge(method: NSURLAuthenticationMethodServerTrust))

        XCTAssertEqual(disposition, .performDefaultHandling)
        XCTAssertNil(credential)
    }

    func testUnsupportedAuthenticationMethod_rejectsTheProtectionSpace() async {
        // Rejecting lets URLSession move on to another method rather than
        // handing the server a credential it did not ask for. Present at both
        // challenge sites so the two cannot answer this cell differently.
        let (disposition, credential) = await respond(
            to: challenge(method: NSURLAuthenticationMethodNTLM))

        XCTAssertEqual(disposition, .rejectProtectionSpace)
        XCTAssertNil(credential)
    }

    // MARK: - Which account answers (PP-4969)

    /// Holds the ONLY strong reference to the account-screen provider, so a test
    /// can decide exactly when it dies. The responder itself holds it weakly, and
    /// the whole point of PP-4969 is what happens after it is gone — so lifetime
    /// has to be explicit here rather than incidental. (A `() -> Void` release
    /// closure is easy to discard by accident, which drops the last reference
    /// before the assertion. Hence a named box.)
    private final class ProviderBox {
        var provider: MockCredentialsProvider?
    }

    /// Returns a responder over a releasable account-screen provider plus a
    /// distinct fallback standing in for "whatever library is current now".
    private func makeReleasableResponder() -> (TPPNetworkResponder, ProviderBox) {
        let box = ProviderBox()
        let screen = MockCredentialsProvider()
        screen.username = "screen-barcode"
        screen.pin = "screen-pin"
        box.provider = screen

        let fallback = MockCredentialsProvider()
        fallback.username = "current-library-barcode"
        fallback.pin = "current-library-pin"

        let responder = bound(TPPNetworkResponder(
            credentialsProvider: screen,
            useFallbackCaching: false,
            fallbackCredentialsProvider: { fallback }))
        return (responder, box)
    }

    func testProviderReleasedMidRequest_declinesRatherThanSendingTheCurrentLibrarysBarcode() async {
        // The heart of PP-4969. The account screen supplied the credentials and
        // has since closed. Falling back to the current library would send THAT
        // library's card to this library's server.
        let (responder, box) = makeReleasableResponder()
        box.provider = nil

        let (disposition, credential) = await respond(responder, to: basicAuthChallenge())

        XCTAssertEqual(disposition, .cancelAuthenticationChallenge,
                       "a released provider must decline, not substitute")
        XCTAssertNil(credential)
        XCTAssertNotEqual(credential?.user, "current-library-barcode",
                          "the current library's barcode must never answer another library's challenge")
    }

    func testProviderReleasedMidRequest_stillDefersOnServerTrust() async {
        // The cell a naive "cancel when the provider is gone" fix breaks.
        // Cancelling a TLS trust challenge would break every https request.
        let (responder, box) = makeReleasableResponder()
        box.provider = nil

        let (disposition, credential) = await respond(
            responder, to: challenge(method: NSURLAuthenticationMethodServerTrust))

        XCTAssertEqual(disposition, .performDefaultHandling)
        XCTAssertNil(credential)
    }

    func testProviderReleasedMidRequest_stillRejectsAnUnsupportedMethod() async {
        // The second cell a naive cancel-on-missing-provider fix would change.
        let (responder, box) = makeReleasableResponder()
        box.provider = nil

        let (disposition, _) = await respond(
            responder, to: challenge(method: NSURLAuthenticationMethodNTLM))

        XCTAssertEqual(disposition, .rejectProtectionSpace)
    }

    func testProviderStillAlive_usesItsCredentialsNotTheFallback() async {
        // Guards the other direction: the new "was it ever supplied" bookkeeping
        // must not divert a live provider to the fallback.
        let (responder, box) = makeReleasableResponder()

        let (disposition, credential) = await respond(responder, to: basicAuthChallenge())

        // Keep `box` alive ACROSS the await above. ARC guarantees a reference
        // only to its last use, so if the only mention of `box` sat before the
        // await, an optimized build could release it — and the provider with it —
        // before the challenge is answered, and this test would fail as a decline.
        // That would make it pass or fail on optimization level rather than on
        // behaviour. Both a use after the await and the explicit call below pin it.
        withExtendedLifetime(box) {}
        XCTAssertNotNil(box.provider)
        XCTAssertEqual(disposition, .useCredential)
        XCTAssertEqual(credential?.user, "screen-barcode")
        XCTAssertEqual(credential?.password, "screen-pin")
    }

    func testNoProviderEverSupplied_stillReachesTheCurrentAccount() async {
        // Every other call site in the app passes nil deliberately and relies on
        // this fallback. Declining here would break all of them, so "released"
        // and "never supplied" must stay distinguishable.
        let fallback = MockCredentialsProvider()
        fallback.username = "current-library-barcode"
        fallback.pin = "current-library-pin"
        let responder = bound(TPPNetworkResponder(
            credentialsProvider: nil,
            useFallbackCaching: false,
            fallbackCredentialsProvider: { fallback }))

        let (disposition, credential) = await respond(responder, to: basicAuthChallenge())

        XCTAssertEqual(disposition, .useCredential)
        XCTAssertEqual(credential?.user, "current-library-barcode")
    }

    func testNoProviderEverSupplied_stillDefersOnServerTrust() async {
        let (disposition, credential) = await respond(
            makeFallbackOnlyResponder(), to: challenge(method: NSURLAuthenticationMethodServerTrust))

        XCTAssertEqual(disposition, .performDefaultHandling)
        XCTAssertNil(credential)
    }

    func testNoProviderEverSupplied_stillRejectsAnUnsupportedMethod() async {
        let (disposition, _) = await respond(
            makeFallbackOnlyResponder(), to: challenge(method: NSURLAuthenticationMethodNTLM))

        XCTAssertEqual(disposition, .rejectProtectionSpace)
    }

    private func makeFallbackOnlyResponder() -> TPPNetworkResponder {
        let fallback = MockCredentialsProvider()
        fallback.username = "current-library-barcode"
        fallback.pin = "current-library-pin"
        return bound(TPPNetworkResponder(
            credentialsProvider: nil,
            useFallbackCaching: false,
            fallbackCredentialsProvider: { fallback }))
    }

    // MARK: - Which hosts are answered (PP-5639)

    /// A CDN or vendor host that answers 401 with a Basic challenge gets no
    /// card, even with a live provider for the task's library.
    func testBasicAuthChallenge_fromThirdPartyHost_cancelsWithoutCredential() async {
        let (disposition, credential) = await respond(
            to: challenge(method: NSURLAuthenticationMethodHTTPBasic, host: "cdn.vendor.test"))

        XCTAssertEqual(disposition, .cancelAuthenticationChallenge)
        XCTAssertNil(credential)
    }

    /// Only the hosts of the library stamped on the task count: a task for
    /// another library challenged by this library's host is not answered.
    func testBasicAuthChallenge_taskForAnotherLibrary_cancels() async {
        let (disposition, credential) = await respond(
            responder, to: basicAuthChallenge(), accountId: "another-library")

        XCTAssertEqual(disposition, .cancelAuthenticationChallenge)
        XCTAssertNil(credential)
    }

    /// A task that names no library has no hosts to answer for.
    func testBasicAuthChallenge_taskWithoutLibrary_cancels() async {
        let (disposition, credential) = await respond(responder, to: basicAuthChallenge(), accountId: .some(nil))

        XCTAssertEqual(disposition, .cancelAuthenticationChallenge)
        XCTAssertNil(credential)
    }

    /// With no provider and no override, the card comes from the account the
    /// task was sent for, read through the executor's accounts manager.
    func testNoProviderEverSupplied_answersWithTheTasksAccount() async {
        let account = TPPUserAccountMock()
        account._credentials = .barcodeAndPin(barcode: "task-library-barcode", pin: "task-pin")
        let requested = LockIsolated<[String]>([])
        library.userAccountResolver = { id in
            requested.withValue { $0.append(id) }
            return account
        }
        let responder = bound(TPPNetworkResponder(credentialsProvider: nil, useFallbackCaching: false))

        let (disposition, credential) = await respond(responder, to: basicAuthChallenge())

        XCTAssertEqual(disposition, .useCredential)
        XCTAssertEqual(credential?.user, "task-library-barcode")
        XCTAssertEqual(requested.value, [library.tppAccountUUID])
    }

    /// The selected library is A; a task sent for B and challenged by B's
    /// host is answered with B's card, never A's.
    func testNoProviderEverSupplied_taskForUnselectedLibrary_answersWithThatLibrarysCard() async {
        let twoLibraries = TwoLibraryAccountsMock(otherLibraryID: "library-b", otherHost: "cm.library-b.test")
        let selected = TPPUserAccountMock()
        selected._credentials = .barcodeAndPin(barcode: "library-a-barcode", pin: "a-pin")
        let other = TPPUserAccountMock()
        other._credentials = .barcodeAndPin(barcode: "library-b-barcode", pin: "b-pin")
        twoLibraries.userAccountResolver = { $0 == "library-b" ? other : selected }
        let executor = TPPNetworkExecutor(cachingStrategy: .ephemeral, accountsManager: twoLibraries, delegateQueue: nil)
        let responder = TPPNetworkResponder(credentialsProvider: nil, useFallbackCaching: false)
        responder.bind(to: executor)

        let (disposition, credential) = await respond(
            responder,
            to: challenge(method: NSURLAuthenticationMethodHTTPBasic, host: "cm.library-b.test"),
            accountId: "library-b")

        withExtendedLifetime(executor) {}
        XCTAssertNotEqual(twoLibraries.currentAccountId, "library-b")
        XCTAssertEqual(disposition, .useCredential)
        XCTAssertEqual(credential?.user, "library-b-barcode")
    }

    /// No provider, no override and no library on the task: declined rather
    /// than answered with the selected library's card.
    func testNoProviderEverSupplied_taskWithoutLibrary_cancels() async {
        let responder = bound(TPPNetworkResponder(credentialsProvider: nil, useFallbackCaching: false))

        let (disposition, credential) = await respond(responder, to: basicAuthChallenge(), accountId: .some(nil))

        XCTAssertEqual(disposition, .cancelAuthenticationChallenge)
        XCTAssertNil(credential)
    }

    // MARK: - Helpers

    /// Invokes the delegate callback and returns its answer.
    ///
    /// A direct call, not optional-requirement dispatch: optional-chaining an
    /// `async` `@objc` requirement that returns a tuple crashes swift-frontend in
    /// SILGen on Xcode 26.2. Registration is asserted separately above, via the
    /// same `respondsToSelector:` URLSession consults.
    private func respond(
        to challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        await respond(responder, to: challenge)
    }

    /// The task is stamped with `accountId`; the default is the fixture library.
    private func respond(
        _ responder: TPPNetworkResponder,
        to challenge: URLAuthenticationChallenge,
        accountId: String?? = .none
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let task = fakeDownloadTask()
        TaskProvenance.setAccount(accountId ?? library.tppAccountUUID, on: task)
        return await responder.urlSession(
            URLSession(configuration: .ephemeral),
            task: task,
            didReceive: challenge)
    }

    private func basicAuthChallenge(previousFailureCount: Int = 0) -> URLAuthenticationChallenge {
        challenge(method: NSURLAuthenticationMethodHTTPBasic,
                  previousFailureCount: previousFailureCount)
    }

    private func challenge(
        method: String,
        host: String? = nil,
        previousFailureCount: Int = 0
    ) -> URLAuthenticationChallenge {
        let protectionSpace = URLProtectionSpace(
            host: host ?? libraryHost,
            port: 443,
            protocol: "https",
            realm: "Palace",
            authenticationMethod: method)

        return URLAuthenticationChallenge(
            protectionSpace: protectionSpace,
            proposedCredential: nil,
            previousFailureCount: previousFailureCount,
            failureResponse: nil,
            error: nil,
            sender: MockChallengeSender())
    }
}

/// The fixture library is selected; one other library is served from
/// `otherHost`.
private final class TwoLibraryAccountsMock: TPPLibraryAccountMock {
    private let otherLibraryID: String
    private let otherLibrary: Account

    init(otherLibraryID: String, otherHost: String) {
        self.otherLibraryID = otherLibraryID
        let catalog = OPDS2Link(href: "https://\(otherHost)/", rel: "http://opds-spec.org/catalog")
        otherLibrary = Account(publication: OPDS2Publication(links: [catalog],
                                                             metadata: OPDS2Publication.Metadata(id: otherLibraryID,
                                                                                                 title: otherLibraryID),
                                                             images: nil),
                               imageCache: MockImageCache())
        super.init()
    }

    override func account(_ uuid: String) -> Account? {
        uuid == otherLibraryID ? otherLibrary : super.account(uuid)
    }
}
