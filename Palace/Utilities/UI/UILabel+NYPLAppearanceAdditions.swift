import UIKit

extension UILabel {

  @objc var fontName: String? {
    get {
      return font.fontName
    }
    set {
      guard let newFontName = newValue else { return }
      let fontSize = font.pointSize
      // fixed-font-size: keeps the point size the label already has; only the typeface changes
      if let newFont = UIFont(name: newFontName, size: fontSize) {
        font = newFont
      }
    }
  }
}

extension UILabel {
  /// Scales the label's current font (a fixed size set in a storyboard) with
  /// the patron's text-size setting, and keeps it in step when the setting
  /// changes. Call once per label: each call scales the font again.
  func scaleFontWithTextSize(_ textStyle: UIFont.TextStyle = .body) {
    font = UIFontMetrics(forTextStyle: textStyle).scaledFont(for: font)
    adjustsFontForContentSizeCategory = true
  }
}

