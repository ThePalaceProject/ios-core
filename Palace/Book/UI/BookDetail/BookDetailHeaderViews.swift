import SwiftUI
import UIKit

/// A section heading on the book detail screen, such as DESCRIPTION or INFORMATION.
///
/// Each heading is one word in every shipped language, and at the largest text
/// sizes that word can be wider than a phone's text column. SwiftUI `Text`
/// truncates a word it cannot fit and does not hyphenate, so the heading is a
/// `UILabel` that keeps the full Dynamic Type size and hyphenates the word (or,
/// with no hyphenation point, breaks it) onto the next line. VoiceOver reads the
/// plain word as a heading.
struct BookDetailSectionHeading: UIViewRepresentable {
    let title: String

    func makeUIView(context: Context) -> UILabel {
        let label = UILabel()
        label.numberOfLines = 0
        label.textColor = .label
        label.accessibilityTraits = .header
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    func updateUIView(_ label: UILabel, context: Context) {
        // Both traits come from the SwiftUI environment so the label follows the
        // text size and Bold Text the way `.font(.headline)` does.
        let traits = UITraitCollection(traitsFrom: [
            UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(context.environment.dynamicTypeSize)),
            UITraitCollection(legibilityWeight: context.environment.legibilityWeight == .bold ? .bold : .regular)
        ])
        let paragraph = NSMutableParagraphStyle()
        paragraph.hyphenationFactor = 1
        paragraph.lineBreakMode = .byWordWrapping
        let text = title.uppercased()
        label.attributedText = NSAttributedString(string: text, attributes: [
            .font: UIFont.preferredFont(forTextStyle: .headline, compatibleWith: traits),
            .paragraphStyle: paragraph
        ])
        label.accessibilityLabel = text
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView label: UILabel, context: Context) -> CGSize? {
        let width = proposal.width ?? .greatestFiniteMagnitude
        let fitted = label.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: min(fitted.width, width), height: fitted.height)
    }
}

/// The collapsed book detail header: title and author beside the book's buttons.
///
/// The header takes the height of its content, so the background behind it covers
/// the title, author and buttons at every text size. With a one-line title at the
/// default size it is 80 points, the collapsed header height.
///
/// The title keeps at most two lines (one at accessibility sizes) and the author
/// one line: wrapped in the narrow column beside the buttons, a long title would
/// fill the screen. The full title and author stay in the page below and in the
/// VoiceOver label.
struct CollapsedBookHeaderLayout<Buttons: View>: View {
    let title: String
    let authors: String?
    let foreground: Color
    @ViewBuilder let buttons: Buttons

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var titleLineLimit: Int {
        dynamicTypeSize.isAccessibilitySize ? 1 : 2
    }

    /// Height of the title and author column at the default size.
    private let textColumnMinimumHeight: CGFloat = 50
    /// `BookButtonsView` pads itself by 16 points above and below. The header
    /// replaces the bottom padding with its own and takes part of the top one, so
    /// the buttons end level with the text and the header stays 80 points tall.
    private let buttonsTopOverlap: CGFloat = 10
    private let buttonsBottomPadding: CGFloat = 16

    var body: some View {
        HStack(alignment: .bottom) {
            VStack(alignment: .leading) {
                Text(title)
                    .lineLimit(titleLineLimit)
                    .multilineTextAlignment(.center)
                    .font(.subheadline)
                    .foregroundStyle(foreground)

                if let authors, !authors.isEmpty {
                    Text(authors)
                        .lineLimit(1)
                        .font(.caption)
                        .foregroundStyle(foreground)
                }
            }
            .frame(minHeight: textColumnMinimumHeight, alignment: .bottomLeading)
            Spacer()
            buttons
                .padding(.top, -buttonsTopOverlap)
                .padding(.bottom, -buttonsBottomPadding)
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, 10)
        .fixedSize(horizontal: false, vertical: true)
    }
}
