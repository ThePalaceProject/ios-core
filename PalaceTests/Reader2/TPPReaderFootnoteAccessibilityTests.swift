//
//  TPPReaderFootnoteAccessibilityTests.swift
//  PalaceTests
//
//  DAISY reading-420 — unit tests for the pure footnote-accessibility
//  core: epub:type/role classification, VoiceOver label composition, link
//  focus and the way back from a note. The page scripts run in a real
//  WKWebView in TPPReaderFootnoteAccessibilityDOMTests.
//

import WebKit
import XCTest
import ReadiumNavigator
import ReadiumShared
@testable import Palace

@MainActor
final class TPPReaderFootnoteAccessibilityTests: XCTestCase {

  typealias FA = TPPReaderFootnoteAccessibility

  // MARK: - role(forEPUBType:)

  func testRole_noteref_isReference() {
    XCTAssertEqual(FA.role(forEPUBType: "doc-noteref"), .reference)
  }

  func testRole_footnote_isNote() {
    XCTAssertEqual(FA.role(forEPUBType: "doc-footnote"), .note)
  }

  func testRole_endnoteAndRearnote_areNote() {
    XCTAssertEqual(FA.role(forEPUBType: "doc-endnote"), .note)
    XCTAssertEqual(FA.role(forEPUBType: "doc-rearnote"), .note)
  }

  func testRole_backlink_isBacklink() {
    XCTAssertEqual(FA.role(forEPUBType: "doc-backlink"), .backlink)
  }

  func testRole_toleratesMissingDocPrefix() {
    XCTAssertEqual(FA.role(forEPUBType: "noteref"), .reference)
    XCTAssertEqual(FA.role(forEPUBType: "backlink"), .backlink)
  }

  func testRole_isCaseInsensitive() {
    XCTAssertEqual(FA.role(forEPUBType: "DOC-NOTEREF"), .reference)
    XCTAssertEqual(FA.role(forEPUBType: "Doc-Footnote"), .note)
  }

  func testRole_multiTokenList_picksReferenceFirst() {
    // ARIA/epub:type can carry several space-separated tokens.
    XCTAssertEqual(FA.role(forEPUBType: "doc-noteref annotation"), .reference)
  }

  func testRole_ariaRoleVocabularyShared() {
    // The DAISY ARIA role vocabulary uses the same doc-* tokens.
    XCTAssertEqual(FA.role(forEPUBType: "doc-backlink"), .backlink)
  }

  func testRole_nilAndEmptyAndUnrelated_areNil() {
    XCTAssertNil(FA.role(forEPUBType: nil))
    XCTAssertNil(FA.role(forEPUBType: ""))
    XCTAssertNil(FA.role(forEPUBType: "doc-chapter"))
    XCTAssertNil(FA.role(forEPUBType: "section"))
  }

  // MARK: - accessibilityLabel(role:marker:)

  func testLabel_referenceWithMarker_includesMarker() {
    XCTAssertEqual(FA.accessibilityLabel(role: .reference, marker: "3"), "Footnote 3")
  }

  func testLabel_referenceWithNonNumericMarker_includesMarker() {
    XCTAssertEqual(FA.accessibilityLabel(role: .reference, marker: "*"), "Footnote *")
    XCTAssertEqual(FA.accessibilityLabel(role: .reference, marker: "a"), "Footnote a")
  }

  func testLabel_referenceTrimsMarker() {
    XCTAssertEqual(FA.accessibilityLabel(role: .reference, marker: "  12\n"), "Footnote 12")
  }

  func testLabel_referenceWithEmptyOrWhitespaceMarker_isGeneric() {
    XCTAssertEqual(FA.accessibilityLabel(role: .reference, marker: nil), "Footnote reference")
    XCTAssertEqual(FA.accessibilityLabel(role: .reference, marker: ""), "Footnote reference")
    XCTAssertEqual(FA.accessibilityLabel(role: .reference, marker: "   "), "Footnote reference")
  }

