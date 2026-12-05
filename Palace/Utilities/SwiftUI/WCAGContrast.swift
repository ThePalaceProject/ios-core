import SwiftUI
import UIKit

/// WCAG 2.1 contrast math, used where text sits on a color the app computes at
/// run time (for example the book detail header, tinted from the cover).
/// Text needs 4.5:1 against its background, icons and other graphics 3:1.
enum WCAGContrast {

    static let minimumTextRatio = 4.5
    static let minimumGraphicRatio = 3.0

    /// Relative luminance of an opaque sRGB color, 0 (black) to 1 (white).
    static func relativeLuminance(_ color: UIColor) -> Double {
        let (red, green, blue, _) = components(color)
        func linear(_ channel: CGFloat) -> Double {
            let value = Double(channel)
            return value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// Contrast ratio between two colors, 1 (none) to 21 (black on white).
    static func ratio(_ first: UIColor, _ second: UIColor) -> Double {
        let lumA = relativeLuminance(first)
        let lumB = relativeLuminance(second)
        return (max(lumA, lumB) + 0.05) / (min(lumA, lumB) + 0.05)
    }

    /// The opaque color seen when `top`, with its own alpha times `opacity`, is
    /// drawn over the opaque `bottom`.
    static func composite(_ top: UIColor, opacity: CGFloat = 1, over bottom: UIColor) -> UIColor {
        let (topR, topG, topB, topA) = components(top)
        let (botR, botG, botB, _) = components(bottom)
        let alpha = min(max(topA * opacity, 0), 1)
        return UIColor(
            red: topR * alpha + botR * (1 - alpha),
            green: topG * alpha + botG * (1 - alpha),
            blue: topB * alpha + botB * (1 - alpha),
            alpha: 1
        )
    }

    /// Black or white, whichever reads better on every one of `backgrounds`:
    /// the choice with the higher worst-case ratio wins.
    static func readableForeground(on backgrounds: [UIColor]) -> UIColor {
        guard !backgrounds.isEmpty else { return .label }
        let worstOnWhite = backgrounds.map { ratio(.white, $0) }.min() ?? 0
        let worstOnBlack = backgrounds.map { ratio(.black, $0) }.min() ?? 0
        return worstOnWhite >= worstOnBlack ? .white : .black
    }

    private static func components(_ color: UIColor) -> (CGFloat, CGFloat, CGFloat, CGFloat) {
        // getRed converts grayscale and extended-sRGB colors to sRGB on iOS.
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return (red, green, blue, alpha)
    }
}
