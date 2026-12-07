import SwiftUI
import UIKit
import PalaceBookModel
import PalaceUtilities

struct BookDetailView: View {
    @Environment(\.dismiss) var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appContainer) private var appContainer

    private var coordinator: NavigationCoordinator? {
        appContainer.navigationCoordinatorHub.coordinator
    }

    typealias DisplayStrings = Strings.BookDetailView
    @State private var selectedBook: TPPBook?
    @State private var descriptionText = ""

    /// Use @StateObject to ensure the ViewModel survives view recreation.
    /// This prevents related books from disappearing after dismissing
    /// the preview fullScreenCover (which can cause SwiftUI to recreate the view).
    @StateObject var viewModel: BookDetailViewModel
    @State private var isExpanded: Bool = false
    @State private var descriptionHeight: CGFloat = 0
    private let collapsedDescriptionHeight: CGFloat = 150
    @State private var headerHeight: CGFloat = UIDevice.current.isIpad ? 300 : 225
    @State private var showCompactHeader: Bool = false
    /// Measured height of the collapsed header, which grows with the text size.
    @State private var collapsedHeaderHeight: CGFloat = 0
    @State private var lastOffset: CGFloat = 0
    @State private var imageScale: CGFloat = 1.0
    @State private var imageOpacity: CGFloat = 1.0
    @State private var titleOpacity: CGFloat = 1.0
    @State private var dragOffset: CGFloat = 0
    @State private var imageBottomPosition: CGFloat = 400
    @State private var lastBookIdentifier: String?
    @AccessibilityFocusState private var isTitleFocused: Bool
    @State private var initialLayoutComplete: Bool = false
    @State private var currentOrientation: UIDeviceOrientation = UIDevice.current.orientation
    /// `.onAppear` fires again on back-navigation while the ScrollView keeps its
    /// offset, so the collapsing header is reset only on the first appearance.
    @State private var hasAppeared: Bool = false

    private let scaleAnimation = Animation.linear(duration: 0.35)

    /// Seeded from the book's dominant color in `init` rather than from
    /// `onAppear`: `onAppear` runs after the first frame, so a view seeded with
    /// the system background painted one plain frame before the colored header.
    @State private var headerColor: Color

    private let maxHeaderHeight: CGFloat = 225
    private let minHeaderHeight: CGFloat = 80
    private let imageTopPadding: CGFloat = 80
    private let dampingFactor: CGFloat = 0.95

    init(book: TPPBook) {
        // Use _viewModel to initialize @StateObject with a parameter
        // This ensures SwiftUI only creates the ViewModel once per view identity
        _viewModel = StateObject(wrappedValue: BookDetailViewModel(book: book))
        _headerColor = State(initialValue: Color(book.dominantUIColor))
    }

    var body: some View {
        ZStack(alignment: .top) {
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    ZStack {
                        if viewModel.isFullSize {
                            VStack {
                                backgroundView
                                    .frame(height: headerHeight)
                                Spacer()
                            }
                        }

                        mainView
                            .padding(.bottom, 100)
                            .background(GeometryReader { proxy in
                                Color.clear
                                    .onChange(of: proxy.frame(in: .global).minY) { _, newValue in
                                        updateHeaderHeight(for: newValue)
                                    }
                            })
                    }
                }
                .ignoresSafeArea(.container, edges: [.top, .bottom])
                .onChange(of: viewModel.book.identifier) { _, newIdentifier in
                    if lastBookIdentifier != newIdentifier {
                        lastBookIdentifier = newIdentifier
                        resetSampleToolbar()
                        let newSummary = viewModel.book.summary ?? ""
                        if self.descriptionText != newSummary { self.descriptionText = newSummary }
                        proxy.scrollTo(0, anchor: .top)
                        // A genuinely new book scrolls back to the top, so the
                        // collapsing header must expand to match (see hasAppeared).
                        expandHeader()
                    } else {
                        let newSummary = viewModel.book.summary ?? self.descriptionText
                        if self.descriptionText != newSummary { self.descriptionText = newSummary }
                    }
                }
            }
            .onAppear {
                headerColor = Color(viewModel.book.dominantUIColor)
                lastBookIdentifier = viewModel.book.identifier

                if !hasAppeared {
                    hasAppeared = true
                    expandHeader()
                }

                viewModel.fetchRelatedBooks()
                Task { await viewModel.hydrateMetadataIfNeeded() }
                self.descriptionText = viewModel.book.summary ?? ""

                appContainer.accessibilityAnnouncer.notifyScreenTransition()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    isTitleFocused = true
                }
            }
            .onDisappear {
                viewModel.showHalfSheet = false
                viewModel.processingButtons.removeAll()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
                handleOrientationChange()
            }
            .onReceive(viewModel.book.dominantUIColorPublisher) { newColor in
                // Don't update while half sheet is showing to prevent unnecessary re-renders
                guard !viewModel.showHalfSheet else { return }

                accessibleWithAnimation(.easeInOut(duration: 0.2)) {
                    headerColor = Color(newColor)
                }
            }
            .onReceive(viewModel.registry.bookStatePublisher.receive(on: RunLoop.main)) { identifier, newState in
                guard identifier == viewModel.book.identifier else { return }

                // Only handle critical state changes that require navigation
                if newState == .unregistered {
                    if let coordinator = coordinator {
                        coordinator.pop()
                    } else {
                        dismiss()
                    }
                }
                // Ignore other state changes - they're handled by the ViewModel's publishers
            }
            .fullScreenCover(item: $selectedBook) { book in
                BookDetailView(book: book)
            }
            .sheet(isPresented: Binding(get: { viewModel.halfSheetIsPresented },
                                        set: { viewModel.showHalfSheet = $0 })) {
                HalfSheetView(viewModel: viewModel, backgroundColor: headerColor, coverImage: $viewModel.book.coverImage)
                    .onAppear {
                        viewModel.halfSheetDidAppear()
                    }
                    .onDisappear {
                        viewModel.isManagingHold = false
                        viewModel.processingButtons.removeAll()
                        viewModel.halfSheetDidDisappear()
                    }
            }
            .alert(item: $viewModel.confirmationAlert) { alert in
                if let secondaryTitle = alert.secondaryButtonTitle {
                    Alert(
                        title: Text(alert.title),
                        message: Text(alert.message),
                        primaryButton: .destructive(
                            Text(alert.buttonTitle ?? Strings.Generic.ok),
                            action: alert.primaryAction
                        ),
                        secondaryButton: .cancel(
                            Text(secondaryTitle),
                            action: alert.secondaryAction
                        )
                    )
                } else {
                    Alert(
                        title: Text(alert.title),
                        message: Text(alert.message),
                        dismissButton: .default(
                            Text(alert.buttonTitle ?? Strings.Generic.ok),
                            action: alert.primaryAction
                        )
                    )
                }
            }

            if !viewModel.isFullSize {
                backgroundView
                    .frame(height: Self.headerBackgroundHeight(
                        headerHeight: headerHeight,
                        collapsedHeaderHeight: collapsedHeaderHeight,
                        showsCollapsedHeader: showCompactHeader
                    ))
                    .accessibleAnimation(scaleAnimation, value: headerHeight)
                    .accessibleAnimation(scaleAnimation, value: showCompactHeader)

                imageView
                    .padding(.top, 50)
            }

            // The collapsed header repeats the title, author and buttons. It is
            // built only while shown: at zero opacity its text stayed in the UI
            // test element tree, where the accessibility audit read it as
            // invisible text over the header color.
            ZStack(alignment: .top) {
                if showCompactHeader {
                    compactHeaderContent
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { collapsedHeaderHeight = $0 }
                        .transition(.opacity)
                }
            }
            .accessibleAnimation(scaleAnimation, value: showCompactHeader)

            SamplePreviewBarView()
        }
        .offset(x: dragOffset)
        .accessibleAnimation(.interactiveSpring(), value: dragOffset)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button(action: {
                    if let coordinator = coordinator {
                        coordinator.pop()
                    } else {
                        dismiss()
                    }
                }, label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.left")
                            .font(.body.weight(.semibold))
                            .accessibilityHidden(true)
                        Text(Strings.Generic.back)
                            .palaceFont(.body)
                    }
                    .foregroundStyle(toolbarForeground)
                })
                .accessibilityLabel(Strings.Generic.goBack)
            }
            // Flag-gated Help entry point. Vanishes with the triage-bot
            // kill-switch via HelpEntryPointPolicy; monochrome per Palace chrome.
            ToolbarItem(placement: .navigationBarTrailing) {
                HelpButton(entryPoint: .bookDetail)
                    .foregroundStyle(toolbarForeground)
            }
        }
        .toolbarBackground(.hidden, for: .navigationBar)
        .modifier(BookStateModifier(viewModel: viewModel, showHalfSheet: $viewModel.showHalfSheet))
        .onDisappear { appContainer.samplePreviewManager.close() }
    }

    // MARK: - View Components

    private var toolbarForeground: Color {
        BookDetailHeaderStyle.foreground(on: headerColor, colorScheme, BookDetailHeaderStyle.toolbarOpacities)
    }

    private var collapsedHeaderForeground: Color {
        BookDetailHeaderStyle.foreground(on: headerColor, colorScheme, BookDetailHeaderStyle.collapsedHeaderOpacities)
    }

    private func dynamicTopPadding() -> CGFloat {
        let basePadding: CGFloat = 20
        let iPadPadding: CGFloat = 40
        let notchPadding: CGFloat = 60

        if UIDevice.current.userInterfaceIdiom == .pad {
            return iPadPadding
        } else {
            let topInset: CGFloat
            if let win = UIApplication.shared.mainKeyWindow {
                topInset = win.safeAreaInsets.top
            } else {
                topInset = 0
            }
            return topInset > 20 ? notchPadding : basePadding
        }
    }

    @ViewBuilder private var mainView: some View {
        if viewModel.isFullSize {
            fullView
        } else {
            compactView
        }
    }

    private var fullView: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 30) {
                HStack(alignment: .top, spacing: 25) {
                    imageView
                    titleView
                        .padding(.top, 20)
                }
                .padding(.top, 110)

                descriptionView
                informationView
                Spacer()
            }
            .padding(30)

            relatedBooksView
        }
    }

    private var compactView: some View {
        VStack(spacing: 10) {
            VStack {
                titleView
                    .opacity(titleOpacity)
                    .scaleEffect(max(0.8, titleOpacity))
                    .offset(y: (1 - titleOpacity) * -10)
                    .accessibleAnimation(scaleAnimation, value: titleOpacity)

                VStack(spacing: 20) {
                    descriptionView
                    informationView
                }
            }
            .padding(.horizontal, 30)

            relatedBooksView
                .padding(.top)

            Spacer(minLength: 50)
        }
        .padding(.top, imageBottomPosition + 10)
        .accessibleAnimation(scaleAnimation, value: imageBottomPosition)
    }

    private var imageView: some View {
        BookImageView(book: viewModel.book, height: 280 * imageScale)
            .accessibilityIdentifier(AccessibilityID.BookDetail.coverImage)
            .opacity(imageOpacity)
            .adaptiveShadow()
            .accessibleAnimation(scaleAnimation, value: imageScale)
            .accessibleAnimation(scaleAnimation, value: imageOpacity)
            .background(GeometryReader { _ in
                Color.clear
                    .onAppear { updateImageBottomPosition() }
                    .onChange(of: imageScale) { _, _ in updateImageBottomPosition() }
            })
    }

    private var titleView: some View {
        VStack(alignment: viewModel.isFullSize ? .leading : .center, spacing: 8) {
            Text(viewModel.book.title)
                .font(.title3)
                .lineLimit(nil)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, alignment: viewModel.isFullSize ? .leading : .center)
                .accessibilityIdentifier(AccessibilityID.BookDetail.title)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($isTitleFocused)

            if let authors = viewModel.book.authors, !authors.isEmpty {
                Text(authors)
                    .font(.subheadline)
                    .accessibilityIdentifier(AccessibilityID.BookDetail.author)
            }

            BookButtonsView(
                provider: viewModel,
                backgroundColor: viewModel.isFullSize ? headerColor : (colorScheme == .dark ? .black : .white)
            ) { type in
                handleButtonAction(type)
            }

            if !viewModel.book.isAudiobook && viewModel.book.hasAudiobookSample {
                audiobookAvailable
                    .padding(.top)
            }
        }
        .foregroundStyle(viewModel.isFullSize ? collapsedHeaderForeground : Color(UIColor.label))
        .accessibleAnimation(scaleAnimation, value: imageScale)
    }

    private var backgroundView: some View {
        ZStack(alignment: .top) {
            Color.primary
                .ignoresSafeArea()

            LinearGradient(
                gradient: Gradient(colors: [
                    headerColor.opacity(1.0),
                    headerColor.opacity(0.5)
                ]),
                startPoint: .bottom,
                endPoint: .top
            )
            .ignoresSafeArea()
        }
    }

    private var compactHeaderContent: some View {
        CollapsedBookHeaderLayout(
            title: viewModel.book.title,
            authors: viewModel.book.authors,
            foreground: collapsedHeaderForeground
        ) {
            BookButtonsView(provider: viewModel, backgroundColor: headerColor, size: .small) { type in
                handleButtonAction(type)
            }
        }
    }

    private var descriptionOverflows: Bool {
        Self.descriptionOverflows(contentHeight: descriptionHeight, collapsedHeight: collapsedDescriptionHeight)
    }

    @ViewBuilder private var descriptionView: some View {
        if !self.descriptionText.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                BookDetailSectionHeading(title: DisplayStrings.description)

                Divider()
                    .padding(.vertical)

                VStack {
                    HTMLTextView(htmlContent: self.descriptionText)
                        .lineLimit(nil)
                        .frame(maxWidth: .infinity)
                        .fixedSize(horizontal: false, vertical: true)
                        .background(GeometryReader { proxy in
                            Color.clear
                                .onAppear { descriptionHeight = proxy.size.height }
                                .onChange(of: proxy.size.height) { _, height in descriptionHeight = height }
                        })
                }
                .frame(maxHeight: isExpanded ? .infinity : collapsedDescriptionHeight, alignment: .top)
                .clipped()
                .mask(
                    VStack(spacing: 0) {
                        Color.white
                        LinearGradient(
                            stops: [
                                .init(color: .white,                location: 0.0),
                                .init(color: .white.opacity(0.85), location: 0.25),
                                .init(color: .white.opacity(0.45), location: 0.55),
                                .init(color: .white.opacity(0.10), location: 0.80),
                                .init(color: .clear,               location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: Self.descriptionFadeHeight(isExpanded: isExpanded, overflows: descriptionOverflows))
                    }
                )

                if descriptionOverflows {
                    Button(isExpanded ? DisplayStrings.less.capitalized : DisplayStrings.more.capitalized) {
                        withAnimation(UIAccessibility.isReduceMotionEnabled ? .none : .default) {
                            isExpanded.toggle()
                        }
                    }
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .padding(.bottom)
        }
    }

    @ViewBuilder private var relatedBooksView: some View {
        if viewModel.relatedBooksByLane.count > 0 {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(DisplayStrings.otherBooks.uppercased())
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)

                    Divider()
                        .padding(.vertical, 20)
                }
                .padding(.horizontal, 30)

                ForEach(viewModel.relatedBooksByLane.keys.sorted(), id: \.self) { laneTitle in
                    if laneTitle != viewModel.relatedBooksByLane.keys.sorted().first {
                        Divider()
                    }

                    if let lane = viewModel.relatedBooksByLane[laneTitle] {
                        VStack(alignment: .leading, spacing: 20) {
                            HStack {
                                Text(lane.title)
                                    .font(.headline)
                                    .accessibilityAddTraits(.isHeader)
                                Spacer()
                                if lane.subsectionURL != nil {
                                    Button {
                                        viewModel.showMoreBooksForLane(laneTitle: laneTitle)
                                    } label: {
                                        Text(DisplayStrings.more.capitalized)
                                            .foregroundStyle(.primary)
                                    }
                                }
                            }
                            .padding(.horizontal, 30)

                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(spacing: 12) {
                                    ForEach(lane.books.indices, id: \.self) { index in
                                        if let book = lane.books[safe: index] {
                                            Button(action: {
                                                viewModel.selectRelatedBook(book)
                                            }, label: {
                                                BookImageView(book: book, height: 160)
                                                    .padding()
                                                    .adaptiveShadow(radius: 5)
                                                    .transition(.opacity.combined(with: .scale))
                                            })
                                            .accessibilityLabel(bookAccessibilityLabel(for: book))
                                        } else {
                                            SkeletonCover(width: 100, height: 160)
                                        }
                                    }
                                }
                                .padding(.horizontal, 30)

                            }
                            .accessibilityElement(children: .contain)
                            .accessibilityLabel(lane.title)
                            .accessibilityValue(Strings.SearchAnnouncements.searchResultsListValue(bookCount: lane.books.count))
                            .accessibilityHint(Strings.Generic.horizontalLaneHint)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var audiobookAvailable: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            HStack(alignment: .center, spacing: 5) {
                audiobookIndicator
                    .padding(8)
                Text(Strings.BookDetailView.audiobookAvailable)
            }
            Divider()
        }
    }

    @State private var currentBookID: String?

    @ViewBuilder private var audiobookIndicator: some View {
        ImageProviders.MyBooksView.audiobookBadge
            .scaledToFit()
            .frame(width: 28, height: 28)
            .background(Circle().fill(Color.colorAudiobookBackground))
            .clipped()
            .accessibilityHidden(true)
    }

    @ViewBuilder private var informationView: some View {
        // ordered by patron decision-making priority Format/Audience/
        // Category/Language up top ("what is this?"), Narrators/Duration next
        // ("what's the listening experience like?" — audiobooks only),
        // publication metadata last. Empty fields are omitted entirely
        // (AC #5) so we don't ship rows like "PUBLISHED  —" anymore.
        let book = self.viewModel.book
        VStack(alignment: .leading, spacing: 5) {
            BookDetailSectionHeading(title: DisplayStrings.information)
            Divider()
                .padding(.vertical)

            infoRow(label: DisplayStrings.format.uppercased(),
                    value: book.format,
                    accessibilityID: AccessibilityID.BookDetail.formatLabel)

            infoRow(label: DisplayStrings.audience.uppercased(),
                    value: book.audience,
                    accessibilityID: AccessibilityID.BookDetail.audienceLabel)

            let categoryLabel = book.categoryStrings?.count == 1
                ? DisplayStrings.categories.uppercased()
                : DisplayStrings.category.uppercased()
            infoRow(label: categoryLabel,
                    value: book.categories,
                    accessibilityID: AccessibilityID.BookDetail.categoriesLabel)

            infoRow(label: DisplayStrings.language.uppercased(),
                    value: book.displayLanguage,
                    accessibilityID: AccessibilityID.BookDetail.languageLabel)

            if book.isAudiobook {
                infoRow(label: DisplayStrings.narrators.uppercased(),
                        value: book.narrators,
                        accessibilityID: AccessibilityID.BookDetail.narratorsLabel)
                infoRow(label: DisplayStrings.duration.uppercased(),
                        value: book.bookDuration.flatMap { formatDuration($0) },
                        accessibilityID: AccessibilityID.BookDetail.durationLabel)
            }

            infoRow(label: DisplayStrings.published.uppercased(),
                    value: book.published?.monthDayYearString,
                    accessibilityID: AccessibilityID.BookDetail.publishedLabel)

            // Positioned right after PUBLISHED per design.
            seriesRow(book: book)

            infoRow(label: DisplayStrings.publisher.uppercased(),
                    value: book.publisher,
                    accessibilityID: AccessibilityID.BookDetail.publisherLabel)
            infoRow(label: DisplayStrings.distributor.uppercased(),
                    value: book.distributor,
                    accessibilityID: AccessibilityID.BookDetail.distributorLabel)

            Spacer()
        }
    }

    // MARK: - Helper Functions

    /// Renders an INFORMATION row, but only when `value` is non-nil and non-empty
    /// (AC #5 — fields with no available data are omitted).
    @ViewBuilder
    private func infoRow(label: String, value: String?, accessibilityID: String) -> some View {
        if let value, !value.isEmpty {
            InfoRowLayout {
                infoLabel(label: label)
            } value: {
                infoValue(value: value)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(accessibilityID)
        }
    }

    @ViewBuilder private func infoLabel(label: String) -> some View {
        Text(label)
            .palaceFont(.caption, weight: .bold)
    }

    /// SERIES information row. Three states, decided purely by
    /// `BookDetailViewModel.seriesRowDisplay`:
    ///   - `.link` — series name + a series-search URL (other books in the
    ///     catalog): tapping the name opens the series lane for
    ///     `book.seriesURL` through `BookDetailViewModel.showSeriesLane()`.
    ///   - `.plainText` — series name known but NO series URL (no other books in
    ///     the catalog): the name is shown as static, non-tappable text
    ///     with no `.isLink` trait, so VoiceOver reads it as plain text (AC #4).
    ///   - `.hidden` — no series name: no row.
    @ViewBuilder
    private func seriesRow(book: TPPBook) -> some View {
        switch BookDetailViewModel.seriesRowDisplay(name: book.seriesName, url: book.seriesURL) {
        case .hidden:
            EmptyView()

        case let .link(seriesName, _):
            InfoRowLayout {
                infoLabel(label: DisplayStrings.series.uppercased())
            } value: {
                Button {
                    viewModel.showSeriesLane()
                } label: {
                    Text(seriesName)
                        .font(.subheadline)
                        .underline()
                        .lineLimit(nil)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(.primary)
                }
                .accessibilityIdentifier(AccessibilityID.BookDetail.seriesLink)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(DisplayStrings.series): \(seriesName)")
            .accessibilityAddTraits(.isLink)
            .accessibilityIdentifier(AccessibilityID.BookDetail.seriesLabel)

        case let .plainText(seriesName):
            InfoRowLayout {
                infoLabel(label: DisplayStrings.series.uppercased())
            } value: {
                // No button, no underline, and no `.isLink` trait below —
                // when the catalog has no other books in the series the name is
                // informational only.
                Text(seriesName)
                    .font(.subheadline)
                    .lineLimit(nil)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier(AccessibilityID.BookDetail.seriesPlainText)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(DisplayStrings.series): \(seriesName)")
            .accessibilityIdentifier(AccessibilityID.BookDetail.seriesLabel)
        }
    }

    @ViewBuilder private func infoValue(value: String) -> some View {
        if let url = Self.webURL(from: value) {
            Link(value, destination: url)
                .font(.subheadline)
                .underline()
                .lineLimit(nil)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text(value)
                .font(.subheadline)
                .lineLimit(nil)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func formatDuration(_ durationInSeconds: String) -> String {
        guard let totalSeconds = Double(durationInSeconds) else {
            return "Invalid input"
        }

        let hours = Int(totalSeconds / 3600)
        let minutes = Int((totalSeconds - Double(hours * 3600)) / 60)

        return String(format: "%d hours, %d minutes", hours, minutes)
    }

    private func bookAccessibilityLabel(for book: TPPBook) -> String {
        var components = [book.title]
        if book.isAudiobook {
            components.append(Strings.Generic.audiobook)
        }
        if let authors = book.authors, !authors.isEmpty {
            components.append(authors)
        }
        return components.joined(separator: ", ")
    }

    private func updateImageBottomPosition() {
        let imageHeight = max(280 * imageScale, 80)
        imageBottomPosition = imageTopPadding + imageHeight + 70
    }

    private func handleOrientationChange() {
        let newOrientation = UIDevice.current.orientation
        guard newOrientation.isValidInterfaceOrientation,
              newOrientation != currentOrientation else { return }

        currentOrientation = newOrientation
        viewModel.orientationChanged.toggle()

        accessibleWithAnimation(.easeInOut(duration: 0.3)) {
            headerHeight = viewModel.isFullSize ? 300 : 225
            imageScale = viewModel.isFullSize ? 1.0 : imageScale
            imageOpacity = viewModel.isFullSize ? 1.0 : imageOpacity
            titleOpacity = viewModel.isFullSize ? 1.0 : titleOpacity
            showCompactHeader = false
            lastOffset = 0
        }
    }

    private func resetSampleToolbar() {
        viewModel.showSampleToolbar = false
        appContainer.samplePreviewManager.close()
    }

    private func setupSampleToolbarIfNeeded() {
        let bookID = viewModel.book.identifier

        if !appContainer.samplePreviewManager.isShowingPreview(for: viewModel.book) || bookID != currentBookID {
            currentBookID = bookID
        }
    }

    /// Whether a button press opens content (reader / player) rather than
    /// acting on the half-sheet.
    ///
    /// On iPad (`isFullSize`, no half-sheet) Read and Listen must open
    /// content directly. The `.read` / `.listen` arm of `handleButtonAction` must
    /// mirror this; it is a separate value because a `case _ where` in the switch
    /// would defeat its exhaustiveness guard.
    static func opensContentDirectly(_ button: BookButtonType) -> Bool {
        switch button {
        case .read, .listen:
            return true
        case .retry, .cancel, .returning, .close,
             .sample, .audiobookSample, .readStreaming,
             .download, .get, .reserve, .remove, .return,
             .cancelHold, .manageHold:
            return false
        }
    }

    private func handleButtonAction(_ buttonType: BookButtonType) {
        let account = appContainer.accountsManager.currentUserAccount
        let needsAuth = account.needsAuth && !account.hasCredentials()

        // Exhaustive (no `default:`) — F-011 class-of-bug guard. Compiler
        // now flags this if BookButtonType gains a new case, so a button
        // can't be silently funneled into the half-sheet-toggle fallback.
        switch buttonType {
        case .sample, .audiobookSample:
            viewModel.handleAction(for: buttonType)

        case .download, .get:
            if needsAuth {
                // Present sign-in directly; don't show half sheet first
                viewModel.handleAction(for: buttonType)
            } else {
                viewModel.showHalfSheet = true
                viewModel.handleAction(for: buttonType)
            }

        case .reserve:
            if needsAuth {
                // Present sign-in directly for placing holds
                viewModel.handleAction(for: buttonType)
            } else {
                viewModel.showHalfSheet = true
                viewModel.handleAction(for: buttonType)
            }

        case .manageHold:
            viewModel.isManagingHold = true
            accessibleWithAnimation(.spring()) {
                viewModel.showHalfSheet.toggle()
            }

        case .readStreaming:
            // No half-sheet or sign-in detour; the button only appears
            // after a borrow, so the patron is already signed in.
            viewModel.handleAction(for: buttonType)

        case .return, .remove, .cancelHold:
            if needsAuth {
                // Present sign-in for return/cancel actions
                viewModel.handleAction(for: buttonType)
            } else if buttonType == .cancelHold {
                // Guard hold cancellations with a confirmation alert — the action
                // fires a server-side revoke with no other confirmation gate here.
                viewModel.confirmationAlert = AlertModel(
                    title: Strings.BookCell.removeHold,
                    message: String(format: Strings.BookCell.removeHoldMessage, viewModel.book.title),
                    buttonTitle: Strings.BookCell.removeHold,
                    primaryAction: { [weak viewModel] in
                        viewModel?.showHalfSheet = true
                        viewModel?.handleAction(for: .cancelHold)
                    },
                    secondaryButtonTitle: Strings.Generic.cancel,
                    secondaryAction: {}
                )
            } else {
                if buttonType == .return {
                    viewModel.bookState = .returning
                }
                accessibleWithAnimation(.spring()) {
                    viewModel.showHalfSheet = true
                }
                if buttonType != .return {
                    viewModel.handleAction(for: buttonType)
                }
            }

        case .read, .listen:
            // These open the content; they are not half-sheet-local.
            // Dispatch async, as HalfSheetview does, so any in-flight sheet
            // dismissal finishes before the reader is presented.
            viewModel.showHalfSheet = false
            DispatchQueue.main.async {
                viewModel.handleAction(for: buttonType)
            }

        case .retry, .cancel, .returning, .close:
            // Genuinely half-sheet-local: these act on the sheet itself.
            // Listed explicitly to preserve exhaustive matching.
            accessibleWithAnimation(.spring()) {
                viewModel.showHalfSheet.toggle()
            }
        }
    }

    /// Resets the collapsing header to fully expanded. Shared by the
    /// first-appearance path and the new-book path (both land the scroll at
    /// the top, so the header must match).
    private func expandHeader() {
        showCompactHeader = false
        headerHeight = viewModel.isFullSize ? 300 : 225
        imageScale = 1.0
        imageOpacity = 1.0
        titleOpacity = 1.0
        lastOffset = 0
    }

    private func updateHeaderHeight(for offset: CGFloat) {
        guard !viewModel.isFullSize else { return }

        let dampedOffset = offset * dampingFactor
        let newHeight = headerHeight + dampedOffset
        let adjustedHeight = max(minHeaderHeight, min(newHeight, maxHeaderHeight))
        let progress = (adjustedHeight - minHeaderHeight) / (maxHeaderHeight - minHeaderHeight)

        headerHeight = adjustedHeight
        imageScale = progress
        imageOpacity = progress
        titleOpacity = showCompactHeader ? 0 : progress

        let compactThreshold = minHeaderHeight + (maxHeaderHeight - minHeaderHeight) * 0.3
        let expandThreshold = minHeaderHeight + (maxHeaderHeight - minHeaderHeight) * 0.6

        if offset < lastOffset {
            if adjustedHeight <= compactThreshold && !showCompactHeader {
                showCompactHeader = true
            }
        } else if offset > lastOffset {
            if adjustedHeight >= expandThreshold && showCompactHeader {
                showCompactHeader = false
            }
        }

        lastOffset = offset
    }

    private var customBackButton: some View {
        VStack {
            HStack {
                Button(action: {
                    if let coordinator = coordinator {
                        coordinator.pop()
                    } else {
                        dismiss()
                    }
                }, label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.left")
                            .font(.body.weight(.semibold))
                        Text("Back")
                            .palaceFont(.body)
                    }
                    .foregroundStyle(toolbarForeground)
                })
                .padding(.leading, 8)
                .padding(.top, UIDevice.current.isIpad ? 8 : 0)

                Spacer()
            }

            Spacer()
        }
    }
}

private struct BookStateModifier: ViewModifier {
    @ObservedObject var viewModel: BookDetailViewModel
    @Binding var showHalfSheet: Bool
    @Environment(\.dismiss) var dismiss
    @Environment(\.appContainer) private var appContainer

    private var coordinator: NavigationCoordinator? {
        appContainer.navigationCoordinatorHub.coordinator
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: viewModel.bookState) { _, _ in
            }
    }
}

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
