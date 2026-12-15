//
//  FixtureLibrarySteps.swift
//  PalaceUITests
//
//  The fixture library from `journey_sign_in_and_borrow` and the steps that
//  several journeys share: signing in, borrowing its one book, and borrowing
//  and opening the audiobook the audiobook scenarios list instead.
//

import XCTest

enum FixtureLibrary {
    static let scenario = "journey_sign_in_and_borrow"
    static let libraryID = "urn:uuid:7f1d8a52-3b0e-4c86-9a5e-1f2a3b4c5d6e"
    static let libraryName = "Fixture Public Library"
    static let bookID = "urn:palace-fixtures:book:quiet-harbors"
    static let bookTitle = "A Field Guide to Quiet Harbors"
    static let barcode = "23333000000001"
    static let pin = "1234"
}

/// The one audiobook the `journey_audiobook_*` scenarios list.
enum FixtureLibraryAudiobook {
    static let bookID = "urn:palace-fixtures:book:still-water"
    static let title = "Still Water"
    /// Serves the track, so the book plays.
    static let playbackScenario = "journey_audiobook_playback"
    /// The scenarios' track, and so the chapter, is 600 s long.
    static let chapterSeconds: TimeInterval = 600
    /// Read as `as? Bool`, so it must arrive as a plist boolean, not the string
    /// "YES"; without it the remote config decides which player opens.
    static let inAppPlayerArguments = ["-RemoteFeatureFlags.inAppPlaybackNavLocalOverride", "<true/>"]
}

extension JourneyTestCase {

    /// Borrows the audiobook, opens it in the in-app player from My Books and
    /// waits until playback has moved the position.
    func openPlayingAudiobook() -> XCUIElement {
        launch(scenario: FixtureLibraryAudiobook.playbackScenario, resetState: true,
               arguments: FixtureLibraryAudiobook.inAppPlayerArguments)
        signInWithLibraryCard()
        borrowAudiobookFromDetailPage()
        let bar = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", SpokenText.AudiobookPlayer.seekBarLabel)).firstMatch
        step("Open the audiobook from My Books and let it play") {
            openTab(AccessibilityID.TabBar.myBooksTab)
            waitUntil(NSPredicate(format: "enabled == true"), on: shelfListenButton(), "the shelf's Listen button is not ready")
            shelfListenButton().tap()
            waitFor(bar, "the player shows no seek bar", timeout: 60)
            waitFor(app.buttons[SpokenText.AudiobookPlayer.pauseLabel], "the player never started playing", timeout: 60)
            let started = elapsedSeconds(bar)
            let advanced = NSPredicate { _, _ in self.elapsedSeconds(bar) > started }
            // The fixture track can take a while to start on a loaded machine.
            waitUntil(advanced, on: bar, "the position did not advance, so the track is not playing", timeout: 30)
        }
        return bar
    }

