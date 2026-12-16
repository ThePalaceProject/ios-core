import SwiftUI
import PalaceBookModel
import PalaceBookRegistry
import PalaceUtilities

/// Which progress cue the half-sheet shows. Extracted from the view so the
/// decision is unit-testable; showing nothing while a multi-gigabyte `.lcpa`
/// transfers makes patrons think the app failed.
enum HalfSheetProgressCue: Equatable {
    /// Borrow request in flight, download not started — indeterminate spinner
    /// plus "Borrowing…" (slow distributors such as Overdrive).
    case borrowing
    /// A transfer is running — determinate linear bar.
    case downloading
    /// Nothing in flight — invisible spacer that preserves layout height.
    case idle

    /// - Parameters:
    ///   - isBorrowProcessing: registry processing flag, set by `BorrowOperation`.
    ///   - downloadProgress: 0…1 from the download centre.
    ///   - bookState: registry state.
    ///   - buttonState: resolved button state.
    ///   - isDownloadingLCPContent: the background `.lcpa` content re-download
    ///     is running. A separate input because that path leaves the book at
    ///     `.downloadSuccessful`, which `bookState` cannot distinguish.
    ///   - contentRequiredBeforePlayback: the archive must land before the book
    ///     can be opened (LCP streaming off, the default). Distinguishes a
    ///     transfer the patron is waiting on from a background prefetch.
    static func resolve(
        isBorrowProcessing: Bool,
        downloadProgress: Double,
        bookState: TPPBookState,
        buttonState: BookButtonState,
        isDownloadingLCPContent: Bool,
        contentRequiredBeforePlayback: Bool
    ) -> HalfSheetProgressCue {
        // Invariant: a progress cue fires only while the patron is waiting to be
        // able to open this book — transfers can outlive that wait. The button
        // states that allow a cue are an allowlist (`mayShowProgressCue`), so a
        // state shows a cue only if it is named there. For example, a bar beside
        // a working Listen button (PP-4957 streaming with PP-5135 fetching the
        // `.lcpa` behind it) would tell the patron to wait for nothing.
        //
        // A book being returned is answered first and unconditionally, before
        // the wait clause below could put a bar onto the Return confirmation.
        if buttonState == .returning { return .idle }

        // A transfer the patron must wait for outranks the allowlist. With LCP
        // streaming off (`lcp_audiobook_streaming_enabled` defaults off),
        // `shouldTriggerContentDownloadBeforeOpen` blocks the open until the
        // archive lands while the book still reads `.downloadSuccessful`.
        if isDownloadingLCPContent && contentRequiredBeforePlayback {
            return .downloading
        }
        guard mayShowProgressCue(buttonState, isBorrowProcessing: isBorrowProcessing) else {
            return .idle
        }
        // Checked before the borrow spinner: borrow stays marked processing
        // across the whole `.lcpa` fetch, which reports zero until its first
        // byte, so the spinner would otherwise show for the entire download.
        if isDownloadingLCPContent {
            return .downloading
        }
        if isBorrowProcessing && downloadProgress == 0 {
            return .borrowing
        }
        if bookState == .downloading {
            return .downloading
        }
        return .idle
    }

    /// Whether a progress cue may fire at all for this button state — i.e.
    /// whether the patron is still waiting to be able to open the book.
    ///
    /// Exhaustive with no `default:`, so a new `BookButtonState` will not
    /// compile until it is classified here.
    private static func mayShowProgressCue(
        _ buttonState: BookButtonState,
        isBorrowProcessing: Bool
    ) -> Bool {
        switch buttonState {
        // Waiting to acquire — a cue is the only signal the patron has, and
        // withholding it is what made the sheet look inert and hung.
        case .downloadInProgress, .downloadNeeded:
            return true
        // A borrow in flight is a wait to acquire. `BorrowOperation` sets the
        // processing flag before `fetchBook` (up to 30s on a slow distributor)
        // and only moves the registry afterwards, so the button still reads
        // `.canBorrow` for the whole round trip.
        case .canBorrow:
            return isBorrowProcessing
        // Already openable: renders Listen / Read.
        case .downloadSuccessful, .used:
            return false
        // Unreachable in practice (`resolve` answers `.returning` first); kept so
        // the switch stays exhaustive without a `default:`.
        case .returning:
            return false
        // Not acquired, or not acquirable: nothing is being waited on here.
        case .canHold, .holding, .holdingFrontOfQueue,
             .managingHold, .downloadFailed, .unsupported:
            return false
        }
    }
}

