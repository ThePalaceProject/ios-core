//
//  SignInModalAutoDismissTests.swift
//  PalaceTests
//
//  The sign-in sheet closes itself when the account becomes signed in. At
//  launch that can happen while the sheet's own alert is still animating in
//  (Crashlytics fe741015); the sheet must close without UIKit throwing.
//

import XCTest
import UIKit
@testable import Palace

@MainActor
final class SignInModalAutoDismissTests: XCTestCase {

    private var window: UIWindow?

    override func tearDown() async throws {
        if let window {
            window.rootViewController?.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            self.window = nil
        }
        try await super.tearDown()
    }

    private func makeRoot() -> UIViewController {
        let root = UIViewController()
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
    private func spin(until condition: () -> Bool, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        return condition()
    }

    /// With no library account loaded the sheet raises its "connection failed"
    /// alert as it appears. A sign-in that lands before that alert is shown
    /// must still close the sheet once, and leave nothing presented.
    func testAutoDismiss_WhenSignedInWhileSheetRaisesAlert_ClosesSheetOnce() {
        let publisher = UserAccountPublisher()
        let container = makeTestAppContainer(userAccountPublisher: publisher)
        let root = makeRoot()
        var dismissals = 0
        let modal = SignInModalPresenter.makeSignInModalController(
            libraryAccountID: "urn:uuid:not-loaded-at-launch",
            appContainer: container
        ) { dismissals += 1 }

        root.present(modal, animated: true)
        // The sheet appears at the start of its transition and raises the
        // alert then; sign in while the sheet is still animating in.
        _ = spin(until: { false }, timeout: 0.15)
        XCTAssertTrue(modal.isBeingPresented, "the sheet finished presenting, so the race was not set up")

        publisher.markLoggedIn()

        let closed = spin(until: { dismissals > 0 && root.presentedViewController == nil }, timeout: 10)
        XCTAssertTrue(closed, "the sheet did not close after sign-in")
        XCTAssertEqual(dismissals, 1)
        XCTAssertNil(modal.presentingViewController)
    }
}
