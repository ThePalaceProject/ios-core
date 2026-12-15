//
//  AudiobookCloseMidLoadJourneyTests.swift
//  PalaceUITests
//
//  A patron opens an audiobook and closes the player while it is still loading
//  (PP-5302). The `journey_audiobook_close_mid_load` scenario holds the first
//  open's bearer-token fulfil request, so the close always lands mid-load.
//

import XCTest

private enum FixtureAudiobook {
    static let scenario = "journey_audiobook_close_mid_load"
    /// The scenario holds the first open's fulfil request this long.
    static let holdSeconds: TimeInterval = 15
}

final class AudiobookCloseMidLoadJourneyTests: JourneyTestCase {

    /// Closing the player mid-load returns the patron to a usable shelf with
    /// no spinner or error left behind, also after a second open. In Debug,
    /// `openAudiobook`'s local `loader` outlives the await, so the released-loader
    /// exit is out of reach here; `AudiobookLoaderReleasedMidLoadTests` covers it.
    func testClosingThePlayerWhileItLoads_LeavesTheBookReadyToOpenAgain() {
        // The loading shell and its close button belong to the in-app player.
        launch(scenario: FixtureAudiobook.scenario, resetState: true,
               arguments: FixtureLibraryAudiobook.inAppPlayerArguments)
        signInWithLibraryCard()
        borrowAudiobookFromDetailPage()

        step("Open the audiobook from My Books; it is still loading") {
            openTab(AccessibilityID.TabBar.myBooksTab)
            waitUntil(NSPredicate(format: "enabled == true"), on: shelfListenButton(), "the shelf's Listen button is not ready")
            shelfListenButton().tap()
            waitFor(app.descendants(matching: .any)[playerLoadingLabel], "the player never showed its loading state")
        }

        step("Close the player while it loads") {
            let close = app.buttons["Close"].firstMatch
            waitFor(close, "the loading player offers no Close button").tap()
            // Well inside the hold, so the player can only have gone because of the close.
            waitUntil(NSPredicate(format: "exists == false"), on: app.descendants(matching: .any)[playerLoadingLabel],
                      "Close did not dismiss the loading player", timeout: 5)
        }

        step("My Books is usable again, with no spinner or error") {
            let listen = shelfListenButton()
            waitUntil(NSPredicate(format: "enabled == true"), on: listen,
                      "the Listen button stayed busy after the player closed",
                      timeout: FixtureAudiobook.holdSeconds + Self.defaultTimeout)
            XCTAssertEqual(listen.activityIndicators.count, 0, "the Listen button still shows a spinner")
            XCTAssertFalse(app.descendants(matching: .any)[playerLoadingLabel].exists, "the player's loading state is still on screen")
            assertNoLoadErrorShown()
        }

        // This step shows the shelf stays usable with no error after a second
        // open; it cannot tell a finished load from a quietly cancelled one.
        // AudiobookSessionManagerStopDuringLoadTests covers those late results.
        step("Opening the book again leaves a usable shelf with no error") {
            shelfListenButton().tap()
            // The scenario holds this open briefly too, so the loading player is
            // reliably on screen and proves the tap started an open.
            let loading = app.descendants(matching: .any)[playerLoadingLabel]
            waitFor(loading, "the second open never showed the loading player")
            waitUntil(NSPredicate(format: "exists == false"), on: loading, "the second open's loading player never cleared")
            dismissAudiobookUnavailableAlerts()
            waitUntil(NSPredicate(format: "enabled == true"), on: shelfListenButton(), "the Listen button stayed busy after the second open")
            XCTAssertEqual(shelfListenButton().activityIndicators.count, 0, "the Listen button still shows a spinner")
            assertNoLoadErrorShown()
        }
    }

    // MARK: - Steps

    private let playerLoadingLabel = "Loading…"

    /// Test artefact, not the behaviour under test: AVPlayer cannot fetch the
    /// fixture audio, so the bound player fails. That ends in zero or more
    /// "Audiobook Unavailable" alerts, depending on whether AVPlayer reported
    /// playing first; only that alert is dismissed here. A first-play failure
    /// re-opens the book once before the alert (PP-4973), so it can arrive
    /// several seconds after the loading player clears; the wait covers that.
    private func dismissAudiobookUnavailableAlerts() {
        let unavailable = app.alerts["Audiobook Unavailable"]
        var dismissed = 0
        while dismissed < 5, unavailable.waitForExistence(timeout: 15) {
            unavailable.buttons["OK"].tap()
            dismissed += 1
            // A queued copy can replace it at once, so this wait may time out.
            _ = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"),
                                                                 object: unavailable)], timeout: 2)
        }
        XCTAssertFalse(unavailable.exists, "the Audiobook Unavailable alert kept coming back")
    }

    private func assertNoLoadErrorShown() {
        XCTAssertEqual(app.alerts.count, 0, "an alert is on screen: \(app.alerts.firstMatch.label)")
        for text in ["Load cancelled", "Playback failed"] {
            XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.exists,
                           "the screen reports '\(text)'")
        }
    }
}
