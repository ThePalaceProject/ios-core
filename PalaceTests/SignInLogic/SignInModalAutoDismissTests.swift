//
//  SignInModalAutoDismissTests.swift
//  PalaceTests
//
//  The sign-in sheet closes itself when the account becomes signed in. At
//  launch that can happen while the sheet's own alert is still pending
//  (Crashlytics fe741015); the sheet must close once, without UIKit throwing.
//

import XCTest
import UIKit
@testable import Palace

@MainActor
final class SignInModalAutoDismissTests: XCTestCase {

    private var window: UIWindow?

    override func tearDown() {
        if let window {
            // Drain pending main-queue hops so nothing presents after teardown,
            // then release the window so it cannot stay key for a later test.
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            window.rootViewController?.dismiss(animated: false, completion: nil)
            window.isHidden = true
            window.rootViewController = nil
            window.resignKey()
            self.window = nil
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        super.tearDown()
    }

    // MARK: - Helpers

    private final class CountingRoot: UIViewController {
        private(set) var dismissCalls = 0
        override func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
            dismissCalls += 1
            super.dismiss(animated: flag, completion: completion)
        }
    }

    private func makeRoot() -> CountingRoot {
        let root = CountingRoot()
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow(frame: UIScreen.main.bounds)
        }
        window.rootViewController = root
        window.makeKeyAndVisible()
        self.window = window
        return root
    }

    /// Spins the main run loop until `condition` holds or `timeout` passes.
    @discardableResult
    private func spin(until condition: () -> Bool, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        return condition()
    }

    private func presentProductionSheet(on root: UIViewController,
                                        publisher: UserAccountPublisher,
                                        dismisser: SignInModalDismisser = SignInModalDismisser(),
                                        onDidFullyDismiss: @escaping () -> Void) -> UIViewController {
        let container = makeTestAppContainer(userAccountPublisher: publisher)
        let modal = SignInModalPresenter.makeSignInModalController(
            libraryAccountID: "urn:uuid:not-loaded-at-launch",
            appContainer: container,
            dismisser: dismisser,
            onDidFullyDismiss: onDidFullyDismiss
        )
        root.present(modal, animated: true)
        return modal
    }

    /// A transition coordinator whose `animate` refuses to queue and never
    /// runs its completion.
    private final class RefusingCoordinator: NSObject, UIViewControllerTransitionCoordinator {
        private(set) var animateCalls = 0
        func animate(alongsideTransition animation: ((UIViewControllerTransitionCoordinatorContext) -> Void)?,
                     completion: ((UIViewControllerTransitionCoordinatorContext) -> Void)? = nil) -> Bool {
            animateCalls += 1
            return false
        }
        func animateAlongsideTransition(in view: UIView?,
                                        animation: ((UIViewControllerTransitionCoordinatorContext) -> Void)?,
                                        completion: ((UIViewControllerTransitionCoordinatorContext) -> Void)? = nil) -> Bool { false }
        func notifyWhenInteractionEnds(_ handler: @escaping (UIViewControllerTransitionCoordinatorContext) -> Void) {}
        func notifyWhenInteractionChanges(_ handler: @escaping (UIViewControllerTransitionCoordinatorContext) -> Void) {}
        var isAnimated: Bool { true }
        var presentationStyle: UIModalPresentationStyle { .formSheet }
        var initiallyInteractive: Bool { false }
        var isInterruptible: Bool { false }
        var isInteractive: Bool { false }
        var isCancelled: Bool { false }
        var transitionDuration: TimeInterval { 0.3 }
        var percentComplete: CGFloat { 0 }
        var completionVelocity: CGFloat { 1 }
        var completionCurve: UIView.AnimationCurve { .easeInOut }
        func viewController(forKey key: UITransitionContextViewControllerKey) -> UIViewController? { nil }
        func view(forKey key: UITransitionContextViewKey) -> UIView? { nil }
        var containerView: UIView { UIView() }
        var targetTransform: CGAffineTransform { .identity }
    }

    /// Reports `stub` as its coordinator until the stub has been asked to animate.
    private final class StubCoordinatorSheet: UIViewController {
        let stub = RefusingCoordinator()
        var reportsStub = false
        override var transitionCoordinator: UIViewControllerTransitionCoordinator? {
            if reportsStub && stub.animateCalls == 0 { return stub }
            return super.transitionCoordinator
        }
    }

    /// Reports a presentation in flight without a transition coordinator.
    private final class PresentingWithoutCoordinatorSheet: UIViewController {
        var reportsBeingPresented = false
        override var isBeingPresented: Bool { reportsBeingPresented || super.isBeingPresented }
    }

    // MARK: - Production sheet

    /// A sheet opened because the stored credentials were refused stays open
    /// when another request, still carrying the old token, succeeds and marks
    /// the account signed in again: the patron has not signed in on it.
    func testSelfHeal_After_RefusedRefresh_DoesNotDismissSheet() {
        let publisher = UserAccountPublisher()
        let root = makeRoot()
        var dismissals = 0
        let modal = presentProductionSheet(on: root, publisher: publisher) { dismissals += 1 }
        XCTAssertTrue(spin(until: { root.presentedViewController === modal && !modal.isBeingPresented }, timeout: 10))

        let account = TPPUserAccountMock()
        account.setAuthToken("token", barcode: "barcode", pin: "pin", expirationDate: nil)
        publisher.updateState(from: account)

        XCTAssertFalse(spin(until: { root.dismissCalls > 0 || dismissals > 0 || root.presentedViewController !== modal },
                            timeout: 3),
                       "the sheet closed although the patron did not sign in on it")
    }

    /// A sign-in in the sheet that ends without signing in (the server refused
    /// the new credentials) leaves the sheet open.
    func testAutoDismiss_WhenSignInInSheetEndsNotSignedIn_KeepsSheetOpen() {
        let publisher = UserAccountPublisher()
        let root = makeRoot()
        var dismissals = 0
        let dismisser = SignInModalDismisser()
        let modal = presentProductionSheet(on: root, publisher: publisher, dismisser: dismisser) { dismissals += 1 }
        XCTAssertTrue(spin(until: { root.presentedViewController === modal && !modal.isBeingPresented }, timeout: 10))

        dismisser.signInCompleted(authState: .credentialsStale)

        XCTAssertFalse(spin(until: { root.dismissCalls > 0 || dismissals > 0 || root.presentedViewController !== modal },
                            timeout: 3),
                       "the sheet closed although the sign-in did not succeed")
    }

    /// A sign-in completed on the sheet's own account page closes the sheet and
    /// then runs the caller's completion (the borrow waiting on the sign-in).
    /// This goes through the page's view model, so both links count: the sheet
    /// handing the page its completion, and the page handing it to the model.
    func testSignInOnSheet_ClosesSheetAndRunsCallerCompletion() {
        let publisher = UserAccountPublisher()
        let root = makeRoot()
        let container = makeTestAppContainer(userAccountPublisher: publisher)
        let signedIn = TPPUserAccount.CredentialSnapshot(
            hasCredentials: true, hasAuthToken: false, authState: .loggedIn,
            barcode: "01230000000237", pin: "1234", authToken: nil, authDefinition: nil, cookies: nil)
        let accountPage = AccountDetailViewModel(
            libraryAccountID: "urn:uuid:not-loaded-at-launch",
            accountsManager: container.accountsManager,
            bookRegistry: container.bookRegistry,
            downloadCenter: container.downloadCenter,
            settings: container.settings,
            userAccountPublisher: publisher,
            drmAuthorizerProvider: { nil },
            credentialSnapshotProvider: { _ in signedIn },
            appNetwork: SignInAppNetworkSpy())
        var callerCompletions = 0
        let modal = SignInModalPresenter.makeSignInModalController(
            libraryAccountID: "urn:uuid:not-loaded-at-launch",
            appContainer: container,
            accountViewModel: accountPage
        ) { callerCompletions += 1 }
        root.present(modal, animated: true)
        XCTAssertTrue(spin(until: { accountPage.onSignInCompleted != nil }, timeout: 10),
                      "the account page never received the sheet's sign-in completion")

        accountPage.businessLogicDidCompleteSignIn(accountPage.businessLogic)

        XCTAssertTrue(spin(until: { callerCompletions == 1 && root.presentedViewController == nil }, timeout: 10),
                      "the sheet stayed open after a sign-in on it")
    }

    /// With no library account loaded the sheet raises its "connection failed"
    /// alert as it appears. A sign-in that lands before that alert is shown
    /// must close the sheet once, after the alert has been presented.
    func testAutoDismiss_WhenSignedInWhileSheetRaisesAlert_ClosesSheetOnce() {
        let publisher = UserAccountPublisher()
        let root = makeRoot()
        var dismissals = 0
        let dismisser = SignInModalDismisser()
        let modal = presentProductionSheet(on: root, publisher: publisher, dismisser: dismisser) { dismissals += 1 }

        // The sheet's view enters the window at the start of its transition;
        // AccountDetailView requests the alert from onAppear a few turns later.
        XCTAssertTrue(spin(until: { modal.viewIfLoaded?.window != nil }, timeout: 10))
        spin(until: { false }, timeout: 0.05)
        XCTAssertTrue(modal.isBeingPresented, "the sheet finished presenting, so the race was not set up")
        XCTAssertNil(modal.presentedViewController, "the alert is already up, so the race was not set up")

        dismisser.signInCompleted(authState: .loggedIn)

        var sawAlert = false
        let closed = spin(until: {
            if modal.presentedViewController is UIAlertController { sawAlert = true }
            return dismissals > 0 && root.presentedViewController == nil
        }, timeout: 10)
        XCTAssertTrue(sawAlert, "the sheet never presented its alert, so the race was not exercised")
        XCTAssertTrue(closed, "the sheet did not close after sign-in")
        XCTAssertEqual(dismissals, 1)
        XCTAssertEqual(root.dismissCalls, 1)
    }

    /// After one sheet closed itself, a second sheet presented on the same
    /// root also closes on sign-in.
    func testAutoDismiss_AfterEarlierAutoDismiss_ClosesRepresentedSheet() {
        let publisher = UserAccountPublisher()
        let root = makeRoot()
        var firstDismissals = 0
        let firstDismisser = SignInModalDismisser()
        let first = presentProductionSheet(on: root, publisher: publisher, dismisser: firstDismisser) { firstDismissals += 1 }
        XCTAssertTrue(spin(until: { root.presentedViewController === first && !first.isBeingPresented }, timeout: 10))
        firstDismisser.signInCompleted(authState: .loggedIn)
        XCTAssertTrue(spin(until: { firstDismissals == 1 && root.presentedViewController == nil }, timeout: 10))

        var secondDismissals = 0
        let secondDismisser = SignInModalDismisser()
        let second = presentProductionSheet(on: root, publisher: publisher, dismisser: secondDismisser) { secondDismissals += 1 }
        XCTAssertTrue(spin(until: { root.presentedViewController === second && !second.isBeingPresented }, timeout: 10))
        secondDismisser.signInCompleted(authState: .loggedIn)

        XCTAssertTrue(spin(until: { secondDismissals == 1 && root.presentedViewController == nil }, timeout: 10),
                      "the re-presented sheet did not close after sign-in")
        XCTAssertEqual(firstDismissals, 1)
    }

    // MARK: - SignInModalDismisser

    /// No alert: a close requested while the sheet animates in runs once the
    /// presentation has finished.
    func testDismisser_DuringSheetPresentationWithoutAlert_ClosesSheetOnce() {
        let root = makeRoot()
        let sheet = UIViewController()
        sheet.modalPresentationStyle = .formSheet
        let dismisser = SignInModalDismisser()
        dismisser.controller = sheet
        root.present(sheet, animated: true)

        dismisser.dismissWhenSettled()

        XCTAssertTrue(spin(until: { root.presentedViewController == nil }, timeout: 10))
        XCTAssertEqual(root.dismissCalls, 1)
    }

    /// Cancel while an auto-close is waiting: the two requests close the sheet once.
    func testDismisser_SecondRequestDuringWait_ClosesSheetOnce() {
        let root = makeRoot()
        let sheet = UIViewController()
        sheet.modalPresentationStyle = .formSheet
        let dismisser = SignInModalDismisser()
        dismisser.controller = sheet
        root.present(sheet, animated: true)

        dismisser.dismissWhenSettled()
        dismisser.dismissWhenSettled()

        XCTAssertTrue(spin(until: { root.presentedViewController == nil }, timeout: 10))
        spin(until: { false }, timeout: 0.3)
        XCTAssertEqual(root.dismissCalls, 1)
    }

    /// A coordinator that refuses to queue the completion must not leave the
    /// sheet open over a signed-in app.
    func testDismisser_WhenCoordinatorRefusesCompletion_StillClosesSheet() {
        let root = makeRoot()
        let sheet = StubCoordinatorSheet()
        let shown = expectation(description: "sheet shown")
        root.present(sheet, animated: false) { shown.fulfill() }
        wait(for: [shown], timeout: 10)  // STARVE-001-OK: UIKit's own non-animated present completion on the main run loop; no background work
        let dismisser = SignInModalDismisser()
        dismisser.controller = sheet
        sheet.reportsStub = true

        dismisser.dismissWhenSettled()

        XCTAssertTrue(spin(until: { root.presentedViewController == nil }, timeout: 5),
                      "the sheet stayed open after the coordinator refused the completion")
        XCTAssertEqual(sheet.stub.animateCalls, 1)
    }

    /// A presentation in flight without a coordinator holds the close until
    /// it ends.
    func testDismisser_WhilePresentationInFlightWithoutCoordinator_WaitsThenCloses() {
        let root = makeRoot()
        let sheet = PresentingWithoutCoordinatorSheet()
        let shown = expectation(description: "sheet shown")
        root.present(sheet, animated: false) { shown.fulfill() }
        wait(for: [shown], timeout: 10)  // STARVE-001-OK: UIKit's own non-animated present completion on the main run loop; no background work
        let dismisser = SignInModalDismisser()
        dismisser.controller = sheet
        sheet.reportsBeingPresented = true

        dismisser.dismissWhenSettled()
        spin(until: { false }, timeout: 0.2)
        XCTAssertEqual(root.dismissCalls, 0, "closed while a presentation was in flight")

        sheet.reportsBeingPresented = false
        XCTAssertTrue(spin(until: { root.presentedViewController == nil }, timeout: 5))
        XCTAssertEqual(root.dismissCalls, 1)
    }

    /// A presentation that starts on the turn after a quiet check (as
    /// SwiftUI's alert does after the sheet's transition) holds the close.
    func testDismisser_WhenPresentationStartsOnNextTurn_WaitsForIt() {
        let root = makeRoot()
        let sheet = PresentingWithoutCoordinatorSheet()
        let shown = expectation(description: "sheet shown")
        root.present(sheet, animated: false) { shown.fulfill() }
        wait(for: [shown], timeout: 10)  // STARVE-001-OK: UIKit's own non-animated present completion on the main run loop; no background work
        let dismisser = SignInModalDismisser()
        dismisser.controller = sheet
        DispatchQueue.main.async { sheet.reportsBeingPresented = true }

        dismisser.dismissWhenSettled()
        XCTAssertEqual(root.dismissCalls, 0, "closed before a quiet second turn")
        spin(until: { false }, timeout: 0.2)
        XCTAssertEqual(root.dismissCalls, 0, "closed while the next-turn presentation was in flight")

        sheet.reportsBeingPresented = false
        XCTAssertTrue(spin(until: { root.presentedViewController == nil }, timeout: 5))
        XCTAssertEqual(root.dismissCalls, 1)
    }
}
