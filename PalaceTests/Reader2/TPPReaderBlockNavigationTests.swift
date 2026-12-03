//
//  TPPReaderBlockNavigationTests.swift
//  PalaceTests
//
//  DAISY reading-810 — unit tests for the pure block-navigation core:
//  the block-element selector / tag classifier and the shape of the DOM-marking
//  JavaScript. The WKWebView marking + focus-walk JS is a thin mirror of this
//  spec and is verified at runtime (device VoiceOver / simdrive host-AX), not
//  here — the runtime DOM effect crosses the host-AX boundary the simulator
//  cannot inspect.
//

import XCTest
@testable import Palace

@MainActor
final class TPPReaderBlockNavigationTests: XCTestCase {

  typealias BN = TPPReaderBlockNavigation

  // MARK: - isBlockTag(_:)

  func testIsBlockTag_paragraph_isTrue() {
    XCTAssertTrue(BN.isBlockTag("p"))
  }

  func testIsBlockTag_headings_areTrue() {
    XCTAssertTrue(BN.isBlockTag("h1"))
    XCTAssertTrue(BN.isBlockTag("h2"))
    XCTAssertTrue(BN.isBlockTag("h6"))
  }

  func testIsBlockTag_listItem_isTrue() {
    XCTAssertTrue(BN.isBlockTag("li"))
  }

  func testIsBlockTag_blockquote_isTrue() {
    XCTAssertTrue(BN.isBlockTag("blockquote"))
  }

  func testIsBlockTag_definitionAndFigureAndPre_areTrue() {
    XCTAssertTrue(BN.isBlockTag("dd"))
    XCTAssertTrue(BN.isBlockTag("dt"))
    XCTAssertTrue(BN.isBlockTag("figcaption"))
    XCTAssertTrue(BN.isBlockTag("pre"))
  }

  func testIsBlockTag_inlineElements_areFalse() {
    XCTAssertFalse(BN.isBlockTag("span"))
    XCTAssertFalse(BN.isBlockTag("a"))
    XCTAssertFalse(BN.isBlockTag("em"))
  }

  func testIsBlockTag_isCaseInsensitive() {
    XCTAssertTrue(BN.isBlockTag("P"))
    XCTAssertTrue(BN.isBlockTag("BlockQuote"))
  }

  func testIsBlockTag_nilAndUnrelated_areFalse() {
    XCTAssertFalse(BN.isBlockTag(nil))
    XCTAssertFalse(BN.isBlockTag(""))
    XCTAssertFalse(BN.isBlockTag("div"))
  }

  // MARK: - blockSelector

  func testBlockSelector_containsKeyBlockTags() {
    let s = BN.blockSelector
    XCTAssertTrue(s.contains("p"))
    XCTAssertTrue(s.contains("h1"))
    XCTAssertTrue(s.contains("li"))
    XCTAssertTrue(s.contains("blockquote"))
    XCTAssertTrue(s.contains("[role=\"heading\"]"))
    XCTAssertTrue(s.contains("[role=\"listitem\"]"))
  }

  // MARK: - annotationJavaScript()

  func testAnnotationJS_isNonEmptyAndCarriesSelectorMarkerAndCount() {
    let js = BN.annotationJavaScript()
    XCTAssertFalse(js.isEmpty)
    // Mirrors the Swift selector spec and writes the atomic-stop marker.
    XCTAssertTrue(js.contains("querySelectorAll"))
    XCTAssertTrue(js.contains("blockquote"))
    XCTAssertTrue(js.contains("data-pp-block"))
    XCTAssertTrue(js.contains("tabindex"))
    // Returns a count for verification logging.
    XCTAssertTrue(js.contains("return n"))
  }

  func testAnnotationJS_skipsNestedBlocks() {
    // Only the OUTERMOST matching element is marked (an <li> wrapping a <p>
    // is one stop, not two), implemented via an ancestor `closest` check.
    let js = BN.annotationJavaScript()
    XCTAssertTrue(js.contains("closest"))
  }

  // MARK: - nextBlockJavaScript(forward:)