@MainActor
protocol HalfSheetProvider: ObservableObject, BookButtonProvider {
    var isFullSize: Bool { get }
    var bookState: TPPBookState { get set }
    var buttonState: BookButtonState { get }
    var isReturning: Bool { get }
    var isManagingHold: Bool { get }
    var downloadProgress: Double { get }
    var book: TPPBook { get }

    /// `true` while a borrow request is in flight at the network layer
    /// (set by `BorrowOperation` via `bookRegistry.setProcessing`). The
    /// half-sheet uses this to show an indeterminate spinner + "Borrowing…"
    /// label during the borrow phase, before the download itself begins
    /// emitting progress.
    var isBorrowProcessing: Bool { get }

    /// `true` while the background `.lcpa` content re-download is running for
    /// this book. A book that is already `.downloadSuccessful` with only its
    /// content missing has no `.downloading` state to drive the usual bar.
    /// Both current providers implement it; `BookCellModel` must, because the
    /// content self-heal fires for books on the My Books shelf.
    var isDownloadingLCPContent: Bool { get }
    /// True when the `.lcpa` must land before the book can be opened — LCP
    /// streaming OFF. See `HalfSheetProgressCue.resolve`.
    ///
    /// Deliberately has no default: `BookCellModel` also presents this sheet,
    /// and a `false` default would show a blank sheet during a required
    /// multi-gigabyte wait. Every conformer must decide.
    var contentRequiredBeforePlayback: Bool { get }

    /// Error alert to present via SwiftUI `.alert` on the half sheet.
    var downloadErrorAlert: AlertModel? { get set }

    /// Confirmation alert (return, cancel-hold) that must render on the
    /// half-sheet so it is visible and interactive (SQ-008).
    var showAlert: AlertModel? { get set }
}

extension HalfSheetProvider {
    var isDownloadingLCPContent: Bool { false }

    var isReturning: Bool {
        bookState == .returning
    }

    var isManagingHold: Bool {
        // Exhaustive (no `default:`) — F-011 class-of-bug guard. Compiler
        // flags this site if BookButtonState gains a new case so a hold-like
        // state can't silently be classified as "not managing a hold".
        switch buttonState {
        case .managingHold, .holding, .holdingFrontOfQueue:
            true
        case .canBorrow, .canHold, .downloadNeeded, .downloadSuccessful,
             .used, .downloadInProgress, .returning, .downloadFailed,
             .unsupported:
            false
        }
    }

    /// Default for legacy providers (BookCellModel) that don't track a
    /// distinct borrow phase. They render the previous behavior.
    var isBorrowProcessing: Bool { false }
}