  func testLabel_note_isFootnote() {
    XCTAssertEqual(FA.accessibilityLabel(role: .note, marker: nil), "Footnote")
  }

  func testLabel_backlink_isBackToReference() {
    XCTAssertEqual(FA.accessibilityLabel(role: .backlink, marker: nil), "Back to reference")
  }

  // MARK: - annotationJavaScript()

  func testAnnotationJS_isNonEmptyAndCarriesLabelsAndSelectors() {
    let js = FA.annotationJavaScript()
    XCTAssertFalse(js.isEmpty)
    // Mirrors the Swift rule: detects the doc-* tokens and writes aria-label.
    XCTAssertTrue(js.contains("noteref"))
    XCTAssertTrue(js.contains("backlink"))
    XCTAssertTrue(js.contains("aria-label"))
    // Localized templates are interpolated into the DOM walker.
    XCTAssertTrue(js.contains("Footnote"))
    XCTAssertTrue(js.contains("Back to reference"))
  }

  // MARK: - userScript()

  /// Readium builds a new web view on every spread load and reload; the label
  /// pass has to run in each one at load, in the frame that holds the chapter.
  func testUserScript_runsTheAnnotationAtDocumentEndInEveryFrame() {
    let script = FA.userScript()

    XCTAssertEqual(script.source, FA.annotationJavaScript())
    XCTAssertEqual(script.injectionTime, .atDocumentEnd)
    XCTAssertFalse(script.isForMainFrameOnly, "fixed-layout spreads render chapters in iframes")
  }

  // MARK: - LinkFocus

  /// Following an in-page link with VoiceOver on moves focus to the link target.
  func testLinkFocus_inPageLinkWithVoiceOver_focusesItsFragmentAfterTheJump() {
    var focus = FA.LinkFocus()

    focus.linkActivated(href: "OPS/tests.xhtml#ft2f", voiceOverRunning: true)

    XCTAssertEqual(focus.fragmentToFocus(afterJumpTo: ["ft2f"]), "ft2f")
  }

  func testLinkFocus_whenVoiceOverIsOff_doesNotFocus() {
    var focus = FA.LinkFocus()

    focus.linkActivated(href: "OPS/tests.xhtml#ft2f", voiceOverRunning: false)

    XCTAssertNil(focus.fragmentToFocus(afterJumpTo: ["ft2f"]))
  }

  func testLinkFocus_linkWithoutFragment_doesNotFocus() {
    var focus = FA.LinkFocus()

    focus.linkActivated(href: "OPS/chapter2.xhtml", voiceOverRunning: true)

    XCTAssertNil(focus.fragmentToFocus(afterJumpTo: []))
  }

  func testLinkFocus_linkWithEmptyFragment_doesNotFocus() {
    var focus = FA.LinkFocus()

    focus.linkActivated(href: "OPS/chapter2.xhtml#", voiceOverRunning: true)

    XCTAssertNil(focus.fragmentToFocus(afterJumpTo: [""]))
  }

  /// Table-of-contents jumps and the reading-position restore also report a
  /// jump; only a followed link may move VoiceOver focus.
  func testLinkFocus_jumpWithoutAFollowedLink_doesNotFocus() {
    var focus = FA.LinkFocus()

    XCTAssertNil(focus.fragmentToFocus(afterJumpTo: ["reading-420"]))
  }

  func testLinkFocus_jumpToAnotherFragment_doesNotFocusAndDropsThePendingTarget() {
    var focus = FA.LinkFocus()
    focus.linkActivated(href: "OPS/tests.xhtml#ft2f", voiceOverRunning: true)

    XCTAssertNil(focus.fragmentToFocus(afterJumpTo: ["reading-420"]))
    XCTAssertNil(focus.fragmentToFocus(afterJumpTo: ["ft2f"]),
                 "a later jump must not inherit a target from an earlier link")
  }

  func testLinkFocus_isConsumedByTheFirstMatchingJump() {
    var focus = FA.LinkFocus()
    focus.linkActivated(href: "OPS/tests.xhtml#ft2f", voiceOverRunning: true)

    XCTAssertEqual(focus.fragmentToFocus(afterJumpTo: ["ft2f"]), "ft2f")
    XCTAssertNil(focus.fragmentToFocus(afterJumpTo: ["ft2f"]))
  }

