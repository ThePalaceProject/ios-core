//
//  FontFamily.swift
//  Palace
//
//  Typography system — available font families for EPUB reader.
//

import SwiftUI
import UIKit

/// Categories for grouping fonts in the picker UI.
enum FontCategory: String, Codable, CaseIterable {
    case serif = "Serif"
    case sansSerif = "Sans-Serif"
    case accessibility = "Accessibility"

    /// Localized section title. `rawValue` is the Codable value and stays English.
    var displayName: String {
        switch self {
        case .serif: return Strings.ReaderTypography.fontCategorySerif
        case .sansSerif: return Strings.ReaderTypography.fontCategorySansSerif
        case .accessibility: return Strings.ReaderTypography.fontCategoryAccessibility
        }
    }
}

/// Represents a font family available for use in the EPUB reader.
/// Each font provides its CSS value for injection into Readium's rendering pipeline.
enum TPPFontFamily: String, Codable, CaseIterable, Identifiable {
    case sfPro = "SF Pro"
    case newYork = "New York"
    case georgia = "Georgia"
    case palatino = "Palatino"
    case timesNewRoman = "Times New Roman"
    case helveticaNeue = "Helvetica Neue"
    case avenir = "Avenir"
    case openDyslexic = "OpenDyslexic"

    var id: String { rawValue }

    /// Font family names are PROPER NAMES and are deliberately not localized.
    var displayName: String { rawValue }

    /// The CSS font-family value injected into EPUB content via Readium.
    var cssValue: String {
        switch self {
        case .sfPro:
            return "-apple-system, 'SF Pro Text', 'SF Pro Display', system-ui, sans-serif"
        case .newYork:
            return "'New York', 'SFUI-NYSerif', ui-serif, Georgia, serif"
        case .georgia:
            return "Georgia, 'Times New Roman', serif"
        case .palatino:
            return "'Palatino Linotype', Palatino, 'Book Antiqua', serif"
        case .timesNewRoman:
            return "'Times New Roman', Times, serif"
        case .helveticaNeue:
            return "'Helvetica Neue', Helvetica, Arial, sans-serif"
        case .avenir:
            return "'Avenir Next', Avenir, 'Helvetica Neue', sans-serif"
        case .openDyslexic:
            return "'OpenDyslexic3', 'OpenDyslexic', sans-serif"
        }
    }

    /// The category this font belongs to, used for grouping in the picker.
    var category: FontCategory {
        switch self {
        case .georgia, .palatino, .timesNewRoman, .newYork:
            return .serif
        case .sfPro, .helveticaNeue, .avenir:
            return .sansSerif
        case .openDyslexic:
            return .accessibility
        }
    }

    /// Sample preview text shown in the font picker row.
    var previewText: String {
        "The quick brown fox jumps over the lazy dog"
    }

    /// The installed font name, or nil for the system font.
    private var postScriptName: String? {
        switch self {
        case .sfPro: return nil
        case .newYork, .georgia: return "Georgia"
        case .palatino: return "Palatino"
        case .timesNewRoman: return "TimesNewRomanPSMT"
        case .helveticaNeue: return "HelveticaNeue"
        case .avenir: return "AvenirNext-Regular"
        case .openDyslexic: return "OpenDyslexic3"
        }
    }

    /// Returns a UIFont for this family at the given size, falling back to system font.
    /// The size is the reader's own text size, so it is not scaled again here;
    /// settings UI that labels a font uses `scaledUIFont(size:)`.
    func uiFont(size: CGFloat) -> UIFont {
        // fixed-font-size: the reader text size, set by the patron in the reader
        let fallback = UIFont.systemFont(ofSize: size)
        if self == .newYork,
           let descriptor = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .body).withDesign(.serif) {
            // fixed-font-size: the reader text size, set by the patron in the reader
            return UIFont(descriptor: descriptor, size: size)
        }
        guard let name = postScriptName else { return fallback }
        // fixed-font-size: the reader text size, set by the patron in the reader
        return UIFont(name: name, size: size) ?? fallback
    }

    /// This family at `size` points for the default text size, scaled for the
    /// patron's text-size setting. For labels in the settings UI.
    func scaledUIFont(size: CGFloat) -> UIFont {
        UIFontMetrics.default.scaledFont(for: uiFont(size: size))
    }

    /// SwiftUI Font for use in previews and settings UI.
    func swiftUIFont(size: CGFloat) -> Font {
        Font(uiFont(size: size))
    }

    /// Whether this font is available on the current device.
    var isAvailable: Bool {
        switch self {
        case .sfPro:
            return true // System font always available
        case .newYork:
            return UIFontDescriptor.preferredFontDescriptor(withTextStyle: .body)
                .withDesign(.serif) != nil
        case .openDyslexic:
            // fixed-font-size: availability probe; the size does not matter
            return UIFont(name: "OpenDyslexic3", size: 12) != nil
        default:
            // fixed-font-size: availability probe; the size does not matter
            let system = UIFont.systemFont(ofSize: 12)
            let probe = uiFont(size: 12)
            return probe.familyName != system.familyName || probe.fontName != system.fontName
        }
    }

    /// All fonts in a given category.
    static func fonts(in category: FontCategory) -> [TPPFontFamily] {
        allCases.filter { $0.category == category }
    }
}
