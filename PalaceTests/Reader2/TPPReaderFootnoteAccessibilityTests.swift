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

  private func link(_ id: String?, document: String? = nil, returnLink: Bool = false) -> NR.FollowedLink {
    NR.FollowedLink(documentURL: document ?? chapterURL, elementID: id, isReturnLink: returnLink)
  }

  /// A followed reference is the way back: the note is offered its address.
  func testNoteReturn_referenceWithID_offersItsAddressAtTheNextJump() {
    var state = NR()
    state.linkClicked(link("ref1"))

    state.linkActivated(voiceOverRunning: true)
    let landing = state.jumpLanded()

    XCTAssertEqual(landing.returnHREF, "https://readium/OEBPS/ch1.xhtml#ref1")
    XCTAssertFalse(landing.announcesReturn)
  }

  /// The address is the document's; a fragment the page reported is dropped.
  func testNoteReturn_documentAddressWithFragment_isReplacedByTheReferenceID() {
    var state = NR()
    state.linkClicked(link("ref1", document: chapterURL + "#old"))

    state.linkActivated(voiceOverRunning: true)

    XCTAssertEqual(state.jumpLanded().returnHREF, "https://readium/OEBPS/ch1.xhtml#ref1")
  }

  /// Ids come from the book; one with a space must still be one fragment.
  func testNoteReturn_referenceIDWithSpace_isPercentEncodedInTheAddress() {
    var state = NR()
    state.linkClicked(link("note ref"))

    state.linkActivated(voiceOverRunning: true)

    XCTAssertEqual(state.jumpLanded().returnHREF, "https://readium/OEBPS/ch1.xhtml#note%20ref")
  }

  /// A link the page reported without an id has no address to return to.
  func testNoteReturn_linkWithoutID_offersNothing() {
    var state = NR()
    state.linkClicked(link(nil))

    state.linkActivated(voiceOverRunning: true)

    XCTAssertNil(state.jumpLanded().returnHREF)
  }

  /// A link the page script did not report offers nothing.
  func testNoteReturn_linkWithNoPageMessage_offersNothing() {
    var state = NR()

    state.linkActivated(voiceOverRunning: true)

    XCTAssertNil(state.jumpLanded().returnHREF)
  }

  /// The way back is only offered for VoiceOver, which is what reaches it.
  func testNoteReturn_whenVoiceOverIsOff_offersNothing() {
    var state = NR()
    state.linkClicked(link("ref1"))

    state.linkActivated(voiceOverRunning: false)

    let landing = state.jumpLanded()
    XCTAssertNil(landing.returnHREF)
    XCTAssertFalse(landing.announcesReturn)
  }

  /// The offer is used once: a later jump (the table of contents) offers nothing.
  func testNoteReturn_offer_isConsumedByTheFirstJump() {
    var state = NR()
    state.linkClicked(link("ref1"))
    state.linkActivated(voiceOverRunning: true)
    _ = state.jumpLanded()

    XCTAssertNil(state.jumpLanded().returnHREF)
  }

  /// The next reference replaces the one before it.
  func testNoteReturn_secondReference_replacesTheFirst() {
    var state = NR()
    state.linkClicked(link("ref1"))
    state.linkActivated(voiceOverRunning: true)
    state.linkClicked(link("ref2"))

    state.linkActivated(voiceOverRunning: true)

    XCTAssertEqual(state.jumpLanded().returnHREF, "https://readium/OEBPS/ch1.xhtml#ref2")
  }

  /// A second link that offers nothing drops the first link's offer, so it
  /// cannot reach a later, unrelated jump.
  func testNoteReturn_secondLinkWithNothingToOffer_dropsTheFirstOffer() {
    var state = NR()
    state.linkClicked(link("ref1"))
    state.linkActivated(voiceOverRunning: true)
    state.linkClicked(link(nil))

    state.linkActivated(voiceOverRunning: true)

    XCTAssertNil(state.jumpLanded().returnHREF)
  }

  /// Turning VoiceOver off drops an offer made while it was on.
  func testNoteReturn_linkWithVoiceOverOffAfterAnOffer_dropsTheOffer() {
    var state = NR()
    state.linkClicked(link("ref1"))
    state.linkActivated(voiceOverRunning: true)

    state.linkActivated(voiceOverRunning: false)

    XCTAssertNil(state.jumpLanded().returnHREF)
  }

  /// A page message is used by the link it precedes only.
  func testNoteReturn_pageMessage_isConsumedByTheNextLink() {
    var state = NR()
    state.linkClicked(link("ref1"))
    state.linkActivated(voiceOverRunning: true)
    _ = state.jumpLanded()

    state.linkActivated(voiceOverRunning: true)

    XCTAssertNil(state.jumpLanded().returnHREF)
  }

  /// Following the way back offers nothing and announces the return at the jump, once.
  func testNoteReturn_followingTheWayBack_announcesTheReturnOnce() {
    var state = NR()
    state.linkClicked(link("ref1"))
    state.linkActivated(voiceOverRunning: true)
    _ = state.jumpLanded()
    state.linkClicked(link(nil, document: "https://readium/OEBPS/notes.xhtml", returnLink: true))

    state.linkActivated(voiceOverRunning: true)
    let landing = state.jumpLanded()

    XCTAssertNil(landing.returnHREF)
    XCTAssertTrue(landing.announcesReturn)
    XCTAssertFalse(state.jumpLanded().announcesReturn)
  }

  /// The way back followed with VoiceOver off is not announced.
  func testNoteReturn_wayBackWithVoiceOverOff_isNotAnnounced() {
    var state = NR()
    state.linkClicked(link(nil, returnLink: true))

    state.linkActivated(voiceOverRunning: false)

    XCTAssertFalse(state.jumpLanded().announcesReturn)
  }

  /// An ordinary link after the way back drops the pending announcement.
  func testNoteReturn_linkAfterTheWayBackBeforeTheJump_dropsTheAnnouncement() {
    var state = NR()
    state.linkClicked(link(nil, returnLink: true))
    state.linkActivated(voiceOverRunning: true)
    state.linkClicked(link("ref2"))

    state.linkActivated(voiceOverRunning: true)

    let landing = state.jumpLanded()
    XCTAssertFalse(landing.announcesReturn)
    XCTAssertEqual(landing.returnHREF, "https://readium/OEBPS/ch1.xhtml#ref2")
  }

  func testNoteReturn_messageBody_isReadIntoAFollowedLink() {
    let followed = NR.followedLink(fromMessageBody: ["document": chapterURL, "id": "ref1", "returnLink": true])

    XCTAssertEqual(followed, link("ref1", returnLink: true))
  }

  func testNoteReturn_messageBodyWithEmptyIDAndNoReturnFlag_hasNoIDAndIsNotAReturn() {
    let followed = NR.followedLink(fromMessageBody: ["document": chapterURL, "id": ""])

    XCTAssertEqual(followed, link(nil))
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

  /// A second script message handler under one name raises an Objective-C
  /// exception, which would end the app; setting up one controller twice must not.
  func testReader_setupUserScriptsTwiceOnOneController_doesNotRaise() throws {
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

  /// Without VoiceOver nothing is offered.
  func testReader_followedLinkWithoutVoiceOver_offersNoWayBack() throws {
    let reader = try makeReader()
    reader.isVoiceOverRunningNow = { false }
    reader.focusLinkTarget = { _ in }

    message(reader, id: "ref1")
    _ = follow(reader, "chapter1.xhtml#ft2f")

    var state = reader.noteReturn
    XCTAssertNil(state.jumpLanded().returnHREF)
  }

  // MARK: - FocusHold

  private let t0 = Date(timeIntervalSinceReferenceDate: 1_000)
  private let noteRequest = FA.FocusRequest(elementID: "en2", returnHREF: "#ref2", announcesReturn: false)
  private let noteRepeat = FA.FocusRequest(elementID: "en2", returnHREF: "#ref2", announcesReturn: false, isRepeat: true)

  private func heldHold() -> FA.FocusHold {
    var hold = FA.FocusHold()
    hold.jumpFocused(noteRequest, at: t0)
    return hold
  }

  /// VoiceOver leaving the page soon after the jump focuses the target again.
  func testFocusHold_focusLeavesTheContentWithinTheWindow_focusesTheTargetAgain() {
    var hold = heldHold()

    let again = hold.focusMoved(insideContent: false, at: t0.addingTimeInterval(0.9))

    XCTAssertEqual(again, noteRepeat)
  }

  /// The return is announced once, so focusing the reference again does not repeat it.
  func testFocusHold_returnRequest_focusesAgainWithoutAnnouncing() {
    var hold = FA.FocusHold()
    hold.jumpFocused(FA.FocusRequest(elementID: "ref1", returnHREF: nil, announcesReturn: true), at: t0)

    let again = hold.focusMoved(insideContent: false, at: t0.addingTimeInterval(0.5))

    XCTAssertEqual(again, FA.FocusRequest(elementID: "ref1", returnHREF: nil, announcesReturn: false, isRepeat: true))
  }

  func testFocusHold_focusLeavesTheContentTwice_focusesAgainOnlyOnce() {
    var hold = heldHold()
    _ = hold.focusMoved(insideContent: false, at: t0.addingTimeInterval(0.9))

    let second = hold.focusMoved(insideContent: false, at: t0.addingTimeInterval(1.2))

    XCTAssertNil(second)
  }

  /// Focus arriving on the note, or a swipe inside the page, is left alone
  /// and does not end the hold.
  func testFocusHold_focusInsideTheContent_isLeftAloneAndKeepsTheHold() {
    var hold = heldHold()

    let inside = hold.focusMoved(insideContent: true, at: t0.addingTimeInterval(0.1))
    let later = hold.focusMoved(insideContent: false, at: t0.addingTimeInterval(0.9))

    XCTAssertNil(inside)
    XCTAssertEqual(later, noteRepeat)
  }

  /// A patron who moves to the top bar after the window keeps that focus.
  func testFocusHold_focusLeavesTheContentAfterTheWindow_isLeftAlone() {
    var hold = heldHold()

    let late = hold.focusMoved(insideContent: false, at: t0.addingTimeInterval(FA.FocusHold.window + 0.1))
    let afterThat = hold.focusMoved(insideContent: false, at: t0.addingTimeInterval(0.5))

    XCTAssertNil(late)
    XCTAssertNil(afterThat, "a hold past its window must end")
  }

  func testFocusHold_focusLeavesTheContentAtTheEndOfTheWindow_focusesAgain() {
    var hold = heldHold()

    let atEnd = hold.focusMoved(insideContent: false, at: t0.addingTimeInterval(FA.FocusHold.window))

    XCTAssertEqual(atEnd, noteRepeat)
  }

  func testFocusHold_withoutAFocusedJump_doesNothing() {
    var hold = FA.FocusHold()

    XCTAssertNil(hold.focusMoved(insideContent: false, at: t0))
  }

  /// Following another link ends the hold for the earlier target.
  func testFocusHold_anotherLinkFollowed_endsTheHold() {
    var hold = heldHold()

    hold.linkActivated()

    XCTAssertNil(hold.focusMoved(insideContent: false, at: t0.addingTimeInterval(0.5)))
  }

  // MARK: - Reader: focus held after a followed link

  /// After a followed link lands, VoiceOver moving to the top bar sends
  /// focus back to the target once.
  func testReader_voiceOverLeavesThePageAfterAFocusedJump_focusesTheTargetAgain() throws {
    let reader = try makeReader()
    reader.isVoiceOverRunningNow = { true }
    var now = t0
    reader.currentDate = { now }
    var requests: [FA.FocusRequest] = []
    reader.focusLinkTarget = { requests.append($0) }
    _ = follow(reader, "chapter1.xhtml#ft2f")
    jump(reader, toFragment: "ft2f")
    now = t0.addingTimeInterval(0.9)

    reader.voiceOverFocusMoved(insideReaderContent: false)

    XCTAssertEqual(requests.map(\.elementID), ["ft2f", "ft2f"])
    XCTAssertEqual(requests.map(\.isRepeat), [false, true])
  }

  func testReader_voiceOverMovesInsideThePageAfterAFocusedJump_focusesNothingMore() throws {
    let reader = try makeReader()
    reader.isVoiceOverRunningNow = { true }
    reader.currentDate = { self.t0 }
    var requests: [FA.FocusRequest] = []
    reader.focusLinkTarget = { requests.append($0) }
    _ = follow(reader, "chapter1.xhtml#ft2f")
    jump(reader, toFragment: "ft2f")

    reader.voiceOverFocusMoved(insideReaderContent: true)

    XCTAssertEqual(requests.map(\.elementID), ["ft2f"])
  }

  /// A jump that focused nothing (a table of contents jump) holds nothing.
  func testReader_voiceOverLeavesThePageAfterAnUnfocusedJump_focusesNothing() throws {
    let reader = try makeReader()
    reader.isVoiceOverRunningNow = { true }
    reader.currentDate = { self.t0 }
    var requests: [FA.FocusRequest] = []
    reader.focusLinkTarget = { requests.append($0) }
    jump(reader, toFragment: "ft2f")

    reader.voiceOverFocusMoved(insideReaderContent: false)

    XCTAssertEqual(requests, [])
  }

  /// The reader's own views count as its content; the navigation bar does not.
  func testReader_focusedElementInTheNavigatorView_isInsideTheContent() throws {
    let reader = try makeReader()
    reader.loadViewIfNeeded()
    let inPage = UIView()
    reader.navigator.view.addSubview(inPage)
    let page = UIAccessibilityElement(accessibilityContainer: inPage)

    XCTAssertTrue(reader.isInsideReaderContent(inPage))
    XCTAssertTrue(reader.isInsideReaderContent(page))
    XCTAssertFalse(reader.isInsideReaderContent(UIButton()))
    let outside = UIView()
    XCTAssertFalse(reader.isInsideReaderContent(UIAccessibilityElement(accessibilityContainer: outside)))
  }

  /// An element with no view to place it never triggers a second focus.
  func testReader_focusedElementWithNoView_countsAsContent() throws {
    let reader = try makeReader()
    reader.loadViewIfNeeded()

    XCTAssertTrue(reader.isInsideReaderContent(NSObject()))
    XCTAssertTrue(reader.isInsideReaderContent(nil))
  }

  /// The reader listens for VoiceOver focus changes once its view loads.
  func testReader_voiceOverFocusNotificationOutsideThePage_focusesTheTargetAgain() throws {
    let reader = try makeReader()
    reader.loadViewIfNeeded()
    reader.isVoiceOverRunningNow = { true }
    reader.currentDate = { self.t0 }
    var requests: [FA.FocusRequest] = []
    reader.focusLinkTarget = { requests.append($0) }
    _ = follow(reader, "chapter1.xhtml#ft2f")
    jump(reader, toFragment: "ft2f")

    NotificationCenter.default.post(name: UIAccessibility.elementFocusedNotification, object: nil,
                                    userInfo: [UIAccessibility.focusedElementUserInfoKey: UIButton()])

    XCTAssertEqual(requests.map(\.elementID), ["ft2f", "ft2f"])
  }

  /// Following another link ends the hold on the earlier target.
  func testReader_anotherLinkFollowedAfterAFocusedJump_dropsTheHold() throws {
    let reader = try makeReader()
    reader.isVoiceOverRunningNow = { true }
    reader.currentDate = { self.t0 }
    var requests: [FA.FocusRequest] = []
    reader.focusLinkTarget = { requests.append($0) }
    _ = follow(reader, "chapter1.xhtml#ft2f")
    jump(reader, toFragment: "ft2f")

    _ = follow(reader, "chapter2.xhtml")
    reader.voiceOverFocusMoved(insideReaderContent: false)

    XCTAssertEqual(requests.map(\.elementID), ["ft2f"])
  }
}