  func testLinkFocus_percentEncodedFragment_isMatchedDecoded() {
    var focus = FA.LinkFocus()

    focus.linkActivated(href: "OPS/tests.xhtml#note%201", voiceOverRunning: true)

    XCTAssertEqual(focus.fragmentToFocus(afterJumpTo: ["note 1"]), "note 1")
  }

  /// A later link replaces an earlier one that never produced a jump.
  func testLinkFocus_secondLinkBeforeAnyJump_targetsTheSecondLink() {
    var focus = FA.LinkFocus()
    focus.linkActivated(href: "OPS/tests.xhtml#ft1", voiceOverRunning: true)

    focus.linkActivated(href: "OPS/tests.xhtml#ft2", voiceOverRunning: true)

    XCTAssertEqual(focus.fragmentToFocus(afterJumpTo: ["ft2"]), "ft2")
  }

  func testLinkFocus_linkWithVoiceOverOffAfterOneWithItOn_clearsThePendingTarget() {
    var focus = FA.LinkFocus()
    focus.linkActivated(href: "OPS/tests.xhtml#ft1", voiceOverRunning: true)

    focus.linkActivated(href: "OPS/tests.xhtml#ft1", voiceOverRunning: false)

    XCTAssertNil(focus.fragmentToFocus(afterJumpTo: ["ft1"]))
  }

  /// A followed link into another document changes the chapter; VoiceOver
  /// should speak the focused target there, not the chapter title.
  func testLinkFocus_locationChangeIntoTheDocumentOfAFocusedJump_isReported() {
    var focus = FA.LinkFocus()

    focus.recordFocusedJump(toHREF: "OEBPS/ch2.xhtml")

    XCTAssertTrue(focus.locationChangeLandsOnFocusedLink(href: "OEBPS/ch2.xhtml"))
  }

  func testLinkFocus_focusedJump_isConsumedByTheFirstLocationChange() {
    var focus = FA.LinkFocus()
    focus.recordFocusedJump(toHREF: "OEBPS/ch2.xhtml")

    _ = focus.locationChangeLandsOnFocusedLink(href: "OEBPS/ch2.xhtml")

    XCTAssertFalse(focus.locationChangeLandsOnFocusedLink(href: "OEBPS/ch2.xhtml"),
                   "a later return to the same chapter must be announced")
  }

  func testLinkFocus_locationChangeIntoAnotherDocument_isNotReportedAndDropsTheRecord() {
    var focus = FA.LinkFocus()
    focus.recordFocusedJump(toHREF: "OEBPS/ch2.xhtml")

    XCTAssertFalse(focus.locationChangeLandsOnFocusedLink(href: "OEBPS/ch3.xhtml"))
    XCTAssertFalse(focus.locationChangeLandsOnFocusedLink(href: "OEBPS/ch2.xhtml"))
  }

  func testLinkFocus_locationChangeWithoutAFocusedJump_isNotReported() {
    var focus = FA.LinkFocus()

    XCTAssertFalse(focus.locationChangeLandsOnFocusedLink(href: "OEBPS/ch2.xhtml"))
  }

  func testLinkFocus_focusedJumpWithAFragment_matchesTheDocument() {
    var focus = FA.LinkFocus()

    focus.recordFocusedJump(toHREF: "OEBPS/ch2.xhtml#enref1")

    XCTAssertTrue(focus.locationChangeLandsOnFocusedLink(href: "OEBPS/ch2.xhtml"))
  }

  /// A newly followed link starts over; an older focused jump must not
  /// silence the chapter change it causes.
  func testLinkFocus_newLinkActivated_dropsAnEarlierFocusedJump() {
    var focus = FA.LinkFocus()
    focus.recordFocusedJump(toHREF: "OEBPS/ch2.xhtml")

    focus.linkActivated(href: "OEBPS/notes.xhtml", voiceOverRunning: true)

    XCTAssertFalse(focus.locationChangeLandsOnFocusedLink(href: "OEBPS/ch2.xhtml"))
  }

