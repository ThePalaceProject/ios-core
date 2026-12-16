//
//  BookReturnAlertCompletionTests.swift
//  PalaceTests
//
//  When a patron's return ends in an alert, its completion closes the half
//  sheet the alert is presented on. These tests pin that the completion waits
//  for the alert to go away, and that it runs once however the alert goes.
//

import XCTest
import PalaceBookModel
import PalaceCatalog
import PalaceDownloads
@testable import Palace
@testable import PalaceBookRegistry

@MainActor
final class BookReturnAlertCompletionTests: XCTestCase {

    private static let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
    private static let serverError = NSError(domain: "test", code: 500)

    private var registry: TPPBookRegistryMock!
    private var book: TPPBook!
    /// Alerts on screen. Emptying it releases them, as UIKit does.
    private var alerts: [UIAlertController] = []
    /// Fulfilled when an alert is shown or a return completes, whichever `waitForEvent` waits on.
    private let event = LockIsolated<XCTestExpectation?>(nil)
    private let completions = LockIsolated(0)
    private var window: UIWindow?

    override func setUp() {
        super.setUp()
        registry = TPPBookRegistryMock()
        book = Self.makeLoan()
        registry.addBook(book, state: .downloadSuccessful)
    }

    override func tearDown() {
        alerts = []
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        book = nil
        registry = nil
        super.tearDown()
    }

    // MARK: - Buttons

    func testQueuedReturn_CompletesWhenThePatronTapsOK_NotWhileTheAlertIsShown() async {
        let service = makeService(errors: [Self.offline])
        await startReturn(service)
        await settle()
        XCTAssertEqual(completions.value, 0, "completing now closes the sheet, and the alert with it")

        tap(Strings.Generic.ok)
        await settle()
        // `alerts` still holds the alert, so the tap itself completed the return.
        XCTAssertEqual(completions.value, 1)

        alerts = []
        await settle()
        XCTAssertEqual(completions.value, 1, "releasing the alert completes nothing more")
    }

    func testFailedReturn_CompletesOnceWhenThePatronChoosesCancelOrRemove() async {
        for button in [Strings.Generic.cancel, "Remove from Device"] {
            completions.value = 0
            registry.addBook(book, state: .downloadSuccessful)
            let service = makeService(errors: [Self.serverError])
            await startReturn(service)
            await settle()
            XCTAssertEqual(completions.value, 0, "\(button): the alert is still shown")

            tap(button)
            await settle()
            XCTAssertEqual(completions.value, 1, button)

            alerts = []
            await settle()
            XCTAssertEqual(completions.value, 1, "\(button): releasing the alert completes nothing more")
        }
    }

    /// Retry keeps the return going, so the completion belongs to the new attempt.
    func testFailedReturn_RetriedByThePatron_CompletesOnceAfterTheNewAttempt() async {
        let service = makeService(errors: [Self.serverError, Self.offline])
        await startReturn(service)
        var failureAlert = alerts.popLast()

        await waitForEvent { tap(Strings.MyDownloadCenter.retry, in: failureAlert) }
        XCTAssertEqual(alerts.count, 1, "the new attempt shows its own alert")
        await settle()
        failureAlert = nil
        await settle()
        XCTAssertEqual(completions.value, 0, "the new attempt's alert is still shown")

        tap(Strings.Generic.ok)
        alerts = []
        await settle()

        XCTAssertEqual(completions.value, 1)
    }

    /// UIKit runs a button's handler after its alert has left the screen.
    func testFailedReturn_WhenTheAlertIsGoneBeforeRetryRuns_LeavesTheCompletionToTheNewAttempt() async {
        let root = makeRoot()
        let service = makeService(errors: [Self.serverError, Self.offline])
        await startReturn(service)
        guard let failureAlert = alerts.popLast() else { return XCTFail("the return shows no alert") }
        await present(failureAlert, on: root)
        await dismissAlert(from: root)
        await settle()
        XCTAssertEqual(completions.value, 0, "Retry can still run")

        await waitForEvent { tap(Strings.MyDownloadCenter.retry, in: failureAlert) }
        await settle()
        XCTAssertEqual(completions.value, 0, "the new attempt's alert is still shown")

        tap(Strings.Generic.ok)
        await settle()
        XCTAssertEqual(completions.value, 1)
    }

