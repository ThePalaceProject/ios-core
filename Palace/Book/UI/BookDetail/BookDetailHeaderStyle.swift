import SwiftUI
import UIKit

/// Picks the text and icon color for content drawn on the book detail header.
///
/// The header is the cover's dominant color, drawn as a gradient from 50%
/// opacity at the top to 100% at the bottom over `Color.primary` (black in
/// light mode, white in dark mode). The color the patron sees is that blend,
/// not the dominant color itself, so the choice is made against the blend at
/// the opacities the content sits on.
enum BookDetailHeaderStyle {

    /// The navigation bar items sit in the upper part of the header.
    static let toolbarOpacities: [CGFloat] = [0.5, 0.75]
    /// The collapsed header's title and buttons span its full height.
    static let collapsedHeaderOpacities: [CGFloat] = [0.5, 1.0]

    static func base(for colorScheme: ColorScheme) -> UIColor {
        colorScheme == .dark ? .white : .black
    }

    /// The colors the patron sees behind content at each of `opacities`.
    static func renderedBackgrounds(
        headerColor: UIColor,
        colorScheme: ColorScheme,
        opacities: [CGFloat]
    ) -> [UIColor] {
        let base = base(for: colorScheme)
        return opacities.map { WCAGContrast.composite(headerColor, opacity: $0, over: base) }
    }

    /// Black or white, whichever keeps the better worst-case contrast over
    /// the part of the header the content sits on.
    static func foreground(
        headerColor: UIColor,
        colorScheme: ColorScheme,
        opacities: [CGFloat]
    ) -> UIColor {
        WCAGContrast.readableForeground(
            on: renderedBackgrounds(headerColor: headerColor, colorScheme: colorScheme, opacities: opacities)
        )
    }

    /// The background that the header's buttons are drawn for, so that they match the text beside them.
    static func buttonBackground(on headerColor: Color, _ colorScheme: ColorScheme) -> Color {
        foreground(headerColor: UIColor(headerColor), colorScheme: colorScheme, opacities: collapsedHeaderOpacities) == .white ? .black : .white
    }

    /// The SwiftUI form used by the header's views.
    static func foreground(on headerColor: Color, _ colorScheme: ColorScheme, _ opacities: [CGFloat]) -> Color {
        Color(foreground(headerColor: UIColor(headerColor), colorScheme: colorScheme, opacities: opacities))
    }
}