struct HalfSheetView<ViewModel: HalfSheetProvider>: View {
    typealias DisplayStrings = Strings.BookDetailView
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.appContainer) private var appContainer

    @ObservedObject var viewModel: ViewModel
    var backgroundColor: Color
    @Binding var coverImage: UIImage?
    @AccessibilityFocusState private var isBookTitleFocused: Bool
    @AccessibilityFocusState private var isPrimaryActionFocused: Bool
    @State private var focusSequencer = BorrowSheetFocusSequencer()
    @State private var originalState: TPPBookState = .unregistered
    @State private var didChangeState: Bool = false
    @State private var contentHeight: CGFloat = 0
    @State private var visibleHeight: CGFloat = 0
    /// Stays set once the content did not fit: the taller sheet fits it, and
    /// clearing the flag then would switch back and forth between the two heights.
    @State private var isTallerThanUsualSheet = false
    let accountsManager: AccountsManager
    let bookRegistry: TPPBookRegistryProvider

    init(viewModel: ViewModel, backgroundColor: Color, coverImage: Binding<UIImage?>, accountsManager: AccountsManager = AppContainer.production().accountsManager, bookRegistry: TPPBookRegistryProvider = AppContainer.production().bookRegistry) {
        self.viewModel = viewModel
        self.backgroundColor = backgroundColor
        self._coverImage = coverImage
        self.accountsManager = accountsManager
        self.bookRegistry = bookRegistry
    }

    /// The sheet's heights. At accessibility text sizes the sheet opens at full
    /// height, because the medium height cannot hold the wrapped loan lines.
    /// - Parameter tallContentHeight: the content's height when the usual sheet
    ///   is too short for it, as the medium sheet is on a 375 by 667 point phone;
    ///   nil when the content fits.
    static func detents(
        isManagingHold: Bool, isIpad: Bool, dynamicTypeSize: DynamicTypeSize, tallContentHeight: CGFloat? = nil
    ) -> Set<PresentationDetent> {
        if dynamicTypeSize.isAccessibilitySize {
            return [.large]
        }
        if let tallContentHeight {
            return isManagingHold ? [.height(tallContentHeight), .large] : [.height(tallContentHeight)]
        }
        // The Cancel Hold button needs more room than .medium provides.
        if isManagingHold {
            return [.medium, .large]
        }
        return [isIpad ? .height(540) : .medium]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: viewModel.isFullSize ? 20 : 10) {

            headerView

            Text(accountsManager.currentAccount?.name ?? "")
                .font(.headline)
                .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
                .accessibilityAddTraits(.isHeader)

            bookInfoView
            statusInfoView

            progressIndicator

            if viewModel.isFullSize {
                BookButtonsView(provider: viewModel, previewEnabled: false, onButtonTapped: { type in
                    // Exhaustive (no `default:`) — F-011 class-of-bug guard.
                    // Compiler now flags this if BookButtonType gains a case.
                    switch type {
                    case .close:
                        viewModel.bookState = originalState
                        dismiss()
                    case .read, .listen, .readStreaming:
                        // Async hop lets the half-sheet finish dismissing before
                        // the reader is presented (PP-4161 adds .readStreaming).
                        didChangeState = true
                        DispatchQueue.main.async {
                            viewModel.handleAction(for: type)
                        }
                    case .return:
                        if viewModel.isReturning {
                            didChangeState = true
                            viewModel.handleAction(for: .return)
                        } else {
                            viewModel.bookState = .returning
                        }
                    case .remove,
                         .get, .reserve, .download, .retry, .cancel,
                         .sample, .audiobookSample, .cancelHold,
                         .manageHold, .returning:
                        didChangeState = true
                        viewModel.handleAction(for: type)
                    }
                }, primaryActionFocus: $isPrimaryActionFocused)
                .horizontallyCentered()
            } else {
                BookButtonsView(provider: viewModel, previewEnabled: false, onButtonTapped: { type in
                    // Exhaustive (no `default:`) — F-011 class-of-bug guard.
                    // Compiler now flags this if BookButtonType gains a case.
                    switch type {
                    case .close:
                        viewModel.bookState = originalState
                        dismiss()
                    case .read, .listen, .readStreaming:
                        // Async hop lets the half-sheet finish dismissing before
                        // the reader is presented (PP-4161 adds .readStreaming).
                        didChangeState = true
                        DispatchQueue.main.async {
                            viewModel.handleAction(for: type)
                        }
                    case .return:
                        if viewModel.isReturning {
                            didChangeState = true
                            viewModel.handleAction(for: .return)
                        } else {
                            viewModel.bookState = .returning
                        }
                    case .remove,
                         .get, .reserve, .download, .retry, .cancel,
                         .sample, .audiobookSample, .cancelHold,
                         .manageHold, .returning:
                        didChangeState = true
                        viewModel.handleAction(for: type)
                    }
                }, primaryActionFocus: $isPrimaryActionFocused)
            }
        }
        .padding([.horizontal, .top])
        .padding(.bottom, bottomPadding)
        // Set inside the scroll view: on the outside it would name only the
        // scroll view, and the sheet's texts would lose it.
        .accessibilityIdentifier(AccessibilityID.BookDetail.halfSheet)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
            contentHeight = $0
            updateSheetHeight()
        }
        .scrollsWhenTallerThanSheet()
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
            visibleHeight = $0
            updateSheetHeight()
        }
        .accessibleAnimation(.easeInOut(duration: 0.2), value: viewModel.bookState)
        .accessibleAnimation(.easeInOut(duration: 0.2), value: viewModel.buttonState)
        .accessibleAnimation(.easeInOut(duration: 0.15), value: viewModel.downloadProgress)
        .presentationDetents(Self.detents(
            isManagingHold: viewModel.isManagingHold,
            isIpad: UIDevice.current.isIpad,
            dynamicTypeSize: dynamicTypeSize,
            tallContentHeight: isTallerThanUsualSheet ? contentHeight : nil
        ))
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(viewModel.isProcessing(for: .returning))
        // Single .alert(item:): stacking two .alert modifiers on one view
        // suppresses the first one (SwiftUI quirk). downloadErrorAlert takes
        // precedence so a late download error isn't hidden behind a stale
        // confirmation.
        .alert(
            item: Binding(
                get: { viewModel.downloadErrorAlert ?? viewModel.showAlert },
                set: { _ in
                    viewModel.downloadErrorAlert = nil
                    viewModel.showAlert = nil
                }
            )
        ) { alertModel in
            if let secondary = alertModel.secondaryButtonTitle {
                Alert(
                    title: Text(alertModel.title),
                    message: Text(alertModel.message),
                    primaryButton: alertModel.isPrimaryDestructive
                        ? .destructive(
                            Text(alertModel.buttonTitle ?? Strings.Generic.ok),
                            action: alertModel.primaryAction
                        )
                        : .default(
                            Text(alertModel.buttonTitle ?? Strings.MyDownloadCenter.retry),
                            action: alertModel.primaryAction
                        ),
                    secondaryButton: .cancel(
                        Text(secondary),
                        action: alertModel.secondaryAction
                    )
                )
            } else {
                Alert(
                    title: Text(alertModel.title),
                    message: Text(alertModel.message),
                    dismissButton: .default(Text(alertModel.buttonTitle ?? Strings.Generic.ok))
                )
            }
        }
        .onAppear {
            originalState = bookRegistry.state(for: viewModel.book.identifier)
            appContainer.accessibilityAnnouncer.notifyScreenTransition()
            sendFocusEvent(.appeared(isWaitingForBook: BorrowSheetFocusSequencer.isWaitingForBook(
                buttonState: viewModel.buttonState,
                progressCue: progressCue
            )))
            if showsPrimaryAction {
                sendFocusEvent(.primaryActionShown)
            }
        }
        .onChange(of: showsPrimaryAction) { _, shows in
            if shows {
                sendFocusEvent(.primaryActionShown)
            }
        }
        .onDisappear {
            // Always sync to latest registry state to avoid reverting the UI after a successful download
            viewModel.bookState = bookRegistry.state(for: viewModel.book.identifier)
            if let cellModel = viewModel as? BookCellModel {
                cellModel.isManagingHold = false
            }
        }
        .onReceive(bookRegistry.bookStatePublisher.receive(on: RunLoop.main)) { identifier, newState in
            guard identifier == viewModel.book.identifier else { return }

            // Dismiss only when a return/remove fully completed to unregistered
            if viewModel.isReturning && newState == .unregistered {
                // Reset state and dismiss sheet - parent BookDetailView will handle navigation dismissal
                if let cellModel = viewModel as? BookCellModel {
                    cellModel.isManagingHold = false
                }
                dismiss()
            }
        }
    }

    /// Keeps the buttons clear of the home indicator.
    private var bottomPadding: CGFloat { 40 }

    /// Switches to a sheet as tall as the content when the usual one hides part
    /// of it. The empty bottom padding may stay below the fold.
    private func updateSheetHeight() {
        guard contentHeight > 0, visibleHeight > 0, contentHeight - bottomPadding > visibleHeight else { return }
        isTallerThanUsualSheet = true
    }

    @ViewBuilder private var headerView: some View {
        if viewModel.isReturning || viewModel.isManagingHold {
            VStack(alignment: .leading) {
                Text(
                    viewModel.isManagingHold
                        ? DisplayStrings.manageHold.uppercased()
                        : DisplayStrings.returning.uppercased()
                )
                .font(.subheadline)
                .padding(.top, 8)

                Divider()
                    .padding(.vertical, 8)
            }
        }
    }
}

