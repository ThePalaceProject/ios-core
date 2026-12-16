//
//  BookCellModel.swift
//  Palace
//
//  Created by Maurice Carrier on 2/2/23.
//  Copyright © 2023 The Palace Project. All rights reserved.
//

import Foundation
import Combine
import SwiftUI
import SafariServices
import PalaceAudiobookToolkit
import PalaceLogging
import PalaceNetwork
import PalaceBookModel
import PalaceBookRegistry

enum BookCellState {
    case normal(BookButtonState)
    case downloading(BookButtonState)
    case downloadFailed(BookButtonState)

    var buttonState: BookButtonState {
        switch self {
        case .normal(let state),
             .downloading(let state),
             .downloadFailed(let state):
            return state
        }
    }
}

/// The sign-in step a borrow or hold from a book row waits on.
@MainActor
struct BookCellSignInGate {
    /// The current library wants a sign-in and the patron has no credentials.
    var needsSignIn: () -> Bool
    /// Read after the sheet closes: true only if the patron signed in.
    var hasCredentials: () -> Bool
    /// Opens the sign-in sheet; the completion runs when it closes, signed in or cancelled.
    var present: @MainActor (@escaping () -> Void) -> Void

    nonisolated static func needsSignIn(needsAuth: Bool, hasCredentials: Bool) -> Bool {
        needsAuth && !hasCredentials
    }

    static func live(accountsManager: AccountsManager) -> BookCellSignInGate {
        BookCellSignInGate(
            needsSignIn: {
                let account = accountsManager.currentUserAccount
                return BookCellSignInGate.needsSignIn(needsAuth: account.needsAuth, hasCredentials: account.hasCredentials())
            },
            hasCredentials: { accountsManager.currentUserAccount.hasCredentials() },
            present: { completion in
                AppContainer.production().signInModalSheetPresenter
                    .presentSignInModalForCurrentAccount(completion: completion)
            }
        )
    }
}

extension BookCellState {
    init(_ bookButtonState: BookButtonState) {
        // Exhaustive (no `default:`) — F-011 class-of-bug guard. Compiler
        // flags this site if BookButtonState gains a case, so a download-
        // adjacent state can't silently classify as `.normal`.
        switch bookButtonState {
        case .downloadInProgress:
            self = .downloading(bookButtonState)
        case .downloadFailed:
            self = .downloadFailed(bookButtonState)
        case .canBorrow, .canHold, .holding, .holdingFrontOfQueue,
             .downloadNeeded, .downloadSuccessful, .used, .returning,
             .managingHold, .unsupported:
            self = .normal(bookButtonState)
        }
    }
}

@MainActor
class BookCellModel: ObservableObject {
    typealias DisplayStrings = Strings.BookCell

    @Published var image = UIImage()
    @Published var showAlert: AlertModel?
    @Published var downloadErrorAlert: AlertModel?
    @Published var isLoading: Bool = false {
        didSet {
            statePublisher.send(isLoading)
        }
    }

    // Debounce guard for the Read/Listen button. Rapid taps used to stack two
    // reader presentations because isLoading flips back to false
    // synchronously after the presentation trigger.
    @Published private(set) var isPresentingReader: Bool = false
    private static let readerPresentationLockWindow: TimeInterval = 0.5

    @Published private var currentBookIdentifier: String?

    private var cancellables = Set<AnyCancellable>()
    let imageCache: ImageCacheType
    let bookRegistry: TPPBookRegistryProvider
    let downloadCenter: MyBooksDownloadCenter
    private let accountsManager: AccountsManager
    private let samplePreviewManager: SamplePreviewManager
    private let readerService: ReaderService
    private let reachability: Reachability
    private let bookOpenDependencies: BookOpenDependencies
    private var isFetchingImage = false
    #if LCP
    private var didPrefetchLCPStreaming = false
    #endif

    /// Set by a Listen tap on a loan whose license is not on disk yet.
    /// The registry sink opens the player once the fulfilment makes it playable.
    private var pendingListen: StreamableLoanListen.Phase?

    /// Starts a fulfilment. Tests replace it to observe the start without running one.
    var downloadStarter: (TPPBook) -> Void

    /// The sign-in a Get or Reserve tap waits on. Tests replace it to drive the sheet's outcome.
    var signInGate: BookCellSignInGate

    var statePublisher = PassthroughSubject<Bool, Never>()
    @Published private(set) var state: BookCellState

    @Published var book: TPPBook {
        didSet {
            if book.identifier != currentBookIdentifier {
                currentBookIdentifier = book.identifier
                loadBookCoverImage()
            }
        }
    }

    @Published var isManagingHold: Bool = false

    /// True while the background `.lcpa` content re-download is running for this
    /// book. Satisfies `HalfSheetProvider`, whose protocol-extension default is
    /// `false` — and the default was the wrong answer here, because the self-heal
    /// fires for books on the My Books shelf, which is exactly the route this
    /// model backs. Without it the half-sheet reached from a shelf cell showed no
    /// progress for the whole transfer.
    @Published var isDownloadingLCPContent: Bool = false

