//
//  EPUBBookEndDetector.swift
//  Palace
//
//  Decides when a reader has reached the end of an EPUB, for the rating
//  prompt's "finished a book" moment (PP-5692).
//

import Foundation
@preconcurrency import ReadiumShared
@preconcurrency import ReadiumNavigator

enum EPUBBookEndDetector {

  /// The progression at which a book counts as finished.
  static let finishedProgression = 0.99

  /// - Parameters:
  ///   - totalProgression: the reported location's total progression. Readium
  ///     reports where the visible page starts, so on a short book the last
  ///     page can start well below `finishedProgression`.
  ///   - viewport: the navigator's visible range, which also gives where the
  ///     visible page ends.
  ///   - lastReadingOrderHref: the publication's last reading-order item.
  static func isAtEnd(
    totalProgression: Double?,
    viewport: NavigatorViewport?,
    lastReadingOrderHref: AnyURL?
  ) -> Bool {
    if let totalProgression, totalProgression >= finishedProgression {
      return true
    }
    guard let lastReadingOrderHref,
          let lastVisible = viewport?.resources.last else {
      return false
    }
    return lastVisible.href.removingFragment().isEquivalentTo(lastReadingOrderHref.removingFragment())
      && lastVisible.progression.upperBound >= finishedProgression
  }
}
