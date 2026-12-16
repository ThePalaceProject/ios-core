import SwiftUI
import PalaceBookModel
import PalaceUtilities

private typealias DisplayStrings = Strings.BookButton

@MainActor
protocol BookButtonProvider: ObservableObject {
    var book: TPPBook { get }
    var buttonTypes: [BookButtonType] { get }
    func handleAction(for type: BookButtonType)
    func isProcessing(for type: BookButtonType) -> Bool
    /// A point for tests to show long titles. The app uses the default below: a list row's
    /// VoiceOver actions read `title(for:)`, so another title here would differ from the spoken one.
    func buttonTitle(for type: BookButtonType) -> String
}

extension BookButtonProvider {
    func buttonTitle(for type: BookButtonType) -> String {
        type.title(for: book)
    }
}

// MARK: - BookButtonsView
struct BookButtonsView<T: BookButtonProvider>: View {
    @ObservedObject var provider: T
    var previewEnabled: Bool = true
    var backgroundColor: Color?
    var size: ButtonSize = .large
    /// Set inside a book list row, which offers the buttons as named VoiceOver
    /// actions. A button that cannot be used now is then hidden, so SwiftUI does
    /// not merge it into the row as an action. Usable buttons stay in the tree
    /// for Voice Control, Full Keyboard Access and UI tests.
    var hidesUnusableButtonsFromAccessibility = false
    /// Set inside a book list row, where the space beside the cover can be
    /// narrower than two long titles: the buttons then stack, and a title wider
    /// than the row wraps. Book detail and the loan sheet leave it off because
    /// their heights are sized for one line of buttons.
    var stacksWhenTooWide = false
    var onButtonTapped: ((BookButtonType) -> Void)?
    /// When set, VoiceOver focus can be moved to the button that opens the book
    /// (Read, Listen or streaming Read). The half sheet uses it after a borrow.
    var primaryActionFocus: AccessibilityFocusState<Bool>.Binding?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var isDarkBackground: Bool {
        backgroundColor?.isDark ?? (colorScheme == .dark)
    }

    /// At accessibility text sizes a row of buttons is wider than a phone
    /// screen, so the buttons stack one above the other.
    private var layout: AnyLayout {
        if dynamicTypeSize.isAccessibilitySize {
            return AnyLayout(VStackLayout(alignment: .leading, spacing: size.buttonSpacing / 2))
        }
        if stacksWhenTooWide {
            return AnyLayout(FittingButtonLayout(spacing: size.buttonSpacing, stackedSpacing: size.buttonSpacing / 2))
        }
        return AnyLayout(HStackLayout(spacing: size.buttonSpacing))
    }

    private var filteredButtonTypes: [BookButtonType] {
        BookButtonType.shown(provider.buttonTypes, previewEnabled: previewEnabled)
    }

    private var primaryActionType: BookButtonType? {
        filteredButtonTypes.first(where: BorrowSheetFocusSequencer.isPrimaryAction)
    }

    var body: some View {
        layout {
            ForEach(filteredButtonTypes, id: \.self) { buttonType in
                ActionButton(
                    type: buttonType,
                    provider: provider,
                    isDarkBackground: isDarkBackground,
                    size: size,
                    wrapsTitle: stacksWhenTooWide && !dynamicTypeSize.isAccessibilitySize,
                    onButtonTapped: onButtonTapped
                )
                .modifier(PrimaryActionFocus(binding: buttonType == primaryActionType ? primaryActionFocus : nil))
                .modifier(UnusableButtonHiding(
                    isEnabled: hidesUnusableButtonsFromAccessibility,
                    isUsable: BookButtonType.isUsable(buttonType, isProcessing: provider.isProcessing(for: buttonType))
                ))
                .transition(.asymmetric(
                    insertion: .scale(scale: 0.8).combined(with: .opacity),
                    removal: .opacity
                ))
            }
        }
        .padding(.vertical)
        .accessibleAnimation(.spring(response: 0.4, dampingFraction: 0.7), value: filteredButtonTypes)
    }
}

