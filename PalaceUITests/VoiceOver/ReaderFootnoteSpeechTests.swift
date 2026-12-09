//
//  ReaderFootnoteSpeechTests.swift
//  PalaceUITests
//
//  What VoiceOver says at a footnote and an endnote in the EPUB reader. The
//  fixture's Chapter Three marks up its footnote like the DAISY reading-420
//  test: a doc-noteref link around a <sup> number, a doc-footnote aside, and a
//  doc-backlink at the start of the note. Chapter Two links to an endnote in a
//  separate Notes document, and to a second endnote that has no backlink.
//  The reader labels these with aria-label, moves focus when a link is followed
//  and adds a way back to a note with no backlink (TPPReaderFootnoteAccessibility).
//

import XCTest

final class ReaderFootnoteSpeechTests: VoiceOverSpeechTestCase {

    private let chapter = "Chapter Three: The Slipway"
    private let endnoteChapter = "Chapter Two: The Lantern Room"

    /// Walks the footnote the way a VoiceOver patron does: swipe to the
    /// reference, touch it, double-tap it, read on, and return by the backlink.
    func testFootnote_FollowedWithVoiceOver_IsAnnouncedAndReturns() throws {
        launch(scenario: FixtureLibrary.scenario, resetState: true)
        signInWithLibraryCard()
        borrowFixtureBookFromDetailPage()
        step("Open the book at \(chapter)") { openChapter(chapter) }
        try startVoiceOver()
        // From here each criterion reports on its own; one failing must not
        // hide the result of the next.
        continueAfterFailure = true

        var referenceUtterance: String?
        try step("Swiping reaches the reference and speaks it as a footnote reference") {
            referenceUtterance = try expectSpoken(where: { $0.contains("Link") || $0.contains("link") },
                                                  described: "a link in \(chapter)")
            XCTAssertTrue(referenceUtterance?.hasPrefix(SpokenText.Footnote.referenceLabel) == true,
                          "the reference was spoken as \"\(referenceUtterance ?? "nothing")\"")
        }

        let reference = app.webViews.links[SpokenText.Footnote.referenceLabel].firstMatch
        try step("Touching the reference speaks it as a footnote reference") {
            waitFor(reference, "the page has no link labelled \(SpokenText.Footnote.referenceLabel)")
            reference.tap()
            let spoken = try speech.current()
            XCTAssertTrue(spoken.contains(SpokenText.Footnote.referenceLabel),
                          "touching the reference spoke \"\(spoken)\"")
        }

        try step("Double-tapping the reference moves focus into the note and announces it") {
            reference.doubleTap()
            XCTAssertEqual(try currentAfterFocusSettles(), SpokenText.Footnote.noteArrival)
        }

        try step("The note the link scrolled to sits below the navigation bar") {
            let backlink = app.webViews.links[SpokenText.Footnote.backlinkLabel].firstMatch
            waitFor(backlink, "the note has no link labelled \(SpokenText.Footnote.backlinkLabel)")
            assertBelowNavigationBar(backlink, "the footnote's backlink")
        }

        try step("The next swipes read the note's backlink, then the note's own text") {
            let first = try speech.next()
            XCTAssertTrue(first.hasPrefix(SpokenText.Footnote.backlinkLabel),
                          "the first swipe after the note label spoke \"\(first)\"")
            let second = try speech.next()
            XCTAssertTrue(second.hasPrefix(SpokenText.Footnote.noteTextStart),
                          "the second swipe after the note label spoke \"\(second)\"")
        }

        try step("The backlink returns focus to the reference") {
            let back = try speech.previous()
            XCTAssertTrue(back.hasPrefix(SpokenText.Footnote.backlinkLabel), "swiping back spoke \"\(back)\"")
            let backlink = app.webViews.links[SpokenText.Footnote.backlinkLabel].firstMatch
            waitFor(backlink, "the note has no link labelled \(SpokenText.Footnote.backlinkLabel)")
            backlink.doubleTap()
            // Compared with what the swipe spoke at the reference, so this step
            // checks where focus lands, not the label.
            let spoken = try currentAfterFocusSettles()
            XCTAssertEqual(spoken, referenceUtterance, "after the backlink VoiceOver is not on the reference")
        }
    }