    /// Whether the `.lcpa` must land before this book can be opened — LCP
    /// streaming OFF, so the background fetch IS the patron's wait.
    ///
    /// This model presents the SAME half-sheet as `BookDetailViewModel`
    /// (`NormalBookCell` → `HalfSheetView(viewModel: model)`), so it must answer
    /// for itself. An earlier revision let it inherit a `false` protocol
    /// default, which turned a required multi-gigabyte wait into a blank sheet
    /// on the My Books route. Reads the download centre's existing provider
    /// rather than `.shared`, so a test can drive both flag states.
    var contentRequiredBeforePlayback: Bool { !downloadCenter.lcpStreamingEnabledProvider() }

    /// Progress samples observed from `downloadProgressPublisher`. Needed
    /// because the LCP content re-download is not registered in the download
    /// center's `downloadInfo`, so the computed `downloadProgress` below has no
    /// other source for it. Reset on the rising edge of a new content transfer
    /// so a book whose earlier download reached 1.0 does not show a full bar.
    @Published private var observedProgress: Double = 0.0

    @Published private(set) var stableButtonState: BookButtonState = .unsupported {
        didSet {
            // Always update state when stableButtonState changes - avoids comparison edge cases
            let newState = BookCellState(stableButtonState)
            state = newState
        }
    }
    @Published private(set) var registryState: TPPBookState
    @Published private var localBookStateOverride: TPPBookState?
    @Published var showHalfSheet: Bool = false

    var title: String { book.title }
    var authors: String { book.authors ?? "" }
    var showUnreadIndicator: Bool {
        if case .normal(let bookState) = state, bookState == .downloadSuccessful {
            return true
        } else {
            return false
        }
    }

    var buttonTypes: [BookButtonType] {
        if localBookStateOverride == .returning { return BookButtonState.returning.buttonTypes(book: book) }
        return stableButtonState.buttonTypes(book: book, lcpStreamingEnabled: downloadCenter.lcpStreamingEnabledProvider())
    }

    // MARK: - Initializer

    /// Convenience: builds a BookCellModel from the standard AppContainer graph.
    convenience init(book: TPPBook, appContainer: AppContainer) {
        self.init(
            book: book,
            imageCache: appContainer.imageCache,
            bookRegistry: appContainer.bookRegistry,
            downloadCenter: appContainer.downloadCenter,
            accountsManager: appContainer.accountsManager,
            samplePreviewManager: appContainer.samplePreviewManager,
            readerService: appContainer.readerService,
            reachability: appContainer.reachability,
            bookOpenDependencies: appContainer.bookOpenDependencies
        )
    }

    /// Creates a BookCellModel with explicit injectable dependencies for tests.
    /// Production code should prefer `init(book:appContainer:)`.
    init(
        book: TPPBook,
        imageCache: ImageCacheType,
        bookRegistry: TPPBookRegistryProvider,
        downloadCenter: MyBooksDownloadCenter,
        accountsManager: AccountsManager,
        samplePreviewManager: SamplePreviewManager,
        readerService: ReaderService,
        reachability: Reachability = AppContainer.production().reachability,
        bookOpenDependencies: BookOpenDependencies
    ) {
        self.book = book
        self.bookRegistry = bookRegistry
        self.downloadCenter = downloadCenter
        self.accountsManager = accountsManager
        self.samplePreviewManager = samplePreviewManager
        self.readerService = readerService
        self.reachability = reachability
        self.bookOpenDependencies = bookOpenDependencies
        self.downloadStarter = { [downloadCenter] book in downloadCenter.startDownload(for: book, withRequest: nil) }
        self.signInGate = .live(accountsManager: accountsManager)
        self.isLoading = bookRegistry.processing(forIdentifier: book.identifier)
        self.currentBookIdentifier = book.identifier
        self.imageCache = imageCache

        // Get registry state and compute initial button state from it
        let currentRegistryState = bookRegistry.state(for: book.identifier)
        self.registryState = currentRegistryState

        // Compute initial button state from registry state (not just book data)
        let initialButtonState = Self.computeButtonState(
            book: book,
            registryState: currentRegistryState,
            isManagingHold: false,
            override: nil,
            bookRegistry: bookRegistry
        )
        self.stableButtonState = initialButtonState
        // Initialize state from computed button state (didSet doesn't fire during init)
        self.state = BookCellState(initialButtonState)

        self.image = generatePlaceholder(for: book)
        bindConnectivityChanges()
        loadBookCoverImage()
        bindRegistryState()
        bindReachability()
        bindProcessingState()
        setupStableButtonState()
        #if LCP
        prefetchLCPStreamingIfPossible()
        #endif
    }

    // MARK: - Image Loading