/// Places buttons side by side, closing the gap to `stackedSpacing` when that
/// makes them fit, or one above the other when they are still too wide. One
/// layout for both forms keeps each button's identity, so its tap debounce
/// survives the switch, which `ViewThatFits` would reset.
struct FittingButtonLayout: Layout {
    let spacing: CGFloat
    let stackedSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        frames(for: subviews, in: proposal.width).reduce(.zero) {
            CGSize(width: max($0.width, $1.maxX), height: max($0.height, $1.maxY))
        }
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, frames(for: subviews, in: proposal.width)) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                proposal: ProposedViewSize(frame.size)
            )
        }
    }

    private func frames(for subviews: Subviews, in width: CGFloat?) -> [CGRect] {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        guard let width else { return line(of: sizes, gap: spacing) }
        let room = width - sizes.map(\.width).reduce(0, +)
        let gaps = CGFloat(sizes.count - 1)
        if room >= gaps * stackedSpacing {
            return line(of: sizes, gap: gaps > 0 ? min(spacing, room / gaps) : 0)
        }
        return stack(of: subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)) })
    }

    private func line(of sizes: [CGSize], gap: CGFloat) -> [CGRect] {
        let height = sizes.map(\.height).max() ?? 0
        var x: CGFloat = 0
        return sizes.map { size in
            defer { x += size.width + gap }
            return CGRect(origin: CGPoint(x: x, y: (height - size.height) / 2), size: size)
        }
    }

    private func stack(of sizes: [CGSize]) -> [CGRect] {
        var y: CGFloat = 0
        return sizes.map { size in
            defer { y += size.height + stackedSpacing }
            return CGRect(origin: CGPoint(x: 0, y: y), size: size)
        }
    }
}

extension BookButtonType {
    /// The buttons a book row or sheet shows: sample buttons are left out
    /// when the list turns previews off.
    static func shown(_ types: [BookButtonType], previewEnabled: Bool) -> [BookButtonType] {
        guard !previewEnabled else { return types }
        return types.filter { $0 != .sample && $0 != .audiobookSample }
    }

    /// Whether a shown button can be used now. A processing row's buttons are
    /// disabled, and "Returning" is a progress indicator: activating it would
    /// start a second return without the confirmation.
    static func isUsable(_ type: BookButtonType, isProcessing: Bool) -> Bool {
        type != .returning && !isProcessing
    }
}

// MARK: - Tap debounce

/// Decides whether a repeat press on the same control should be delivered.
///
/// None of the book action buttons debounced. Five quick taps on
/// Borrow started five borrows; three on Remove sent three returns. The action
/// buttons show a spinner via `isProcessing`, but they were never disabled and
/// `isProcessing` only flips once the action has already been dispatched — so
/// every tap inside that window was delivered.
///
/// Time-based rather than state-based on purpose. Gating on
/// `provider.isProcessing` would leave a button permanently dead if processing
/// state ever failed to clear, which is a known failure mode on this path; a
/// window that expires on its own cannot strand a control.
///
/// This addresses repeat presses on the SAME control. It does not address a
/// tap landing on a DIFFERENT control after the first press reflows or pops the
/// view — that is a navigation-level problem and is out of scope here.
enum ButtonTapDebounce {

    /// Presses closer together than this are treated as one.
    ///
    /// 400ms: comfortably longer than an accidental double-tap or a stutter
    /// from an unresponsive-feeling screen, comfortably shorter than a
    /// deliberate second press (a patron cancelling and re-borrowing is not
    /// doing it inside half a second).
    static let window: TimeInterval = 0.4

    /// `true` when this press should be delivered.
    /// - Parameters:
    ///   - now: the incoming press.
    ///   - lastAccepted: the last press that was delivered, or `nil` if none.
    static func shouldAccept(now: TimeInterval, lastAccepted: TimeInterval?) -> Bool {
        guard let lastAccepted else { return true }
        return (now - lastAccepted) >= window
    }
}

/// Applies `accessibilityFocused` only when a focus binding is given.
private struct PrimaryActionFocus: ViewModifier {
    let binding: AccessibilityFocusState<Bool>.Binding?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let binding {
            content.accessibilityFocused(binding)
        } else {
            content
        }
    }
}

/// Hides an unusable button only where the caller asks for it. Elsewhere no
/// accessibility-hidden value is set at all: an explicit `false` keeps a button
/// in the accessibility tree after a parent fades it to zero opacity, and book
/// detail hides its expanded title block that way when the header collapses.
private struct UnusableButtonHiding: ViewModifier {
    let isEnabled: Bool
    let isUsable: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content.accessibilityHidden(!isUsable)
        } else {
            content
        }
    }
}

// MARK: - ActionButton
struct ActionButton<T: BookButtonProvider>: View {
    let type: BookButtonType
    @ObservedObject var provider: T
    var isDarkBackground: Bool = true
    var size: ButtonSize = .large
    /// Lets a title wider than the offered space use a second line.
    var wrapsTitle = false
    var onButtonTapped: ((BookButtonType) -> Void)?

    @ObservedObject private var previewManager = AppContainer.production().samplePreviewManager
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var buttonTitle: String {
        provider.buttonTitle(for: type)
    }

    private var accessibilityString: String {
        return buttonTitle
    }