// MARK: - VoiceOver focus
private extension HalfSheetView {

    var showsPrimaryAction: Bool {
        viewModel.buttonTypes.contains(where: BorrowSheetFocusSequencer.isPrimaryAction)
    }

    /// Runs the focus sequencer and performs its effect. After a borrow the
    /// status announcements are spoken first; focus moves to Read or Listen
    /// only once they have finished, so the two do not talk over each other.
    func sendFocusEvent(_ event: BorrowSheetFocusSequencer.Event) {
        switch focusSequencer.handle(event) {
        case .none:
            break
        case .focus(.title):
            // Lets the sheet finish presenting before focus moves.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                isBookTitleFocused = true
            }
        case .focus(.primaryAction):
            isPrimaryActionFocused = true
        case .awaitAnnouncements:
            appContainer.accessibilityAnnouncer.whenAnnouncementsSettle {
                sendFocusEvent(.announcementsSettled)
            }
        }
    }
}

// MARK: - Subviews
private extension HalfSheetView {

    /// The borrow/download progress cue; see `HalfSheetProgressCue.resolve`.
    var progressCue: HalfSheetProgressCue {
        HalfSheetProgressCue.resolve(
            isBorrowProcessing: viewModel.isBorrowProcessing,
            downloadProgress: viewModel.downloadProgress,
            bookState: viewModel.bookState,
            buttonState: viewModel.buttonState,
            isDownloadingLCPContent: viewModel.isDownloadingLCPContent,
            contentRequiredBeforePlayback: viewModel.contentRequiredBeforePlayback
        )
    }

