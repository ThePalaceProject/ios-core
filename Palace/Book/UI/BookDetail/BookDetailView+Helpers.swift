import CoreGraphics
import Foundation

/// Pure decisions behind the book detail screen, kept apart so tests can call
/// them without building the view.
extension BookDetailView {

    /// Whether the description runs past its collapsed height. Only then is
    /// its end faded and More offered; text that fits keeps full contrast.
    static func descriptionOverflows(contentHeight: CGFloat, collapsedHeight: CGFloat) -> Bool {
        contentHeight > collapsedHeight
    }

    /// Height of the fade over the bottom of the description: only a collapsed
    /// description that overflows is faded.
    static func descriptionFadeHeight(isExpanded: Bool, overflows: Bool) -> CGFloat {
        isExpanded || !overflows ? 0 : 70
    }

    /// Height of the colored header background behind the top of the screen.
    /// While the collapsed header shows, the background is at least as tall as
    /// that header, which grows past the collapsed height at large text sizes.
    /// Where the title block stays in the page instead, it ends under the top bar.
    static func headerBackgroundHeight(
        headerHeight: CGFloat, collapsedHeaderHeight: CGFloat, isCollapsed: Bool, keepsTitleInPlace: Bool
    ) -> CGFloat {
        guard isCollapsed else { return headerHeight }
        return keepsTitleInPlace ? 0 : max(headerHeight, collapsedHeaderHeight)
    }

    /// Height of the cover while the header is expanded.
    static let expandedCoverHeight: CGFloat = 280

    /// Top padding of the scrolling content, which puts the title under the cover.
    ///
    /// The cover is laid out below the navigation bar, but the content scrolls
    /// under it from the top of the screen. Where the bar is tall enough to push
    /// the cover's bottom past `imageBottomPosition` (a Pro Max on iOS 27), the
    /// title starts 10 points below the cover instead. The cover's top stays put
    /// while the header collapses and only its height scales, so the cover's
    /// bottom follows `imageScale`. `coverTopInScreen` is 0 until the cover is
    /// laid out.
    static func titleTopPadding(imageBottomPosition: CGFloat, coverTopInScreen: CGFloat, imageScale: CGFloat) -> CGFloat {
        let gap: CGFloat = 10
        let coverBottom = coverTopInScreen + expandedCoverHeight * imageScale
        return max(imageBottomPosition, coverBottom) + gap
    }

    /// The web URL an INFORMATION value should link to, or `nil` when the value
    /// is ordinary metadata and must render as text.
    ///
    /// Requires an `http`/`https` URL rather than asking `canOpenURL`:
    /// `URL(string:)` accepts values like "LONDON:  WALTER SCOTT", and
    /// `canOpenURL` crosses to SpringBoard, is rate-limited, and logs a refusal
    /// for unknown schemes on every row re-render.
    static func webURL(from value: String) -> URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty
        else {
            return nil
        }
        return url
    }
}
