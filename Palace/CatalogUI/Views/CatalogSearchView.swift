import SwiftUI
import Combine
import UIKit
import PalaceNetwork
import PalaceCatalog
import PalaceBookModel
import PalaceBookRegistry
import PalaceUtilities

// MARK: - Accessibility focus target
// After a search completes, VoiceOver focus must remain on the search
// field (WCAG 3.2.2 On Input) rather than drift into the results list.
private enum SearchAccessibilityFocus: Hashable {
    case searchField
}

// MARK: - Post-search accessibility gate
/// Pure decision for whether, when a search finishes, we should perform the
/// post-search VoiceOver work: re-assert focus on the search field and announce
/// the result count. Extracted so the gating logic is unit-testable without a
/// live VoiceOver session. The view owns the actual focus/announcement effects.
enum SearchAccessibilityFocusPolicy {
    static func shouldHandlePostSearchAccessibility(
        isLoading: Bool,
        query: String,
        isVoiceOverRunning: Bool
    ) -> Bool {
        !isLoading
            && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && isVoiceOverRunning
    }
}

// MARK: - SearchView
struct CatalogSearchView: View {
    @StateObject private var viewModel: CatalogSearchViewModel
    // The search field is a UIViewRepresentable (VerbatimTextField),
    // which does not participate in SwiftUI's focus system. The field drives
    // this flag both ways through its delegate.
    @State private var isSearchFieldFocused: Bool = false
    @AccessibilityFocusState private var accessibilityFocus: SearchAccessibilityFocus?
    /// The clear button lies over the end of the search field and grows with the text size.
    @ScaledMetric(relativeTo: .body) private var clearButtonWidth: CGFloat = 20
    let books: [TPPBook]
    let onBookSelected: (TPPBook) -> Void
    let downloadCenter: MyBooksDownloadCenter
    private let bookRegistry: TPPBookRegistryProvider

    init(
        repository: CatalogRepositoryProtocol,
        baseURL: @escaping () -> URL?,
        books: [TPPBook],
        onBookSelected: @escaping (TPPBook) -> Void,
        appContainer: AppContainer
    ) {
        self._viewModel = StateObject(wrappedValue: Self.makeViewModel(
            repository: repository,
            baseURL: baseURL,
            appContainer: appContainer
        ))
        self.books = books
        self.onBookSelected = onBookSelected
        self.downloadCenter = appContainer.downloadCenter
        self.bookRegistry = appContainer.bookRegistry
    }

    /// Search announces through the container's center, which screens tell
    /// about transitions, so its results wait for a transition to settle.
    static func makeViewModel(
        repository: CatalogRepositoryProtocol,
        baseURL: @escaping () -> URL?,
        appContainer: AppContainer
    ) -> CatalogSearchViewModel {
        CatalogSearchViewModel(
            repository: repository,
            baseURL: baseURL,
            announcements: appContainer.accessibilityAnnouncer,
            bookRegistry: appContainer.bookRegistry,
            bookCellModelCache: appContainer.bookCellModelCache
        )
    }

    /// Searches through `appContainer`'s catalog repository, so results share
    /// the feed cache of the catalog screens built from the same container.
    init(
        books: [TPPBook],
        onBookSelected: @escaping (TPPBook) -> Void,
        appContainer: AppContainer
    ) {
        self.init(
            repository: appContainer.catalogRepository,
            baseURL: { nil },
            books: books,
            onBookSelected: onBookSelected,
            appContainer: appContainer
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            searchBar

            if viewModel.formatEntries.count > 1 {
                formatFilterRow
            }

            resultsScrollView
        }
        .onAppear {
            viewModel.updateBooks(books)
            viewModel.loadFormatEntryPoints()
            // when returning from book detail, registry state may have
            // changed (cancel hold, return, etc.) while a throttled notification
            // was in flight or the view was off-screen. Force a full reconcile.
            viewModel.applyRegistryUpdates(changedIdentifier: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                isSearchFieldFocused = true
            }
        }
        .onChange(of: books) { _, newBooks in
            viewModel.updateBooks(newBooks)
        }
        .onReceive(registryChangePublisher) { changedId in
            viewModel.applyRegistryUpdates(changedIdentifier: changedId)
        }
        .onReceive(downloadProgressPublisher) { changedId in
            viewModel.applyRegistryUpdates(changedIdentifier: changedId)
        }
    }

    // MARK: - Publishers

    /// Identifier of each book whose registry state changes, unthrottled.
    var registryChanges: AnyPublisher<String, Never> {
        bookRegistry.bookStatePublisher
            .map { $0.0 }
            .eraseToAnyPublisher()
    }

    private var registryChangePublisher: AnyPublisher<String, Never> {
        // Emit the changed identifier so just the affected result row
        // refreshes.
        registryChanges
            .throttle(for: .milliseconds(350), scheduler: DispatchQueue.main, latest: true)
            .eraseToAnyPublisher()
    }

    private var downloadProgressPublisher: AnyPublisher<String, Never> {
        downloadCenter.downloadProgressPublisher
            .throttle(for: .milliseconds(350), scheduler: DispatchQueue.main, latest: true)
            .map { $0.0 }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }
}

// MARK: - Private Views
private extension CatalogSearchView {
    var resultsScrollView: some View {
        ScrollViewReader { proxy in
            resultsContent
                .scrollDismissesKeyboard(.immediately)
                .simultaneousGesture(
                    TapGesture().onEnded { isSearchFieldFocused = false }
                )
                .onChange(of: viewModel.searchId) { _, _ in
                    proxy.scrollTo("search-results-top", anchor: .top)
                }
                .onChange(of: viewModel.isLoading) { _, isLoading in
                    handlePostSearchAccessibility(isLoading: isLoading)
                }
        }
    }

