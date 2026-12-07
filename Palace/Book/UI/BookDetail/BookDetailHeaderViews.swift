import SwiftUI

/// A section heading on the book detail screen, such as DESCRIPTION or INFORMATION.
///
/// Each heading is one word in every shipped language. At the largest text sizes
/// that word is wider than a phone's text column, and SwiftUI truncates a word it
/// cannot fit rather than breaking it, so the heading takes the largest text size
/// at which the whole word fits on one line.
struct BookDetailSectionHeading: View {
    let title: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            heading
            heading.dynamicTypeSize(...DynamicTypeSize.accessibility4)
            heading.dynamicTypeSize(...DynamicTypeSize.accessibility3)
            heading.dynamicTypeSize(...DynamicTypeSize.accessibility2)
            heading.dynamicTypeSize(...DynamicTypeSize.accessibility1)
            heading.dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .minimumScaleFactor(0.5)
        }
        .accessibilityAddTraits(.isHeader)
    }

    private var heading: some View {
        Text(title.uppercased())
            .font(.headline)
            .lineLimit(1)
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
    /// `BookButtonsView` pads itself above and below. The bottom padding is empty
    /// space, so it may run past the header without leaving a visible gap.
    private let buttonsBottomPadding: CGFloat = 16

    var body: some View {
        HStack(alignment: .top) {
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
            .padding(.bottom, 10)
            Spacer()
            buttons
                .padding(.bottom, -buttonsBottomPadding)
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .fixedSize(horizontal: false, vertical: true)
    }
}
