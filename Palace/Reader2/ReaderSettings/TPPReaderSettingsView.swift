//
//  TPPReaderSettingsView.swift
//  Palace
//
//  Created by Vladimir Fedorov on 02.02.2022.
//  Copyright © 2022 The Palace Project. All rights reserved.
//

import SwiftUI
import ReadiumShared
import ReadiumNavigator
import CryptoKit

/// Height of settings view controls
private let buttonHeight = 50.0

struct TPPReaderSettingsView: View {

    @ObservedObject var settings: TPPReaderSettings

    /// Popover size: 320 by 240 points at the default text size. The height
    /// grows with the text-size setting, and the content scrolls when the
    /// screen cannot give the popover that much room.
    static func preferredContentSize(compatibleWith traits: UITraitCollection?) -> CGSize {
        CGSize(width: 320, height: UIFontMetrics.default.scaledValue(for: 240, compatibleWith: traits))
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                fontButtons
                Divider()
                appearanceButtons
                Divider()
                fontSizeButtons
                Divider()
                brightnessControl
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity)
        .background(
            Rectangle()
                .edgesIgnoringSafeArea([.top]) // This extends background to cover popover triangle
                .foregroundStyle(Color(settings.backgroundColor))
        )
        // Cross-fade the whole panel (text + background colors) when the reader
        // appearance changes (white / sepia / black) instead of hard-cutting.
        .accessibleAnimation(PalaceMotion.standard, value: settings.appearanceIndex)
    }

    /// Set of font family buttons
    @ViewBuilder
    var fontButtons: some View {
        HStack(spacing: 0) {
            ForEach(TPPReaderFont.allCases.dropFirst()) { readerFont in
                Button {
                    settings.changeFontFamily(fontFamilyIndex: readerFont.propertyIndex)
                } label: {
                    Text("Aa").underline(readerFont.propertyIndex == settings.fontFamilyIndex)
                }
                .accessibility(label: Text(readerFont.accessibilityText))
                .buttonStyle(SettingsButtonStyle(settings: settings))
                .font(readerFont.font)

                if readerFont.propertyIndex != TPPReaderFont.allCases.last?.propertyIndex {
                    Divider()
                        .frame(height: buttonHeight)
                }
            }
        }
    }

    /// Set of reader appearance buttons
    @ViewBuilder
    var appearanceButtons: some View {
        HStack(spacing: 0) {
            ForEach(TPPReaderAppearance.allCases) { readerAppearance in
                Button {
                    settings.changeAppearance(appearanceIndex: readerAppearance.propertyIndex)
                } label: {
                    // Four samples share the popover width; at large text sizes
                    // a shorter sample fits whole. The accessibility label names the theme.
                    ViewThatFits(in: .horizontal) {
                        Text("ABCabc").underline(readerAppearance.propertyIndex == settings.appearanceIndex)
                        Text("Aa").underline(readerAppearance.propertyIndex == settings.appearanceIndex)
                    }
                }
                .accessibility(label: Text(readerAppearance.accessibilityText))
                .buttonStyle(SettingsButtonStyle(settings: settings, textColor: readerAppearance.associatedColors.textColor))
                .font(.body)
                .background(
                    Rectangle()
                        .foregroundStyle(Color(readerAppearance.associatedColors.backgroundColor))
                )

                if readerAppearance.propertyIndex != TPPReaderAppearance.allCases.last?.propertyIndex {
                    Divider()
                        .frame(height: buttonHeight)
                }
            }
        }
    }

    /// Buttons to decrease and increase the size of text font
    var fontSizeButtons: some View {
        HStack(alignment: .center, spacing: 0) {
            Button {
                settings.decreaseFontSize()
            } label: {
                fontSizeText(size: 14)
                    .foregroundStyle(Color(settings.textColor))
                    .imageScale(.large)
                    .opacity(imageOpacity(state: settings.canDecreaseFontSize))
            }
            .buttonStyle(SettingsButtonStyle(settings: settings))
            .disabled(!settings.canDecreaseFontSize)
            .accessibilityLabel(Strings.ReaderFontSize.decrease)

            Divider()
                .frame(height: buttonHeight)

            Button {
                settings.increaseFontSize()
            } label: {
                fontSizeText(size: 20)
                    .foregroundStyle(Color(settings.textColor))
                    .imageScale(.large)
                    .opacity(imageOpacity(state: settings.canIncreaseFontSize))
            }
            .buttonStyle(SettingsButtonStyle(settings: settings))
            .disabled(!settings.canIncreaseFontSize)
            .accessibilityLabel(Strings.ReaderFontSize.increase)
        }
    }

    /// "A" text element for font size buttons
    ///
    /// Font size is number rather than style to avoid scaling.
    ///
    /// - Parameter size: text size
    /// - Returns: Text element
    @ViewBuilder
    func fontSizeText(size: Double) -> some View {
        Text("A")
            // fixed-font-size: the glyph size is the control's meaning; scaling it would make small and large read alike
            .font(.system(size: size, weight: .medium, design: .rounded))
            .accessibilityLabel(String(format: NSLocalizedString("Font size %g", comment: "Font size picker option"), size))
    }

    /// Screen brightness control
    var brightnessControl: some View {
        HStack(spacing: 0) {
            Image(systemName: "sun.min")
                .foregroundStyle(Color(settings.textColor))
                .accessibilityHidden(true) // Slider provides accessibility

            Slider(
                value: $settings.screenBrightness,
                in: 0...1.0,
                step: 0.01
            )
            .accentColor(Color(settings.textColor))
            .accessibilityLabel(NSLocalizedString("Screen brightness", comment: "Brightness slider accessibility"))

            Image(systemName: "sun.max")
                .imageScale(.large)
                .foregroundStyle(Color(settings.textColor))
                .accessibilityHidden(true) // Slider provides accessibility
        }
        .padding()
        .onReceive(NotificationCenter.default.publisher(for: UIScreen.brightnessDidChangeNotification)) { notification in
            if let screen = notification.object as? UIScreen, screen.brightness != settings.screenBrightness {
                settings.screenBrightness = screen.brightness
            }
        }
    }

    /// Opacity for images depending on the model variable state
    /// - Parameter state: Boolean variable, enabled or disabled
    /// - Returns: opacity for the state
    func imageOpacity(state: Bool) -> Double {
        state ? 1 : 0.3
    }
}

struct SettingsButtonStyle: ButtonStyle {

    @ObservedObject var settings: TPPReaderSettings

    var textColor: UIColor?

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Color(textColor ?? settings.textColor))
            .frame(minWidth: buttonHeight, maxWidth: .infinity, minHeight: buttonHeight)
            .contentShape(Rectangle())
    }
}

struct TPPReaderSettingsView_Previews: PreviewProvider {
    static var previews: some View {
        TPPReaderSettingsView(settings: TPPReaderSettings())
    }
}