    // MARK: - Alert gone without a tap

    /// The sheet or tab under the alert can be closed by a sync or a deep link.
    func testReturn_WhenTheAlertIsDismissedWithoutATap_CompletesOnce() async {
        for error in [Self.offline, Self.serverError] {
            completions.value = 0
            let root = makeRoot()
            // Only UIKit holds the alert, as in the app.
            let service = makeService(errors: [error]) { [event] alert in
                root.present(alert, animated: false) { Self.signal(event) }
            }
            await waitForEvent {
                service.returnBook(withIdentifier: book.identifier) { [completions, event] in
                    completions.withValue { $0 += 1 }
                    Self.signal(event)
                }
            }
            await settle()
            XCTAssertEqual(completions.value, 0, "\(error.code): the alert is still shown")

            await waitForEvent { root.dismiss(animated: false) }
            await settle()
            XCTAssertEqual(completions.value, 1, "\(error.code)")
        }
    }

    private func present(_ alert: UIAlertController, on root: UIViewController) async {
        await withCheckedContinuation { (shown: CheckedContinuation<Void, Never>) in
            root.present(alert, animated: false) { shown.resume() }
        }
    }

    private func dismissAlert(from root: UIViewController) async {
        await withCheckedContinuation { (gone: CheckedContinuation<Void, Never>) in
            root.dismiss(animated: false) { gone.resume() }
        }
    }

    /// With no root view controller the alert is dropped before it is shown.
    func testReturn_WhenTheAlertCannotBePresented_StillCompletesOnce() async {
        for error in [Self.offline, Self.serverError] {
            completions.value = 0
            let service = makeService(errors: [error]) { alert in
                TPPPresentationUtils.safelyPresent(alert, animated: false, completion: nil,
                                                   rootProvider: { nil }, scheduleAlertRetry: { _ in })
            }

            await waitForEvent {
                service.returnBook(withIdentifier: book.identifier) { [completions, event] in
                    completions.withValue { $0 += 1 }
                    Self.signal(event)
                }
            }
            await settle()

            XCTAssertEqual(completions.value, 1, "\(error.code)")
        }
    }

    // MARK: - Return run by the offline queue

    /// The queue waits for the outcome, so an open alert must not hold it.
    func testQueueReturn_WhenItFails_CompletesWhileTheAlertIsShown() async {
        let service = makeService(errors: [Self.serverError])

        await startReturn(service, origin: .offlineQueue(unreachable: {}))
        await settle()
        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(completions.value, 1)

        tap(Strings.Generic.cancel, ifItActs: true)
        alerts = []
        await settle()
        XCTAssertEqual(completions.value, 1, "closing the alert reports no second outcome")
    }

    // MARK: - Helpers

    private func makeService(errors: [Error],
                             presenter: (@MainActor @Sendable (UIAlertController) -> Void)? = nil) -> BookReturnService {
        BookReturnService(
            bookRegistry: registry,
            localContentService: LocalBookContentService(
                bookRegistry: registry,
                accountsManager: makeTestAppContainer().accountsManager,
                bookFileManager: BookFileManager(bookRegistry: registry)),
            opdsFeedService: FailingFeedFetcher(errors: errors),
            downloadAnnouncementService: DownloadAnnouncementService(),
            bookmarkDeletionLog: .shared,
            reauthenticator: TPPReauthenticatorMock(),
            userRetryTracker: UserRetryTracker(),
            userAccountProvider: { TPPUserAccountMock() },
            offlineReturnEnqueuer: { _ in true },
            offlineQueueDrainer: {},
            alertPresenter: presenter ?? { [unowned self] alert in
                alerts.append(alert)
                Self.signal(event)
            }
        )
    }

