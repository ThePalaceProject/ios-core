//
//  DRMAdversarialTests.swift
//  PalaceTests
//
//  Adversarial / negative-path tests for DRM acquisition and fulfillment.
//  These tests PASS by confirming that DRM-protected content is rejected
//  when license, passphrase, or signature constraints are violated.
//
//  Hermetic — uses HTTPStubURLProtocol for any network and on-disk fixtures
//  for license/EPUB payloads. No live DRM servers are contacted.
//

import XCTest
import PalaceCatalog
import PalaceBookModel
import PalaceBookRegistry
@testable import Palace

@MainActor
final class DRMAdversarialTests: XCTestCase {

    private var session: URLSession!
    /// Per-test isolated container — built via `makeTestAppContainer()` so
    /// each test method gets a fresh service graph (no cross-test pollution
    /// through `AppContainer._cached`).
    private var appContainer: AppContainer!

    override func setUp() {
        super.setUp()
        HTTPStubURLProtocol.reset()
        session = URLSession.stubbedSession()
        appContainer = makeTestAppContainer()
    }

    override func tearDown() {
        HTTPStubURLProtocol.reset()
        session = nil
        appContainer = nil
        super.tearDown()
    }

    // MARK: - Adobe DRM: missing/invalid license

    func testAdobe_epubWithoutValidLicense_openFails() throws {
        #if FEATURE_DRM_CONNECTOR
        // Build an EPUB-shaped temp file with no rights.xml / no ACSM payload.
        let bogusEPUB = try makeTempFile(ext: "epub", contents: Data("PK\u{03}\u{04}not-a-real-epub".utf8))
        defer { try? FileManager.default.removeItem(at: bogusEPUB) }

        let service = AdobeDRMLibraryService()

        // canFulfill is the entry seam. An EPUB without an ACSM should NOT be fulfillable
        // by the Adobe service (which targets `.acsm`), and `fulfill` on such a file
        // must throw rather than silently producing a publication.
        XCTAssertFalse(
            service.canFulfill(bogusEPUB),
            "Adobe DRM must not claim ability to fulfill an arbitrary EPUB without an ACSM license."
        )
        #else
        throw XCTSkip("FEATURE_DRM_CONNECTOR disabled — Adobe DRM not linkable in this build.")
        #endif
    }

    // MARK: - LCP: passphrase / expiry / wrong-passphrase

    func testLCP_publicationWithoutPassphrase_returnsAuthRequired() throws {
        #if LCP
        let service = LCPLibraryService()
        // A bare .epub (no .lcpl sidecar, no passphrase prompt fulfilled) must NOT
        // be claimed as fulfillable by the LCP service. canFulfill is the public
        // negative-side check.
        let plainEPUB = try makeTempFile(ext: "epub", contents: Data("not-lcp".utf8))
        defer { try? FileManager.default.removeItem(at: plainEPUB) }

        XCTAssertFalse(
            service.canFulfill(plainEPUB),
            "LCP must not fulfill an EPUB without a passphrase / license sidecar."
        )
        #else
        throw XCTSkip("LCP feature flag disabled — LCPLibraryService not linkable.")
        #endif
    }

    // MARK: - Adobe DRM: on-demand activation at download fulfillment time

    /// A downloaded Adobe ACSM must pass through device activation before it is
    /// fulfilled, and fulfillment must use the IDs of the account the dispatcher was given.
    func testAdobe_fulfillmentPath_callsEnsureDeviceActivated() async throws {
        #if FEATURE_DRM_CONNECTOR
        let account = TPPUserAccountMock()
        account.setUserID("adobe-user-1")
        account.setDeviceID("adobe-device-1")
        let adobe = AdobeActivationSpy(activationError: nil)
        let fulfilled = expectation(description: "ACSM fulfilled")
        adobe.onFulfill = { fulfilled.fulfill() }
        let fixture = try AdobeDispatchFixture(account: account, adobe: adobe)
        defer { fixture.cleanUp() }

        _ = await fixture.dispatchAdobe()
        await fulfillment(of: [fulfilled], timeout: 5)

        XCTAssertEqual(adobe.calls, [
            .activate(licensorGracePeriod: 0),
            .fulfill(acsm: fixture.acsmData, tag: fixture.book.identifier,
                     userID: "adobe-user-1", deviceID: "adobe-device-1")
        ], "activation must run, without a licensor wait, before the ACSM is fulfilled")
        XCTAssertTrue(fixture.delegate.alertErrors.isEmpty)
        #else
        throw XCTSkip("FEATURE_DRM_CONNECTOR disabled — Adobe DRM not linkable in this build.")
        #endif
    }

