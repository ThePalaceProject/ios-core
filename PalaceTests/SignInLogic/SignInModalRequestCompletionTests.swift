//
//  SignInModalRequestCompletionTests.swift
//  PalaceTests
//
//  Every request to show the sign-in modal must complete, also when no modal
//  is shown. Callers such as the credential refresh and the borrow retry wait
//  on that completion; one that never comes leaves them waiting for good.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import Combine
import XCTest
@testable import Palace

@MainActor
final class SignInModalRequestCompletionTests: XCTestCase {

    private var container: AppContainer!

    override func setUp() {
        super.setUp()
        container = makeTestAppContainer()
        container.accountsManager._setAccountSwitchingForTesting(true)
    }

    override func tearDown() {
        container.accountsManager._setAccountSwitchingForTesting(false)
        container = nil
        super.tearDown()
    }

    /// During a library switch no modal is shown, and the request completes at once so its caller re-checks credentials.
    func testPresentSignInModal_duringAccountSwitch_completesWithoutPresenting() {
        var completions = 0

        SignInModalPresenter.presentSignInModal(libraryAccountID: "switching-library",
                                                appContainer: container) { completions += 1 }

        XCTAssertEqual(completions, 1)
    }

    /// A request that arrives while a modal is up waits for it and completes when it closes.
    func testPresentSignInModal_whileAModalIsUp_completesWhenItCloses() {
        let gate = SignInModalPresenter.gate
        XCTAssertTrue(gate.admit(nil), "precondition: no modal is up")
        defer { if gate.isPresenting { gate.close(running: nil) } }
        var completions = 0

        SignInModalPresenter.presentSignInModal(libraryAccountID: "joined-library",
                                                appContainer: container) { completions += 1 }
        let beforeClose = completions
        gate.close(running: nil)

        XCTAssertEqual(beforeClose, 0, "the request waits for the modal on screen")
        XCTAssertEqual(completions, 1, "a dropped request never completes")
    }

    /// The sheet presenter, driving the real presenter during a switch, completes each request and does not stay busy.
    func testSheetPresenter_withProductionDriverDuringAccountSwitch_completesEveryRequest() {
        let presenter = SignInModalSheetPresenter(
            appContainer: container,
            currentAccountIDProvider: { "switching-library" },
            needsAuthProvider: { _ in true },
            driver: SignInModalSheetPresenter.productionDriver)
        var completions = 0

        presenter.presentSignInModalForCurrentAccount { completions += 1 }
        presenter.presentSignInModalForCurrentAccount { completions += 1 }

        XCTAssertEqual(completions, 2, "A request that never completes leaves the presenter busy, and it then ignores every later request")
        XCTAssertNil(presenter.presentationState)
    }

    /// The presenter reports a sheet as up from the request until the sheet has
    /// closed; the book page holds its half-sheet on this signal.
    func testSheetPresenter_isPresentingPublisher_followsTheSheetFromRequestToClose() {
        var closeSheet: (() -> Void)?
        let presenter = SignInModalSheetPresenter(
            appContainer: container,
            currentAccountIDProvider: { "is-presenting" },
            needsAuthProvider: { _ in true },
            driver: { _, _, completion in closeSheet = completion })
        var values: [Bool] = []
        let watch = presenter.isPresentingPublisher.sink { values.append($0) }
        defer { watch.cancel() }

        presenter.presentSignInModalForCurrentAccount(completion: nil)
        XCTAssertEqual(values, [false, true])

        closeSheet?()
        XCTAssertEqual(values, [false, true, false])
    }

}
