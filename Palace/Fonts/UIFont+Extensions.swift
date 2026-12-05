import UIKit

extension UIFont {
    /// The Palace typeface at `fontSize` points for the default text size,
    /// scaled for the patron's text-size setting through `UIFontMetrics`.
    @objc class func palaceFont(ofSize fontSize: CGFloat) -> UIFont {
        palaceFont(ofSize: fontSize, compatibleWith: nil)
    }

    @objc class func semiBoldPalaceFont(ofSize fontSize: CGFloat) -> UIFont {
        semiBoldPalaceFont(ofSize: fontSize, compatibleWith: nil)
    }

    @objc class func boldPalaceFont(ofSize fontSize: CGFloat) -> UIFont {
        boldPalaceFont(ofSize: fontSize, compatibleWith: nil)
    }

    /// `traits` picks the text size to scale for; nil uses the current one.
    class func palaceFont(ofSize fontSize: CGFloat, compatibleWith traits: UITraitCollection?) -> UIFont {
        scaled(fixedPalaceFont(ofSize: fontSize), compatibleWith: traits)
    }

    class func semiBoldPalaceFont(ofSize fontSize: CGFloat, compatibleWith traits: UITraitCollection?) -> UIFont {
        scaled(fixedSemiBoldPalaceFont(ofSize: fontSize), compatibleWith: traits)
    }

    class func boldPalaceFont(ofSize fontSize: CGFloat, compatibleWith traits: UITraitCollection?) -> UIFont {
        let base = UIFont(name: TPPConfiguration.boldSystemFontName(), size: fontSize) // fixed-font-size: base size, scaled on return
            ?? .boldSystemFont(ofSize: fontSize) // fixed-font-size: base size, scaled on return
        return scaled(base, compatibleWith: traits)
    }

    /// Unscaled, for tab bar and navigation bar titles only. Those bars keep a
    /// fixed height, and at accessibility text sizes the system shows their
    /// titles in the Large Content Viewer on a long press instead.
    @objc class func fixedPalaceFont(ofSize fontSize: CGFloat) -> UIFont {
        UIFont(name: TPPConfiguration.systemFontName(), size: fontSize) // fixed-font-size: bar titles, see doc comment
            ?? .systemFont(ofSize: fontSize) // fixed-font-size: bar titles, see doc comment
    }

    /// Unscaled semibold variant of `fixedPalaceFont(ofSize:)`, for bar titles only.
    @objc class func fixedSemiBoldPalaceFont(ofSize fontSize: CGFloat) -> UIFont {
        UIFont(name: TPPConfiguration.semiBoldSystemFontName(), size: fontSize) // fixed-font-size: bar titles, see doc comment
            ?? .systemFont(ofSize: fontSize, weight: .semibold) // fixed-font-size: bar titles, see doc comment
    }

    /// Monospaced system font at `fontSize` points for the default text size,
    /// scaled on the footnote curve for the patron's text-size setting.
    class func scaledMonospacedFont(ofSize fontSize: CGFloat, weight: UIFont.Weight) -> UIFont {
        UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .monospacedSystemFont(ofSize: fontSize, weight: weight))
    }

    private class func scaled(_ font: UIFont, compatibleWith traits: UITraitCollection?) -> UIFont {
        UIFontMetrics.default.scaledFont(for: font, compatibleWith: traits)
    }
}