    @ViewBuilder
    var progressIndicator: some View {
        switch progressCue {
        case .borrowing:
            BorrowingProgressRow()
                .accessibilityIdentifier(AccessibilityID.BookDetail.borrowingProgress)
                .accessibilityLabel(Strings.BookDetailView.borrowingInProgress)
        case .downloading:
            ProgressView(value: viewModel.downloadProgress, total: 1.0)
                .progressViewStyle(LinearProgressViewStyle())
                .frame(height: 6)
                .accessibilityIdentifier(AccessibilityID.BookDetail.downloadProgress)
        case .idle:
            // Reserve consistent space so the layout doesn't jump when the
            // indicator appears/disappears.
            Color.clear
                .frame(height: 6)
        }
    }

    @ViewBuilder
    var bookInfoView: some View {
        VStack(alignment: .leading) {
            Divider()
                .padding(.vertical, 8)

            HStack(alignment: .top, spacing: 16) {
                if let coverImage {
                    Image(uiImage: coverImage)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 60, height: 90)
                        .cornerRadius(4)
                        .adaptiveShadowLight(radius: 2)
                        .accessibilityHidden(true)
                } else {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.gray.opacity(0.25))
                        .frame(width: 60, height: 90)
                        .opacity(0.8)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(viewModel.book.title)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
                        .accessibilityFocused($isBookTitleFocused)

                    if let authors = viewModel.book.authors, !authors.isEmpty {
                        Text(authors)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
                    }
                }
                Spacer()
            }
            Divider()
                .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    var statusInfoView: some View {
        VStack(alignment: .leading) {
            // Exhaustive (no `default:`) so a new TPPBookState case fails to
            // compile until it is handled here.
            switch viewModel.bookState {
            case .downloadSuccessful, .used:
                borrowedInfoView
            case .downloading, .downloadNeeded:
                borrowingInfoView
            case .returning:
                returningInfoView
            case .unregistered, .holding, .unsupported, .SAMLStarted, .downloadFailed:
                if viewModel.isManagingHold {
                    holdingInfoView
                } else {
                    borrowedInfoView
                }
            }
        }
        .frame(minHeight: 50) // Consistent minimum height to prevent layout shifts
    }