  func testNextBlockJS_forwardAndBackBothFocusAMarkedBlock() {
    let fwd = BN.nextBlockJavaScript(forward: true)
    let back = BN.nextBlockJavaScript(forward: false)
    XCTAssertFalse(fwd.isEmpty)
    XCTAssertFalse(back.isEmpty)
    for js in [fwd, back] {
      XCTAssertTrue(js.contains("data-pp-block"))
      XCTAssertTrue(js.contains("activeElement"))
      XCTAssertTrue(js.contains(".focus()"))
    }
    // Direction is carried into the DOM walk.
    XCTAssertTrue(fwd.contains("var FORWARD = true"))
    XCTAssertTrue(back.contains("var FORWARD = false"))
  }

  // MARK: - RotorStepper

  /// A rotor step must return without waiting on the web view, then report the
  /// move once the focus walk answers on the main actor.
  func testRotorStep_WhenWebViewAnswersWithTag_ReturnsAtOnceAndReportsMove() async {
    var results: [(Bool, String?)] = []
    let stepper = BN.RotorStepper(
      evaluate: { _ in "P" },
      completion: { forward, tag in results.append((forward, tag)) }
    )

    let start = Date()
    let reported = stepper.step(forward: true)
    let elapsed = Date().timeIntervalSince(start)
    await stepper.pendingStep?.value

    XCTAssertTrue(reported)
    XCTAssertLessThan(elapsed, 0.1, "the rotor step blocked the main thread")
    XCTAssertEqual(results.map(\.0), [true])
    XCTAssertEqual(results.map(\.1), ["P"])
  }

  /// After the walk reports the chapter edge in one direction, the next step
  /// that way reports no item (VoiceOver plays its boundary sound) without
  /// running the walk again; the other direction still steps.
  func testRotorStep_AfterEdgeReached_ReportsNoItemInThatDirectionOnly() async {
    var answers: [Any?] = [NSNull(), "H2"]
    var evaluated: [String] = []
    var results: [String?] = []
    let stepper = BN.RotorStepper(
      evaluate: { js in evaluated.append(js); return answers.removeFirst() },
      completion: { _, tag in results.append(tag) }
    )

    _ = stepper.step(forward: true)
    await stepper.pendingStep?.value
    let forwardAtEdge = stepper.step(forward: true)
    let back = stepper.step(forward: false)
    await stepper.pendingStep?.value

    XCTAssertFalse(forwardAtEdge)
    XCTAssertTrue(back)
    XCTAssertEqual(evaluated.count, 2)
    XCTAssertEqual(results, [nil, "H2"])
  }

  /// A move in the opposite direction leaves the edge, so stepping forward
  /// runs the walk again.
  func testRotorStep_AfterMovingAwayFromEdge_StepsTowardItAgain() async {
    var answers: [Any?] = [NSNull(), "P", "LI"]
    var results: [String?] = []
    let stepper = BN.RotorStepper(
      evaluate: { _ in answers.removeFirst() },
      completion: { _, tag in results.append(tag) }
    )

    _ = stepper.step(forward: true)
    await stepper.pendingStep?.value
    _ = stepper.step(forward: false)
    await stepper.pendingStep?.value
    let forwardAgain = stepper.step(forward: true)
    await stepper.pendingStep?.value

    XCTAssertTrue(forwardAgain)
    XCTAssertEqual(results, [nil, "P", "LI"])
  }

  /// A new chapter clears the edges, so a step toward a former edge runs.
  func testRotorStep_AfterReset_StepsTowardFormerEdge() async {
    var answers: [Any?] = [NSNull(), "P"]
    var results: [String?] = []
    let stepper = BN.RotorStepper(
      evaluate: { _ in answers.removeFirst() },
      completion: { _, tag in results.append(tag) }
    )

    _ = stepper.step(forward: true)
    await stepper.pendingStep?.value
    stepper.reset()
    let afterReset = stepper.step(forward: true)
    await stepper.pendingStep?.value

    XCTAssertTrue(afterReset)
    XCTAssertEqual(results, [nil, "P"])
  }

  /// Two quick steps report in the order they were taken, even when the first
  /// walk answers later than the second would.
  func testRotorStep_TwoQuickSteps_ReportInOrder() async {
    var results: [String?] = []
    var call = 0
    let stepper = BN.RotorStepper(
      evaluate: { _ in
        call += 1
        if call == 1 {
          try? await Task.sleep(nanoseconds: 50_000_000)
          return "P"
        }
        return "H1"
      },
      completion: { _, tag in results.append(tag) }
    )

    _ = stepper.step(forward: true)
    _ = stepper.step(forward: true)
    await stepper.pendingStep?.value

    XCTAssertEqual(results, ["P", "H1"])
  }
}
