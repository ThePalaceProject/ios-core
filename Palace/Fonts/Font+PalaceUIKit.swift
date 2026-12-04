//
//  Font+Extensions.swift
//  Palace
//
//  Created by Vladimir Fedorov on 14.11.2023.
//  Copyright © 2023 The Palace Project. All rights reserved.
//

import SwiftUI

public struct PalaceFontModifier: ViewModifier {

    var style: Font.TextStyle
    var size: CGFloat?
    var weight: Font.Weight?

    public func body(content: Content) -> some View {
        content.font(
            .custom(palaceFontName, size: size ?? Self.designSize(for: style), relativeTo: style)
                .weight(weight ?? fontWeight(for: style))
        )
    }

    private let palaceFontName = "OpenSans-Regular"

    // Font sizes are described in pixels: https://www.figma.com/file/BxLs5QNmU5tCIKhO9ccAyh/TPP-UI---Style-Guidelines?type=design&node-id=1-12&mode=design&t=sGPJYuRIuFdWCIg3-0
    /// The size at the default text size. `relativeTo:` scales it, so a style
    /// without a design size reads the system size at the default text size;
    /// reading the current size would scale it twice.
    private static func designSize(for textStyle: Font.TextStyle) -> CGFloat {
        switch textStyle {
        case .largeTitle: return 34
        case .title: return 28
        case .title2: return 22
        case .title3: return 20
        case .headline: return 17
        case .subheadline: return 15
        case .body: return 17
        default:
            let defaultTextSize = UITraitCollection(preferredContentSizeCategory: .large)
            return UIFont.preferredFont(forTextStyle: translateTextStyle(textStyle), compatibleWith: defaultTextSize).pointSize
        }
    }

    private func fontWeight(for textStyle: Font.TextStyle) -> Font.Weight {
        switch textStyle {
        case .largeTitle: return .bold
        case .title: return .bold
        case .title2: return .bold
        case .title3: return .bold
        case .headline: return .bold
        case .subheadline: return .bold
        case .body: return .regular
        default: return .regular
        }
    }

    private static func translateTextStyle(_ textStyle: Font.TextStyle) -> UIFont.TextStyle {
        switch textStyle {
        case .largeTitle: return .largeTitle
        case .title: return .title1
        case .title2: return .title2
        case .title3: return .title3
        case .headline: return .headline
        case .subheadline: return .subheadline
        case .body: return .body
        case .callout: return .callout
        case .footnote: return .footnote
        case .caption: return .caption1
        case .caption2: return .caption2
        @unknown default: return .body
        }
    }
}

public extension View {
    func palaceFont(_ style: Font.TextStyle, weight: Font.Weight? = nil) -> some View {
        self.modifier(PalaceFontModifier(style: style, weight: weight))
    }
    func palaceFont(size: CGFloat, weight: Font.Weight? = nil) -> some View {
        self.modifier(PalaceFontModifier(style: .body, size: size, weight: weight))
    }
}