    private func generatePlaceholder(for book: TPPBook) -> UIImage {
        let size = CGSize(width: 80, height: 120)
        let format = UIGraphicsImageRendererFormat()
        format.scale = UIScreen.main.scale
        return UIGraphicsImageRenderer(size: size, format: format)
            .image { ctx in
                if let view = NYPLTenPrintCoverView(
                    frame: CGRect(origin: .zero, size: size),
                    withTitle: book.title,
                    withAuthor: book.authors ?? "Unknown Author",
                    withScale: 0.4
                ) {
                    view.layer.render(in: ctx.cgContext)
                }
            }
    }

    func loadBookCoverImage() {
        let simpleKey = book.identifier
        let thumbnailKey = "\(book.identifier)_thumbnail"

        if let cachedImage = imageCache.get(for: simpleKey) ?? imageCache.get(for: thumbnailKey) {
            image = cachedImage
        } else if let registryImage = bookRegistry.cachedThumbnailImage(for: book) {
            setImageAndCache(registryImage)
        } else {
            fetchAndCacheImage()
        }
    }

    private func fetchAndCacheImage() {
        guard !isFetchingImage else { return }
        isFetchingImage = true
        isLoading = true

        bookRegistry.thumbnailImage(for: self.book) { [weak self] fetchedImage in
            guard let self else { return }
            // Always clear loading state, even if image fetch failed
            self.isLoading = false
            self.isFetchingImage = false

            if let fetchedImage {
                self.setImageAndCache(fetchedImage)
            }
        }
    }

    private func setImageAndCache(_ image: UIImage) {
        let simpleKey = book.identifier
        let thumbnailKey = "\(book.identifier)_thumbnail"
        imageCache.set(image, for: [simpleKey, thumbnailKey])
        self.image = image
    }

    // MARK: - Connectivity

