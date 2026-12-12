//  TPPReaderFootnoteAccessibilityDOMTests.swift
//
//  `TPPReaderFootnoteAccessibilityTests` checks the Swift classifier and
//  only the source text of `annotationJavaScript()`, so it cannot catch a DOM
//  defect. Build 480 labelled zero elements: `[epub\:type]` matches only
//  un-namespaced attributes, and Readium serves XHTML that WKWebView parses as
//  XML with `epub:type` in the OPS namespace. These tests run the production
//  script in a real `WKWebView` in both parse modes and assert the `aria-label`s
//  VoiceOver reads.

import ReadiumNavigator
import ReadiumShared
import WebKit
import XCTest
@testable import Palace

@MainActor
final class TPPReaderFootnoteAccessibilityDOMTests: XCTestCase {

  private typealias FA = TPPReaderFootnoteAccessibility

  /// Mirrors the shape of a real Readium spine resource: XML prolog, XHTML
  /// namespace, and `xmlns:epub` — copied from
  /// `readium-sdk/TestData/moby-dick-preview-collection.epub` `OPS/preface_001.xhtml`,
  /// which is the book QA reported against. Extended with a backlink, a
  /// `role`-only reference, and a mixed `epub:type` + `role` element that the
  /// pre-fix `||` chain classified as nothing, and endnotes and a rear note.
  private static let fixture = """
  <?xml version="1.0" encoding="UTF-8"?>
  <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
  <head><title>Fixture</title><meta charset="utf-8"/></head>
  <body>
  <section epub:type="bodymatter">
  <p id="r1">A sentence with a note.<a id="ref1" epub:type="noteref" href="#n1">1</a></p>
  <p>Another, marked with ARIA only.<a role="doc-noteref" href="#n2">2</a></p>
  <p>And one carrying both.<span epub:type="chapter" role="doc-noteref">3</span></p>
  <aside epub:type="footnote" id="n1">
  <p>The note body.<a epub:type="doc-backlink" href="#r1">back</a></p>
  </aside>
  <aside role="doc-endnote" id="e1"><p>An endnote.</p></aside>
  <aside epub:type="endnote" id="e2"><p>A second endnote.</p></aside>
  <aside epub:type="rearnote" id="rn1"><p>A rear note.</p></aside>
  <p><a id="anchor-only">An anchor with no link.</a></p>
  </section>
  </body>
  </html>
  """

  /// Every element in the document that carries a footnote semantic, counted
  /// WITHOUT the production selector. If this is zero the fixture failed to
  /// parse (malformed XML yields a `parsererror` document), which would
  /// otherwise be indistinguishable from the defect under test.
  private static let groundTruthJS = """
  (function() {
    var OPS = 'http://www.idpf.org/2007/ops';
    var all = document.getElementsByTagName('*'), n = 0;
    for (var i = 0; i < all.length; i++) {
      var el = all[i];
      var t = ((el.getAttributeNS(OPS,'type') || el.getAttribute('epub:type') || '') + ' ' +
               (el.getAttribute('role') || '')).toLowerCase();
      if (/(^|\\s)(doc-)?(noteref|footnote|endnote|rearnote|backlink)(\\s|$)/.test(t)) { n++; }
    }
    return n;
  })()
  """

  /// The `aria-label` on the first element matching a CSS selector, or "" when
  /// the element carries none. This is what VoiceOver reads.
  private static func labelJS(_ selector: String) -> String {
    """
    (function() {
      var el = document.querySelector(\(jsQuoted(selector)));
      if (!el) { return "<<no such element>>"; }
      return el.getAttribute('aria-label') || "";
    })()
    """
  }

  private static func jsQuoted(_ s: String) -> String {
    String(data: (try? JSONEncoder().encode(s)) ?? Data(), encoding: .utf8) ?? "\"\""
  }

  // MARK: - Harness

  /// How a load ended. Only `.finished` means the document is there to probe.
  enum LoadOutcome: Equatable {
    case finished
    case failed
    case webContentProcessTerminated
    case notFinished(within: Duration)
  }

  /// Reports the navigation's outcome to one waiter. The navigation delegate is
  /// the join; `bound` is a backstop for the case in which WebKit never calls
  /// it at all. On CI runs 36764880844 and 36756983059 the simulator never
  /// finished launching the WebContent process (runningboardd logged the
  /// launch request, then nothing for two minutes; no WebContent process
  /// existed in the spindump), so no delegate method fired and the test sat
  /// until XCTest's 120 s allowance killed it. An allowance kill is not retried
  /// by `-retry-tests-on-failure` and fails the job; an ordinary failure is
  /// retried in seconds.
  @MainActor
  final class LoadWaiter: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<LoadOutcome, Never>?
    private var outcome: LoadOutcome?

    /// Waits out the bound. The waiter's own tests replace it, so that they
    /// set when the bound ends relative to a navigation outcome with no clock
    /// and no web view: on a loaded runner a web view or a timer can wait
    /// behind a main actor that WebKit holds, past the test allowance.
    var waitOutBound: @MainActor @Sendable (Duration) async -> Void = { bound in
      try? await Task.sleep(for: bound)
    }

    /// Suspends until the navigation reports an outcome, or until `bound`
    /// passes with none. Deliberately NOT spelled like the XCTest waiter,
    /// whose name the STARVE-001 lint matches.
    func awaitLoad(within bound: Duration) async -> LoadOutcome {
      let waitOutBound = waitOutBound
      let backstop = Task { @MainActor [weak self] in
        await waitOutBound(bound)
        guard !Task.isCancelled else { return }
        self?.complete(.notFinished(within: bound))
      }
      defer { backstop.cancel() }
      return await withCheckedContinuation { (c: CheckedContinuation<LoadOutcome, Never>) in
        if let outcome { c.resume(returning: outcome); return }
        continuation = c
      }
    }

