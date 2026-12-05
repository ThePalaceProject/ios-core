//
//  TPPReaderFont.swift
//  Palace
//
//  Created by Vladimir Fedorov on 15.02.2022.
//  Copyright © 2022 The Palace Project. All rights reserved.
//

import SwiftUI

enum TPPReaderFont: String, CaseIterable, Identifiable {
    case original = "Original" // Readium2 shows default book font for index 0
    case sansSerif = "Helvetica"
    case serif = "Georgia"
    case dyslexic = "OpenDyslexic"

    typealias DisplayStrings = Strings.TPPReaderFont

    var id: String {
        rawValue
    }

    /// Font size for preview
    var previewSize: CGFloat {
        switch self {
        case .dyslexic: return 20.0
        default: return 24.0
        }
    }

    /// Property index returns non-optional element index
    var propertyIndex: Int {
        guard let index = TPPReaderFont.allCases.firstIndex(of: self) else {
            return 0 // default book font
        }
        return index
    }

    /// UIFont object for TPPReaderFont element. It grows with the text-size
    /// setting up to 36 points, the most the 50-point button row can show.
    private var uiFont: UIFont? {
        let name = self == .dyslexic ? "OpenDyslexic3" : rawValue // "OpenDyslexic" in Readium2
        guard let base = UIFont(name: name, size: previewSize) else { return nil } // fixed-font-size: base size, scaled below
        return UIFontMetrics.default.scaledFont(for: base, maximumPointSize: 36)
    }

    /// SwiftUI Font structure for TPPReaderFont element
    var font: Font? {
        if let uiFont = uiFont {
            return Font(uiFont: uiFont)
        }
        return nil
    }

    /// Accessibility text for accessibility labels
    var accessibilityText: String {
        switch self {
        case .original: return DisplayStrings.original
        case .sansSerif: return DisplayStrings.sans
        case .serif: return DisplayStrings.serif
        case .dyslexic: return DisplayStrings.dyslexic
        }
    }
}