    @ViewBuilder
    var holdingInfoView: some View {
        let details = viewModel.book.getReservationDetails()
        if details.holdPosition > 0 {
            if details.copiesAvailable > 0 {
                Text(
                    DisplayStrings.holdStatus(
                        position: details.holdPosition.ordinal(),
                        copiesInUse: details.copiesAvailable
                    )
                )
                .font(.footnote)
            } else {
                Text(
                    String(
                        format: DisplayStrings.holdPositionOnly,
                        details.holdPosition.ordinal()
                    )
                )
                .font(.footnote)
            }
        } else {
            Text(
                String(
                    format: DisplayStrings.holdPositionOnly,
                    1.ordinal()
                )
            )
            .font(.footnote)
        }
    }

    @ViewBuilder
    var borrowingInfoView: some View {
        if let timeRemaining = viewModel.book.loanTimeRemaining() {
            VStack(alignment: .leading) {
                LoanStatusRow(label: DisplayStrings.borrowingFor, value: timeRemaining.displayText)

                Divider()
                    .padding(.vertical, 8)
            }
        }
    }

    @ViewBuilder
    var borrowedInfoView: some View {
        if let availableUntil = viewModel.book.getExpirationDate()?.monthDayYearString {
            VStack(alignment: .leading) {
                LoanStatusRow(label: DisplayStrings.borrowedUntil, value: availableUntil)

                Divider()
                    .padding(.vertical, 8)
            }
        }
    }

    @ViewBuilder
    var returningInfoView: some View {
        if let expirationDate = viewModel.book.getExpirationDate() {
            VStack(alignment: .leading) {
                LoanStatusRow(
                    label: "\(DisplayStrings.due) \(expirationDate.monthDayYearString)",
                    value: LoanTimeRemaining(dueDate: expirationDate).displayText
                )

                Divider()
                    .padding(.vertical, 8)
            }
        }
    }
}

/// A spinner and "Borrowing…" while a borrow request is in flight. Below
/// accessibility sizes it keeps the 6-point slot the other progress cues use;
/// at accessibility sizes it takes the height of its text so it does not draw
/// over the next row.
struct BorrowingProgressRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let grows = dynamicTypeSize.isAccessibilitySize
        HStack(spacing: 8) {
            ProgressView()
                .progressViewStyle(CircularProgressViewStyle())
                .controlSize(.small)
            Text(Strings.BookDetailView.borrowingInProgress)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: grows)
            Spacer(minLength: 0)
        }
        .frame(height: grows ? nil : 6)
    }
}

/// The sheet's content can be taller than the screen, at larger text sizes or
/// in landscape. A sheet centres content that does not fit and cuts off its top
/// and bottom, so the content scrolls instead. It does not bounce when it fits.
struct ScrollsWhenTallerThanSheet: ViewModifier {
    func body(content: Content) -> some View {
        ScrollView { content }
            .scrollBounceBehavior(.basedOnSize)
    }
}

extension View {
    func scrollsWhenTallerThanSheet() -> some View {
        modifier(ScrollsWhenTallerThanSheet())
    }
}
