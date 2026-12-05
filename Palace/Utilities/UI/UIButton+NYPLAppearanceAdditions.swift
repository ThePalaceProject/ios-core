import UIKit

extension UIButton {

  @objc var titleFontName: String? {
    get {
      return titleLabel?.font.fontName
    }
    set {
      guard let newFontName = newValue,
            let fontSize = titleLabel?.font.pointSize,
            // fixed-font-size: keeps the point size the button already has; only the typeface changes
            let newFont = UIFont(name: newFontName, size: fontSize) else { return }
      titleLabel?.font = newFont
    }
  }
}
