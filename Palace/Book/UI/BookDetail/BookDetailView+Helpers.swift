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