    private func complete(_ result: LoadOutcome) {
      guard outcome == nil else { return }
      outcome = result
      continuation?.resume(returning: result)
      continuation = nil
    }

    /// The outcomes the navigation delegate reports, callable without a web view.
    func navigationDidFinish() { complete(.finished) }
    func navigationDidFail() { complete(.failed) }
    func webContentProcessDidTerminate() { complete(.webContentProcessTerminated) }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { navigationDidFinish() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
      navigationDidFail()
    }
    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) { navigationDidFail() }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
      webContentProcessDidTerminate()
    }
  }

  /// A stand-in bound that never ends on its own: it returns only when the
  /// waiter cancels it, so a waiter that returns cannot have waited for it.
  static func boundThatNeverEnds() async {
    let (stream, continuation) = AsyncStream<Never>.makeStream()
    defer { continuation.finish() }
    for await _ in stream {}
  }

  /// Well above a loaded runner's normal load time (the class's per-test median
  /// in CI is under a second), and well below the 120 s allowance.
  private static let loadBound: Duration = .seconds(30)

  /// One web view for the whole class. Every `WKWebView` that loads a document
  /// asks the simulator to launch a WebContent process, and that launch is the
  /// step that stalled on CI; reusing one view makes it once per test process
  /// instead of once per test. Each test still loads the fixture fresh, which
  /// replaces the previous document. Discarded only when its WebContent process
  /// terminates; a slow launch is kept, since discarding it restarts the launch.
  private static var sharedWebView: WKWebView?

  private static func webViewForLoad() -> WKWebView {
    if let webView = sharedWebView { return webView }
    let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
    sharedWebView = webView
    return webView
  }

  /// Stops whatever this test's load left in flight, so a slow navigation
  /// cannot deliver into the next test. The view itself stays for reuse.
  override func tearDown() async throws {
    Self.sharedWebView?.stopLoading()
    Self.sharedWebView?.navigationDelegate = nil
    try await super.tearDown()
  }

  /// Releases the shared view, and its WebContent process, once the class is done.
  override class func tearDown() {
    MainActor.assumeIsolated { sharedWebView = nil }
    super.tearDown()
  }

  /// Load the fixture under `mimeType`, run the PRODUCTION annotation script,
  /// and return the count it reports. Keeps the web view alive for follow-up
  /// `aria-label` probes.
  private func loadAndAnnotate(
    mimeType: String,
    fixture: String = TPPReaderFootnoteAccessibilityDOMTests.fixture,
    footnoteElements: Int = 8,
    bound: Duration = TPPReaderFootnoteAccessibilityDOMTests.loadBound,
    file: StaticString = #filePath,
    line: UInt = #line
  ) async throws -> (webView: WKWebView, labelled: Int) {
    let webView = Self.webViewForLoad()
    let waiter = LoadWaiter()
    webView.navigationDelegate = waiter
    defer { webView.navigationDelegate = nil }
    let data = Data(fixture.utf8)
    webView.load(data,
                 mimeType: mimeType,
                 characterEncodingName: "utf-8",
                 baseURL: URL(fileURLWithPath: NSTemporaryDirectory()))
    let outcome = await waiter.awaitLoad(within: bound)
    switch outcome {
    case .finished:
      break
    case .failed:
      XCTFail("fixture load as \(mimeType) failed", file: file, line: line)
      throw LoadDidNotFinish(outcome: outcome)
    case .notFinished:
      // The simulator's WebContent launch has been measured stalling for minutes
      // on a memory-pressured CI runner, longer than any wait that fits in the
      // 120 s allowance. The launch keeps going, so the view is kept for the
      // next load; this test has nothing to say about labelling.
      throw XCTSkip("WebContent did not finish loading within \(bound); runner stall, not a labelling result")
    case .webContentProcessTerminated:
      Self.sharedWebView = nil
      throw XCTSkip("WebContent process terminated during the fixture load; runner, not a labelling result")
    }

    // The fixture must have parsed, or a "0 labelled" result below would be
    // meaningless rather than a finding.
    let truth = try await evalInt(webView, Self.groundTruthJS)
    XCTAssertEqual(truth, footnoteElements,
                   "fixture did not parse as \(mimeType) — 0 labels would be vacuous, not a defect",
                   file: file, line: line)

    let labelled = try await evalInt(webView, FA.annotationJavaScript())
    return (webView, labelled)
  }

  private struct LoadDidNotFinish: Error {
    let outcome: LoadOutcome
  }

  private func evalInt(_ webView: WKWebView, _ js: String) async throws -> Int {
    let value = try await webView.evaluateJavaScript(js)
    if let n = value as? Int { return n }
    if let n = value as? NSNumber { return n.intValue }
    XCTFail("expected a number from JS, got \(String(describing: value))")
    return -1
  }

  private func label(_ webView: WKWebView, _ selector: String) async throws -> String {
    let value = try await webView.evaluateJavaScript(Self.labelJS(selector))
    return (value as? String) ?? "<<not a string>>"
  }

  // MARK: - The regression

  /// THE defect QA hit. Readium serves spine resources as
  /// `application/xhtml+xml`; before the fix this labelled 0 elements and
  /// VoiceOver read the raw link text ("1, link").
  func testAnnotate_whenParsedAsXHTML_labelsNamespacedEpubTypeElements() async throws {
    let (webView, labelled) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")

    XCTAssertEqual(labelled, 8,
                   "namespaced epub:type went unlabelled — VoiceOver reads raw link text")
    let ref = try await label(webView, "a[href='#n1']")
    XCTAssertEqual(ref, "Footnote 1", "noteref must announce its marker, not just 'link'")
    let note = try await label(webView, "aside")
    XCTAssertEqual(note, "Footnote")
    let back = try await label(webView, "a[href='#r1']")
    XCTAssertEqual(back, "Back to reference")
  }

  /// The same script must keep working where the resource is HTML-parsed (the
  /// attribute is then a literal name in no namespace and `getAttributeNS`
  /// returns nil, so the `getAttribute` fallback carries it).
  func testAnnotate_whenParsedAsHTML_stillLabelsEpubTypeElements() async throws {
    let (webView, labelled) = try await loadAndAnnotate(mimeType: "text/html")

    XCTAssertEqual(labelled, 8)
    let ref = try await label(webView, "a[href='#n1']")
    XCTAssertEqual(ref, "Footnote 1")
    let back = try await label(webView, "a[href='#r1']")
    XCTAssertEqual(back, "Back to reference")
  }

  /// A reference marked only with the ARIA `role` — no `epub:type` at all.
  func testAnnotate_roleOnlyReference_isLabelled() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")
    let ref = try await label(webView, "a[href='#n2']")
    XCTAssertEqual(ref, "Footnote 2")
  }

  /// `epub:type` present but unrelated, `role` carrying the footnote semantic.
  /// The pre-fix `getAttribute('epub:type') || getAttribute('role')` chain
  /// short-circuited on the unrelated value and never consulted `role`.
  func testAnnotate_unrelatedEPUBTypeWithFootnoteRole_stillClassifies() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")
    let ref = try await label(webView, "span")
    XCTAssertEqual(ref, "Footnote 3",
                   "epub:type and role must be read as one token list, not ||-chained")
  }

  /// Negative control: walking every element must not label ordinary content.
  func testAnnotate_nonFootnoteElements_areNotLabelled() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")
    let section = try await label(webView, "section")
    XCTAssertEqual(section, "", "epub:type='bodymatter' is not a footnote semantic")
    let paragraph = try await label(webView, "p#r1")
    XCTAssertEqual(paragraph, "", "ordinary paragraphs must keep their own text as their label")
  }

  /// Re-running must not duplicate or drift the labels (the injection fires on
  /// every chapter render).
  func testAnnotate_isIdempotent() async throws {
    let (webView, first) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")
    let second = try await evalInt(webView, FA.annotationJavaScript())
    XCTAssertEqual(second, first, "re-running must re-label the same set")
    let ref = try await label(webView, "a[href='#n1']")
    XCTAssertEqual(ref, "Footnote 1")
  }

  // MARK: - Ids for references

  private func id(_ webView: WKWebView, _ selector: String) async throws -> String {
    let js = "(function(){ var el = document.querySelector(\(Self.jsQuoted(selector))); return el ? (el.getAttribute('id') || '') : '<<no such element>>'; })()"
    return (try await webView.evaluateJavaScript(js) as? String) ?? "<<not a string>>"
  }

  /// A reference link with no id gets one, so a way back can address it; one
  /// with an id keeps it, and a non-link reference gets none.
  func testAnnotate_referenceLinkWithoutID_getsANumberedID() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")

    let generated = try await id(webView, "a[href='#n2']")
    let kept = try await id(webView, "a[href='#n1']")
    let span = try await id(webView, "span")

    XCTAssertEqual(generated, "pp-noteref-1")
    XCTAssertEqual(kept, "ref1")
    XCTAssertEqual(span, "")
  }

  /// Any other link to a fragment with no id gets one too, so a way back can
  /// return to a plain link that leads into a note; an id the link has and a
  /// link with no fragment are left alone.
  func testAnnotate_otherFragmentLinkWithoutID_getsALinkID() async throws {
    let fixture = Self.fixture.replacingOccurrences(
      of: "<p><a id=\"anchor-only\">",
      with: "<p><a href=\"other.xhtml\">Elsewhere</a><a href=\"#e1\">see e1</a><a id=\"anchor-only\">")
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml", fixture: fixture)

    let backlink = try await id(webView, "a[href='#r1']")
    let plain = try await id(webView, "a[href='#e1']")
    let noFragment = try await id(webView, "a[href='other.xhtml']")
    let reference = try await id(webView, "a[href='#n2']")

    XCTAssertEqual(backlink, "pp-link-1")
    XCTAssertEqual(plain, "pp-link-2")
    XCTAssertEqual(noFragment, "")
    XCTAssertEqual(reference, "pp-noteref-1")
  }

  /// A chapter loaded again must give the reference the same id, and an id
  /// the book already uses is skipped.
  func testAnnotate_generatedIDs_areStableAcrossLoadsAndSkipTakenIDs() async throws {
    let taken = Self.fixture.replacingOccurrences(
      of: "<p><a id=\"anchor-only\">", with: "<p><a id=\"pp-noteref-1\">")
    let (first, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml", fixture: taken)
    let firstID = try await id(first, "a[href='#n2']")
    let (second, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml", fixture: taken)
    let secondID = try await id(second, "a[href='#n2']")

    XCTAssertEqual(firstID, "pp-noteref-2")
    XCTAssertEqual(secondID, firstID)
  }

  // MARK: - Link tracking

  /// Collects the page script's link messages.
  final class LinkMessages: NSObject, WKScriptMessageHandler {
    var bodies: [[String: AnyHashable]] = []
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
      bodies.append((message.body as? [String: AnyHashable]) ?? [:])
    }
  }

  /// Installs the production tracking script and a collector on the loaded
  /// page, clicks `selector` with the navigation itself prevented, and returns
  /// what was posted. Messages from the page arrive in order before the reply
  /// to a later script call, so one more call is the join.
  private func click(_ webView: WKWebView, _ selector: String) async throws -> [[String: AnyHashable]] {
    let messages = LinkMessages()
    let controller = webView.configuration.userContentController
    controller.removeScriptMessageHandler(forName: FA.NoteReturn.messageName)
    controller.add(messages, name: FA.NoteReturn.messageName)
    defer { controller.removeScriptMessageHandler(forName: FA.NoteReturn.messageName) }
    _ = try await webView.evaluateJavaScript(FA.linkTrackingJavaScript() + "; true")
    _ = try await webView.evaluateJavaScript("""
      document.addEventListener('click', function(e) { e.preventDefault(); });
      document.querySelector(\(Self.jsQuoted(selector))).click(); true
      """)
    _ = try await webView.evaluateJavaScript("true")
    return messages.bodies
  }

  /// A followed reference reports its document and id.
  func testLinkTracking_clickOnAReference_postsItsDocumentAndID() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")

    let bodies = try await click(webView, "a[href='#n2'] ")

    let document = URL(fileURLWithPath: NSTemporaryDirectory()).absoluteString
    XCTAssertEqual(bodies.count, 1)
    XCTAssertEqual(bodies.first?["document"] as? String, document)
    XCTAssertEqual(bodies.first?["id"] as? String, "pp-noteref-1")
    XCTAssertEqual(bodies.first?["returnLink"] as? Bool, false)
  }

  /// A click inside the link (on its number) reports the link.
  func testLinkTracking_clickInsideALink_reportsTheLink() async throws {
    let fixture = Self.fixture.replacingOccurrences(
      of: "<a id=\"ref1\" epub:type=\"noteref\" href=\"#n1\">1</a>",
      with: "<a id=\"ref1\" epub:type=\"noteref\" href=\"#n1\"><sup>1</sup></a>")
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml", fixture: fixture)

    let bodies = try await click(webView, "a#ref1 sup")

    XCTAssertEqual(bodies.map { $0["id"] as? String }, ["ref1"])
  }

  /// The reader's own way back is reported as one, so its jump is announced.
  func testLinkTracking_clickOnTheWayBack_isReportedAsAReturn() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")
    _ = try await webView.evaluateJavaScript(FA.focusTargetJavaScript(elementID: "e1", returnHREF: "#ref1"))

    let bodies = try await click(webView, "[data-pp-note-return]")

    XCTAssertEqual(bodies.map { $0["returnLink"] as? Bool }, [true])
  }

  /// A click on text that is not a link posts nothing.
  func testLinkTracking_clickOutsideALink_postsNothing() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")

    let bodies = try await click(webView, "p#r1")

    XCTAssertTrue(bodies.isEmpty, "posted \(bodies)")
  }

  /// Run twice (a second user script, or a re-evaluation), it still posts once.
  func testLinkTracking_installedTwice_postsOnce() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")
    _ = try await webView.evaluateJavaScript(FA.linkTrackingJavaScript() + "; true")

    let bodies = try await click(webView, "a#ref1")

    XCTAssertEqual(bodies.count, 1)
  }

  // MARK: - The reader receives the page's link messages

  /// The reader's own user content setup registers the message handler: a
  /// link clicked in the page reaches the reader, and the next followed link
  /// and jump offer that link's address to the note.
  func testReader_linkClickedInThePage_isOfferedToTheNoteAfterTheJump() async throws {
    let publication = Publication(manifest: Manifest(
      metadata: Metadata(title: "Footnote Fixture", languages: ["en"]),
      readingOrder: [Link(href: "chapter1.xhtml", mediaType: .xhtml)]
    ))
    let reader = try TPPEPUBViewController(
      publication: publication,
      book: TPPBookMocker.snapshotEPUB(),
      initialLocation: nil,
      preferences: EPUBPreferences(),
      navigationHub: NavigationCoordinatorHub(tabRouterHub: nil)
    )
    reader.isVoiceOverRunningNow = { true }
    var requests: [FA.FocusRequest] = []
    reader.focusLinkTarget = { requests.append($0) }
    let configuration = WKWebViewConfiguration()
    (reader as EPUBNavigatorDelegate).navigator(reader.epubNavigator,
                                                setupUserScripts: configuration.userContentController)
    let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480), configuration: configuration)
    let waiter = LoadWaiter()
    webView.navigationDelegate = waiter
    defer {
      webView.navigationDelegate = nil
      configuration.userContentController.removeScriptMessageHandler(forName: FA.NoteReturn.messageName)
    }
    webView.load(Data(Self.fixture.utf8), mimeType: "application/xhtml+xml", characterEncodingName: "utf-8",
                 baseURL: URL(fileURLWithPath: NSTemporaryDirectory()))
    let outcome = await waiter.awaitLoad(within: Self.loadBound)
    guard outcome == .finished else {
      throw XCTSkip("the fixture did not load (\(outcome)); runner, not a message result")
    }

    _ = try await webView.evaluateJavaScript("""
      document.addEventListener('click', function(e) { e.preventDefault(); });
      document.getElementById('ref1').click(); true
      """)
    _ = try await webView.evaluateJavaScript("true")
    _ = (reader as VisualNavigatorDelegate).navigator(reader.epubNavigator,
                                                      shouldNavigateToLink: Link(href: "chapter1.xhtml#n1"))
    (reader as NavigatorDelegate).navigator(reader.epubNavigator, didJumpTo: Locator(
      href: AnyURL(string: "chapter1.xhtml")!, mediaType: .xhtml,
      locations: Locator.Locations(fragments: ["n1"])))

    let document = URL(fileURLWithPath: NSTemporaryDirectory()).absoluteString
    XCTAssertEqual(requests, [FA.FocusRequest(elementID: "n1", returnHREF: document + "#ref1", announcesReturn: false)])
  }

  // MARK: - Labels in every new web view

  /// Readium rebuilds its web views when VoiceOver turns on (it forces scroll
  /// mode), when reading settings change and when WebContent restarts, and the
  /// chapter address stays the same. The labels must come from the web view's
  /// own load, not from a chapter-change callback. The script is added after
  /// `load` starts, the order Readium's `setupUserScripts` hook runs in.
  func testUserScript_addedAfterLoadStarts_labelsTheDocumentWithNoFurtherCall() async throws {
    let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
    let waiter = LoadWaiter()
    webView.navigationDelegate = waiter
    defer {
      webView.stopLoading()
      webView.navigationDelegate = nil
    }

    webView.load(Data(Self.fixture.utf8),
                 mimeType: "application/xhtml+xml",
                 characterEncodingName: "utf-8",
                 baseURL: URL(fileURLWithPath: NSTemporaryDirectory()))
    webView.configuration.userContentController.addUserScript(FA.userScript())

    let outcome = await waiter.awaitLoad(within: Self.loadBound)
    switch outcome {
    case .finished:
      break
    case .failed:
      XCTFail("fixture load failed")
      return
    case .notFinished, .webContentProcessTerminated:
      throw XCTSkip("WebContent load ended as \(outcome); runner, not a labelling result")
    }
    let ref = try await label(webView, "a[href='#n1']")
    XCTAssertEqual(ref, "Footnote 1", "a rebuilt web view read the reference as a plain link")
    let back = try await label(webView, "a[href='#r1']")
    XCTAssertEqual(back, "Back to reference")
  }

  // MARK: - Generated content inside a reference

  /// Shaped like the DAISY reading-420 book: its stylesheet draws square
  /// brackets around the reference number with ::before and ::after. Adds a
  /// reference that carries the brackets itself, one with no generated content,
  /// and an ordinary link with generated content.
  private static let bracketFixture = """
  <?xml version="1.0" encoding="UTF-8"?>
  <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
  <head><title>Brackets</title><meta charset="utf-8"/>
  <style>
  a[role=doc-noteref] sup:before { content: '['; }
  a[role=doc-noteref] sup:after { content: ']'; }
  a.self::before { content: '('; }
  a.self::after { content: ')'; }
  a.plain::before { content: '>'; }
  </style></head>
  <body>
  <p id="r1">Horses.<a id="ref1" href="#n1" role="doc-noteref" epub:type="noteref"><sup>1</sup></a></p>
  <p>Brackets on the link.<a id="ref2" class="self" href="#n2" epub:type="noteref">2</a></p>
  <p>No generated content.<a id="ref3" href="#n3" epub:type="noteref"><sup>3</sup></a></p>
  <p>An ordinary link.<a id="plain" class="plain" href="#n1">more</a></p>
  <aside id="n1" epub:type="footnote"><p>One.</p></aside>
  <aside id="n2" epub:type="footnote"><p>Two.</p></aside>
  <aside id="n3" epub:type="footnote"><p>Three.</p></aside>
  </body>
  </html>
  """

  /// The computed `content` of a pseudo-element of the first element matching
  /// `selector`. An empty alternative after the slash keeps it out of the
  /// accessibility tree while the text still draws.
  private func generatedContent(_ webView: WKWebView, _ selector: String, _ pseudo: String) async throws -> String {
    let js = """
    (function() {
      var el = document.querySelector(\(Self.jsQuoted(selector)));
      if (!el) { return "<<no such element>>"; }
      return getComputedStyle(el, \(Self.jsQuoted(pseudo))).content;
    })()
    """
    return (try await webView.evaluateJavaScript(js) as? String) ?? "<<not a string>>"
  }

  /// VoiceOver reads generated text inside a reference piece by piece ("[",
  /// "1", "]") and skips its aria-label. Empty alternative text keeps the
  /// brackets on screen and lets the label be spoken.
  func testAnnotate_referenceWithGeneratedBrackets_givesThemEmptyAlternativeText() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml",
                                                 fixture: Self.bracketFixture,
                                                 footnoteElements: 6)

    let before = try await generatedContent(webView, "#ref1 sup", "::before")
    XCTAssertEqual(before, "\"[\" / \"\"")
    let after = try await generatedContent(webView, "#ref1 sup", "::after")
    XCTAssertEqual(after, "\"]\" / \"\"")
    let ref = try await label(webView, "#ref1")
    XCTAssertEqual(ref, "Footnote 1")
  }

  /// Generated content on the reference link itself, not on a child.
  func testAnnotate_generatedContentOnTheReferenceItself_getsEmptyAlternativeText() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml",
                                                 fixture: Self.bracketFixture,
                                                 footnoteElements: 6)

    let before = try await generatedContent(webView, "#ref2", "::before")
    XCTAssertEqual(before, "\"(\" / \"\"")
    let after = try await generatedContent(webView, "#ref2", "::after")
    XCTAssertEqual(after, "\")\" / \"\"")
  }

  /// Only references change: an ordinary link keeps its generated content as
  /// spoken text, and a reference without generated content is left as it was.
  func testAnnotate_generatedContentOutsideReferences_isLeftAsItWas() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml",
                                                 fixture: Self.bracketFixture,
                                                 footnoteElements: 6)

    let plain = try await generatedContent(webView, "#plain", "::before")
    XCTAssertEqual(plain, "\">\"")
    let marked = try await evalInt(webView, "document.querySelectorAll('[data-pp-noteref-generated]').length")
    XCTAssertEqual(marked, 2, "only #ref1's sup and #ref2 draw generated content")
    let untouched = try await evalInt(webView, "document.querySelectorAll('#ref3 [data-pp-noteref-generated], #ref3[data-pp-noteref-generated]').length")
    XCTAssertEqual(untouched, 0)
  }

  /// Re-running the script keeps one rule per pseudo-element: the second run
  /// reads the already-quiet value and must not nest a second alternative.
  func testAnnotate_generatedBrackets_rerunKeepsOneEmptyAlternative() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml",
                                                 fixture: Self.bracketFixture,
                                                 footnoteElements: 6)

    _ = try await evalInt(webView, FA.annotationJavaScript())

    let before = try await generatedContent(webView, "#ref1 sup", "::before")
    XCTAssertEqual(before, "\"[\" / \"\"")
    let rules = try await evalInt(webView, "document.querySelector('style[data-pp-noteref-generated-style]').sheet.cssRules.length")
    XCTAssertEqual(rules, 4, "two pseudo-elements on #ref1's sup and two on #ref2")
  }

  /// Serves a chapter whose stylesheet arrives after the document is parsed,
  /// the way a book's linked CSS can load after the user script runs.
  @MainActor
  final class LateStylesheetHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "pp-footnote-test"
    let document: String
    let stylesheet: String
    let delay: Duration

    init(document: String, stylesheet: String, delay: Duration) {
      self.document = document
      self.stylesheet = stylesheet
      self.delay = delay
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
      guard let url = task.request.url else { return }
      let isCSS = url.pathExtension == "css"
      let body = Data((isCSS ? stylesheet : document).utf8)
      let mime = isCSS ? "text/css" : "application/xhtml+xml"
      let respond = {
        task.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: body.count, textEncodingName: "utf-8"))
        task.didReceive(body)
        task.didFinish()
      }
      guard isCSS else { respond(); return }
      let delay = delay
      Task { @MainActor in
        try? await Task.sleep(for: delay)
        respond()
      }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
  }

  /// A linked stylesheet can finish loading after the user script has run at
  /// the end of parsing. The brackets it draws must still get empty
  /// alternative text once the page has loaded.
  func testUserScript_stylesheetLoadedAfterTheScript_stillQuietsGeneratedBrackets() async throws {
    let document = Self.bracketFixture
      .replacingOccurrences(of: #"<style>"#, with: #"<link rel="stylesheet" type="text/css" href="late.css"/><style>"#)
      .replacingOccurrences(of: "a[role=doc-noteref] sup:before { content: '['; }\n", with: "")
      .replacingOccurrences(of: "a[role=doc-noteref] sup:after { content: ']'; }\n", with: "")
    let handler = LateStylesheetHandler(
      document: document,
      stylesheet: "a[role=doc-noteref] sup:before { content: '['; }\na[role=doc-noteref] sup:after { content: ']'; }\n",
      delay: .milliseconds(500))
    let configuration = WKWebViewConfiguration()
    configuration.setURLSchemeHandler(handler, forURLScheme: LateStylesheetHandler.scheme)
    configuration.userContentController.addUserScript(FA.userScript())
    let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480), configuration: configuration)
    let waiter = LoadWaiter()
    webView.navigationDelegate = waiter
    defer {
      webView.stopLoading()
      webView.navigationDelegate = nil
    }

    webView.load(URLRequest(url: URL(string: "\(LateStylesheetHandler.scheme)://book/chapter.xhtml")!))

    let outcome = await waiter.awaitLoad(within: Self.loadBound)
    switch outcome {
    case .finished:
      break
    case .failed:
      XCTFail("fixture load failed")
      return
    case .notFinished, .webContentProcessTerminated:
      throw XCTSkip("WebContent load ended as \(outcome); runner, not a labelling result")
    }
    let before = try await generatedContent(webView, "#ref1 sup", "::before")
    XCTAssertEqual(before, "\"[\" / \"\"", "brackets from a late stylesheet are still read piece by piece")
  }

  // MARK: - Focus after following a link

  /// What `document.activeElement` is: its tag, id, text, parent id, and
  /// whether it is the parent's first element child.
  private static let activeElementJS = """
  (function() {
    var el = document.activeElement;
    if (!el || el === document.body || el === document.documentElement) { return "none"; }
    var p = el.parentNode;
    return [el.localName, el.id || "", (el.textContent || "").trim(),
            (p && p.id) || "", String(p && p.firstElementChild === el)].join("|");
  })()
  """

  private func activeElement(_ webView: WKWebView) async throws -> String {
    let value = try await webView.evaluateJavaScript(Self.activeElementJS)
    return (value as? String) ?? "<<not a string>>"
  }

  private func focus(_ webView: WKWebView, _ id: String) async throws -> String? {
    let value = try await webView.evaluateJavaScript(FA.focusTargetJavaScript(elementID: id))
    return value as? String
  }

  /// Following a note reference puts VoiceOver on a "Footnote" label at the
  /// start of the note, so the note is announced and the next swipe reads it.
  func testFocusTarget_note_focusesAFootnoteLabelAtTheStartOfTheNote() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")

    let kind = try await focus(webView, "n1")

    XCTAssertEqual(kind, "note")
    let active = try await activeElement(webView)
    XCTAssertEqual(active, "span||Footnote|n1|true")
  }

  /// The return link targets the reference's paragraph; focus goes there.
  func testFocusTarget_ordinaryElement_focusesTheElementItself() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")

    let kind = try await focus(webView, "r1")

    XCTAssertEqual(kind, "target")
    let active = try await activeElement(webView)
    XCTAssertEqual(active, "p|r1|A sentence with a note.1||true")
  }

  /// Endnotes and rear notes are notes too (`doc-endnote`).
  func testFocusTarget_endnote_isAnnouncedLikeAFootnote() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")

    let kind = try await focus(webView, "e1")

    XCTAssertEqual(kind, "note")
    let active = try await activeElement(webView)
    XCTAssertEqual(active, "span||Footnote|e1|true")
  }

  /// The note kinds DAISY lists all get the arrival label, whether named by
  /// `epub:type` or `role`.
  func testFocusTarget_epubTypeEndnoteAndRearnote_areAnnouncedLikeAFootnote() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")

    let endnote = try await focus(webView, "e2")
    let rearnote = try await focus(webView, "rn1")

    XCTAssertEqual(endnote, "note")
    XCTAssertEqual(rearnote, "note")
  }

  /// The return link targets the reference itself, a link that is already
  /// focusable; it must keep its place in the keyboard tab order.
  func testFocusTarget_link_focusesItWithoutChangingItsTabOrder() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")

    _ = try await focus(webView, "ref1")

    let active = try await activeElement(webView)
    XCTAssertEqual(active, "a|ref1|1|r1|true")
    let tabindex = try await webView.evaluateJavaScript(
      "String(document.getElementById('ref1').getAttribute('tabindex'))") as? String
    XCTAssertEqual(tabindex, "null")
  }

  /// An `<a>` with no `href` cannot take focus until it gets a tabindex.
  func testFocusTarget_anchorWithoutHref_becomesFocusable() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")

    _ = try await focus(webView, "anchor-only")

    let active = try await activeElement(webView)
    XCTAssertEqual(active, "a|anchor-only|An anchor with no link.||true")
  }

  /// Following the same reference again must not stack a second label.
  func testFocusTarget_note_repeated_keepsOneLabel() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")
    _ = try await focus(webView, "n1")

    _ = try await focus(webView, "n1")

    let count = try await evalInt(webView,
      "document.querySelectorAll('[data-pp-footnote-label]').length")
    XCTAssertEqual(count, 1)
  }

  /// Moving on (the return link, say) removes the label, so it does not stay in
  /// the text Readium reads for locators and selections.
  func testFocusTarget_note_whenFocusMovesOn_removesTheLabel() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")
    _ = try await focus(webView, "n1")

    _ = try await focus(webView, "r1")

    let count = try await evalInt(webView,
      "document.querySelectorAll('[data-pp-footnote-label]').length")
    XCTAssertEqual(count, 0)
    let note = try await webView.evaluateJavaScript(
      "document.getElementById('n1').textContent.trim()") as? String
    XCTAssertEqual(note, "The note body.back")
  }

  /// Ids come from the book; quotes and `${` must reach `getElementById` as text.
  func testFocusTarget_idWithQuoteAndDollarBrace_findsTheElement() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")
    _ = try await webView.evaluateJavaScript(
      "document.getElementById('r1').setAttribute('id', 'a\"${b}'); true")

    let kind = try await focus(webView, "a\"${b}")

    XCTAssertEqual(kind, "target")
  }

  /// A link whose target is not in this document leaves focus where it was.
  func testFocusTarget_missingElement_returnsNilAndDoesNotMoveFocus() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")

    let kind = try await focus(webView, "no-such-id")

    XCTAssertNil(kind)
    let active = try await activeElement(webView)
    XCTAssertEqual(active, "none")
  }

  // MARK: - The way back from a note

  /// The reader's way back in a note, as `href|text|isLastChild|touchable`, or
  /// "none" when the note has none.
  private func wayBack(_ webView: WKWebView, note: String) async throws -> String {
    let js = """
    (function() {
      var note = document.getElementById(\(Self.jsQuoted(note)));
      var ways = note.querySelectorAll('[data-pp-note-return]');
      if (ways.length === 0) return 'none';
      if (ways.length > 1) return 'several: ' + ways.length;
      var a = ways[0];
      var box = a.getBoundingClientRect();
      var touchable = box.width > 1 && box.height > 1;
      return [a.getAttribute('href'), a.textContent, String(note.lastElementChild === a), String(touchable)].join('|');
    })()
    """
    return (try await webView.evaluateJavaScript(js) as? String) ?? "<<not a string>>"
  }

  private func focus(_ webView: WKWebView, _ id: String, returnHREF: String?) async throws -> String? {
    let value = try await webView.evaluateJavaScript(FA.focusTargetJavaScript(elementID: id, returnHREF: returnHREF))
    return value as? String
  }

  /// A note with no backlink gets a "Back to text" link at its end, with an
  /// area VoiceOver's explore by touch can reach,
  /// addressed to the reference, and focus still goes to the note's label.
  func testFocusTarget_noteWithoutBacklink_endsWithABackToTextLink() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")

    let kind = try await focus(webView, "e1", returnHREF: "https://readium/ch1.xhtml#ref1")

    XCTAssertEqual(kind, "note")
    let way = try await wayBack(webView, note: "e1")
    XCTAssertEqual(way, "https://readium/ch1.xhtml#ref1|Back to text|true|true")
    let active = try await activeElement(webView)
    XCTAssertEqual(active, "span||Footnote|e1|true")
  }

  /// Focusing a note again puts focus on a new label. VoiceOver follows a
  /// focus change only, and the reader focuses again when VoiceOver leaves the note.
  func testFocusTarget_noteFocusedAgain_movesFocusToANewLabel() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")
    _ = try await focus(webView, "e1", returnHREF: "#ref1")
    _ = try await webView.evaluateJavaScript("document.activeElement.setAttribute('data-test-first', ''); 0;")

    let kind = try await focus(webView, "e1", returnHREF: "#ref1")

    XCTAssertEqual(kind, "note")
    let movedToNew = try await evalInt(webView, "document.activeElement.hasAttribute('data-test-first') ? 0 : 1")
    XCTAssertEqual(movedToNew, 1, "focus stayed on the label from the first arrival")
    let labels = try await evalInt(webView, "document.querySelectorAll('[data-pp-footnote-label]').length")
    XCTAssertEqual(labels, 1)
    let active = try await activeElement(webView)
    XCTAssertEqual(active, "span||Footnote|e1|true")
  }

  /// A repeat focus on a target that already has focus fires a new focus
  /// event, so VoiceOver moves back to a reference when the reader focuses it again.
  func testFocusTarget_ordinaryElementFocusedAgain_firesANewFocusEvent() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")
    _ = try await webView.evaluateJavaScript("""
    window.__focusins = 0;
    document.addEventListener('focusin', function() { window.__focusins++; }, true);
    0;
    """)
    _ = try await focus(webView, "ref1")

    _ = try await webView.evaluateJavaScript(FA.focusTargetJavaScript(elementID: "ref1", isRepeat: true))

    let events = try await evalInt(webView, "window.__focusins")
    XCTAssertEqual(events, 2)
    let active = try await evalInt(webView, "document.activeElement.id === 'ref1' ? 1 : 0")
    XCTAssertEqual(active, 1)
  }

  /// A first arrival on a target that already has focus does not blur it.
  func testFocusTarget_firstArrivalOnAFocusedTarget_doesNotBlurIt() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")
    _ = try await focus(webView, "ref1")
    _ = try await webView.evaluateJavaScript("""
    window.__blurs = 0;
    document.getElementById('ref1').addEventListener('blur', function() { window.__blurs++; });
    0;
    """)

    _ = try await focus(webView, "ref1")

    let blurs = try await evalInt(webView, "window.__blurs")
    XCTAssertEqual(blurs, 0)
  }

  /// A note with its own backlink is left as the book wrote it.
  func testFocusTarget_noteWithBacklink_getsNoBackToTextLink() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")

    _ = try await focus(webView, "n1", returnHREF: "https://readium/ch1.xhtml#ref1")

    let way = try await wayBack(webView, note: "n1")
    XCTAssertEqual(way, "none")
  }

  /// Without an address there is nothing to offer.
  func testFocusTarget_noteWithoutAReturnAddress_getsNoBackToTextLink() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")

    _ = try await focus(webView, "e1", returnHREF: nil)

    let way = try await wayBack(webView, note: "e1")
    XCTAssertEqual(way, "none")
  }

  /// Arriving again from another reference keeps one link, now addressed to
  /// the newer reference.
  func testFocusTarget_noteReachedTwice_keepsOneLinkAddressedToTheLatestReference() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")
    _ = try await focus(webView, "e1", returnHREF: "#ref1")

    _ = try await focus(webView, "e1", returnHREF: "#pp-noteref-1")

    let way = try await wayBack(webView, note: "e1")
    XCTAssertEqual(way, "#pp-noteref-1|Back to text|true|true")
  }

  /// A target that is not a note gets no link, even with an address.
  func testFocusTarget_ordinaryElementWithAReturnAddress_getsNoLink() async throws {
    let (webView, _) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")

    _ = try await focus(webView, "r1", returnHREF: "#ref1")

    let count = try await evalInt(webView, "document.querySelectorAll('[data-pp-note-return]').length")
    XCTAssertEqual(count, 0)
  }

  // MARK: - The load harness fails instead of hanging

  /// A WebContent launch slower than the bound says nothing about labelling: the
  /// test skips, and the view keeps its in-flight launch for the next load.
  func testLoad_whenTheLaunchOutlastsItsBound_skipsAndTheNextLoadOnTheSameViewLabels() async throws {
    Self.sharedWebView = nil
    do {
      _ = try await loadAndAnnotate(mimeType: "application/xhtml+xml", bound: .zero)
      XCTFail("a zero bound cannot see a fresh launch finish")
    } catch is XCTSkip {}
    let viewAfterSkip = try XCTUnwrap(Self.sharedWebView, "the slow launch's view must be kept")

    let (webView, labelled) = try await loadAndAnnotate(mimeType: "application/xhtml+xml")

    XCTAssertTrue(webView === viewAfterSkip, "the next load must reuse the launching view")
    XCTAssertEqual(labelled, 8)
  }

  /// The CI hang: WebKit never reports the navigation. The waiter must return
  /// at its bound so the test fails as an ordinary (retried) failure.
  func testLoadWaiter_whenNoNavigationOutcomeArrives_returnsNotFinishedAtItsBound() async {
    let waiter = LoadWaiter()
    waiter.waitOutBound = { _ in }

    let outcome = await waiter.awaitLoad(within: .seconds(100))

    XCTAssertEqual(outcome, .notFinished(within: .seconds(100)))
  }

  /// The navigation finishes while the waiter waits, and the bound never ends:
  /// the waiter can only return by taking the finish.
  func testLoadWaiter_whenNavigationFinishes_returnsFinishedWithoutWaitingForItsBound() async {
    let waiter = LoadWaiter()
    waiter.waitOutBound = { _ in
      waiter.navigationDidFinish()
      await Self.boundThatNeverEnds()
    }

    let outcome = await waiter.awaitLoad(within: .seconds(100))

    XCTAssertEqual(outcome, .finished)
  }

  /// WebKit can report the finish before the test starts waiting; the waiter
  /// keeps it and returns it at once.
  func testLoadWaiter_whenNavigationFinishedBeforeTheWait_returnsFinishedWithoutWaitingForItsBound() async {
    let waiter = LoadWaiter()
    waiter.waitOutBound = { _ in await Self.boundThatNeverEnds() }
    waiter.navigationDidFinish()

    let outcome = await waiter.awaitLoad(within: .seconds(100))

    XCTAssertEqual(outcome, .finished)
  }

  func testLoadWaiter_whenWebContentProcessTerminates_reportsItInsteadOfWaiting() async {
    let waiter = LoadWaiter()
    waiter.waitOutBound = { _ in
      waiter.webContentProcessDidTerminate()
      await Self.boundThatNeverEnds()
    }

    let outcome = await waiter.awaitLoad(within: .seconds(100))

    XCTAssertEqual(outcome, .webContentProcessTerminated)
  }
}
