//
//  EPUBBookEndDetectorTests.swift
//  PalaceTests
//
//  When an EPUB counts as finished for the rating prompt (PP-5692): at the end
//  of the last reading-order item, not only at a total progression of 0.99.
//

import XCTest
@preconcurrency import ReadiumShared
@preconcurrency import ReadiumNavigator
@testable import Palace

final class EPUBBookEndDetectorTests: XCTestCase {

  private let chapter1 = AnyURL(string: "OEBPS/chapter1.xhtml")!
  private let lastChapter = AnyURL(string: "OEBPS/chapter7.xhtml")!

  private func viewport(_ resources: [(AnyURL, ClosedRange<Double>)],
                        total: ClosedRange<Double> = 0.9...0.95) -> NavigatorViewport {
    NavigatorViewport(
      resources: resources.map { NavigatorViewport.Resource(href: $0.0, progression: $0.1) },
      progression: total
    )
  }

  /// The 7-page book seen in testing: its last page starts at 0.946 but shows
  /// the end of the last chapter.
  func testShortBook_lastPageShowsTheEndOfTheLastItem_isAtEnd() {
    XCTAssertTrue(EPUBBookEndDetector.isAtEnd(
      totalProgression: 0.946,
      viewport: viewport([(lastChapter, 0.6...1.0)]),
      lastReadingOrderHref: lastChapter))
  }

  /// The end of the last item within the 0.99 threshold also counts.
  func testLastItem_visibleToNearTheEnd_isAtEnd() {
    XCTAssertTrue(EPUBBookEndDetector.isAtEnd(
      totalProgression: 0.5,
      viewport: viewport([(lastChapter, 0.8...0.995)]),
      lastReadingOrderHref: lastChapter))
  }

  /// The threshold itself counts as the end.
  func testLastItem_visibleExactlyToTheThreshold_isAtEnd() {
    XCTAssertTrue(EPUBBookEndDetector.isAtEnd(
      totalProgression: 0.5,
      viewport: viewport([(lastChapter, 0.8...0.99)]),
      lastReadingOrderHref: lastChapter))
  }

  /// Two resources visible (a spread): the LAST visible one decides.
  func testSpread_endingAtTheEndOfTheLastItem_isAtEnd() {
    XCTAssertTrue(EPUBBookEndDetector.isAtEnd(
      totalProgression: 0.9,
      viewport: viewport([(chapter1, 0.9...1.0), (lastChapter, 0.0...1.0)]),
      lastReadingOrderHref: lastChapter))
  }

  /// The last chapter's first page is not the end of the book.
  func testLastItem_middleOfTheChapter_isNotAtEnd() {
    XCTAssertFalse(EPUBBookEndDetector.isAtEnd(
      totalProgression: 0.9,
      viewport: viewport([(lastChapter, 0.2...0.6)]),
      lastReadingOrderHref: lastChapter))
  }

  /// The end of an earlier chapter is not the end of the book.
  func testEarlierItem_atItsEnd_isNotAtEnd() {
    XCTAssertFalse(EPUBBookEndDetector.isAtEnd(
      totalProgression: 0.5,
      viewport: viewport([(chapter1, 0.7...1.0)]),
      lastReadingOrderHref: lastChapter))
  }

  /// A fragment on the visible href still matches the last item.
  func testLastItemWithFragment_atItsEnd_isAtEnd() {
    XCTAssertTrue(EPUBBookEndDetector.isAtEnd(
      totalProgression: 0.9,
      viewport: viewport([(AnyURL(string: "OEBPS/chapter7.xhtml#end")!, 0.7...1.0)]),
      lastReadingOrderHref: lastChapter))
  }

  /// The existing rule still applies when there is no viewport.
  func testNoViewport_totalProgressionAtThreshold_isAtEnd() {
    XCTAssertTrue(EPUBBookEndDetector.isAtEnd(
      totalProgression: 0.99, viewport: nil, lastReadingOrderHref: lastChapter))
  }

  func testNoViewport_totalProgressionBelowThreshold_isNotAtEnd() {
    XCTAssertFalse(EPUBBookEndDetector.isAtEnd(
      totalProgression: 0.946, viewport: nil, lastReadingOrderHref: lastChapter))
  }

  /// Without a known last item, the viewport cannot decide.
  func testNoLastItem_isDecidedByTotalProgressionOnly() {
    XCTAssertFalse(EPUBBookEndDetector.isAtEnd(
      totalProgression: 0.946,
      viewport: viewport([(lastChapter, 0.6...1.0)]),
      lastReadingOrderHref: nil))
  }
}