  // MARK: - focusTargetJavaScript(elementID:)

  /// The element id is passed as a JSON string literal, so an id holding a
  /// quote cannot end the string and run as script.
  /// Readium wraps fixed-layout scripts in a template literal, where `${` in a
  /// book's id would be evaluated.
  func testFocusTargetJS_idWithDollarBrace_carriesNoTemplateInterpolation() {
    let js = FA.focusTargetJavaScript(elementID: "a${alert(1)}")

    XCTAssertFalse(js.contains("${"))
    XCTAssertTrue(js.contains("a\\u0024{alert(1)}"))
  }

  func testFocusTargetJS_quotesTheElementIDAsAJSONString() {
    let js = FA.focusTargetJavaScript(elementID: "a\"b")

    XCTAssertTrue(js.contains("\"a\\\"b\""))
  }

  // MARK: - NoteReturn

  private typealias NR = FA.NoteReturn

  private let chapterURL = "https://readium/OEBPS/ch1.xhtml"
  private let position = Locator(href: AnyURL(string: "OEBPS/ch1.xhtml")!, mediaType: .xhtml,
                                 locations: Locator.Locations(progression: 0.4))
  private let otherPosition = Locator(href: AnyURL(string: "OEBPS/ch2.xhtml")!, mediaType: .xhtml,
                                      locations: Locator.Locations(progression: 0.7))

  private func reference(_ id: String?, document: String? = nil, returnLink: Bool = false) -> NR.FollowedLink {
    NR.FollowedLink(documentURL: document ?? chapterURL, elementID: id, isReturnLink: returnLink)
  }

  /// A reference with an id is the way back: the note is offered its address.
  func testNoteReturn_referenceWithID_offersItsAddressAtTheNextJump() {
    var state = NR()
    state.linkClicked(reference("ref1"))

    let goTo = state.linkActivated(href: "OEBPS/notes.xhtml#en1", voiceOverRunning: true, position: position)
    let landing = state.jumpLanded()

    XCTAssertNil(goTo)
    XCTAssertEqual(landing.returnHREF, "https://readium/OEBPS/ch1.xhtml#ref1")
    XCTAssertFalse(landing.announcesReturn)
  }

  /// The address is the document's; a fragment the page reported is dropped.
  func testNoteReturn_documentAddressWithFragment_isReplacedByTheReferenceID() {
    var state = NR()
    state.linkClicked(reference("ref1", document: chapterURL + "#old"))

    _ = state.linkActivated(href: "OEBPS/notes.xhtml#en1", voiceOverRunning: true, position: nil)

    XCTAssertEqual(state.jumpLanded().returnHREF, "https://readium/OEBPS/ch1.xhtml#ref1")
  }

  /// Ids come from the book; one with a space must still be one fragment.
  func testNoteReturn_referenceIDWithSpace_isPercentEncodedInTheAddress() {
    var state = NR()
    state.linkClicked(reference("note ref"))

    _ = state.linkActivated(href: "OEBPS/notes.xhtml#en1", voiceOverRunning: true, position: nil)

    XCTAssertEqual(state.jumpLanded().returnHREF, "https://readium/OEBPS/ch1.xhtml#note%20ref")
  }

  /// With no id the way back is the reading position when the link was followed.
  func testNoteReturn_referenceWithoutID_offersThePositionLinkAndReturnsThatPosition() {
    var state = NR()
    state.linkClicked(reference(nil))
    _ = state.linkActivated(href: "OEBPS/notes.xhtml#en1", voiceOverRunning: true, position: position)
    let landing = state.jumpLanded()

    state.linkClicked(reference(nil, document: "https://readium/OEBPS/notes.xhtml", returnLink: true))
    let goTo = state.linkActivated(href: "OEBPS/notes.xhtml#" + NR.positionFragment,
                                   voiceOverRunning: true, position: otherPosition)

    XCTAssertEqual(landing.returnHREF, "#" + NR.positionFragment)
    XCTAssertEqual(goTo, position)
  }