    /// The same walk for an endnote, whose note is in another document: the
    /// reference is spoken as a footnote reference, following it lands on the
    /// note and reads its text, and its backlink returns to the reference.
    func testEndnote_FollowedWithVoiceOver_ReadsTheNoteAndReturns() throws {
        launch(scenario: FixtureLibrary.scenario, resetState: true)
        signInWithLibraryCard()
        borrowFixtureBookFromDetailPage()
        step("Open the book at \(endnoteChapter)") { openChapter(endnoteChapter) }
        try startVoiceOver()
        continueAfterFailure = true

        var referenceUtterance: String?
        try step("Swiping reaches the endnote reference and speaks it as a footnote reference") {
            referenceUtterance = try expectSpoken(where: { $0.contains("Link") || $0.contains("link") },
                                                  described: "a link in \(endnoteChapter)")
            XCTAssertTrue(referenceUtterance?.hasPrefix(SpokenText.Endnote.referenceLabel) == true,
                          "the reference was spoken as \"\(referenceUtterance ?? "nothing")\"")
        }

        let reference = app.webViews.links[SpokenText.Endnote.referenceLabel].firstMatch
        try step("Double-tapping the reference opens the Notes document with focus on the note") {
            waitFor(reference, "the page has no link labelled \(SpokenText.Endnote.referenceLabel)")
            reference.tap()
            _ = try speech.current()
            reference.doubleTap()
            let spoken = try current(until: { !$0.contains("Link") })
            XCTAssertEqual(spoken, SpokenText.Endnote.noteArrival)
        }

        try step("The next swipe reads the note's own text") {
            let next = try speech.next()
            XCTAssertTrue(next.contains(SpokenText.Endnote.noteTextStart),
                          "the swipe after the note label spoke \"\(next)\"")
        }

        try step("The backlink returns focus to the reference in \(endnoteChapter)") {
            let next = try speech.next()
            XCTAssertTrue(next.hasPrefix(SpokenText.Endnote.backlinkLabel), "the swipe after the note text spoke \"\(next)\"")
            let backlink = app.webViews.links[SpokenText.Endnote.backlinkLabel].firstMatch
            waitFor(backlink, "the note has no link labelled \(SpokenText.Endnote.backlinkLabel)")
            assertBelowNavigationBar(backlink, "the endnote's backlink")
            backlink.doubleTap()
            // The backlink loads the chapter again, so VoiceOver adds its
            // first-stop hint to the reference.
            let expected = referenceUtterance.map { "\($0) \(SpokenText.Endnote.newDocumentHint)" }
            let spoken = try current(until: { $0 == expected })
            XCTAssertEqual(spoken, expected, "after the backlink VoiceOver is not on the reference")
        }
    }

    /// An endnote with no backlink: the reader adds a "Back to text" link at
    /// the end of the note, and following it returns focus to the reference
    /// and announces the return.
    func testEndnoteWithoutBacklink_FollowedWithVoiceOver_OffersBackToTextAndReturns() throws {
        typealias Spoken = SpokenText.EndnoteWithoutBacklink
        launch(scenario: FixtureLibrary.scenario, resetState: true)
        signInWithLibraryCard()
        borrowFixtureBookFromDetailPage()
        step("Open the book at \(endnoteChapter)") { openChapter(endnoteChapter) }
        try startVoiceOver()
        continueAfterFailure = true

        var referenceUtterance: String?
        try step("Swiping reaches the reference and speaks it as a footnote reference") {
            referenceUtterance = try expectSpoken(where: { $0.hasPrefix(Spoken.referenceLabel) },
                                                  described: "the second note reference in \(endnoteChapter)")
            XCTAssertTrue(referenceUtterance?.hasPrefix(Spoken.referenceLabel) == true,
                          "the reference was spoken as \"\(referenceUtterance ?? "nothing")\"")
        }

        let reference = app.webViews.links[Spoken.referenceLabel].firstMatch
        try step("Double-tapping the reference opens the Notes document with focus on the note") {
            waitFor(reference, "the page has no link labelled \(Spoken.referenceLabel)")
            reference.tap()
            _ = try speech.current()
            reference.doubleTap()
            let spoken = try current(until: { $0 == Spoken.noteArrival })
            XCTAssertEqual(spoken, Spoken.noteArrival)
        }

        // About a second after the jump VoiceOver can move to the back button;
        // the reader brings it back to the note. Waiting past that point makes
        // the next swipe show where focus ended up.
        try step("Focus stays on the note, and the next swipe reads the note's own text") {
            _ = XCTWaiter().wait(for: [XCTestExpectation(description: "focus settles")], timeout: 3)
            let next = try speech.next()
            XCTAssertTrue(next.contains(Spoken.noteTextStart), "the swipe after the note label spoke \"\(next)\"")
        }

        try step("The swipe after the note's text reaches the reader's Back to text link") {
            let next = try speech.next()
            XCTAssertTrue(next.hasPrefix(Spoken.returnLinkLabel), "the swipe after the note's text spoke \"\(next)\"")
        }

        try step("Back to text returns focus to the reference and announces the return") {
            let link = app.webViews.links[Spoken.returnLinkLabel].firstMatch
            guard link.waitForExistence(timeout: Self.defaultTimeout) else {
                XCTFail("the note has no link labelled \(Spoken.returnLinkLabel)")
                return
            }
            link.doubleTap()
            // A chapter loaded again adds VoiceOver's first-stop hint to
            // the reference, so the reference is matched by its start.
            let reference = referenceUtterance ?? Spoken.referenceLabel
            let heard = try utterances(within: 20) { heard in
                heard.contains { $0.hasPrefix(reference) } && heard.contains(Spoken.returnAnnouncement)
            }
            XCTAssertTrue(heard.contains { $0.hasPrefix(reference) },
                          "after Back to text VoiceOver is not on the reference; heard \(heard)")
            XCTAssertTrue(heard.contains(Spoken.returnAnnouncement),
                          "the return was not announced; heard \(heard)")
            // current() keeps the last utterance, so the order shows that
            // focus reached the reference before the announcement.
            let landed = heard.firstIndex { $0.hasPrefix(reference) }
            let announced = heard.firstIndex(of: Spoken.returnAnnouncement)
            if let landed, let announced {
                XCTAssertLessThan(landed, announced, "heard \(heard)")
            }
        }
    }