    /// When activation fails (for example, no Adobe licensor for the account), the
    /// ACSM is never fulfilled; the book is marked failed and the typed error reaches the alert.
    func testAdobe_fulfillmentPath_whenActivationFails_failsDownloadWithoutFulfilling() async throws {
        #if FEATURE_DRM_CONNECTOR
        let adobe = AdobeActivationSpy(activationError: PalaceError.drm(.noActivation))
        let fixture = try AdobeDispatchFixture(account: TPPUserAccountMock(), adobe: adobe)
        defer { fixture.cleanUp() }
        let alerted = expectation(description: "activation failure alerted")
        fixture.delegate.onAlert = { alerted.fulfill() }

        _ = await fixture.dispatchAdobe()
        await fulfillment(of: [alerted], timeout: 5)

        XCTAssertEqual(adobe.calls, [.activate(licensorGracePeriod: 0)])
        XCTAssertEqual(fixture.registry.state(for: fixture.book.identifier), .downloadFailed)
        guard case .drm(.noActivation)? = fixture.delegate.alertErrors.first as? PalaceError else {
            return XCTFail("expected PalaceError.drm(.noActivation) at the alert; got \(fixture.delegate.alertErrors)")
        }
        #else
        throw XCTSkip("FEATURE_DRM_CONNECTOR disabled — Adobe DRM not linkable in this build.")
        #endif
    }

    /// PP-3649 contract: after activation moved ahead of fulfillment, an
    /// Adobe "no authorization present" callback must NOT reauthenticate or
    /// present anything — it only logs, because reaching it means the device
    /// was deauthorized mid-download (rare) and a modal there is confusing.
    ///
    /// This test previously called the method on `MyBooksDownloadCenter` and
    /// asserted nothing ("if we got here without a crash, the test passes").
    /// The method moved to `AdobeDRMHandler` in the Phase 7 decomposition
    /// (#890) and the call site rotted — invisibly, because PalaceTests did
    /// not define FEATURE_DRM_CONNECTOR, so this whole body compiled to the
    /// `#else` skip. Now it drives the real owner and asserts the actual
    /// contract: zero delegate interactions.
    func testAdobe_didIgnoreFulfillment_doesNotReauthenticateOrAlert() {
        #if FEATURE_DRM_CONNECTOR
        let spy = NoAuthorizationDelegateSpy()
        let handler = AdobeDRMHandler(delegate: spy)

        handler.didIgnoreFulfillmentWithNoAuthorizationPresent()

        XCTAssertEqual(spy.calls, [],
                       "a no-authorization callback must not reach the delegate at all — "
                       + "any call here is a sign-in modal or download failure the patron should not see")
        #endif
    }

    // MARK: - Helpers

    private func makeTempFile(ext: String, contents: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(ext)
        try contents.write(to: url)
        return url
    }
}

#if FEATURE_DRM_CONNECTOR
/// Records every delegate interaction so "did nothing" is assertable.
private final class NoAuthorizationDelegateSpy: AdobeDRMHandlerDelegate {
    private(set) var calls: [String] = []
    let bookRegistry: TPPBookRegistryProvider = TPPBookRegistryMock()

    func fileUrl(for identifier: String) -> URL? { calls.append("fileUrl"); return nil }
    func failDownloadWithAlert(for book: TPPBook, withMessage message: String?) { calls.append("failDownloadWithAlert") }
    /// Mirrors `MyBooksDownloadCenter.markDownloadSuccessful`, which writes the
    /// state as well as announcing. Recording the call alone cannot show the
    /// `.unregistered` to `.downloadSuccessful` move the handler must not make.
    func markDownloadSuccessful(for book: TPPBook) {
        calls.append("markDownloadSuccessful")
        bookRegistry.setState(.downloadSuccessful, for: book.identifier)
    }
    func handleAdobeDownloadProgress(_ progress: Double, for tag: String) { calls.append("handleAdobeDownloadProgress") }
}
#endif

