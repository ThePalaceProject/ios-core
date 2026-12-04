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
