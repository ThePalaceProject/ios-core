import SwiftUI

/// How the book page places its cover, title and buttons. Only the page's width and the text size decide.
enum BookPageLayout: Equatable {
    /// Cover above a centered title, with a header that collapses while the page scrolls.
    case upright
    /// Cover at the left, title and buttons at the right.
    case sideBySide
    /// A small cover above the title: at the accessibility text sizes a column beside the cover is too narrow.
    case stackedSmallCover

    static let wideWidth: CGFloat = 600
    /// Space between the navigation bar and a wide page's cover.
    static let wideTopPadding: CGFloat = 10
    /// Space between a small cover and the title below it.
    static let stackedSpacing: CGFloat = 20

    static func make(width: CGFloat, dynamicTypeSize: DynamicTypeSize) -> BookPageLayout {
        guard width >= wideWidth else { return .upright }
        return dynamicTypeSize.isAccessibilitySize ? .stackedSmallCover : .sideBySide
    }

    /// Whether the header shrinks while the page scrolls. A wide page's header scrolls away with the page.
    var collapsesHeader: Bool { self == .upright }

    /// The header after the page changed to this layout, for example when the device turned. Nil for a wide page,
    /// which measures its own header. An upright page drops the wide page's bar background, and a page that stays
    /// scrolled keeps its header collapsed, so the open header's cover does not lie on the title.
    func headerAfterChange(isAtTop: Bool) -> HeaderAfterLayoutChange? {
        guard collapsesHeader else { return nil }
        return HeaderAfterLayoutChange(wideHeader: .open, isCollapsed: !isAtTop)
    }

    func coverHeight(pageHeight: CGFloat) -> CGFloat {
        switch self {
        case .upright: BookDetailView.expandedCoverHeight
        case .sideBySide: pageHeight < 500 ? 200 : BookDetailView.expandedCoverHeight
        case .stackedSmallCover: 120
        }
    }
}

struct HeaderAfterLayoutChange: Equatable {
    let wideHeader: WideHeaderPosition
    let isCollapsed: Bool
}

/// How far a wide page's header has scrolled under the navigation bar.
enum WideHeaderPosition {
    case open
    /// Its cover lies under the bar, which then needs a background.
    case underBar
    /// Its title and buttons are out of sight, so the small header takes their place. A cover taller than the
    /// text beside it can still be partly in sight.
    case gone

    static func at(coverTop: CGFloat, detailsBottom: CGFloat, barBottom: CGFloat) -> WideHeaderPosition {
        if detailsBottom <= barBottom { return .gone }
        return coverTop < barBottom ? .underBar : .open
    }

    /// Whether the bar needs its own background. With VoiceOver on the title stays in place of the small header, so
    /// the bar keeps its background after the header has gone.
    func barNeedsBackground(keepsTitleInPlace: Bool) -> Bool {
        self == .underBar || (self == .gone && keepsTitleInPlace)
    }
}

/// The layout of a book page and the measures that go with it.
struct BookPage: Equatable {
    let layout: BookPageLayout
    let coverHeight: CGFloat
    /// Height of the navigation bar and what is above it. The page starts at the top of the screen.
    let topInset: CGFloat

    init(size: CGSize, safeArea: EdgeInsets, dynamicTypeSize: DynamicTypeSize) {
        layout = .make(width: size.width + safeArea.leading + safeArea.trailing, dynamicTypeSize: dynamicTypeSize)
        coverHeight = layout.coverHeight(pageHeight: size.height + safeArea.top + safeArea.bottom)
        topInset = safeArea.top
    }

    /// How far above the top of a wide page's title its cover starts: beside the title, or above it.
    var coverAboveDetails: CGFloat {
        layout == .stackedSmallCover ? coverHeight + BookPageLayout.stackedSpacing : 0
    }
}

/// Measures the page outside its scroll view and builds it in the same layout pass, so the first frame already has
/// the right layout. The safe area counts as part of the page: a bar, a mini player or a keyboard changes nothing.
struct BookPageReader<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ViewBuilder let content: (BookPage) -> Content

    var body: some View {
        GeometryReader { proxy in
            if proxy.size.width > 0 {
                content(BookPage(size: proxy.size, safeArea: proxy.safeAreaInsets, dynamicTypeSize: dynamicTypeSize))
            }
        }
    }
}

/// The header of a wide page. Its colored background is as tall as its content.
struct WideBookHeader<Cover: View, Details: View, Background: View>: View {
    let page: BookPage
    @ViewBuilder let cover: Cover
    @ViewBuilder let details: Details
    @ViewBuilder let background: Background

    var body: some View {
        let stack = page.layout == .sideBySide
            ? AnyLayout(HStackLayout(alignment: .top, spacing: 25))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: BookPageLayout.stackedSpacing))
        stack {
            cover
            details
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 30)
        .padding(.top, page.topInset + BookPageLayout.wideTopPadding)
        .padding(.bottom, 30)
        .background(background)
    }
}