#if FEATURE_DRM_CONNECTOR
/// Stands in for the Adobe service so the dispatcher's activation and fulfillment
/// calls are recorded without reaching RMSDK or the live account in the keychain.
private final class AdobeActivationSpy: AdobeDRMService, @unchecked Sendable {
    enum Call: Equatable {
        case activate(licensorGracePeriod: TimeInterval)
        case fulfill(acsm: Data, tag: String, userID: String?, deviceID: String?)
    }

    private let callLock = NSLock()
    private var recorded: [Call] = []
    private let activationError: Error?
    var onFulfill: (() -> Void)?

    var calls: [Call] { callLock.withLock { recorded } }

    init(activationError: Error?) {
        self.activationError = activationError
        super.init(activationCoordinator: AdobeActivationCoordinator())
    }

    override func ensureDeviceActivated(licensorGracePeriod: TimeInterval = 0) async throws {
        callLock.withLock { recorded.append(.activate(licensorGracePeriod: licensorGracePeriod)) }
        if let activationError { throw activationError }
    }

    override func fulfill(withACSMData acsmData: Data, tag: String, userID: String?, deviceID: String?) {
        callLock.withLock { recorded.append(.fulfill(acsm: acsmData, tag: tag, userID: userID, deviceID: deviceID)) }
        onFulfill?()
    }
}

private final class AlertRecordingDispatchDelegate: RightsManagementDispatcherDelegate {
    private(set) var alertErrors: [Error?] = []
    var onAlert: (() -> Void)?

    func logBookDownloadFailure(_ book: TPPBook, reason: String, downloadTask: URLSessionTask, metadata: [String: Any]?) {}
    func fulfillLCPLicense(fileUrl: URL, forBook book: TPPBook, downloadTask: URLSessionDownloadTask) {}
    func failDownloadWithAlert(for book: TPPBook, withMessage message: String?) {}
    func alertForProblemDocument(_ problemDoc: TPPProblemDocument?, error: Error?, book: TPPBook) {
        alertErrors.append(error)
        onAlert?()
    }
}

/// A dispatcher wired only to fakes, plus a non-PDF ACSM on disk for the `.adobe` arm.
@MainActor
private struct AdobeDispatchFixture {
    let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
    let registry = TPPBookRegistryMock()
    let delegate = AlertRecordingDispatchDelegate()
    let acsmData = Data("<fulfillmentToken><dc:format>application/epub+zip</dc:format></fulfillmentToken>".utf8)
    let acsmURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("drm-adversarial-\(UUID().uuidString).acsm")
    let dispatcher: RightsManagementDispatcher

    init(account: TPPUserAccountMock, adobe: AdobeDRMService) throws {
        try acsmData.write(to: acsmURL)
        registry.addBook(book, state: .downloading)
        dispatcher = RightsManagementDispatcher(
            stateManager: DownloadStateManager(),
            fileOps: NoFileOps(),
            bookRegistry: registry,
            userAccountProvider: { account },
            adobeDRMService: adobe
        )
        dispatcher.delegate = delegate
    }

    func dispatchAdobe() async -> RightsManagementDispatchResult {
        await dispatcher.dispatch(
            book: book,
            task: URLSession(configuration: .ephemeral).downloadTask(with: acsmURL),
            location: acsmURL,
            session: URLSession(configuration: .ephemeral),
            rights: .adobe,
            failureError: nil
        )
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: acsmURL)
    }
}

private final class NoFileOps: BackgroundDownloadFileOps {
    func replaceBook(_ book: TPPBook, withFileAtURL sourceLocation: URL, forDownloadTask downloadTask: URLSessionDownloadTask) -> Bool { false }
    func moveFile(at sourceLocation: URL, toDestinationForBook book: TPPBook, forDownloadTask downloadTask: URLSessionDownloadTask) -> Bool { false }
}
#endif
