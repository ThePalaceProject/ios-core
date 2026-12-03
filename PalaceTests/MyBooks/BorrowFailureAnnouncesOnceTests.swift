//
//  BorrowFailureAnnouncesOnceTests.swift
//  PalaceTests
//
//  The borrow-failure publish must not announce: the alert
//  path already posts the same string to VoiceOver, and the announcer's dedup
//  cannot see that post because it goes straight to UIAccessibility. This
//  drives the real `MyBooksDownloadCenter` publish wiring rather than a
//  stand-in, so restoring the announcing call fails here. The alert goes to a
//  recorder, so nothing is presented on the shared window.
//

import XCTest
import Combine
import UIKit
import PalaceCatalog
import PalaceBookModel
import PalacePreferences
@testable import Palace

@MainActor
final class BorrowFailureAnnouncesOnceTests: XCTestCase {

    /// Counts what reaches `UIAccessibility`, through the one seam
    /// `TPPAccessibilityAnnouncementCenter` exposes for it.
    private final class AnnouncementRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var messages: [String] = []

        func record(_ message: String) {
            lock.lock(); defer { lock.unlock() }
            messages.append(message)
        }

        var all: [String] {
            lock.lock(); defer { lock.unlock() }
            return messages
        }

        /// The borrow lifecycle announces starting as well as failing; this is
        /// the slice the duplicate would land in.
        var failureAnnouncements: [String] {
            all.filter { $0.localizedCaseInsensitiveContains("fail") }
        }
    }

    /// Records each borrow-failed alert the download centre asks to present,
    /// in place of a UIKit presentation on the shared window.
    private final class BorrowAlertRecorder {
        private(set) var alerts: [(title: String, message: String, bookIdentifier: String)] = []

        @MainActor func present(title: String, message: String, originalError: NSError?,
                                problemDocument: TPPProblemDocument?, book: TPPBook,
                                retryAction: (() -> Void)?) {
            alerts.append((title, message, book.identifier))
        }
    }

    private var recorder: AnnouncementRecorder!
    private var alertRecorder: BorrowAlertRecorder!

    override func setUp() {
        super.setUp()
        recorder = AnnouncementRecorder()
        alertRecorder = BorrowAlertRecorder()
    }

    override func tearDown() {
        recorder = nil
        alertRecorder = nil
        super.tearDown()
    }

    /// A borrow failure must reach VoiceOver once. Two utterances is what the
    /// publish produced while it went through `publishAndAnnounceError`:
    /// `announceStatus` renders `"<title>. <message>"`, byte-identical to the
    /// string `TPPAlertUtils` posts directly for the same alert.
    func testBorrowFailure_announcesOnce_throughTheRealDownloadCentreWiring() async throws {
        let recorder = self.recorder!
        let announcer = TPPAccessibilityAnnouncementCenter(
            postHandler: { _, message in recorder.record(message) },
            isVoiceOverRunning: { true },
            // Zero the dedup window and the transition settle so the count is
            // the number of announcements attempted, not a timing artifact.
            deduplicationInterval: 0,
            transitionSettleDelay: 0
        )

        // Fires at the top of `borrowAsync`, before any network, and routes to
        // the same `showBorrowError` the real failures use.
        //
        // Scoped to its own defaults suite, never `.standard`: this flag makes
        // every borrow throw a simulated 500, and `MyBooksDownloadCenter` hands
        // the instance straight to `BorrowOperation`, so the scope holds. The
        // domain is removed even if an assertion below throws.
        let suiteName = "pp5407.announceonce.\(UUID().uuidString)"
        let scopedDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { scopedDefaults.removePersistentDomain(forName: suiteName) }
        let debugSettings = DebugSettings(defaults: scopedDefaults)
        debugSettings.simulatedBorrowError = .genericServerError

        // A mock registry, so this suite reads no production object graph it
        // does not need. The publish closure is the real one the download
        // center builds; the alert goes to the recorder.
        let alertRecorder = self.alertRecorder!
        let downloadCenter = MyBooksDownloadCenter(
            bookRegistry: TPPBookRegistryMock(),
            accessibilityAnnouncements: announcer,
            downloadAnnouncementService: DownloadAnnouncementService(announcer: announcer),
            presentBorrowErrorAlert: alertRecorder.present,
            debugSettings: debugSettings
        )

        // Also pin that the closure still PUBLISHES. Counting announcements
        // alone passes just as well if the body is emptied to `{ _ in }`, which
        // the compiler cannot catch — the parameter would still be supplied.
        var published: [DownloadErrorInfo] = []
        let subscription = downloadCenter.downloadErrorPublisher.sink { published.append($0) }
        defer { subscription.cancel() }

        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        do {
            _ = try await downloadCenter.borrowAsync(book, attemptDownload: false)
            XCTFail("the simulated borrow error must throw")
        } catch {
            // Expected — the announcement count below is the assertion.
        }

        // The lifecycle also announces the borrow STARTING, which is a separate
        // and wanted utterance; only the failure ones are counted here.
        await awaitConditionAsync { !recorder.failureAnnouncements.isEmpty }

        XCTAssertEqual(published.count, 1,
                       "the borrow failure must still reach downloadErrorPublisher — that publish is what unsticks the half-sheet")
        XCTAssertEqual(published.first?.kind, .borrow)
        XCTAssertEqual(published.first?.presentsAlert, false,
                       "the alert is already on screen; a subscriber raising a second one is the defect this flag prevents")
        XCTAssertEqual(
            recorder.failureAnnouncements.count, 1,
            "one borrow failure, one announcement — got \(recorder.all). The alert path posts "
            + "its own, so publishing through publishAndAnnounceError reads the failure twice."
        )

        // The failure still raises exactly one alert for this book. The
        // presentation itself (and the VoiceOver post it makes) is covered by
        // `TPPAlertUtilsTests`.
        XCTAssertEqual(alertRecorder.alerts.count, 1, "one borrow failure, one alert")
        XCTAssertEqual(alertRecorder.alerts.first?.bookIdentifier, book.identifier)
        XCTAssertFalse(alertRecorder.alerts.first?.message.isEmpty ?? true)
    }

    /// Without an injected presenter, a borrow failure shows the borrow-failed
    /// alert on the key window's top controller through `BorrowErrorAlert.present`.
    func testBorrowFailure_withTheDefaultPresenter_presentsTheAlertOnTheKeyWindow() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.mainWindowScene, "the test host has no window scene")
        let previousKeyWindow = UIApplication.shared.mainKeyWindow
        // A key window of the test's own, so the alert never lands on the
        // shared app window and is removed by this test.
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            root.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }

        let suiteName = "announceonce.default.\(UUID().uuidString)"
        let scopedDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { scopedDefaults.removePersistentDomain(forName: suiteName) }
        let debugSettings = DebugSettings(defaults: scopedDefaults)
        debugSettings.simulatedBorrowError = .genericServerError
        let downloadCenter = MyBooksDownloadCenter(
            bookRegistry: TPPBookRegistryMock(),
            debugSettings: debugSettings
        )

        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        do {
            _ = try await downloadCenter.borrowAsync(book, attemptDownload: false)
            XCTFail("the simulated borrow error must throw")
        } catch {
            // Expected.
        }
        // The alert is presented in the one main-queue hop the presenter schedules.
        await drainMainQueueAsync()

        let alert = try XCTUnwrap(root.presentedViewController as? UIAlertController,
                                  "the default presenter must show the borrow-failed alert")
        XCTAssertEqual(alert.title, Strings.MyDownloadCenter.borrowFailed)
        // UIKit ignores a dismiss while the presentation is still animating.
        await awaitConditionAsync(timeout: 30) { !alert.isBeingPresented }
    }
}