  /// No page message (a link the script did not see) falls back to the position.
  func testNoteReturn_linkWithNoPageMessage_offersThePositionLink() {
    var state = NR()

    _ = state.linkActivated(href: "OEBPS/notes.xhtml#en1", voiceOverRunning: true, position: position)

    XCTAssertEqual(state.jumpLanded().returnHREF, "#" + NR.positionFragment)
  }

  /// Without an id or a position there is nothing to return to.
  func testNoteReturn_noIDAndNoPosition_offersNothing() {
    var state = NR()
    state.linkClicked(reference(nil))

    _ = state.linkActivated(href: "OEBPS/notes.xhtml#en1", voiceOverRunning: true, position: nil)

    XCTAssertNil(state.jumpLanded().returnHREF)
  }

  /// The way back is only offered for VoiceOver, which is what reaches it.
  func testNoteReturn_whenVoiceOverIsOff_offersNothing() {
    var state = NR()
    state.linkClicked(reference("ref1"))

    _ = state.linkActivated(href: "OEBPS/notes.xhtml#en1", voiceOverRunning: false, position: position)

    let landing = state.jumpLanded()
    XCTAssertNil(landing.returnHREF)
    XCTAssertFalse(landing.announcesReturn)
  }

  /// The offer is used once: a later jump (the table of contents) offers nothing.
  func testNoteReturn_offer_isConsumedByTheFirstJump() {
    var state = NR()
    state.linkClicked(reference("ref1"))
    _ = state.linkActivated(href: "OEBPS/notes.xhtml#en1", voiceOverRunning: true, position: nil)
    _ = state.jumpLanded()

    XCTAssertNil(state.jumpLanded().returnHREF)
  }

  /// The next reference replaces the one before it.
  func testNoteReturn_secondReference_replacesTheFirst() {
    var state = NR()
    state.linkClicked(reference("ref1"))
    _ = state.linkActivated(href: "OEBPS/notes.xhtml#en1", voiceOverRunning: true, position: nil)
    state.linkClicked(reference("ref2"))

    _ = state.linkActivated(href: "OEBPS/notes.xhtml#en2", voiceOverRunning: true, position: nil)

    XCTAssertEqual(state.jumpLanded().returnHREF, "https://readium/OEBPS/ch1.xhtml#ref2")
  }

  /// A page message is used by the link it precedes only.
  func testNoteReturn_pageMessage_isConsumedByTheNextLink() {
    var state = NR()
    state.linkClicked(reference("ref1"))
    _ = state.linkActivated(href: "OEBPS/notes.xhtml#en1", voiceOverRunning: true, position: nil)
    _ = state.jumpLanded()

    _ = state.linkActivated(href: "OEBPS/notes.xhtml#en2", voiceOverRunning: true, position: nil)

    XCTAssertNil(state.jumpLanded().returnHREF)
  }

  /// Following the way back offers nothing and announces the return at the jump.
  func testNoteReturn_followingTheWayBack_announcesTheReturnOnce() {
    var state = NR()
    state.linkClicked(reference("ref1"))
    _ = state.linkActivated(href: "OEBPS/notes.xhtml#en1", voiceOverRunning: true, position: nil)
    _ = state.jumpLanded()
    state.linkClicked(reference(nil, document: "https://readium/OEBPS/notes.xhtml", returnLink: true))

    let goTo = state.linkActivated(href: "OEBPS/ch1.xhtml#ref1", voiceOverRunning: true, position: otherPosition)
    let landing = state.jumpLanded()

    XCTAssertNil(goTo)
    XCTAssertNil(landing.returnHREF)
    XCTAssertTrue(landing.announcesReturn)
    XCTAssertFalse(state.jumpLanded().announcesReturn)
  }

