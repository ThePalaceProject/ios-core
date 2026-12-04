//
//  ReaderFootnoteSpeechTests.swift
//  PalaceUITests
//
//  What VoiceOver says at a footnote in the EPUB reader. The fixture's
//  Chapter Three marks up its footnote like the DAISY reading-420 test: a
//  doc-noteref link around a <sup> number, a doc-footnote aside, and a
//  doc-backlink at the start of the note. The reader labels these with
//  aria-label and moves focus when a link is followed
//  (TPPReaderFootnoteAccessibility).
//

import XCTest

final class ReaderFootnoteSpeechTests: VoiceOverSpeechTestCase {

    private let chapter = "Chapter Three: The Slipway"

    /// The DAISY stylesheet wraps the number in generated "[" and "]", and
    /// VoiceOver reads the link's text pieces ("[ Link", "1 Link") instead of
    /// its aria-label. Strict: remove the expectation once the label is spoken.
    private static let referenceNotSpoken =
        "footnote reference is not spoken as a footnote reference when its number has generated brackets"

    override func setUp() {
        super.setUp()
        // Each criterion below reports on its own; one failing must not hide
        // the result of the next.
        continueAfterFailure = true
    }

    /// Walks the footnote the way a VoiceOver patron does: swipe to the
    /// reference, touch it, double-tap it, read on, and return by the backlink.
    func testFootnote_FollowedWithVoiceOver_IsAnnouncedAndReturns() throws {
        launch(scenario: FixtureLibrary.scenario, resetState: true)
        signInWithLibraryCard()
        borrowFixtureBookFromDetailPage()
        step("Open the book at \(chapter)") { openChapterThree() }
        try startVoiceOver()

        var referenceUtterance: String?
        try step("Swiping reaches the reference and speaks it as a footnote reference") {
            referenceUtterance = try expectSpoken(where: { $0.contains("Link") || $0.contains("link") },
                                                  described: "a link in \(chapter)")
            XCTExpectFailure(Self.referenceNotSpoken) {
                XCTAssertTrue(referenceUtterance?.hasPrefix(SpokenText.Footnote.referenceLabel) == true,
                              "the reference was spoken as \"\(referenceUtterance ?? "nothing")\"")
            }
        }

        let reference = app.webViews.links[SpokenText.Footnote.referenceLabel].firstMatch
        try step("Touching the reference speaks it as a footnote reference") {
            waitFor(reference, "the page has no link labelled \(SpokenText.Footnote.referenceLabel)")
            reference.tap()
            let spoken = try speech.current()
            XCTExpectFailure(Self.referenceNotSpoken) {
                XCTAssertTrue(spoken.contains(SpokenText.Footnote.referenceLabel),
                              "touching the reference spoke \"\(spoken)\"")
            }
        }

        try step("Double-tapping the reference moves focus into the note and announces it") {
            reference.doubleTap()
            XCTAssertEqual(try currentAfterFocusSettles(), SpokenText.Footnote.noteArrival)
        }

        try step("The next swipe reads inside the note") {
            let next = try speech.next()
            XCTAssertTrue(next.hasPrefix(SpokenText.Footnote.backlinkLabel) || next.hasPrefix(SpokenText.Footnote.noteTextStart),
                          "the swipe after the note label spoke \"\(next)\"")
        }

        try step("The backlink returns focus to the reference") {
            let backlink = app.webViews.links[SpokenText.Footnote.backlinkLabel].firstMatch
            waitFor(backlink, "the note has no link labelled \(SpokenText.Footnote.backlinkLabel)")
            backlink.doubleTap()
            // Compared with what the swipe spoke at the reference, so this step
            // checks where focus lands, not the label.
            let spoken = try currentAfterFocusSettles()
            XCTAssertEqual(spoken, referenceUtterance, "after the backlink VoiceOver is not on the reference")
        }
    }

    // MARK: - Helpers

    private func openChapterThree() {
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
