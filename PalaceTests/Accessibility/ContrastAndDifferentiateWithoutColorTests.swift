import SwiftUI
import XCTest
@testable import Palace

/// Contrast of the app's own colors (default and Increase Contrast) and the
/// non-color selection cue shown with Differentiate Without Color.
final class ContrastAndDifferentiateWithoutColorTests: XCTestCase {

    // MARK: - Helpers

    private func hex(_ value: UInt32) -> UIColor {
        UIColor(red: CGFloat((value >> 16) & 0xFF) / 255,
                green: CGFloat((value >> 8) & 0xFF) / 255,
                blue: CGFloat(value & 0xFF) / 255,
                alpha: 1)
    }

    private func traits(dark: Bool, highContrast: Bool) -> UITraitCollection {
        UITraitCollection(traitsFrom: [
            UITraitCollection(userInterfaceStyle: dark ? .dark : .light),
            UITraitCollection(accessibilityContrast: highContrast ? .high : .normal),
        ])
    }

    private func asset(_ name: String, _ traits: UITraitCollection) throws -> UIColor {
        let color = try XCTUnwrap(UIColor(named: name, in: .main, compatibleWith: traits), "\(name) is missing")
        return color.resolvedColor(with: traits)
    }

    // MARK: - WCAGContrast

    func testRatio_BlackOnWhite_IsTwentyOne() {
        XCTAssertEqual(WCAGContrast.ratio(.black, .white), 21, accuracy: 0.01)
        XCTAssertEqual(WCAGContrast.ratio(.white, .black), 21, accuracy: 0.01)
    }

    func testComposite_HalfOpacityRedOverBlack_HalvesTheRedChannel() {
        let blended = WCAGContrast.composite(.red, opacity: 0.5, over: .black)
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        blended.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        XCTAssertEqual(red, 0.5, accuracy: 0.001)
        XCTAssertEqual(green, 0, accuracy: 0.001)
        XCTAssertEqual(alpha, 1, accuracy: 0.001)
    }

    func testReadableForeground_PicksTheColorWithTheBetterWorstCase() {
        XCTAssertEqual(WCAGContrast.readableForeground(on: [hex(0x101010)]), .white)
        XCTAssertEqual(WCAGContrast.readableForeground(on: [hex(0xF0F0F0)]), .black)
        // Mixed: black is better on the mid-gray stop, but nearly invisible on
        // the dark one, so white has the better worst case.
        XCTAssertEqual(WCAGContrast.readableForeground(on: [hex(0x909090), hex(0x101010)]), .white)
    }

    func testReadableForeground_NoBackgrounds_FallsBackToLabel() {
        XCTAssertEqual(WCAGContrast.readableForeground(on: []), .label)
    }

    // MARK: - Book detail header