  /// An ordinary link after the way back drops the pending announcement.
  func testNoteReturn_linkAfterTheWayBackBeforeTheJump_dropsTheAnnouncement() {
    var state = NR()
    state.linkClicked(reference(nil, returnLink: true))
    _ = state.linkActivated(href: "OEBPS/ch1.xhtml#ref1", voiceOverRunning: true, position: nil)
    state.linkClicked(reference("ref2"))

    _ = state.linkActivated(href: "OEBPS/notes.xhtml#en2", voiceOverRunning: true, position: nil)

    XCTAssertFalse(state.jumpLanded().announcesReturn)
  }

  /// A position link with nothing recorded (VoiceOver was off since) goes nowhere.
  func testNoteReturn_positionLinkAfterVoiceOverWasOff_returnsNoPosition() {
    var state = NR()
    _ = state.linkActivated(href: "OEBPS/notes.xhtml#en1", voiceOverRunning: true, position: position)
    _ = state.jumpLanded()
    _ = state.linkActivated(href: "OEBPS/ch2.xhtml#x", voiceOverRunning: false, position: nil)

    let goTo = state.linkActivated(href: "OEBPS/notes.xhtml#" + NR.positionFragment,
                                   voiceOverRunning: true, position: otherPosition)

    XCTAssertNil(goTo)
  }

  /// A position link with VoiceOver off is followed like any other link.
  func testNoteReturn_positionLinkWithVoiceOverOff_isFollowed() {
    var state = NR()
    _ = state.linkActivated(href: "OEBPS/notes.xhtml#en1", voiceOverRunning: true, position: position)
    _ = state.jumpLanded()

    let goTo = state.linkActivated(href: "OEBPS/notes.xhtml#" + NR.positionFragment,
                                   voiceOverRunning: false, position: otherPosition)

    XCTAssertNil(goTo)
  }

  func testNoteReturn_messageBody_isReadIntoAFollowedLink() {
    let link = NR.followedLink(fromMessageBody: ["document": chapterURL, "id": "ref1", "returnLink": true])

    XCTAssertEqual(link, reference("ref1", returnLink: true))
  }

  func testNoteReturn_messageBodyWithEmptyIDAndNoReturnFlag_hasNoIDAndIsNotAReturn() {
    let link = NR.followedLink(fromMessageBody: ["document": chapterURL, "id": ""])

    XCTAssertEqual(link, reference(nil))
  }

  func testNoteReturn_malformedMessageBody_isIgnored() {
    XCTAssertNil(NR.followedLink(fromMessageBody: "click"))
    XCTAssertNil(NR.followedLink(fromMessageBody: ["id": "ref1"]))
    XCTAssertNil(NR.followedLink(fromMessageBody: ["document": "", "id": "ref1"]))
  }

  /// The way-back address reaches the page as a JSON string, like the id.
  func testFocusTargetJS_returnHREF_isQuotedAndNullWhenAbsent() {
    let with = FA.focusTargetJavaScript(elementID: "en1", returnHREF: "a\"b${c}")
    let without = FA.focusTargetJavaScript(elementID: "en1")

    XCTAssertTrue(with.contains("RETURN = \"a\\\"b\\u0024{c}\""), with)
    XCTAssertTrue(without.contains("RETURN = null"))
  }

  // MARK: - Reader wiring

  /// Readium calls these through its delegate protocols; a signature that only
  /// nearly matches would leave Readium's default in place with no error.
  private func makeReader() throws -> TPPEPUBViewController {
    let publication = Publication(manifest: Manifest(
      metadata: Metadata(title: "Footnote Fixture", languages: ["en"]),
      readingOrder: [Link(href: "chapter1.xhtml", mediaType: .xhtml)]
    ))
    return try TPPEPUBViewController(
      publication: publication,
      book: TPPBookMocker.snapshotEPUB(),
      initialLocation: nil,
      preferences: EPUBPreferences(),
      navigationHub: NavigationCoordinatorHub(tabRouterHub: nil)
    )
  }