    /// `gesture` moves the position near `fraction` of the chapter, and the bar
    /// then keeps advancing.
    func assertSeeks(_ bar: XCUIElement, to fraction: Double, by gesture: () -> Void) {
        let target = Int(fraction * FixtureLibraryAudiobook.chapterSeconds)
        let timeout: TimeInterval = 30
        // Playback alone must not be able to carry the position into the window.
        let start = elapsedSeconds(bar)
        XCTAssertFalse((target - 2 * Int(timeout)...target + 2 * Int(timeout)).contains(start),
                       "the position is already near \(target) s, at \(start) s")
        let began = Date()
        gesture()
        // The track plays on after the seek, so the position may lead the target
        // by the time that has passed, however slow the machine is.
        let landed = NSPredicate { _, _ in
            let played = Int(Date().timeIntervalSince(began))
            return (target - 5...target + played + 5).contains(self.elapsedSeconds(bar))
        }
        guard XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: landed, object: bar)], timeout: timeout) == .completed else {
            return XCTFail("the bar did not seek near \(target) s; it went from \(start) s to \(elapsedSeconds(bar)) s")
        }
        let afterSeek = elapsedSeconds(bar)
        let advanced = NSPredicate { _, _ in self.elapsedSeconds(bar) > afterSeek }
        waitUntil(advanced, on: bar, "the bar stopped following playback at \(afterSeek) s", timeout: timeout)
    }

    /// Chapter seconds from the seek bar's value, "15%, 1:30".
    func elapsedSeconds(_ bar: XCUIElement) -> Int {
        let value = (bar.value as? String) ?? ""
        let time = value.split(separator: ",").last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return time.split(separator: ":").compactMap { Int($0) }.reduce(0) { $0 * 60 + $1 }
    }

    /// Signs in from Settings and waits until the account shows as signed in.
    func signInWithLibraryCard() {
        step("Sign in with a library card") {
            openTab(AccessibilityID.TabBar.settingsTab)
            tapWhenHittable(app.descendants(matching: .any)[AccessibilityID.Settings.manageLibrariesButton],
                            "Settings has no Libraries row")
            // The selected row's checkmark image carries the row's identifier
            // too, so the identifier can match two elements.
            waitFor(app.descendants(matching: .any)
                        .matching(identifier: "\(AccessibilityID.Libraries.row).\(FixtureLibrary.libraryID)").firstMatch,
                    "the fixture library is not in the Libraries list")
            tapWhenHittable(app.staticTexts[FixtureLibrary.libraryName].firstMatch, "the fixture library row takes no taps")

            let barcode = waitFor(app.textFields[AccessibilityID.SignIn.barcodeField], "no barcode field")
            tapWhenHittable(barcode, "the barcode field takes no taps")
            barcode.typeText(FixtureLibrary.barcode)
            // iOS 26 publishes a field's accessibility value a moment after
            // typeText returns, so an immediate read can show only the first
            // character. Wait for it to settle, then compare exactly: a dropped
            // keystroke would otherwise reach the server as a different card.
            settle(barcode, until: NSPredicate(format: "value == %@", FixtureLibrary.barcode))
            XCTAssertEqual(barcode.value as? String, FixtureLibrary.barcode,
                           "the typed barcode did not land exactly")
            let pin = app.secureTextFields[AccessibilityID.SignIn.pinField]
            tapWhenHittable(waitFor(pin, "no PIN field"), "the PIN field takes no taps")
            pin.typeText(FixtureLibrary.pin)
            // A secure field exposes only its masking characters, so compare the length.
            settle(pin, until: NSPredicate { field, _ in
                ((field as? XCUIElement)?.value as? String)?.count == FixtureLibrary.pin.count
            })
            XCTAssertEqual((pin.value as? String)?.count, FixtureLibrary.pin.count,
                           "the typed PIN did not land with every character")
            // Before the tap: a sign-in the server accepts can still fail a
            // check below, and the teardown must sign out even then. Signing
            // out an account that is not signed in finds "Sign in" and stops.
            signedInToFixtureLibrary = true
            let signInButton = app.buttons[AccessibilityID.SignIn.signInButton]
            revealLikeAPatron(signInButton, named: "Sign in")
            tapWhenHittable(signInButton, "the Sign in button takes no taps")
        }

        step("Settings shows the patron as signed in") {
            let signInButton = app.buttons[AccessibilityID.SignIn.signInButton]
            waitUntil(NSPredicate(format: "label == %@", "Sign out"), on: signInButton,
                      "the account never reached the signed-in state")
            XCTAssertFalse(app.textFields[AccessibilityID.SignIn.barcodeField].isEnabled,
                           "a signed-in account locks the barcode field")
        }
    }

    /// Brings `element` on screen the way a patron would: scroll the form up,
    /// then close the keyboard with a downward swipe and scroll again. At the
    /// largest text size on a 6.3-inch screen the keyboard covers the Sign in
    /// button. The keyboard's return key ("Go") would submit the form, so it is
    /// not used to close it.
    private func revealLikeAPatron(_ element: XCUIElement, named name: String,
                                   file: StaticString = #filePath, line: UInt = #line) {
        waitFor(element, "no \(name) button", file: file, line: line)
        let form = app.collectionViews.firstMatch
        let scrolledIntoView = {
            for _ in 0..<4 {
                if self.becomesHittable(element) { return true }
                form.swipeUp()
            }
            return self.becomesHittable(element)
        }
        if scrolledIntoView() { return }
        form.swipeDown()
        if scrolledIntoView() { return }
        let arguments = app.launchArguments
        let sizeIndex = arguments.firstIndex(of: "-UIPreferredContentSizeCategoryName").map { $0 + 1 }
        let contentSize = sizeIndex.flatMap { $0 < arguments.count ? arguments[$0] : nil } ?? "the default text size"
        let device = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? UIDevice.current.model
        XCTFail("\(name) not reachable at \(contentSize) on \(device) after scrolling and dismissing the keyboard",
                file: file, line: line)
    }

    private func becomesHittable(_ element: XCUIElement, within timeout: TimeInterval = 2) -> Bool {
        let hittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isHittable == true"), object: element)
        return XCTWaiter().wait(for: [hittable], timeout: timeout) == .completed
    }

    /// Signs out of the fixture library from Settings, the way a patron does,
    /// and waits until the account offers Sign in again. Returns whether it got
    /// there; the teardown uses it and decides what a miss means.
    func signOutOfFixtureLibrary(timeout: TimeInterval = 30) -> Bool {
        let settingsTab = app.tabBars.buttons[AccessibilityID.TabBar.settingsTab]
        guard settingsTab.waitForExistence(timeout: timeout), settingsTab.isHittable else { return false }
        settingsTab.tap()
        let libraries = app.descendants(matching: .any)[AccessibilityID.Settings.manageLibrariesButton]
        guard libraries.waitForExistence(timeout: timeout), libraries.isHittable else { return false }
        libraries.tap()
        let row = app.staticTexts[FixtureLibrary.libraryName].firstMatch
        guard row.waitForExistence(timeout: timeout), row.isHittable else { return false }
        row.tap()
        let button = app.buttons[AccessibilityID.SignIn.signInButton]
        guard button.waitForExistence(timeout: timeout) else { return false }
        if button.label == "Sign out" {
            button.tap()
            let confirm = app.alerts["Sign out"].buttons["Sign out"]
            guard confirm.waitForExistence(timeout: timeout) else { return false }
            confirm.tap()
            // A sync still running at launch adds a second warning alert whose
            // destructive button also reads "Sign out"; confirm that one too.
            let second = app.alerts.buttons["Sign out"]
            if second.waitForExistence(timeout: 5), second.isHittable {
                second.tap()
            }
        }
        let signedOut = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Sign in"),
                                                  object: button)
        return XCTWaiter().wait(for: [signedOut], timeout: timeout) == .completed
    }

    /// Borrows the book from its detail page, checks the loan sheet, and dismisses it.
    func borrowFixtureBookFromDetailPage() {
        step("Borrow the book from its detail page") {
            openTab(AccessibilityID.TabBar.catalogTab)
            dismissSavePasswordPromptIfShown()
            // The row's centre holds its Get button; the title opens the detail page.
            let row = waitFor(app.buttons[AccessibilityID.BookList.cell(FixtureLibrary.bookID)],
                              "the catalog does not list the book")
            tapWhenHittable(row.staticTexts[FixtureLibrary.bookTitle], "the catalog row's title takes no taps")
            waitFor(app.staticTexts[AccessibilityID.BookDetail.title], "the book detail page did not open")
            XCTAssertEqual(app.staticTexts[AccessibilityID.BookDetail.title].label, FixtureLibrary.bookTitle)
            // The catalog row underneath has its own Get button; tap the one on screen.
            let get = app.buttons.matching(identifier: AccessibilityID.BookDetail.getButton)
            waitFor(get.firstMatch, "the book offers no Get button")
            hittable(get, "the detail page's Get button is not on screen").tap()
            waitFor(app.buttons[AccessibilityID.BookDetail.readButton],
                    "the borrowed book never became readable", timeout: 60)
        }

        step("The loan sheet confirms the borrow") {
            waitFor(loanSheetText("Borrowed until"), "no loan confirmation after the borrow")
            XCTAssertTrue(loanSheetText(FixtureLibrary.bookTitle).exists, "the loan sheet names a different book")
            let title = loanSheetText(FixtureLibrary.bookTitle).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            title.press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.99)))
            waitUntil(NSPredicate(format: "exists == false"), on: loanSheetText("Borrowed until"),
                      "the loan sheet did not dismiss")
        }
    }

    /// The loan sheet's elements carry its identifier themselves.
    private func loanSheetText(_ label: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "identifier == %@ AND label == %@",
                                             AccessibilityID.BookDetail.halfSheet, label)).firstMatch
    }

    /// Borrows the audiobook from its detail page and dismisses the loan sheet.
    func borrowAudiobookFromDetailPage() {
        step("Borrow the audiobook from its detail page") {
            openTab(AccessibilityID.TabBar.catalogTab)
            dismissSavePasswordPromptIfShown()
            let row = waitFor(app.buttons[AccessibilityID.BookList.cell(FixtureLibraryAudiobook.bookID)],
                              "the catalog does not list the audiobook")
            // An audiobook row reads its title as "Still Water. Audiobook."
            tapWhenHittable(row.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", FixtureLibraryAudiobook.title)).firstMatch,
                            "the catalog row's title takes no taps")
            waitFor(app.staticTexts[AccessibilityID.BookDetail.title], "the book detail page did not open")
            XCTAssertTrue(app.staticTexts[AccessibilityID.BookDetail.title].label.hasPrefix(FixtureLibraryAudiobook.title),
                          "the detail page shows '\(app.staticTexts[AccessibilityID.BookDetail.title].label)'")
            let get = app.buttons.matching(identifier: AccessibilityID.BookDetail.getButton)
            waitFor(get.firstMatch, "the audiobook offers no Get button")
            hittable(get, "the detail page's Get button is not on screen").tap()
            waitFor(app.buttons[AccessibilityID.BookDetail.listenButton],
                    "the borrowed audiobook never became listenable", timeout: 60)
        }

        step("Dismiss the loan sheet") {
            let borrowedUntil = loanSheetText("Borrowed until")
            waitFor(borrowedUntil, "no loan confirmation after the borrow")
            let title = loanSheetText(FixtureLibraryAudiobook.title).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            title.press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.99)))
            waitUntil(NSPredicate(format: "exists == false"), on: borrowedUntil, "the loan sheet did not dismiss")
        }
    }

    /// The My Books shelf row's Listen button. Opens start here rather than on
    /// the detail page, which in the DRM build first activates Adobe DRM and
    /// stops when the fixture library cannot.
    func shelfListenButton() -> XCUIElement {
        let shelf = waitFor(app.descendants(matching: .any)[AccessibilityID.MyBooks.gridView], "My Books shows no shelf")
        let listen = shelf.buttons.matching(identifier: AccessibilityID.BookDetail.listenButton).firstMatch
        return waitFor(listen, "the shelf offers no Listen button")
    }
}