    private var accessibilityID: String {
        switch type {
        case .get:
            return AccessibilityID.BookDetail.getButton
        case .download:
            return AccessibilityID.BookDetail.downloadButton
        case .read:
            return AccessibilityID.BookDetail.readButton
        case .listen:
            return AccessibilityID.BookDetail.listenButton
        case .readStreaming:
            // Distinct identifier from `readButton` so a simdrive
            // journey can disambiguate "open EPUB reader" from "open streaming
            // web reader" at the accessibility-tree level.
            return AccessibilityID.BookDetail.readStreamingButton
        case .remove:
            return AccessibilityID.BookDetail.deleteButton
        case .return:
            return AccessibilityID.BookDetail.returnButton
        case .reserve:
            return AccessibilityID.BookDetail.reserveButton
        case .cancel:
            return AccessibilityID.BookDetail.cancelButton
        case .retry:
            return AccessibilityID.BookDetail.retryButton
        case .manageHold:
            return AccessibilityID.BookDetail.manageHoldButton
        case .sample:
            return AccessibilityID.BookDetail.sampleButton
        case .audiobookSample:
            return AccessibilityID.BookDetail.audiobookSampleButton
        case .returning, .cancelHold:
            return AccessibilityID.BookDetail.returnButton
        case .close:
            return AccessibilityID.Common.closeButton
        }
    }

    /// Timestamp of the last press this button actually delivered.
    /// Per-button, so debouncing Borrow never suppresses Remove.
    @State private var lastAcceptedTap: TimeInterval?

    var body: some View {
        Button(action: {
            // Swallow repeat presses inside the debounce window.
            let now = Date().timeIntervalSinceReferenceDate
            guard ButtonTapDebounce.shouldAccept(now: now, lastAccepted: lastAcceptedTap) else { return }
            lastAcceptedTap = now

            HapticFeedback.medium()
            withAnimation(UIAccessibility.isReduceMotionEnabled ? .none : .default) {
                onButtonTapped?(type) ?? provider.handleAction(for: type)
            }
        }, label: {
            ZStack {
                if provider.isProcessing(for: type) {
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle())
                        .tint(type.buttonTextColor(isDarkBackground))
                        .transition(.opacity)
                }
                // At accessibility text sizes the title may shrink to fit the
                // screen width; wrapping would break a one-word title mid-word.
                Text(buttonTitle)
                    .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize && !wrapsTitle, vertical: true)
                    .lineLimit(wrapsTitle ? 2 : 1)
                    .multilineTextAlignment(.center)
                    .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 0.5 : 0.8)
                    .font(size.font)
                    .opacity(provider.isProcessing(for: type) ? 0.5 : 1)
                    .scaleEffect(provider.isProcessing(for: type) ? 0.95 : 1.0)
                    .accessibleAnimation(.easeInOut(duration: 0.2), value: provider.isProcessing(for: type))
            }
            .padding(size.padding)
            .frame(minHeight: size.height)
            .background(type.buttonBackgroundColor(isDarkBackground))
            .foregroundStyle(type.buttonTextColor(isDarkBackground))
            .cornerRadius(8)
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(type.borderColor(isDarkBackground), lineWidth: type.hasBorder ? 2 : 0)
            )
        })
        .disabled(provider.isProcessing(for: type))
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityString)
        .accessibilityIdentifier(accessibilityID)
    }
}

// MARK: - Button Size Enum
enum ButtonSize {
    case large
    case medium
    case small

    var height: CGFloat {
        switch self {
        case .large: return 44
        case .medium: return 44
        case .small: return 44
        }
    }

    var font: Font {
        switch self {
        case .large: return .semiBoldPalaceFont(size: 14)
        case .medium: return .semiBoldPalaceFont(size: 13)
        case .small: return .semiBoldPalaceFont(size: 12)
        }
    }

    var padding: EdgeInsets {
        switch self {
        case .large: return EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16)
        case .medium: return EdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14)
        case .small: return EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12)
        }
    }

    var buttonSpacing: CGFloat {
        switch self {
        case .large: return 18
        case .medium: return 16
        case .small: return 12
        }
    }
}

struct HapticFeedback {
    // `UIImpactFeedbackGenerator` and its `prepare()`/`impactOccurred()`
    // members are `@MainActor`-isolated UIKit APIs. Under `complete`-mode
    // strict concurrency a nonisolated `static func` calling them warns.
    // The sole caller is the SwiftUI `Button(action:)` closure in
    // `ActionButton.body`, which is already `@MainActor`, so pinning this to
    // the main actor is the correct isolation and adds no caller ripple.
    @MainActor
    static func medium() {
        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.prepare()
        generator.impactOccurred()
    }
}