  func testReader_setupUserScripts_addsTheFootnoteLabelAndLinkTrackingScripts() throws {
    let reader = try makeReader()
    let controller = WKUserContentController()

    (reader as EPUBNavigatorDelegate).navigator(reader.epubNavigator, setupUserScripts: controller)

    XCTAssertEqual(controller.userScripts.map(\.source),
                   [FA.annotationJavaScript(), FA.linkTrackingJavaScript()])
  }

  /// Readium builds a web view per spread, and a second handler under one
  /// name raises; setting up the same controller twice must not.
  func testReader_setupUserScriptsTwiceOnOneController_registersTheLinkHandlerOnce() throws {
    let reader = try makeReader()
    let controller = WKUserContentController()

    (reader as EPUBNavigatorDelegate).navigator(reader.epubNavigator, setupUserScripts: controller)
    (reader as EPUBNavigatorDelegate).navigator(reader.epubNavigator, setupUserScripts: controller)

    XCTAssertEqual(controller.userScripts.count, 4)
  }

  private func jump(_ reader: TPPEPUBViewController, toFragment fragment: String) {
    let target = Locator(href: AnyURL(string: "chapter1.xhtml")!, mediaType: .xhtml,
                         locations: Locator.Locations(fragments: [fragment]))
    (reader as NavigatorDelegate).navigator(reader.epubNavigator, didJumpTo: target)
  }

  func testReader_followedLinkWithVoiceOver_focusesItsTargetAfterTheMatchingJump() throws {
    let reader = try makeReader()
    reader.isVoiceOverRunningNow = { true }
    var focused: [String] = []
    reader.focusLinkTarget = { focused.append($0.elementID) }

    let allowed = (reader as VisualNavigatorDelegate).navigator(reader.epubNavigator,
                                                               shouldNavigateToLink: Link(href: "chapter1.xhtml#ft2f"))
    jump(reader, toFragment: "ft2f")

    XCTAssertTrue(allowed, "following a link must not be blocked")
    XCTAssertEqual(focused, ["ft2f"])
  }

  /// The reader records the document a focused link jump landed in, so the
  /// chapter change it causes does not announce the chapter title over it.
  func testReader_followedLinkWithVoiceOver_recordsTheDocumentItFocusedIn() throws {
    let reader = try makeReader()
    reader.isVoiceOverRunningNow = { true }
    reader.focusLinkTarget = { _ in }

    _ = (reader as VisualNavigatorDelegate).navigator(reader.epubNavigator,
                                                      shouldNavigateToLink: Link(href: "chapter1.xhtml#ft2f"))
    jump(reader, toFragment: "ft2f")

    var focus = reader.footnoteLinkFocus
    XCTAssertTrue(focus.locationChangeLandsOnFocusedLink(href: "chapter1.xhtml"))
  }

  func testReader_jumpThatFocusesNothing_recordsNoDocument() throws {
    let reader = try makeReader()
    reader.isVoiceOverRunningNow = { true }
    reader.focusLinkTarget = { _ in }

    _ = (reader as VisualNavigatorDelegate).navigator(reader.epubNavigator,
                                                      shouldNavigateToLink: Link(href: "chapter1.xhtml#ft2f"))
    jump(reader, toFragment: "reading-420")

    var focus = reader.footnoteLinkFocus
    XCTAssertFalse(focus.locationChangeLandsOnFocusedLink(href: "chapter1.xhtml"))
  }

  func testReader_followedLinkWithVoiceOver_jumpElsewhere_focusesNothing() throws {
    let reader = try makeReader()
    reader.isVoiceOverRunningNow = { true }
    var focused: [String] = []
    reader.focusLinkTarget = { focused.append($0.elementID) }

    _ = (reader as VisualNavigatorDelegate).navigator(reader.epubNavigator,
                                                      shouldNavigateToLink: Link(href: "chapter1.xhtml#ft2f"))
    jump(reader, toFragment: "reading-420")

    XCTAssertEqual(focused, [])
  }