    // MARK: - Helpers

    /// Reads the current speech four times a second until `done` holds for
    /// what was heard or `seconds` pass, and returns each change in order.
    /// `current()` reports announcements as well as the focused element.
    private func utterances(within seconds: TimeInterval, until done: ([String]) -> Bool) throws -> [String] {
        var heard: [String] = []
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            let spoken = try speech.current()
            if heard.last != spoken { heard.append(spoken) }
            if done(heard) { break }
            _ = XCTWaiter().wait(for: [XCTestExpectation(description: "speech moves on")], timeout: 0.25)
        }
        return heard
    }

    /// With VoiceOver on the reader keeps its navigation bar shown, and a
    /// synthesized double tap activates what is under the element's centre, so
    /// an element under the bar is clipped for sighted readers and its centre
    /// tap reaches the bar.
    private func assertBelowNavigationBar(_ element: XCUIElement, _ what: String,
                                          file: StaticString = #filePath, line: UInt = #line) {
        let bar = app.navigationBars.firstMatch
        waitFor(bar, "the reader shows no navigation bar")
        XCTAssertGreaterThanOrEqual(element.frame.minY, bar.frame.maxY,
                                    "\(what) at \(element.frame) is under the navigation bar at \(bar.frame)",
                                    file: file, line: line)
    }

    /// Reads the current element once a second until `matches` holds or five
    /// readings pass, and returns the last reading.
    private func current(until matches: (String) -> Bool) throws -> String {
        var spoken = try speech.current()
        for _ in 0..<5 where !matches(spoken) {
            _ = XCTWaiter().wait(for: [XCTestExpectation(description: "focus moves")], timeout: 1)
            spoken = try speech.current()
        }
        return spoken
    }

    private func openChapter(_ chapter: String) {
        openTab(AccessibilityID.TabBar.myBooksTab)
        let shelf = waitFor(app.descendants(matching: .any)[AccessibilityID.MyBooks.gridView], "My Books shows no shelf")
        waitFor(shelf.buttons.matching(identifier: AccessibilityID.BookDetail.readButton).firstMatch,
                "the shelf offers no Read button").tap()
        waitFor(app.webViews.staticTexts["Chapter One: The Breakwater"].firstMatch, "the reader shows no page")
        // The reader hides its controls while reading; a tap in the middle shows
        // them, and a tap that lands while the page settles is lost.
        let toc = app.buttons["Table of contents"]
        let deadline = Date().addingTimeInterval(Self.defaultTimeout)
        while !(toc.exists && toc.isHittable), Date() < deadline {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            _ = toc.waitForExistence(timeout: 3)
        }
        toc.tap()
        waitFor(app.staticTexts[chapter], "the table of contents does not list \(chapter)").tap()
        waitFor(app.webViews.staticTexts[chapter].firstMatch, "the reader did not move to \(chapter)")
    }

    /// Following a link moves focus from page script after the scroll ends, so
    /// the first reading can still be the link. Reads again until it changes.
    private func currentAfterFocusSettles() throws -> String {
        var spoken = try speech.current()
        for _ in 0..<5 where spoken.contains("Link") || spoken.contains("link") {
            _ = XCTWaiter().wait(for: [XCTestExpectation(description: "focus moves")], timeout: 1)
            spoken = try speech.current()
        }
        return spoken
    }
}