    /// Any connectivity change clears the cell's own spinner. `dropFirst()`
    /// skips the publisher's replay of the current state.
    private func bindConnectivityChanges() {
        reachability.connectivityPublisher
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateButtons() }
            .store(in: &cancellables)
    }

    private func bindRegistryState() {
        bookRegistry.bookStatePublisher
            .filter { [weak self] in $0.0 == self?.book.identifier }
            .map { $0.1 }
            .receive(on: RunLoop.main) // Use RunLoop.main to avoid "Publishing changes during view updates"
            .sink { [weak self] newState in
                guard let self else { return }

                // Update book from registry so availability data (hold position
                // loan duration, etc.) is current. Without this, views like holdingInfoView
                // read stale data from the pre-borrow catalog book.
                if let updatedBook = self.bookRegistry.book(forIdentifier: self.book.identifier) {
                    self.book = updatedBook
                }

                self.registryState = newState

                // Clear loading state based on state transitions.
                // Exhaustive (no `default:`) — F-011 class-of-bug guard.
                // Compiler flags this site if TPPBookState gains a case, so
                // a new completed/terminal state can't silently leave the
                // cell stuck with isLoading=true.
                switch newState {
                case .downloading, .downloadFailed, .downloadSuccessful, .holding, .unregistered:
                    // These states indicate the action completed - clear loading
                    self.isLoading = false
                case .downloadNeeded, .returning, .used, .unsupported, .SAMLStarted:
                    break
                }

                self.advancePendingListen(on: newState)
            }
            .store(in: &cancellables)

        // LCP `.lcpa` content re-download: the book stays `.downloadSuccessful`
        // (only its content went missing), so no registry-state change signals
        // this transfer and the ordinary progress cue cannot see it.
        // Seed from the registry BEFORE subscribing. `lcpContentDownloadPublisher`
        // is a PassthroughSubject with no replay, so a model constructed AFTER the
        // transfer started would never learn about it and would sit at `false` for
        // the whole download. That is the normal case, not an edge case: the cell
        // model is cache-built on demand with a 120s unused TTL while the measured
        // archives (438 MB / 778 MB / 1.9 GB) all run past three minutes, so a
        // patron opening a book mid-transfer gets a fresh model every time.
        // Without this the cue falls to `.idle`, the shelf offers "Download", and
        // the tap is a silent no-op for the entire transfer.
        isDownloadingLCPContent = downloadCenter.progressReporter
            .isLCPContentTransferActive(for: book.identifier)

        downloadCenter.lcpContentDownloadPublisher
            .filter { [weak self] in $0.0 == self?.book.identifier }
            .receive(on: RunLoop.main)
            .sink { [weak self] update in
                guard let self else { return }
                let isActive = update.1
                if isActive && !self.isDownloadingLCPContent {
                    self.observedProgress = 0.0
                }
                self.isDownloadingLCPContent = isActive
            }
            .store(in: &cancellables)

        downloadCenter.downloadProgressPublisher
            .filter { [weak self] in $0.0 == self?.book.identifier }
            .receive(on: RunLoop.main)
            .sink { [weak self] update in
                guard let self else { return }
                self.observedProgress = max(self.observedProgress, update.1)
            }
            .store(in: &cancellables)

        // Subscribe to download errors so the half sheet can present them via SwiftUI .alert.
        // Filter by error kind: borrow errors only show for unregistered books (user tapped Get),
        // download errors only for books in download-related states.
        downloadCenter.downloadErrorPublisher
            .filter { [weak self] in $0.bookId == self?.book.identifier }
            .filter { [weak self] errorInfo in
                guard let self else { return true }
                switch errorInfo.kind {
                case .borrow:
                    return self.registryState == .unregistered || self.registryState == .holding
                case .download:
                    return self.registryState == .downloading || self.registryState == .downloadFailed
                        || self.registryState == .downloadNeeded
                case .general:
                    return true
                }
            }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] errorInfo in
                guard let self else { return }

                // A producer that already put the failure in front of the
                // patron publishes `presentsAlert: false`; alerting again would
                // stack a second dialog on the first.
                guard errorInfo.presentsAlert else { return }

                let alertModel: AlertModel
                if let retryAction = errorInfo.retryAction {
                    alertModel = .retryable(
                        title: errorInfo.title,
                        message: errorInfo.message,
                        retryAction: retryAction
                    )
                } else {
                    alertModel = AlertModel(
                        title: errorInfo.title,
                        message: errorInfo.message,
                        buttonTitle: Strings.Generic.ok
                    )
                }

                // If the half sheet is visible, present there. Otherwise present from
                // the cell-level alert so list users still get an immediate popup.
                if self.showHalfSheet {
                    self.downloadErrorAlert = alertModel
                    self.showAlert = nil
                } else {
                    self.showAlert = alertModel
                    self.downloadErrorAlert = nil
                }
            }
            .store(in: &cancellables)
    }

    /// Latch for the ONE download-state revert that is provably a transient
    /// re-read and never a real transition (fix/audiobook-first-open-flicker):
    /// once a book has surfaced `.downloadSuccessful` (Listen), a subsequent
    /// `.downloading` re-read is the LCP early-ready artifact (audio still
    /// fetching after the license landed) — hold Listen instead of bouncing to
    /// Cancel. Safe because a REAL re-download never goes
    /// `.downloadSuccessful → .downloading` directly — eviction/re-fulfill route
    /// through `.downloadNeeded` first (`DiskBudgetManager` LRU sets
    /// `.downloadNeeded`; SAML login-cancel sets `.downloadNeeded`). Every other
    /// state — incl. that real `.downloadNeeded` drop and any cancel/return/fail —
    /// drops the latch and passes through, so the label always reflects a genuine
    /// change (no stranded Listen on evicted content).
    ///
    /// Deliberately NARROW: the optimistic-`.downloading`↔`.downloadNeeded`
    /// (#2) and throttle-forward-flip (#1) flickers are timing artifacts that a
    /// state-only latch cannot separate from a real cancel — deferred (see
    /// contract "Not done").
    private var listenLatched = false

    /// Holds Listen against a transient post-success `.downloading` re-read;
    /// passes every other state through and drops the latch. Applied in the
    /// button pipeline (`setupStableButtonState`) only — NOT in the shared
    /// `computeButtonState`, so `validateStateConsistency()` / init stay pure.
    private func clampListenAgainstTransientDownloading(_ state: TPPBookState) -> TPPBookState {
        switch state {
        case .downloadSuccessful:
            listenLatched = true
            return state
        case .downloading where listenLatched:
            return .downloadSuccessful
        default:
            listenLatched = false
            return state
        }
    }

    private func computeButtonState(book: TPPBook, registryState: TPPBookState, isManagingHold: Bool, override: TPPBookState?) -> BookButtonState {
        return Self.computeButtonState(book: book, registryState: registryState, isManagingHold: isManagingHold, override: override, bookRegistry: bookRegistry)
    }

    /// Static version for use during initialization
    private static func computeButtonState(book: TPPBook, registryState: TPPBookState, isManagingHold: Bool, override: TPPBookState?, bookRegistry: TPPBookRegistryProvider) -> BookButtonState {
        // Honor the in-flight UI override (currently used for .returning so the
        // cell shows "Returning…" between the user confirming the return and the
        // registry transitioning to .unregistered after the network round-trip
        // + bookmark deletion + post-return sync). Without this the button keeps
        // showing the pre-return state (Read/Return) until the registry finally
        // flips, which the user perceives as "tap did nothing" (F-017).
        if override == .returning {
            return .returning
        }
        let availability = book.defaultAcquisition?.availability
        // Only reflect actual download state from registry; do not treat UI image loading as download-in-progress
        let isProcessingDownload = registryState == .downloading
        if case .holding = registryState, isManagingHold { return .managingHold }
        return BookButtonMapper.map(
            registryState: registryState,
            availability: availability,
            isProcessingDownload: isProcessingDownload
        )
    }

    private func setupStableButtonState() {
        Publishers.CombineLatest4($book, $registryState, $isManagingHold, $localBookStateOverride)
            .map { [weak self] book, state, isManaging, override in
                guard let self else { return .unsupported }
                // Hold Listen against a transient post-success `.downloading`
                // re-read (fix/audiobook-first-open-flicker); the clamp lives here
                // (pipeline) so init / validateStateConsistency stay side-effect-free.
                let clamped = self.clampListenAgainstTransientDownloading(state)
                return Self.computeButtonState(book: book, registryState: clamped, isManagingHold: isManaging, override: override, bookRegistry: self.bookRegistry)
            }
            .removeDuplicates()
            // Use throttle instead of debounce - throttle emits immediately on first value,
            // then emits the latest value after the interval. Debounce waits for silence.
            .throttle(for: .milliseconds(50), scheduler: RunLoop.main, latest: true)
            .assign(to: &$stableButtonState)
    }

    /// Clears the spinner when the registry says this book is no longer being
    /// processed.
    ///
    /// The cell raises `isLoading` itself on tap, but only a handful of
    /// specific completion paths ever lowered it — so any borrow that failed
    /// without one of those firing left the spinner up for the lifetime of the
    /// cell. `bindReachability` above is the same defect patched for exactly
    /// one cause (a mid-flight network drop); this is the general case.
    ///
    /// Observed 2026-09-09: an Adobe activation failure surfaced its alert, and
    /// dismissing the alert left the list cell spinning, because the failure
    /// path clears the REGISTRY's processing flag and nothing connected that to
    /// the cell.
    private func bindProcessingState() {
        bookRegistry.bookProcessingPublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] change in
                guard let self, change.bookIdentifier == self.currentBookIdentifier else { return }
                let processing = change.isProcessing

                // Only ever LOWER the spinner from here. Raising it on the
                // registry's say-so would fight the cell's own tap handling,
                // which sets isLoading before any registry write happens.
                if !processing, self.isLoading {
                    self.isLoading = false
                }
            }
            .store(in: &cancellables)
    }

    /// Lowers the spinner when connectivity drops mid-flight.
    ///
    /// The pre-flight check on Download/Reserve handles the cold-offline tap;
    /// this subscription handles the case where reachability drops AFTER the
    /// user already kicked off a borrow/download (so `isLoading` is true and the
    /// spinner would otherwise sit there for ~60s waiting on URLSession's
    /// timeout). `dropFirst()` skips the CurrentValueSubject's replay so we only
    /// act on actual transitions.
    private func bindReachability() {
        reachability.connectivityPublisher
            .dropFirst()
            .filter { !$0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isLoading else { return }
                self.isLoading = false
                self.presentOfflineAlert()
            }
            .store(in: &cancellables)
    }

    private func presentOfflineAlert() {
        // The retry routes back through `callDelegate(for: .download)` (not
        // straight into `didSelectDownload`) so the pre-flight reachability
        // check fires again. If the user taps Retry while still offline, the
        // alert reappears — same UX as a fresh tap, no spinner-of-death.
        let alert = AlertModel.retryable(
            title: Strings.MyDownloadCenter.noConnectionTitle,
            message: Strings.MyDownloadCenter.noConnectionMessage,
            retryAction: { [weak self] in self?.callDelegate(for: .download) }
        )
        if showHalfSheet {
            downloadErrorAlert = alert
            showAlert = nil
        } else {
            showAlert = alert
            downloadErrorAlert = nil
        }
    }

    // MARK: - State Consistency Validation

    /// Validates that the model's state is consistent with the registry.
    /// This is useful for debugging state inconsistency issues.
    ///
    /// - Returns: true if state is consistent, false if there's a mismatch
    @discardableResult
    func validateStateConsistency() -> Bool {
        let currentRegistryState = bookRegistry.state(for: book.identifier)
        let expectedButtonState = computeButtonState(book: book, registryState: currentRegistryState, isManagingHold: isManagingHold, override: localBookStateOverride)

        let isConsistent = stableButtonState == expectedButtonState && registryState == currentRegistryState

        #if DEBUG
        if !isConsistent {
            Log.warn(#file, """
        ⚠️ STATE INCONSISTENCY DETECTED for '\(book.title)'
        Book ID: \(book.identifier)
        Model registryState: \(registryState.stringValue())
        Actual registryState: \(currentRegistryState.stringValue())
        Model buttonState: \(stableButtonState)
        Expected buttonState: \(expectedButtonState)
        """)

            // Track for analytics
            TPPErrorLogger.logError(
                withCode: .bookStateInconsistency,
                summary: "BookCellModel state mismatch",
                metadata: [
                    "bookId": book.identifier,
                    "bookTitle": book.title,
                    "modelRegistryState": registryState.stringValue(),
                    "actualRegistryState": currentRegistryState.stringValue(),
                    "modelButtonState": String(describing: stableButtonState),
                    "expectedButtonState": String(describing: expectedButtonState)
                ]
            )
        }
        #endif

        return isConsistent
    }

    private func updateButtons() {
        Task { @MainActor [weak self] in
            self?.isLoading = false
        }
    }
}

extension BookCellModel {
    func callDelegate(for action: BookButtonType) {
        // pre-flight: Download/Retry/Get/Reserve all hit the network
        // (borrow → fulfillment → download). If we're offline, surface the
        // retryable no-connection alert instead of setting isLoading=true and
        // waiting ~60s for URLSession to time out (the original "stale button"
        // bug). Other actions (Read, Listen, Cancel, Return, Remove) are
        // either local or have their own confirmation paths and don't need
        // a connection to begin.
        // Exhaustive (no `default:`) — F-011 class-of-bug guard. Compiler
        // flags this site if BookButtonType gains a case, so a new
        // network-bound action can't silently skip the offline pre-flight.
        // Listen on a loan with no license yet fetches it first, so it
        // needs the network and the spinner like Download.
        switch action {
        case .download, .retry, .get, .reserve:
            if !reachability.isConnectedToNetwork() {
                presentOfflineAlert()
                return
            }
        case .listen where listenNeedsLicenseFirst:
            if !reachability.isConnectedToNetwork() {
                presentOfflineAlert()
                return
            }
        case .readStreaming:
            // Streaming-media reader needs network too — the asset
            // is online-only. Same pre-flight as download/get so the user
            // doesn't tap through to a doomed WKWebView load.
            if !reachability.isConnectedToNetwork() {
                presentOfflineAlert()
                return
            }
        case .read, .listen, .cancel, .close, .sample, .audiobookSample,
             .remove, .cancelHold, .manageHold, .return, .returning:
            break
        }

        // Set loading state for actions that need it.
        // .return and .cancelHold are excluded here because they show a
        // confirmation alert first; loading starts only after the patron confirms.
        // Exhaustive (no `default:`) — F-011 class-of-bug guard.
        switch action {
        case .download, .retry, .get, .reserve, .remove, .returning, .cancel:
            isLoading = true
        case .listen where listenNeedsLicenseFirst:
            isLoading = true
        case .read, .listen, .close, .sample, .audiobookSample,
             .cancelHold, .manageHold, .return, .readStreaming:
            // .readStreaming presents the reader directly — loading state is
            // owned by the StreamingReaderViewModel after presentation. No
            // cell-level spinner so the tap → present transition stays snappy.
            break
        }

        switch action {
        case .download, .retry, .get:
            // Streaming-HTML titles also go through didSelectDownload;
            // DownloadStartDispatcher skips the asset download for them, and the
            // cell then shows [.readStreaming, .return].
            didSelectDownload()
        case .reserve:
            didSelectReserve()
        case .return:
            showAlert = AlertModel(
                title: DisplayStrings.return,
                message: String(format: DisplayStrings.returnMessage, book.title),
                buttonTitle: DisplayStrings.return,
                primaryAction: { [weak self] in
                    self?.isManagingHold = false
                    self?.bookState = .returning
                    self?.didSelectReturn()
                },
                secondaryButtonTitle: Strings.Generic.cancel,
                secondaryAction: { [weak self] in self?.isLoading = false },
                isPrimaryDestructive: true
            )
        case .cancelHold:
            showAlert = AlertModel(
                title: DisplayStrings.removeHold,
                message: String(format: DisplayStrings.removeHoldMessage, book.title),
                buttonTitle: DisplayStrings.removeHold,
                primaryAction: { [weak self] in
                    self?.isManagingHold = false
                    self?.bookState = .returning
                    self?.didSelectReturn()
                },
                secondaryButtonTitle: Strings.Generic.cancel,
                secondaryAction: { [weak self] in self?.isLoading = false },
                isPrimaryDestructive: true
            )
        case .remove, .returning:
            // Local delete and in-progress indicator: no confirmation needed
            isManagingHold = false
            bookState = .returning
            didSelectReturn()
        case .manageHold:
            isManagingHold = true
            bookState = .holding
            showHalfSheet = true
        case .cancel:
            didSelectCancel()
            // Clear loading after a short delay for cancel
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.isLoading = false
            }
        case .sample, .audiobookSample:
            didSelectSample()
        case .listen where listenNeedsLicenseFirst:
            requestDownload(openingPlayerWhenReady: true)
        case .read, .listen, .readStreaming:
            // All three terminal "open the content" actions funnel
            // through didSelectRead — the content-type switch inside picks
            // the right renderer.
            didSelectRead()
        case .close:
            return
        }
    }

    func didSelectRead() {
        guard acquireReaderPresentationLock() else {
            Log.debug(#file, "didSelectRead ignored — reader presentation already in flight")
            return
        }
        isLoading = true
        switch book.defaultBookContentType {
        case .epub:
            readerService.openEPUB(book)
            self.isLoading = false
        case .pdf:
            // Single PDF seam: `ReaderService.openPDF` gates LCP vs plain
            // internally (see `ReaderService.pdfOpenRoute`) so every caller —
            // this cell, BookDetail, and the Continue-reading card — routes
            // identically. Hold the cell spinner until the open dispatches:
            // the completion fires synchronously for a plain PDFKit open and
            // after the async publication open for LCP (key derivation + asset
            // retrieval), keeping the spinner visible while the user waits.
            readerService.openPDF(book) { [weak self] in
                self?.isLoading = false
            }
        case .audiobook:
            openAudiobookFromCell()
        case .streamingHTML:
            // Streaming-media titles present via the
            // NavigationCoordinator's streamingHTML route. No on-disk asset,
            // no reader-service round-trip — just push the route and let
            // StreamingReaderView own the lifecycle from there.
            if let coordinator = AppContainer.production().navigationCoordinatorHub.coordinator {
                coordinator.store(book: book)
                coordinator.push(.streamingHTML(BookRoute(id: book.identifier)))
            } else {
                // Never drop the tap on the floor. A Read button that
                // does nothing is indistinguishable from a broken app.
                ReaderService.presentUnreachableReaderAlert(for: book, source: "BookCellModel.streamingHTML")
            }
            self.isLoading = false
        default:
            self.isLoading = false
        }
    }

    /// Returns `true` if the caller may proceed with reader presentation.
    /// Returns `false` if a presentation is already in flight (rapid repeat tap).
    /// The lock auto-releases after `readerPresentationLockWindow` so the button
    /// stays usable for legitimate re-entry.
    func acquireReaderPresentationLock() -> Bool {
        guard !isPresentingReader else { return false }
        isPresentingReader = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.readerPresentationLockWindow) { [weak self] in
            self?.isPresentingReader = false
        }
        return true
    }

    private func openAudiobookFromCell() {
        BookOpenRouter.open(book, bookRegistry: bookRegistry, dependencies: bookOpenDependencies) { [weak self] in
            self?.isLoading = false
        }
    }

    private func licenseURL(forBookIdentifier identifier: String) -> URL? {
        #if LCP
        guard let contentURL = downloadCenter.fileUrl(for: identifier) else { return nil }
        let license = contentURL.deletingPathExtension().appendingPathExtension("lcpl")
        return FileManager.default.fileExists(atPath: license.path) ? license : nil
        #else
        return nil
        #endif
    }

    #if LCP
    private func prefetchLCPStreamingIfPossible() {
        guard !didPrefetchLCPStreaming, LCPAudiobooks.canOpenBook(book) else { return }
        if let localURL = downloadCenter.fileUrl(for: book.identifier), FileManager.default.fileExists(atPath: localURL.path) {
            return
        }
        guard let license = licenseURL(forBookIdentifier: book.identifier), let lcpAudiobooks = LCPAudiobooks(for: license) else { return }
        didPrefetchLCPStreaming = true
        lcpAudiobooks.startPrefetch()
    }
    #endif

    func didSelectReturn() {
        self.isLoading = true
        let identifier = self.book.identifier
        downloadCenter.returnBook(withIdentifier: identifier) { [weak self] in
            // returnBook's completion is `@Sendable` (Swift 6 targeted, #1149), so it
            // runs in a nonisolated context; hop to the main actor to mutate this
            // @MainActor model's published UI state.
            Task { @MainActor in
                self?.isLoading = false
                self?.isManagingHold = false
                self?.showHalfSheet = false
                // A queued or failed return leaves the loan in the registry, so
                // the row goes back to the registry's state.
                self?.localBookStateOverride = nil
            }
        }
    }

    func didSelectDownload() {
        requestDownload(openingPlayerWhenReady: false)
    }

    /// Whether Listen on this book must fetch the license before the player can open.
    private var listenNeedsLicenseFirst: Bool {
        registryState == .downloadNeeded
            && StreamableLoanListen.offersListen(book: book, streamingEnabled: downloadCenter.lcpStreamingEnabledProvider())
    }

    private func advancePendingListen(on state: TPPBookState) {
        guard let phase = pendingListen else { return }
        switch StreamableLoanListen.step(phase, on: state) {
        case .open:
            pendingListen = nil
            didSelectRead()
        case .wait(let next):
            pendingListen = next
        case .abandon:
            pendingListen = nil
            isLoading = false
        }
    }

    private func requestDownload(openingPlayerWhenReady: Bool) {
        if signInGate.needsSignIn() {
            signInGate.present { [weak self] in
                guard let self else { return }
                // Only proceed if user successfully logged in, not if they cancelled
                guard signInGate.hasCredentials() else {
                    Log.info(#file, "Sign-in cancelled or failed, not starting download")
                    // No borrow runs, so no registry change will clear the
                    // spinner that the tap raised; the disabled button would
                    // stay until the row is rebuilt.
                    self.isLoading = false
                    return
                }
                self.startDownloadNow(openingPlayerWhenReady: openingPlayerWhenReady)
            }
            return
        }
        startDownloadNow(openingPlayerWhenReady: openingPlayerWhenReady)
    }

    private func startDownloadNow(openingPlayerWhenReady: Bool) {
        if case .canHold = state.buttonState {
            NotificationService.requestAuthorization()
        }
        if openingPlayerWhenReady {
            pendingListen = .requested
        }
        downloadStarter(book)
    }

    func didSelectReserve() {
        isLoading = true
        if signInGate.needsSignIn() {
            signInGate.present { [weak self] in
                guard let self else { return }
                // Only proceed if user successfully logged in, not if they cancelled
                guard signInGate.hasCredentials() else {
                    Log.info(#file, "Sign-in cancelled or failed, not proceeding with reservation")
                    self.isLoading = false
                    return
                }
                NotificationService.requestAuthorization()
                Task {
                    do {
                        _ = try await self.downloadCenter.borrowAsync(self.book, attemptDownload: false)
                    } catch {
                        Log.error(#file, "Failed to borrow book: \(error.localizedDescription)")
                    }
                    self.isLoading = false
                }
            }
            return
        }
        NotificationService.requestAuthorization()
        Task {
            do {
                _ = try await downloadCenter.borrowAsync(book, attemptDownload: false)
            } catch {
                Log.error(#file, "Failed to borrow book: \(error.localizedDescription)")
            }
            self.isLoading = false
        }
    }

    func didSelectSample() {
        isLoading = true
        if book.defaultBookContentType == .audiobook {
            if book.sampleAcquisition?.type == "text/html" {
                samplePreviewManager.close()
                if let url = book.sampleAcquisition?.hrefURL,
                   let top = (UIApplication.shared.delegate as? TPPAppDelegate)?.topViewController() {
                    let safari = SFSafariViewController(url: url)
                    top.present(safari, animated: true)
                }
            } else {
                samplePreviewManager.toggle(for: book)
            }
            self.isLoading = false
            return
        }
        samplePreviewManager.close()
        // This closure was main-actor-isolated (the type is
        // `@MainActor`) while `createSample` handed every failure back on the
        // network executor's own thread and hopped only its success case. The
        // first statement below reads `isLoading` and the branches present
        // view controllers, so a sample whose download failed reached
        // main-actor-only work from a background thread. Awaiting puts every
        // arm here.
        Task { @MainActor in
            defer { self.isLoading = false }
            do {
                let sampleURL = try await EpubSampleFactory.createSample(book: self.book)
                if let sampleWebURL = sampleURL as? EpubSampleWebURL {
                    if let appDelegate = UIApplication.shared.delegate as? TPPAppDelegate, let top = appDelegate.topViewController() {
                        let safari = SFSafariViewController(url: sampleWebURL.url)
                        top.present(safari, animated: true)
                    }
                    return
                }
                if self.book.sample?.type == .contentTypeEpubZip {
                    // Readium EPUB reader for EPUB samples
                    self.readerService.openSample(self.book, url: sampleURL.url)
                } else {
                    // WebKit for HTML/web samples
                    let web = BundledHTMLViewController(fileURL: sampleURL.url, title: self.book.title)
                    if let appDelegate = UIApplication.shared.delegate as? TPPAppDelegate, let top = appDelegate.topViewController() {
                        top.present(web, animated: true)
                    }
                }
            } catch {
                Log.debug("Sample generation error for \(self.book.title): \(error.localizedDescription)", "")
            }
        }
    }

    func didSelectCancel() {
        downloadCenter.cancelDownload(for: book.identifier)
    }
}

extension BookCellModel: BookButtonProvider {
    func handleAction(for type: BookButtonType) {
        callDelegate(for: type)
    }

    func isProcessing(for type: BookButtonType) -> Bool {
        isLoading
    }
}

extension BookCellModel: HalfSheetProvider {
    var bookState: TPPBookState {
        get {
            localBookStateOverride ?? registryState
        }
        set {
            if newValue == .returning {
                localBookStateOverride = .returning
            } else {
                localBookStateOverride = nil
            }
        }
    }

    var buttonState: BookButtonState {
        let currentRegistryState = bookRegistry.state(for: book.identifier)
        let availability = book.defaultAcquisition?.availability
        let isDownloading = isLoading || currentRegistryState == .downloading
        return BookButtonMapper.map(
            registryState: currentRegistryState,
            availability: availability,
            isProcessingDownload: isDownloading
        )
    }

    var isFullSize: Bool {
        UIDevice.current.userInterfaceIdiom == .pad
    }

    var downloadProgress: Double {
        // `downloadCenter.downloadProgress(for:)` reads `downloadInfo`, which is
        // populated only for transfers the download center owns. The LCP `.lcpa`
        // content re-download runs on an out-of-band background session and
        // never appears there, so relying on it alone would render a
        // determinate bar pinned at 0% for the whole transfer — the "looks
        // broken" impression this cue exists to remove. `observedProgress`
        // carries the published samples for that case.
        //
        // Scoped to that case deliberately. `observedProgress` is a monotone
        // maximum reset only on the LCP rising edge, so merging it into every
        // download would let a cached cell that once saw 1.0 (this model is
        // cached with a 120s TTL) show a full bar for an unrelated later
        // re-download.
        let reported = downloadCenter.downloadProgress(for: book.identifier)
        guard isDownloadingLCPContent else { return reported }
        return max(reported, observedProgress)
    }
}