    /// Starts a return and waits for its alert.
    private func startReturn(_ service: BookReturnService, origin: ReturnOrigin = .patron) async {
        alerts = []
        await waitForEvent {
            service.returnBook(withIdentifier: book.identifier, origin: origin) { [completions] in
                completions.withValue { $0 += 1 }
            }
        }
    }

    /// Runs `start` and waits for the event it leads to. An event that never
    /// comes fails the test instead of holding the run until its time limit.
    private func waitForEvent(after start: () -> Void) async {
        let happened = expectation(description: "an alert was shown or the return completed")
        event.value = happened
        start()
        await fulfillment(of: [happened], timeout: 15)  // STARVE-001-OK: signalled by the completion, not polled // FLAKE-003-OK: the limit only bounds a completion that never comes
        event.value = nil
    }

    nonisolated private static func signal(_ event: LockIsolated<XCTestExpectation?>) {
        event.withValue { waiting in
            waiting?.fulfill()
            waiting = nil
        }
    }

    /// Lets work already handed to the main queue finish, including work that work hands on.
    private func settle() async {
        for _ in 0..<5 {
            await withCheckedContinuation { (turn: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { turn.resume() }
            }
        }
    }

    /// Runs the button's handler. `ifItActs` allows a button that only closes the alert.
    private func tap(_ title: String, in alert: UIAlertController? = nil, ifItActs: Bool = false,
                     line: UInt = #line) {
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        guard let action = (alert ?? alerts.last)?.actions.first(where: { $0.title == title }) else {
            return XCTFail("no '\(title)' button", line: line)
        }
        guard let block = action.value(forKey: "handler") else {
            if !ifItActs { XCTFail("'\(title)' does nothing", line: line) }
            return
        }
        unsafeBitCast(block as AnyObject, to: Handler.self)(action)
    }

    private static func makeLoan() -> TPPBook {
        let identifier = "loan-\(UUID().uuidString)"
        let acquisition = TPPOPDSAcquisition(
            relation: .generic,
            type: "application/epub+zip",
            hrefURL: URL(string: "https://cm.example.com/\(identifier)")!,
            indirectAcquisitions: [],
            availability: TPPOPDSAcquisitionAvailabilityUnlimited()
        )
        return TPPBook(
            acquisitions: [acquisition],
            authors: [TPPBookAuthor(authorName: "a", relatedBooksURL: nil)],
            categoryStrings: nil,
            distributor: nil,
            identifier: identifier,
            imageURL: nil,
            imageThumbnailURL: nil,
            published: nil,
            publisher: nil,
            subtitle: nil,
            summary: nil,
            title: "Test",
            updated: Date(),
            annotationsURL: nil,
            analyticsURL: nil,
            alternateURL: nil,
            relatedWorksURL: nil,
            previewLink: nil,
            seriesURL: nil,
            revokeURL: URL(string: "https://cm.example.com/\(identifier)/revoke")!,
            reportURL: nil,
            timeTrackingURL: nil,
            contributors: nil,
            bookDuration: nil,
            imageCache: MockImageCache()
        )
    }

    private func makeRoot() -> UIViewController {
        let root = UIViewController()
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        self.window = window
        return root
    }
}

/// Throws the given errors in order, one per fetch, repeating the last.
private final class FailingFeedFetcher: OPDSFeedFetching, @unchecked Sendable {
    private let errors: LockIsolated<[Error]>
    init(errors: [Error]) { self.errors = LockIsolated(errors) }

    func fetchFeed(from url: URL) async throws -> TPPOPDSFeed {
        throw errors.withValue { $0.count > 1 ? $0.removeFirst() : $0[0] }
    }
}