    var resultsContent: some View {
        ScrollView {
            if viewModel.isLoading && viewModel.filteredBooks.isEmpty {
                // Initial search load: show a content-shaped skeleton list
                // (mirrors the result rows) instead of a blank screen + a lone
                // field spinner. Built on the unified Skeleton primitives.
                VStack(spacing: 0) {
                    ForEach(0..<8, id: \.self) { _ in
                        BookRowSkeletonView()
                    }
                }
                // Match `BookListView`'s insets (the loaded results container)
                // so rows don't shift horizontally when the search completes.
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
                .id("search-results-top")
            } else if viewModel.shouldShowNoResultsState {
                // BUG-003: When a completed search returns zero results, render
                // a visible empty state rather than a blank screen so the user
                // can distinguish "no matches" from a hung request.
                noResultsEmptyState
                    .id("search-results-top")
            } else {
                BookListView(
                    books: viewModel.filteredBooks,
                    isLoading: $viewModel.isLoading,
                    onSelect: onBookSelected,
                    onLoadMore: { @MainActor in await viewModel.loadNextPage() },
                    isLoadingMore: viewModel.isLoadingMore,
                    previewEnabled: false
                )
                .id("search-results-top")
            }
        }
        .accessibilityIdentifier(AccessibilityID.Search.resultsScrollView)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(NSLocalizedString("Search results list", comment: "VoiceOver label for search results area"))
        .accessibilityValue(Strings.SearchAnnouncements.searchResultsListValue(bookCount: viewModel.filteredBooks.count))
        .accessibilityHint(Strings.SearchAnnouncements.searchResultsListHint)
    }

    /// "No results" empty state shown when a completed search returns zero books.
    /// Visibility is governed by `viewModel.shouldShowNoResultsState`, which guards
    /// against the loading and "no query yet" cases — see BUG-003.
    var noResultsEmptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                // fixed-font-size: sizes a decorative SF Symbol glyph (accessibilityHidden below), not text, so Dynamic Type does not apply
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(Strings.SearchAnnouncements.noResultsTitle)
                .font(.headline)
                .multilineTextAlignment(.center)
            Text(Strings.SearchAnnouncements.noResultsBody)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.vertical, 48)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier(AccessibilityID.Search.noResultsView)
    }

    /// When a search finishes under VoiceOver, keep focus on the search
    /// field (so activating Search isn't an unexpected change of context) and
    /// announce the result count. The short delay lets the results list render
    /// first, so our focus assertion wins the race against SwiftUI's automatic
    /// relocation into the freshly-changed list.
    func handlePostSearchAccessibility(isLoading: Bool) {
        guard SearchAccessibilityFocusPolicy.shouldHandlePostSearchAccessibility(
            isLoading: isLoading,
            query: viewModel.searchQuery,
            isVoiceOverRunning: UIAccessibility.isVoiceOverRunning
        ) else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            // Re-assert focus on the search field. In the common case focus never
            // left the field, so this is a no-op (no redundant re-announcement);
            // if SwiftUI drifted focus into the results, this brings it back.
            accessibilityFocus = .searchField
            // Preserve the result-count announcement (no regression vs. prior behavior).
            let value = Strings.SearchAnnouncements.searchResultsListValue(bookCount: viewModel.filteredBooks.count)
            let listLabel = NSLocalizedString("Search results list", comment: "VoiceOver label for search results area")
            UIAccessibility.post(notification: .announcement, argument: "\(listLabel), \(value)")
        }
    }

    var formatFilterRow: some View {
        HStack {
            Picker(
                NSLocalizedString("Format", comment: "Format filter picker label"),
                selection: Binding(
                    get: { viewModel.selectedFormatIndex },
                    set: { viewModel.selectFormat(at: $0) }
                )
            ) {
                ForEach(viewModel.formatEntries.indices, id: \.self) { idx in
                    let entry = viewModel.formatEntries[idx]
                    Text(CatalogViewModel.localizedEntryPointTitle(href: entry.groupsFeedURL, serverTitle: entry.title)).tag(idx)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 44)
            .accessibilityIdentifier(AccessibilityID.Search.formatFilterRow)
        }
        .frame(maxWidth: 700)
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.horizontal, 12)
    }

    var searchBar: some View {
        ZStack {
            // A plain SwiftUI TextField cannot reach `smartQuotesType`,
            // so a typed ' arrived at the server as U+2019. Measured: adding
            // .autocorrectionDisabled() does NOT suppress it.
            VerbatimTextField(
                placeholder: NSLocalizedString("Search Catalog", comment: ""),
                text: Binding(
                    get: { viewModel.searchQuery },
                    set: { viewModel.updateSearchQuery($0) }
                ),
                isFocused: $isSearchFieldFocused,
                accessibilityIdentifier: AccessibilityID.Search.searchField,
                onSubmit: { isSearchFieldFocused = false }
            )
            .accessibilityFocused($accessibilityFocus, equals: .searchField)
            .padding(8)
            .padding(.trailing, 20 + clearButtonWidth)
            .background(Color.gray.opacity(0.2))
            .cornerRadius(10)
            .padding(.horizontal)

            HStack {
                Spacer()

                if viewModel.isLoading {
                    ProgressView()
                        .padding(.trailing, 8)
                } else if !viewModel.searchQuery.isEmpty {
                    Button(action: { viewModel.clearSearch() }, label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.gray)
                    })
                    .accessibilityLabel(Strings.Generic.clearSearch)
                    .padding(.trailing, 8)
                }
            }
            .padding(.horizontal)
        }
        .padding(.vertical, 8)
    }
}