  func testReader_followedLinkWithoutVoiceOver_focusesNothing() throws {
    let reader = try makeReader()
    reader.isVoiceOverRunningNow = { false }
    var focused: [String] = []
    reader.focusLinkTarget = { focused.append($0.elementID) }

    _ = (reader as VisualNavigatorDelegate).navigator(reader.epubNavigator,
                                                      shouldNavigateToLink: Link(href: "chapter1.xhtml#ft2f"))
    jump(reader, toFragment: "ft2f")

    XCTAssertEqual(focused, [])
  }

  private func follow(_ reader: TPPEPUBViewController, _ href: String) -> Bool {
    (reader as VisualNavigatorDelegate).navigator(reader.epubNavigator, shouldNavigateToLink: Link(href: href))
  }

  private func message(_ reader: TPPEPUBViewController, id: String, returnLink: Bool = false) {
    reader.noteLinkClicked(messageBody: ["document": "https://readium/chapter1.xhtml", "id": id, "returnLink": returnLink])
  }

  /// The page message, the followed link and the jump together offer the
  /// note the reference's address.
  func testReader_referenceMessageThenLinkAndJump_offersTheReferenceAddressToTheNote() throws {
    let reader = try makeReader()
    reader.isVoiceOverRunningNow = { true }
    var requests: [FA.FocusRequest] = []
    reader.focusLinkTarget = { requests.append($0) }

    message(reader, id: "ref1")
    let allowed = follow(reader, "chapter1.xhtml#ft2f")
    jump(reader, toFragment: "ft2f")

    XCTAssertTrue(allowed)
    XCTAssertEqual(requests, [FA.FocusRequest(elementID: "ft2f",
                                              returnHREF: "https://readium/chapter1.xhtml#ref1",
                                              announcesReturn: false)])
  }

  /// Following the way back focuses the reference and asks for the announcement.
  func testReader_wayBackMessageThenLinkAndJump_focusesTheReferenceAndAnnounces() throws {
    let reader = try makeReader()
    reader.isVoiceOverRunningNow = { true }
    var requests: [FA.FocusRequest] = []
    reader.focusLinkTarget = { requests.append($0) }

    message(reader, id: "", returnLink: true)
    _ = follow(reader, "chapter1.xhtml#ref1")
    jump(reader, toFragment: "ref1")

    XCTAssertEqual(requests, [FA.FocusRequest(elementID: "ref1", returnHREF: nil, announcesReturn: true)])
  }

  /// A reference with no id: the position link returns to the reading position
  /// recorded when the reference was followed, instead of being followed.
  func testReader_positionLink_returnsToTheRecordedPositionInsteadOfFollowing() throws {
    let reader = try makeReader()
    reader.isVoiceOverRunningNow = { true }
    reader.focusLinkTarget = { _ in }
    let recorded = Locator(href: AnyURL(string: "chapter1.xhtml")!, mediaType: .xhtml,
                           locations: Locator.Locations(progression: 0.25))
    reader.currentReadingPosition = { recorded }
    var returned: [Locator] = []
    reader.returnToReadingPosition = { returned.append($0) }

    message(reader, id: "")
    _ = follow(reader, "chapter1.xhtml#ft2f")
    jump(reader, toFragment: "ft2f")
    reader.currentReadingPosition = { nil }
    message(reader, id: "", returnLink: true)
    let allowed = follow(reader, "chapter1.xhtml#" + FA.NoteReturn.positionFragment)

    XCTAssertFalse(allowed, "the position link must not be followed as a link")
    XCTAssertEqual(returned, [recorded])
  }

  /// Without VoiceOver no position is read and nothing is offered.
  func testReader_followedLinkWithoutVoiceOver_offersNoWayBack() throws {
    let reader = try makeReader()
    reader.isVoiceOverRunningNow = { false }
    var positionReads = 0
    reader.currentReadingPosition = { positionReads += 1; return nil }
    var requests: [FA.FocusRequest] = []
    reader.focusLinkTarget = { requests.append($0) }

    message(reader, id: "ref1")
    _ = follow(reader, "chapter1.xhtml#ft2f")
    jump(reader, toFragment: "ft2f")

    XCTAssertEqual(requests, [])
    XCTAssertEqual(positionReads, 0)
  }
}