    /// The fixture cover's header (a muted red) put black Back text on a dark
    /// brown top edge; the choice must hold 4.5:1 where the toolbar sits.
    func testHeaderForeground_MutedRedCoverInLightMode_IsWhiteAndReadable() {
        let header = hex(0xB87066)
        let backgrounds = BookDetailHeaderStyle.renderedBackgrounds(
            headerColor: header, colorScheme: .light, opacities: BookDetailHeaderStyle.toolbarOpacities)
        let foreground = BookDetailHeaderStyle.foreground(
            headerColor: header, colorScheme: .light, opacities: BookDetailHeaderStyle.toolbarOpacities)

        XCTAssertEqual(foreground, .white)
        for background in backgrounds {
            XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(foreground, background), WCAGContrast.minimumTextRatio)
        }
    }

    /// In dark mode the header blends over white, so a pale cover needs black text.
    func testHeaderForeground_PaleCoverInDarkMode_IsBlack() {
        let foreground = BookDetailHeaderStyle.foreground(
            headerColor: hex(0xF4E9D0), colorScheme: .dark, opacities: BookDetailHeaderStyle.toolbarOpacities)
        XCTAssertEqual(foreground, .black)
    }

    func testRenderedBackgrounds_BlendOverTheSchemeBase() {
        let light = BookDetailHeaderStyle.renderedBackgrounds(headerColor: .white, colorScheme: .light, opacities: [0.5])
        let dark = BookDetailHeaderStyle.renderedBackgrounds(headerColor: .black, colorScheme: .dark, opacities: [0.5])
        XCTAssertEqual(WCAGContrast.relativeLuminance(light[0]), WCAGContrast.relativeLuminance(hex(0x808080)), accuracy: 0.01)
        XCTAssertEqual(WCAGContrast.relativeLuminance(dark[0]), WCAGContrast.relativeLuminance(hex(0x808080)), accuracy: 0.01)
    }

    /// Over a spread of cover colors and both schemes, the chosen color is never
    /// worse than the other choice where the toolbar and collapsed header sit.
    func testHeaderForeground_AcrossCoverColors_NeverLosesToTheOtherChoice() {
        let covers: [UInt32] = [0x000000, 0xFFFFFF, 0xB87066, 0xC93015, 0x2B5F8A, 0xF4E9D0, 0x7F7F7F, 0x3C8D2F, 0xE6C200]
        for cover in covers {
            for scheme in [ColorScheme.light, .dark] {
                for opacities in [BookDetailHeaderStyle.toolbarOpacities, BookDetailHeaderStyle.collapsedHeaderOpacities] {
                    let backgrounds = BookDetailHeaderStyle.renderedBackgrounds(
                        headerColor: hex(cover), colorScheme: scheme, opacities: opacities)
                    let chosen = BookDetailHeaderStyle.foreground(
                        headerColor: hex(cover), colorScheme: scheme, opacities: opacities)
                    let other: UIColor = chosen == .white ? .black : .white
                    let chosenWorst = backgrounds.map { WCAGContrast.ratio(chosen, $0) }.min() ?? 0
                    let otherWorst = backgrounds.map { WCAGContrast.ratio(other, $0) }.min() ?? 0
                    XCTAssertGreaterThanOrEqual(chosenWorst, otherWorst,
                                                "cover \(String(cover, radix: 16)) in \(scheme)")
                }
            }
        }
    }

    /// The header's buttons and its title have the same color, so both can be read on every cover.
    func testHeaderButtons_AcrossCoverColors_UseTheColorOfTheTitle() {
        for cover: UInt32 in [0x000000, 0xFFFFFF, 0xB87066, 0x787878, 0xF4E9D0] {
            for scheme in [ColorScheme.light, .dark] {
                let title = BookDetailHeaderStyle.foreground(
                    headerColor: hex(cover), colorScheme: scheme, opacities: BookDetailHeaderStyle.collapsedHeaderOpacities)
                let background = BookDetailHeaderStyle.buttonBackground(on: Color(hex(cover)), scheme)
                let button = BookButtonType.sample.buttonTextColor(background.isDark)
                XCTAssertEqual(button, title == .white ? .white : .black, "cover \(String(cover, radix: 16)) in \(scheme)")
            }
        }
    }

    // MARK: - Book detail description

    /// The collapsed description fades its last lines only when the text runs
    /// past the collapsed height; text that fits keeps full contrast.
    func testDescriptionFade_OnlyWhenTheTextOverflows() {
        XCTAssertFalse(BookDetailView.descriptionOverflows(contentHeight: 0, collapsedHeight: 150))
        XCTAssertFalse(BookDetailView.descriptionOverflows(contentHeight: 60, collapsedHeight: 150))
        XCTAssertFalse(BookDetailView.descriptionOverflows(contentHeight: 150, collapsedHeight: 150))
        XCTAssertTrue(BookDetailView.descriptionOverflows(contentHeight: 151, collapsedHeight: 150))
    }

    /// Every state of the collapsed description: only collapsed text that
    /// overflows is faded; expanded or fitting text is drawn at full contrast.
    func testDescriptionFadeHeight_FadesOnlyCollapsedOverflowingText() {
        XCTAssertEqual(BookDetailView.descriptionFadeHeight(isExpanded: false, overflows: true), 70)
        XCTAssertEqual(BookDetailView.descriptionFadeHeight(isExpanded: false, overflows: false), 0)
        XCTAssertEqual(BookDetailView.descriptionFadeHeight(isExpanded: true, overflows: true), 0)
        XCTAssertEqual(BookDetailView.descriptionFadeHeight(isExpanded: true, overflows: false), 0)
    }

    // MARK: - Color assets

    /// Secondary text keeps 4.5:1 on the plain and grouped backgrounds in every
    /// appearance, with and without Increase Contrast.
    func testSecondaryLabel_MeetsTextContrastOnEveryBackground() throws {
        for dark in [false, true] {
            for highContrast in [false, true] {
                let traits = traits(dark: dark, highContrast: highContrast)
                let text = try asset("PalaceSecondaryLabel", traits)
                let backgrounds: [UIColor] = [.systemBackground, .systemGroupedBackground, .secondarySystemGroupedBackground]
                for background in backgrounds.map({ $0.resolvedColor(with: traits) }) {
                    XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(text, background), WCAGContrast.minimumTextRatio,
                                                "dark=\(dark) highContrast=\(highContrast)")
                }
            }
        }
    }

    /// With Increase Contrast on, each adjusted color stands at least as far
    /// from the background as its default, and further in at least one mode.
    func testHighContrastVariants_RaiseContrastAgainstTheBackground() throws {
        let adjusted = ["PalaceSecondaryLabel", "ColorIcon", "ColorIconLogoBlue", "PalaceErrorBase"]
        for name in adjusted {
            var raisedSomewhere = false
            for dark in [false, true] {
                let normal = traits(dark: dark, highContrast: false)
                let high = traits(dark: dark, highContrast: true)
                let background = UIColor.systemBackground.resolvedColor(with: normal)
                let normalRatio = WCAGContrast.ratio(
                    WCAGContrast.composite(try asset(name, normal), over: background), background)
                let highRatio = WCAGContrast.ratio(
                    WCAGContrast.composite(try asset(name, high), over: background), background)
                XCTAssertGreaterThanOrEqual(highRatio, normalRatio, "\(name) dark=\(dark)")
                raisedSomewhere = raisedSomewhere || highRatio > normalRatio
            }
            XCTAssertTrue(raisedSomewhere, "\(name) has no High Contrast change")
        }
    }

    /// The loan-time text is green on white in light mode and pale green on
    /// black in dark mode; Increase Contrast moves each further from its background.
    func testSuccessColors_HighContrast_RaiseContrastWhereDrawn() throws {
        let lightBackground = UIColor.white
        let darkBackground = UIColor.black
        let greenNormal = try asset("PalaceSuccessDark", traits(dark: false, highContrast: false))
        let greenHigh = try asset("PalaceSuccessDark", traits(dark: false, highContrast: true))
        let paleNormal = try asset("PalaceSuccessLight", traits(dark: true, highContrast: false))
        let paleHigh = try asset("PalaceSuccessLight", traits(dark: true, highContrast: true))
        XCTAssertGreaterThan(WCAGContrast.ratio(greenHigh, lightBackground), WCAGContrast.ratio(greenNormal, lightBackground))
        XCTAssertGreaterThan(WCAGContrast.ratio(paleHigh, darkBackground), WCAGContrast.ratio(paleNormal, darkBackground))
    }

    /// The audiobook badge draws a white glyph on this blue; with Increase
    /// Contrast on, the glyph reaches the 3:1 graphics minimum.
    func testAudiobookBadge_HighContrast_GlyphMeetsGraphicContrast() throws {
        for dark in [false, true] {
            let normal = try asset("ColorAudiobookBackground", traits(dark: dark, highContrast: false))
            let high = try asset("ColorAudiobookBackground", traits(dark: dark, highContrast: true))
            XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(.white, high), WCAGContrast.minimumGraphicRatio)
            XCTAssertGreaterThan(WCAGContrast.ratio(.white, high), WCAGContrast.ratio(.white, normal))
        }
    }

    /// Destructive button text uses this red in dark mode too, on a black background.
    func testErrorBase_InDarkMode_MeetsTextContrastOnBlack() throws {
        let red = try asset("PalaceErrorBase", traits(dark: true, highContrast: false))
        XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(red, .black), WCAGContrast.minimumTextRatio)
    }

    // MARK: - Differentiate Without Color

    func testSelectionCue_OnlySelectedOptionWithSettingOn_GetsAGlyph() {
        XCTAssertEqual(SelectionCue.symbol(isSelected: true, differentiateWithoutColor: true), "checkmark")
        XCTAssertNil(SelectionCue.symbol(isSelected: true, differentiateWithoutColor: false))
        XCTAssertNil(SelectionCue.symbol(isSelected: false, differentiateWithoutColor: true))
        XCTAssertNil(SelectionCue.symbol(isSelected: false, differentiateWithoutColor: false))
    }

    /// The active facet grows by the checkmark only when the setting is on;
    /// an inactive facet looks the same either way.
    @MainActor
    func testFacetChip_ActiveWithSettingOn_DrawsTheCheckmark() throws {
        func width(active: Bool, differentiate: Bool) throws -> CGFloat {
            let chip = FacetChip(title: "Available now", isActive: active,
                                 differentiateWithoutColor: differentiate, action: {})
            let renderer = ImageRenderer(content: chip.fixedSize())
            return try XCTUnwrap(renderer.uiImage).size.width
        }
        XCTAssertGreaterThan(try width(active: true, differentiate: true), try width(active: true, differentiate: false))
        XCTAssertEqual(try width(active: false, differentiate: true), try width(active: false, differentiate: false))
    }

    /// In light mode the My Books due date draws in the secondary label color, which
    /// meets text contrast on every background, and the time left in the dark green.
    @MainActor
    func testMyBooksLoanLine_InLightMode_DrawsSecondaryLabelAndDarkGreen() throws {
        let light = traits(dark: false, highContrast: false)
        let secondaryLabel = try asset("PalaceSecondaryLabel", light)
        let darkGreen = try asset("PalaceSuccessDark", light)
        let row = NormalBookCell.loanTermsRow(dueDate: Date(timeIntervalSince1970: 1_796_000_000))
            .environment(\.colorScheme, .light)
            .frame(width: 343)
        let renderer = ImageRenderer(content: row)
        renderer.scale = 3

        let image = try XCTUnwrap(renderer.cgImage)

        XCTAssertGreaterThan(opaquePixelCount(in: image, matching: secondaryLabel), 20, "no due-date ink in the secondary label color")
        XCTAssertGreaterThan(opaquePixelCount(in: image, matching: darkGreen), 20, "no time-left ink in the dark green")
    }

    /// In dark mode the time left on the My Books loan line draws in the light green.
    @MainActor
    func testMyBooksLoanLine_InDarkMode_DrawsLightGreen() throws {
        let lightGreen = try asset("PalaceSuccessLight", traits(dark: true, highContrast: false))
        let row = NormalBookCell.loanTermsRow(dueDate: Date(timeIntervalSince1970: 1_796_000_000))
            .environment(\.colorScheme, .dark)
            .frame(width: 343)
        let renderer = ImageRenderer(content: row)
        renderer.scale = 3

        let image = try XCTUnwrap(renderer.cgImage)

        XCTAssertGreaterThan(opaquePixelCount(in: image, matching: lightGreen), 20, "no time-left ink in the light green")
    }

    /// Counts fully opaque pixels within two levels per channel of `color`.
    private func opaquePixelCount(in image: CGImage, matching color: UIColor) -> Int {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        let target = [r, g, b].map { Int(($0 * 255).rounded()) }
        let width = image.width, height = image.height
        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB) else { return 0 }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: sRGB,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return 0 }
        var count = 0
        for i in stride(from: 0, to: pixels.count, by: 4) where pixels[i + 3] == 255 {
            if abs(Int(pixels[i]) - target[0]) <= 2,
               abs(Int(pixels[i + 1]) - target[1]) <= 2,
               abs(Int(pixels[i + 2]) - target[2]) <= 2 {
                count += 1
            }
        }
        return count
    }
}
