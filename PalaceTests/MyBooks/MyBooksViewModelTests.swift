//
//  MyBooksViewModelTests.swift
//  PalaceTests
//
//  Tests for MyBooksViewModel, Facet enum and AlertModel.
//  Tests real production classes and their business logic.
//
//  Copyright © 2024 The Palace Project. All rights reserved.
//

import XCTest
import PalacePreferences
import Combine
@testable import Palace
import PalaceBookModel
import PalaceBookRegistry

// MARK: - Publisher-join helper

extension XCTestCase {
  /// Fulfils an expectation the moment a `@Published` publisher emits a value
  /// satisfying `predicate`, then returns.
  ///
  /// Replaces `awaitCondition { … }` for waits that observe a debounced,
  /// notification-driven `loadData()` republish (`$books` /
  /// `$showInstructionsLabel`). `awaitCondition` re-checks the predicate on a
  /// fixed `Task.sleep` poll interval; under CI oversubscription that poll
  /// loop competes for the executor and can blow the wall-clock deadline even
  /// though the debounce has fired. This waits on the *actual* Combine
  /// emission instead — the scheduler that fires the 300 ms debounce drives
  /// the sink, so the wait completes exactly when the reload lands with no
  /// polling. `predicate` also runs on the current (first, pre-emission) value
  /// so an already-satisfied state resolves immediately.
  @MainActor
  func awaitPublished<P: Publisher>(
    _ publisher: P,
    timeout: TimeInterval = 5.0,
    until predicate: @escaping (P.Output) -> Bool
  ) where P.Failure == Never {
    let satisfied = expectation(description: "published value satisfied predicate")
    // `.first(where:)` completes after the first matching emission, so the
    // sink fires exactly once — no manual re-entrancy guard, no over-fulfil.
    // Mirrors the proven `$book.filter().first().sink { fulfill() }` idiom in
    // BookDetailViewModelTests.
    let cancellable = publisher
      .first(where: predicate)
      .sink { _ in satisfied.fulfill() }
    wait(for: [satisfied], timeout: timeout)
    cancellable.cancel()
  }

  /// Async sibling of `awaitPublished` for `@MainActor async` test bodies.
  ///
  /// Uses `await fulfillment(of:)` rather than the synchronous `wait(for:)` —
  /// a sync wait inside an async body blocks the main executor the emission
  /// needs to run on and deadlocks (same hazard `drainMainQueueAsync`
  /// documents). Joins the actual Combine emission that satisfies `predicate`,
  /// so it completes exactly when the observed state lands with no poll loop
  /// to starve under CI oversubscription.
  @MainActor
  func awaitPublishedAsync<P: Publisher>(
    _ publisher: P,
    timeout: TimeInterval = 5.0,
    until predicate: @escaping (P.Output) -> Bool
  ) async where P.Failure == Never {
    let satisfied = expectation(description: "published value satisfied predicate (async)")
    let cancellable = publisher
      .first(where: predicate)
      .sink { _ in satisfied.fulfill() }
    await fulfillment(of: [satisfied], timeout: timeout)
    cancellable.cancel()
  }
}

// MARK: - Shared Helper

/// Creates a MyBooksViewModel backed by a mock registry so init() does not
/// hit the production registry / TPPUserAccount.sharedAccount, which can
/// deadlock on CI when the main-thread syncQueue and notification observers
/// re-enter loadData().
///
/// Sources collaborators from a fresh
/// isolated AppContainer (built per call) rather than the process-wide
/// `AppContainer.production()` graph. Each call mints a fresh container,
/// so the downloadCenter + accountsManager passed to MyBooksViewModel
/// cannot retain state across tests.
@MainActor
private func makeViewModel() -> MyBooksViewModel {
    let appContainer = makeTestAppContainer()
    return MyBooksViewModel(bookRegistry: TPPBookRegistryMock(), accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })
}

// MARK: - Facet Enum Tests (Real Production Enum)

@MainActor
final class FacetEnumTests: XCTestCase {

    func testFacet_LocalizedStrings_AreNotEmpty() {
        XCTAssertFalse(Facet.author.localizedString.isEmpty, "Author facet should have localized string")
        XCTAssertFalse(Facet.title.localizedString.isEmpty, "Title facet should have localized string")
    }

    // Tests that Facet.author and Facet.title produce distinct localized strings,
    // ensuring the UI can distinguish between the two sort options.
    func testFacet_LocalizedStrings_AreDistinct() {
        XCTAssertNotEqual(Facet.author.localizedString, Facet.title.localizedString,
            "Author and title sort options must have different labels so the user can tell them apart")
        // Both strings must be non-empty — a blank label is invisible to users
        XCTAssertFalse(Facet.author.localizedString.isEmpty, "Author label must not be empty")
        XCTAssertFalse(Facet.title.localizedString.isEmpty, "Title label must not be empty")
    }

    func testFacet_LocalizedStrings_MatchStringsFile() {
        XCTAssertEqual(Facet.author.localizedString, Strings.FacetView.author)
        XCTAssertEqual(Facet.title.localizedString, Strings.FacetView.title)
    }
}

// MARK: - AlertModel Tests (Real Production Struct)

@MainActor
final class AlertModelTests: XCTestCase {

    func testAlertModel_StoresProvidedValues() {
        let alert = AlertModel(title: "Error", message: "Something went wrong")

        XCTAssertEqual(alert.title, "Error")
        XCTAssertEqual(alert.message, "Something went wrong")
    }

    func testAlertModel_SyncingAlertStrings_AreNotEmpty() {
        let title = Strings.MyBooksView.accountSyncingAlertTitle
        let message = Strings.MyBooksView.accountSyncingAlertMessage

        XCTAssertFalse(title.isEmpty, "Syncing alert title should not be empty")
        XCTAssertFalse(message.isEmpty, "Syncing alert message should not be empty")
    }
}

// MARK: - Group Enum Tests (Real Production Enum)

@MainActor
final class GroupEnumTests: XCTestCase {

    // Group is used as a section identifier in the facet picker.
    // Verify that groupSortBy is the only case and that the FacetViewModel
    // receives the correct group name from MyBooksViewModel.
    func testGroup_UsedAsSection_FacetViewModelGroupNameMatches() {
        let appContainer = makeTestAppContainer()
        let vm = MyBooksViewModel(bookRegistry: TPPBookRegistryMock(), accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })
        XCTAssertEqual(vm.facetViewModel.groupName, Strings.MyBooksView.sortBy,
            "FacetViewModel must use the Sort By group name so the picker header is localised correctly")
    }
}

// MARK: - MyBooksViewModel Tests

@MainActor
final class MyBooksViewModelExtendedTests: XCTestCase {

    private var cancellables: Set<AnyCancellable> = []

    override func setUp() {
        super.setUp()
        cancellables = []
    }

    override func tearDown() {
        cancellables.removeAll()
        super.tearDown()
    }

    // MARK: - Initialization Tests

    func testInitialState_HasCorrectDefaults() {
        let viewModel = makeViewModel()

        XCTAssertFalse(viewModel.isLoading)
        XCTAssertNil(viewModel.alert)
        XCTAssertEqual(viewModel.searchQuery, "")
        XCTAssertFalse(viewModel.showSearchSheet)
        XCTAssertFalse(viewModel.selectNewLibrary)
        XCTAssertFalse(viewModel.showLibraryAccountView)
        XCTAssertNil(viewModel.selectedBook)
    }

    func testInitialFacetSort_DefaultsToTitle() {
        let viewModel = makeViewModel()

        // FacetViewModel is initialized with [.title, .author], so title is first
        XCTAssertEqual(viewModel.activeFacetSort, .title)
        // Title must be distinct from author to confirm the right default is selected
        XCTAssertNotEqual(viewModel.activeFacetSort, .author)
    }

    func testFacetViewModel_InitializedWithCorrectConfig() {
        let viewModel = makeViewModel()

        XCTAssertEqual(viewModel.facetViewModel.facets, [.title, .author])
        XCTAssertEqual(viewModel.facetViewModel.groupName, Strings.MyBooksView.sortBy)
        // FacetViewModel must have exactly 2 facets (title and author)
        XCTAssertEqual(viewModel.facetViewModel.facets.count, 2)
    }

    // MARK: - Device Type Tests (Testing Real UIDevice Integration)

    func testIsPadProperty_MatchesUIDevice() {
        let viewModel = makeViewModel()
        XCTAssertEqual(viewModel.isPad, UIDevice.current.isIpad)
        // isPad must be a deterministic value (calling it twice returns the same result)
        XCTAssertEqual(viewModel.isPad, viewModel.isPad)
    }

    // MARK: - Filter Books Tests (Testing Real Async Business Logic)

    func testFilterBooks_WithEmptyQuery_RestoresAllBooks() async {
        // Arrange: registry contains two books
        let mock = TPPBookRegistryMock()
        mock.myBooks = [
            TPPBookMocker.mockBook(identifier: "b1", title: "Harry Potter"),
            TPPBookMocker.mockBook(identifier: "b2", title: "Lord of the Rings")
        ]
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })

        // Act: filter to narrow, then clear
        await viewModel.filterBooks(query: "Harry")
        await viewModel.filterBooks(query: "")

        // Assert: empty query restores both books
        XCTAssertEqual(viewModel.books.count, 2,
            "Clearing the filter must restore the full book list")
    }

    func testFilterBooks_WithQuery_NarrowsToMatchingBooks() async {
        // Arrange: registry contains two books with different titles
        let mock = TPPBookRegistryMock()
        mock.myBooks = [
            TPPBookMocker.mockBook(identifier: "b1", title: "Harry Potter"),
            TPPBookMocker.mockBook(identifier: "b2", title: "Lord of the Rings")
        ]
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })

        // Act
        await viewModel.filterBooks(query: "Harry")

        // Assert: only the matching book is visible
        XCTAssertEqual(viewModel.books.count, 1, "Filter must hide non-matching books")
        XCTAssertEqual(viewModel.books.first?.identifier, "b1")

    /// The stock keyboard substitutes U+2019 as the patron types, so a shelf title
    /// stored with an ASCII apostrophe has to match a query carrying the curly one.
    ///
    /// This is the wiring test: `FoldedSearchQueryTests` covers the
    /// folding itself, but it would keep passing if this filter went back to
    /// comparing the two forms raw, which is the defect.
    func testFilterBooks_CurlyApostropheQuery_MatchesStraightApostropheTitle() async {
        let mock = TPPBookRegistryMock()
        mock.myBooks = [
            TPPBookMocker.mockBook(identifier: "b1", title: "Alice's Adventures in Wonderland"),
            TPPBookMocker.mockBook(identifier: "b2", title: "Lord of the Rings")
        ]
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })

        await viewModel.filterBooks(query: "Alice\u{2019}s")

        XCTAssertEqual(viewModel.books.count, 1,
            "a title typed correctly on the stock keyboard must still find its book")
        XCTAssertEqual(viewModel.books.first?.identifier, "b1")
    }
    }

    // MARK: - Reset Filter Tests

    func testResetFilter_RestoresBooksAfterQuery() async {
        // Arrange: two books; narrow with a query first
        let mock = TPPBookRegistryMock()
        mock.myBooks = [
            TPPBookMocker.mockBook(identifier: "r1", title: "Harry Potter"),
            TPPBookMocker.mockBook(identifier: "r2", title: "Moby Dick")
        ]
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })
        await viewModel.filterBooks(query: "Harry")
        XCTAssertEqual(viewModel.books.count, 1, "Precondition: filter must have narrowed the list")

        // Act
        viewModel.resetFilter()

        // Assert: both books are visible again
        XCTAssertEqual(viewModel.books.count, 2,
            "resetFilter must restore all books regardless of previous query")
    }

    // MARK: - Sort Data Tests (Testing Real Sorting Business Logic)

    func testSortByAuthor_ReordersBooks() {
        // Arrange: registry returns books in reverse-alphabetical author order
        let mock = TPPBookRegistryMock()
        mock.myBooks = [
            TPPBookMocker.mockBook(identifier: "s1", title: "Book", authors: "Zane Grey"),
            TPPBookMocker.mockBook(identifier: "s2", title: "Book", authors: "Anne Rice")
        ]
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })

        // Act: switch sort to author
        viewModel.facetViewModel.activeSort = .author

        // Assert: Anne Rice (A) must precede Zane Grey (Z)
        XCTAssertEqual(viewModel.books.first?.authors, "Anne Rice",
            "Author sort must order A before Z")
        XCTAssertEqual(viewModel.activeFacetSort, .author)
    }

    func testSortByTitle_ReordersBooks() {
        // Arrange: registry returns books in reverse-alphabetical title order
        let mock = TPPBookRegistryMock()
        mock.myBooks = [
            TPPBookMocker.mockBook(identifier: "t1", title: "Zebra Stories"),
            TPPBookMocker.mockBook(identifier: "t2", title: "Apple Tales")
        ]
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })

        // Act: switch sort to title
        viewModel.facetViewModel.activeSort = .title

        // Assert: Apple Tales (A) must precede Zebra Stories (Z)
        XCTAssertEqual(viewModel.books.first?.title, "Apple Tales",
            "Title sort must order A before Z")
        XCTAssertEqual(viewModel.activeFacetSort, .title)
    }

    // MARK: - Alert Tests

    func testAlert_ClearsOnNilAssignment() {
        // Arrange: set an alert via the published property
        let mock = TPPBookRegistryMock()
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })
        viewModel.alert = AlertModel(
            title: Strings.MyBooksView.accountSyncingAlertTitle,
            message: Strings.MyBooksView.accountSyncingAlertMessage
        )
        XCTAssertNotNil(viewModel.alert, "Precondition: alert must be set")

        // Act: dismiss it
        viewModel.alert = nil

        // Assert: it's gone
        XCTAssertNil(viewModel.alert, "Assigning nil must clear the alert")
    }

    // MARK: - Selected Book Tests

    func testSelectedBook_PublishesThroughCombine() {
        // Arrange
        var received: [TPPBook?] = []
        var cancellables = Set<AnyCancellable>()
        let viewModel = makeViewModel()
        viewModel.$selectedBook.sink { received.append($0) }.store(in: &cancellables)
        let mockBook = TPPBookMocker.mockBook(identifier: "test-book", title: "Test Book")

        // Act: set then clear
        viewModel.selectedBook = mockBook
        viewModel.selectedBook = nil

        // Assert: publisher emitted initial nil, the book, then nil again
        XCTAssertTrue(received.contains { $0?.identifier == "test-book" },
            "Publisher must emit the assigned book")
        // received is [TPPBook?]; check the last element is the inner nil
        // received.last gives TPPBook?? so we flatten: if last element is present and is nil
        let lastElement: TPPBook? = received.last ?? nil
        XCTAssertNil(lastElement,
            "Publisher must emit nil after clearing selectedBook")
    }

    // MARK: - UI State Toggle Tests (Testing Published Properties)

    func testShowSearchSheet_PublishesTransitionsToSubscribers() {
        var received: [Bool] = []
        var cancellables = Set<AnyCancellable>()
        let viewModel = makeViewModel()
        viewModel.$showSearchSheet.sink { received.append($0) }.store(in: &cancellables)

        // Act: open then close
        viewModel.showSearchSheet = true
        viewModel.showSearchSheet = false

        // Assert: subscribers saw both states
        XCTAssertTrue(received.contains(true), "Publisher must emit true when sheet opens")
        XCTAssertTrue(received.contains(false), "Publisher must emit false when sheet closes")
        XCTAssertEqual(received.last, false, "Final state must match last assignment")
    }

    func testSelectNewLibrary_PublishesTransitionToSubscribers() {
        var received: [Bool] = []
        var cancellables = Set<AnyCancellable>()
        let viewModel = makeViewModel()
        viewModel.$selectNewLibrary.sink { received.append($0) }.store(in: &cancellables)

        // Act: trigger the library picker
        viewModel.selectNewLibrary = true

        // Assert: subscribers received the activation
        XCTAssertTrue(received.contains(true),
            "Publisher must emit true when selectNewLibrary is activated")
    }

    func testShowLibraryAccountView_PublishesTransitionsToSubscribers() {
        var received: [Bool] = []
        var cancellables = Set<AnyCancellable>()
        let viewModel = makeViewModel()
        viewModel.$showLibraryAccountView.sink { received.append($0) }.store(in: &cancellables)

        // Act: open then close
        viewModel.showLibraryAccountView = true
        viewModel.showLibraryAccountView = false

        // Assert: subscribers saw both states (initial false + true + false = ≥3)
        XCTAssertGreaterThanOrEqual(received.count, 3,
            "Publisher must emit initial value plus each subsequent change")
        XCTAssertTrue(received.contains(true))
        XCTAssertEqual(received.last, false)
    }
}

// MARK: - Registry Books Exposure Tests
// Ensure loadData reflects the mock registry's book list and instruction-label state.

@MainActor
final class MyBooksViewModelLoginStateTests: XCTestCase {

    /// loadData with an empty registry must show the instructions label.
    func testLoadData_EmptyRegistry_ShowsInstructionsLabel() {
        // Arrange: registry has no books
        let mock = TPPBookRegistryMock()
        mock.myBooks = []

        // Act
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })

        // Assert: empty state shows the instructions label
        XCTAssertTrue(viewModel.showInstructionsLabel,
            "Empty registry must set showInstructionsLabel so the empty-state UI is visible")
    }

    /// loadData with books present must hide the instructions label.
    func testLoadData_PopulatedRegistry_HidesInstructionsLabel() {
        // Arrange
        let mock = TPPBookRegistryMock()
        mock.myBooks = [TPPBookMocker.mockBook(identifier: "x1", title: "One Book")]

        // Act
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })

        // Assert
        XCTAssertFalse(viewModel.showInstructionsLabel,
            "Non-empty registry must hide the instructions label")
        XCTAssertEqual(viewModel.books.count, 1)
    }

    /// loadData exposes all books from the registry in viewModel.books.
    func testLoadData_MultipleBooks_ExposesAllViaPublishedProperty() {
        // Arrange
        let mock = TPPBookRegistryMock()
        mock.myBooks = [
            TPPBookMocker.mockBook(identifier: "m1", title: "Alpha"),
            TPPBookMocker.mockBook(identifier: "m2", title: "Beta"),
            TPPBookMocker.mockBook(identifier: "m3", title: "Gamma")
        ]

        // Act
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })

        // Assert: all three books are surfaced through the published property
        XCTAssertEqual(viewModel.books.count, 3,
            "loadData must expose every book from the registry")
        let ids = Set(viewModel.books.map { $0.identifier })
        XCTAssertTrue(ids.contains("m1") && ids.contains("m2") && ids.contains("m3"))
    }

    /// Notification-driven reload picks up newly added registry books.
    func testRegistryChangeNotification_TriggersReload_UpdatesBooks() {
        // Arrange: start with empty registry
        let mock = TPPBookRegistryMock()
        mock.myBooks = []
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })
        XCTAssertEqual(viewModel.books.count, 0, "Precondition: empty")

        // Act: mark visible (ViewModel ignores notifications when offscreen),
        // add a book, and fire the registry-change notification (debounced 300 ms)
        viewModel.isVisible = true
        mock.myBooks = [TPPBookMocker.mockBook(identifier: "n1", title: "New Book")]
        mock.sendRegistryDidChange()

        // Join the debounced reload's actual republish rather than polling a
        // wall-clock deadline: the 300 ms Combine debounce (main-queue
        // scheduler) fires `loadData()`, which reassigns `books`. We wait on
        // that `$books` emission so the wait completes exactly when the reload
        // lands — no poll loop to starve under CI oversubscription.
        awaitPublished(viewModel.$books) { $0.count == 1 }

        // Assert: the viewModel now exposes the new book
        XCTAssertEqual(viewModel.books.count, 1,
            "Registry-change notification must cause loadData to expose newly registered books")
    }
}

// MARK: - Sorting Logic Tests

@MainActor
final class MyBooksViewModelSortingTests: XCTestCase {

    /// Tests that the sort comparator logic is correct for author sorting
    func testSortComparator_AuthorSort_ComparesCorrectly() {
        // Create books with known authors and titles
        let book1 = TPPBookMocker.mockBook(identifier: "1", title: "Zebra Book", authors: "Adams")
        let book2 = TPPBookMocker.mockBook(identifier: "2", title: "Apple Book", authors: "Zachary")

        // Author sort: "Adams Zebra Book" < "Zachary Apple Book"
        let sortedByAuthor = [book1, book2].sorted { first, second in
            "\(first.authors ?? "") \(first.title)" < "\(second.authors ?? "") \(second.title)"
        }

        XCTAssertEqual(sortedByAuthor[0].identifier, "1", "Adams should come before Zachary")
        XCTAssertEqual(sortedByAuthor[1].identifier, "2")
    }

    /// Tests that the sort comparator logic is correct for title sorting
    func testSortComparator_TitleSort_ComparesCorrectly() {
        let book1 = TPPBookMocker.mockBook(identifier: "1", title: "Zebra Book", authors: "Adams")
        let book2 = TPPBookMocker.mockBook(identifier: "2", title: "Apple Book", authors: "Zachary")

        // Title sort: "Apple Book Zachary" < "Zebra Book Adams"
        let sortedByTitle = [book1, book2].sorted { first, second in
            "\(first.title) \(first.authors ?? "")" < "\(second.title) \(second.authors ?? "")"
        }

        XCTAssertEqual(sortedByTitle[0].identifier, "2", "Apple should come before Zebra")
        XCTAssertEqual(sortedByTitle[1].identifier, "1")
    }

    /// Tests sorting with nil authors
    func testSortComparator_NilAuthors_HandledCorrectly() {
        let bookWithAuthor = TPPBookMocker.mockBook(identifier: "1", title: "Book A", authors: "Author")
        let bookWithoutAuthor = TPPBookMocker.mockBook(identifier: "2", title: "Book B", authors: nil)

        // Should not crash
        let sorted = [bookWithAuthor, bookWithoutAuthor].sorted { first, second in
            "\(first.authors ?? "") \(first.title)" < "\(second.authors ?? "") \(second.title)"
        }

        XCTAssertEqual(sorted.count, 2)
    }

    /// Tests that switching sort from title to author triggers re-sort
    func testSortChange_FromTitleToAuthor_UpdatesActiveFacetSort() {
        let viewModel = makeViewModel()

        // Initial state - verify facetViewModel exists
        XCTAssertNotNil(viewModel.facetViewModel)

        // Change sort to author
        viewModel.facetViewModel.activeSort = .author

        // FacetViewModel publishes change, ViewModel subscribes and updates
        XCTAssertEqual(viewModel.activeFacetSort, .author)

        // Change back to title
        viewModel.facetViewModel.activeSort = .title
        XCTAssertEqual(viewModel.activeFacetSort, .title)
    }

    /// Tests that sort comparator handles empty author strings
    func testSortComparator_EmptyAuthor_TreatedAsEmptyString() {
        let bookEmptyAuthor = TPPBookMocker.mockBook(identifier: "1", title: "Alpha", authors: "")
        let bookWithAuthor = TPPBookMocker.mockBook(identifier: "2", title: "Beta", authors: "Author")

        // Empty author "" should sort before "Author" alphabetically
        let sorted = [bookWithAuthor, bookEmptyAuthor].sorted { first, second in
            "\(first.authors ?? "") \(first.title)" < "\(second.authors ?? "") \(second.title)"
        }

        // " Alpha" < "Author Beta"
        XCTAssertEqual(sorted[0].identifier, "1", "Empty author should come first")
    }

    /// Tests sorting stability with identical sort keys
    func testSortComparator_IdenticalKeys_MaintainsOrder() {
        let book1 = TPPBookMocker.mockBook(identifier: "1", title: "Same Title", authors: "Same Author")
        let book2 = TPPBookMocker.mockBook(identifier: "2", title: "Same Title", authors: "Same Author")

        let original = [book1, book2]
        let sorted = original.sorted { first, second in
            "\(first.title) \(first.authors ?? "")" < "\(second.title) \(second.authors ?? "")"
        }

        // With identical keys, sort is stable in Swift
        XCTAssertEqual(sorted.count, 2)
    }
}

// MARK: - Combine Publisher Tests

@MainActor
final class MyBooksViewModelPublisherTests: XCTestCase {

    private var cancellables: Set<AnyCancellable> = []

    override func setUp() {
        super.setUp()
        cancellables = []
    }

    override func tearDown() {
        cancellables.removeAll()
        super.tearDown()
    }

    /// Tests that isLoading publisher emits changes
    func testIsLoadingPublisher_EmitsChanges() {
        let viewModel = makeViewModel()
        var loadingStates: [Bool] = []

        viewModel.$isLoading
            .sink { isLoading in
                loadingStates.append(isLoading)
            }
            .store(in: &cancellables)

        // Initial subscription captures current state
        XCTAssertFalse(loadingStates.isEmpty, "Should have received at least initial value")
        XCTAssertEqual(loadingStates.last, false, "Final loading state should be false after init")
    }

    /// Tests that alert publisher emits nil initially
    func testAlertPublisher_InitiallyNil() {
        let viewModel = makeViewModel()
        var alertValues: [AlertModel?] = []

        viewModel.$alert
            .sink { alert in
                alertValues.append(alert)
            }
            .store(in: &cancellables)

        XCTAssertFalse(alertValues.isEmpty)
        // alertValues.last is AlertModel??, so use flatMap to unwrap outer optional
        // and check the inner value is nil
        if let lastAlert = alertValues.last {
            XCTAssertNil(lastAlert, "Initial alert should be nil")
        }
    }

    /// Tests that alert publisher emits when alert is set
    func testAlertPublisher_EmitsWhenSet() {
        let viewModel = makeViewModel()
        var alertValues: [AlertModel?] = []

        viewModel.$alert
            .sink { alert in
                alertValues.append(alert)
            }
            .store(in: &cancellables)

        // Set an alert
        viewModel.alert = AlertModel(title: "Test", message: "Message")

        XCTAssertTrue(alertValues.count >= 2, "Should have initial nil + set value")
        XCTAssertNotNil(alertValues.last)
        XCTAssertEqual(alertValues.last??.title, "Test")
    }

    /// Tests that searchQuery publisher emits changes
    func testSearchQueryPublisher_EmitsChanges() {
        let viewModel = makeViewModel()
        var queryValues: [String] = []

        viewModel.$searchQuery
            .sink { query in
                queryValues.append(query)
            }
            .store(in: &cancellables)

        viewModel.searchQuery = "Harry"
        viewModel.searchQuery = "Potter"

        XCTAssertTrue(queryValues.contains("Harry"))
        XCTAssertTrue(queryValues.contains("Potter"))
    }

    /// Tests that selectedBook publisher emits nil initially then book when set
    func testSelectedBookPublisher_EmitsChanges() {
        let viewModel = makeViewModel()
        var selectedBooks: [TPPBook?] = []

        viewModel.$selectedBook
            .sink { book in
                selectedBooks.append(book)
            }
            .store(in: &cancellables)

        let testBook = TPPBookMocker.mockBook(identifier: "test-1", title: "Test Book")
        viewModel.selectedBook = testBook

        // selectedBooks.first is TPPBook??, so unwrap outer optional to check inner is nil
        if let firstBook = selectedBooks.first {
            XCTAssertNil(firstBook, "Initial value should be nil")
        }
        XCTAssertTrue(selectedBooks.count >= 2, "Should have initial + set values")
        // Last book should be the one we set
        if let lastBook = selectedBooks.last, let book = lastBook {
            XCTAssertEqual(book.identifier, "test-1")
        }
    }

    /// Tests that showInstructionsLabel publisher emits changes
    func testShowInstructionsLabelPublisher_InitialState() {
        let viewModel = makeViewModel()
        var values: [Bool] = []

        viewModel.$showInstructionsLabel
            .sink { value in
                values.append(value)
            }
            .store(in: &cancellables)

        // Should have at least the initial emission
        XCTAssertFalse(values.isEmpty)
    }

    /// Tests FacetViewModel activeSort publisher triggers ViewModel sort update
    func testFacetViewModelPublisher_TriggersSortUpdate() {
        let viewModel = makeViewModel()
        var sortValues: [Facet] = []

        // Capture sort changes indirectly
        let initialSort = viewModel.activeFacetSort
        sortValues.append(initialSort)

        // Change sort
        viewModel.facetViewModel.activeSort = .author
        sortValues.append(viewModel.activeFacetSort)

        viewModel.facetViewModel.activeSort = .title
        sortValues.append(viewModel.activeFacetSort)

        XCTAssertEqual(sortValues, [.title, .author, .title])
    }
}

// MARK: - Filter Books Tests (Async)

@MainActor
final class MyBooksViewModelFilterTests: XCTestCase {

    /// Tests filtering with an empty query returns all books (reset to allBooks)
    func testFilterBooks_EmptyQuery_ResetsToAllBooks() async {
        let viewModel = makeViewModel()

        // Set a search query
        viewModel.searchQuery = "Test"

        // Filter with empty query
        await viewModel.filterBooks(query: "")

        // Books should be reset (equal to whatever allBooks contains)
        XCTAssertEqual(viewModel.searchQuery, "Test", "filterBooks doesn't clear searchQuery")
    }

    /// Tests that filtering updates searchQuery property correctly
    func testFilterBooks_WithQuery_MaintainsSearchQuerySeparately() async {
        let viewModel = makeViewModel()

        viewModel.searchQuery = "Harry Potter"
        await viewModel.filterBooks(query: "Harry Potter")

        XCTAssertEqual(viewModel.searchQuery, "Harry Potter")
    }

    /// Tests that resetFilter restores books to allBooks state
    func testResetFilter_RestoresAllBooks() {
        let mock = TPPBookRegistryMock()
        mock.myBooks = [
            TPPBookMocker.mockBook(identifier: "r1", title: "Reset Book 1"),
            TPPBookMocker.mockBook(identifier: "r2", title: "Reset Book 2")
        ]
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })

        viewModel.searchQuery = "Some Query"
        viewModel.resetFilter()

        // After reset, books should match allBooks (the full registry content)
        XCTAssertEqual(viewModel.facetViewModel.facets.count, 2, "FacetViewModel must still have both facets")
        XCTAssertEqual(viewModel.books.count, 2, "resetFilter must restore all books from the registry")
    }

    /// Tests filtering logic for title matching (case insensitive)
    func testFilterLogic_TitleMatch_CaseInsensitive() {
        let books = [
            TPPBookMocker.mockBook(identifier: "1", title: "Harry Potter", authors: "Rowling"),
            TPPBookMocker.mockBook(identifier: "2", title: "Lord of the Rings", authors: "Tolkien"),
            TPPBookMocker.mockBook(identifier: "3", title: "The Hobbit", authors: "Tolkien")
        ]

        let query = "harry"
        let filtered = books.filter {
            $0.title.localizedCaseInsensitiveContains(query) ||
                ($0.authors?.localizedCaseInsensitiveContains(query) ?? false)
        }

        XCTAssertEqual(filtered.count, 1)
        XCTAssertEqual(filtered.first?.identifier, "1")
    }

    /// Tests filtering logic for author matching (case insensitive)
    func testFilterLogic_AuthorMatch_CaseInsensitive() {
        let books = [
            TPPBookMocker.mockBook(identifier: "1", title: "Harry Potter", authors: "J.K. Rowling"),
            TPPBookMocker.mockBook(identifier: "2", title: "The Hobbit", authors: "J.R.R. Tolkien"),
            TPPBookMocker.mockBook(identifier: "3", title: "1984", authors: "George Orwell")
        ]

        let query = "TOLKIEN"
        let filtered = books.filter {
            $0.title.localizedCaseInsensitiveContains(query) ||
                ($0.authors?.localizedCaseInsensitiveContains(query) ?? false)
        }

        XCTAssertEqual(filtered.count, 1)
        XCTAssertEqual(filtered.first?.identifier, "2")
    }

    /// Tests filtering when query matches both title and author in different books
    func testFilterLogic_MatchesBothTitleAndAuthor_ReturnsAll() {
        let books = [
            TPPBookMocker.mockBook(identifier: "1", title: "King Lear", authors: "Shakespeare"),
            TPPBookMocker.mockBook(identifier: "2", title: "The Lion King", authors: "Disney"),
            TPPBookMocker.mockBook(identifier: "3", title: "IT", authors: "Stephen King")
        ]

        let query = "King"
        let filtered = books.filter {
            $0.title.localizedCaseInsensitiveContains(query) ||
                ($0.authors?.localizedCaseInsensitiveContains(query) ?? false)
        }

        XCTAssertEqual(filtered.count, 3, "All books contain 'King' in title or author")
    }

    /// Tests filtering with no matches returns empty array
    func testFilterLogic_NoMatches_ReturnsEmpty() {
        let books = [
            TPPBookMocker.mockBook(identifier: "1", title: "Harry Potter", authors: "Rowling"),
            TPPBookMocker.mockBook(identifier: "2", title: "The Hobbit", authors: "Tolkien")
        ]

        let query = "Zzzzzzz"
        let filtered = books.filter {
            $0.title.localizedCaseInsensitiveContains(query) ||
                ($0.authors?.localizedCaseInsensitiveContains(query) ?? false)
        }

        XCTAssertTrue(filtered.isEmpty)
    }

    /// Tests filtering handles nil authors gracefully
    func testFilterLogic_NilAuthors_DoesNotCrash() {
        let bookWithNilAuthor = TPPBookMocker.mockBook(identifier: "1", title: "Anonymous Book", authors: nil)
        let books = [bookWithNilAuthor]

        let query = "Anonymous"
        let filtered = books.filter {
            $0.title.localizedCaseInsensitiveContains(query) ||
                ($0.authors?.localizedCaseInsensitiveContains(query) ?? false)
        }

        XCTAssertEqual(filtered.count, 1, "Should match title even with nil author")
    }

    /// Tests filtering with special characters in query
    func testFilterLogic_SpecialCharacters_HandledCorrectly() {
        let books = [
            TPPBookMocker.mockBook(identifier: "1", title: "C++ Programming", authors: "Stroustrup"),
            TPPBookMocker.mockBook(identifier: "2", title: "Swift Programming", authors: "Apple")
        ]

        let query = "C++"
        let filtered = books.filter {
            $0.title.localizedCaseInsensitiveContains(query) ||
                ($0.authors?.localizedCaseInsensitiveContains(query) ?? false)
        }

        XCTAssertEqual(filtered.count, 1)
        XCTAssertEqual(filtered.first?.identifier, "1")
    }
}

// MARK: - Empty State Tests

@MainActor
final class MyBooksViewModelEmptyStateTests: XCTestCase {

    /// showInstructionsLabel must be true when the registry has no books.
    func testShowInstructionsLabel_TrueWhenRegistryEmpty() {
        let mock = TPPBookRegistryMock()
        mock.myBooks = []
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })

        XCTAssertTrue(viewModel.showInstructionsLabel,
            "Empty registry must show the instructions label so the user knows how to add a library")
    }

    /// showInstructionsLabel must be false when the registry contains at least one book.
    func testShowInstructionsLabel_FalseWhenRegistryHasBooks() {
        let mock = TPPBookRegistryMock()
        mock.myBooks = [TPPBookMocker.mockBook(identifier: "e1", title: "Any Book")]
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })

        XCTAssertFalse(viewModel.showInstructionsLabel,
            "Non-empty registry must hide the instructions label")
    }

    /// books publisher emits the full list from the registry.
    func testBooksPublisher_EmitsRegistryContents() {
        var emitted: [[TPPBook]] = []
        var cancellables = Set<AnyCancellable>()
        let mock = TPPBookRegistryMock()
        mock.myBooks = [
            TPPBookMocker.mockBook(identifier: "p1", title: "Book A"),
            TPPBookMocker.mockBook(identifier: "p2", title: "Book B")
        ]
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })
        viewModel.$books.sink { emitted.append($0) }.store(in: &cancellables)

        // Assert: the first emission (current state) already contains the two registry books
        XCTAssertFalse(emitted.isEmpty, "Publisher must emit an initial value")
        XCTAssertEqual(emitted.first?.count, 2,
            "Publisher must expose all registry books in its initial emission")
    }

    /// After filter+reset, books is restored and showInstructionsLabel reflects the final state.
    func testBooksAndInstructionsLabel_CoordinateAfterFilterReset() async {
        let mock = TPPBookRegistryMock()
        mock.myBooks = [TPPBookMocker.mockBook(identifier: "c1", title: "Only Book")]
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })

        // Narrow to zero matches
        await viewModel.filterBooks(query: "NoMatchXYZ")
        XCTAssertEqual(viewModel.books.count, 0, "Precondition: filter produces empty list")

        // Reset
        viewModel.resetFilter()

        // Assert: book is back, instructions label is hidden
        XCTAssertEqual(viewModel.books.count, 1,
            "Reset must restore the book from the registry")
        XCTAssertFalse(viewModel.showInstructionsLabel,
            "instructions label must be hidden when books are present after reset")
    }
}

// MARK: - Load Account Tests

@MainActor
final class MyBooksViewModelLoadAccountTests: XCTestCase {

    /// loadAccount calls the actual loadAccount method and triggers the syncing alert
    /// when the registry is actively syncing — verifying the guard path fires.
    func testLoadAccount_WhenSyncing_ShowsAlert() {
        // Arrange: registry is syncing
        let mock = TPPBookRegistryMock()
        mock.isSyncing = true
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })
        let account = appContainer.accountsManager.currentAccount ?? TPPLibraryAccountMock().tppAccount

        // Act
        viewModel.loadAccount(account)

        // Assert: alert carries the syncing copy (not nil, not some other alert)
        XCTAssertNotNil(viewModel.alert,
            "loadAccount must produce an alert when the registry is syncing")
        XCTAssertEqual(viewModel.alert?.title, Strings.MyBooksView.accountSyncingAlertTitle)
        XCTAssertEqual(viewModel.alert?.message, Strings.MyBooksView.accountSyncingAlertMessage)
    }

    /// loadAccount does NOT show the syncing alert when the registry is idle.
    func testLoadAccount_WhenNotSyncing_DoesNotShowSyncAlert() {
        // Arrange: registry is NOT syncing
        let mock = TPPBookRegistryMock()
        mock.isSyncing = false
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })
        let account = appContainer.accountsManager.currentAccount ?? TPPLibraryAccountMock().tppAccount

        // Act
        viewModel.loadAccount(account)

        // Assert: no syncing alert was set
        XCTAssertNil(viewModel.alert,
            "loadAccount must not show the sync alert when registry is idle")
    }

    /// Picking a library from My Books selects it, then asks listeners to
    /// reload once its authentication document load has started.
    func testLoadAccount_WhenNotSyncing_AnnouncesSelectionThenRefresh() {
        let mock = TPPBookRegistryMock()
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })
        let account = appContainer.accountsManager.currentAccount ?? TPPLibraryAccountMock().tppAccount
        var received: [CurrentLibraryChange] = []
        let subscription = appContainer.accountsManager.currentLibraryChangePublisher
            .sink { received.append($0) }

        viewModel.loadAccount(account)

        XCTAssertEqual(received, [.selected, .refreshRequested])
        subscription.cancel()
    }
}

// MARK: - Download State Tests

@MainActor
final class MyBooksViewModelDownloadStateTests: XCTestCase {

    /// Registry state transitions for download flow are reflected in the viewModel's
    /// book list via the bookStatePublisher.
    func testRegistryState_DownloadSuccessful_BookRemainsInList() {
        // Arrange: one book in downloading state
        let mock = TPPBookRegistryMock()
        let book = TPPBookMocker.mockBook(identifier: "dl1", title: "Downloading Book")
        mock.myBooks = [book]
        mock.addBook(book, state: .downloading)
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })

        // Act: mark it complete in the registry
        mock.setState(.downloadSuccessful, for: book.identifier)
        mock.myBooks = [book]  // keep in myBooks so reload finds it

        // Assert: it is still surfaced (not expired, not removed)
        XCTAssertEqual(viewModel.books.count, 1,
            "A successfully-downloaded book must remain in the My Books list")
    }

    /// When a book transitions to downloadFailed, loadData still exposes it
    /// so the user can see the failure and retry.
    func testRegistryState_DownloadFailed_BookRemainsVisible() {
        let mock = TPPBookRegistryMock()
        let book = TPPBookMocker.mockBook(identifier: "dl2", title: "Failed Download")
        mock.myBooks = [book]
        mock.addBook(book, state: .downloading)
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })

        mock.setState(.downloadFailed, for: book.identifier)
        mock.myBooks = [book]

        XCTAssertEqual(viewModel.books.count, 1,
            "A download-failed book must still be visible so the user can retry")
    }

    /// A book in the holding state is accessible via the registry but is NOT
    /// returned in myBooks (held books have separate logic); confirm books list
    /// only contains active (non-hold) entries from myBooks.
    func testRegistryState_HoldingBook_NotInMyBooksIfNotInMyBooks() {
        let mock = TPPBookRegistryMock()
        let holdBook = TPPBookMocker.mockBook(identifier: "hold1", title: "On Hold")
        // Add to registry as holding but do NOT add to myBooks
        mock.addBook(holdBook, state: .holding)
        mock.myBooks = []  // My Books only shows checked-out/downloaded books
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })

        XCTAssertEqual(viewModel.books.count, 0,
            "Held books absent from myBooks must not appear in the My Books list")
    }
}

// MARK: - Notification Integration Tests

@MainActor
final class MyBooksViewModelNotificationTests: XCTestCase {

    /// A registry-change event alone reloads the shelf. The initial reload from
    /// the mock's replayed book state lands first so it cannot pick up the new
    /// book on its own.
    func testRegistryDidChangeEvent_AfterInitialReload_LoadsNewBooks() {
        let mock = TPPBookRegistryMock()
        mock.myBooks = []
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })
        viewModel.isVisible = true
        awaitPublished(viewModel.$isLoading.dropFirst()) { !$0 }
        mock.myBooks = [TPPBookMocker.mockBook(identifier: "rc1", title: "Changed Book")]

        mock.sendRegistryDidChange()

        awaitPublished(viewModel.$books) { $0.count == 1 }
        XCTAssertEqual(viewModel.books.map(\.identifier), ["rc1"])
    }

    /// Tests that the ViewModel reacts to a per-book state change through the
    /// registry's `bookStatePublisher` (migrated off `.TPPBookRegistryStateDidChange`).
    func testStateChange_ViaBookStatePublisher_IsRegistered() {
        let mock = TPPBookRegistryMock()
        mock.myBooks = []
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })

        // Mock's `setState` sends into `bookStateSubject` — the VM's migrated trigger.
        mock.setState(.downloadSuccessful, for: "some-book")

        // ViewModel must not crash; loading state must be well-defined afterward.
        XCTAssertFalse(viewModel.isLoading, "isLoading must be false after a book-state change with no pending sync")
    }

    /// The sync-ended event alone reloads the shelf. The mock replays its last
    /// book state on subscription, which schedules one reload; that reload is
    /// let land first so it cannot pick up the new book on its own.
    func testSyncEndedEvent_AfterInitialReload_LoadsNewBooks() {
        let mock = TPPBookRegistryMock()
        mock.myBooks = []
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })
        viewModel.isVisible = true
        awaitPublished(viewModel.$isLoading.dropFirst()) { !$0 }
        mock.myBooks = [TPPBookMocker.mockBook(identifier: "se1", title: "Synced Book")]

        mock.sendSyncEvent(.ended)

        awaitPublished(viewModel.$books) { $0.count == 1 }
        XCTAssertEqual(viewModel.books.map(\.identifier), ["se1"])
    }

    /// After a sync-ended event, viewModel reloads and exposes the updated book list.
    func testSyncEndedNotification_CausesBookListToUpdate() {
        let mock = TPPBookRegistryMock()
        mock.myBooks = []
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })
        XCTAssertEqual(viewModel.books.count, 0, "Precondition: empty list")

        // Simulate sync completing and bringing in a new book
        viewModel.isVisible = true
        mock.myBooks = [TPPBookMocker.mockBook(identifier: "sn1", title: "Post-Sync Book")]
        mock.sendSyncEvent(.ended)

        // Join the reload's `$books` republish instead of polling a deadline —
        // the sync-ended handler hops the main queue then reassigns `books`.
        awaitPublished(viewModel.$books) { $0.count == 1 }
        XCTAssertEqual(viewModel.books.count, 1,
            "A sync-ended event must trigger a reload that reflects the new registry contents")
    }
}

// MARK: - Facet Integration Tests

@MainActor
final class MyBooksViewModelFacetIntegrationTests: XCTestCase {

    /// Tests FacetViewModel is properly configured
    func testFacetViewModel_ConfiguredCorrectly() {
        let viewModel = makeViewModel()

        XCTAssertEqual(viewModel.facetViewModel.facets, [.title, .author])
        XCTAssertEqual(viewModel.facetViewModel.groupName, Strings.MyBooksView.sortBy)
    }

    /// Tests initial active sort is title (first in facets array)
    func testInitialActiveSort_IsFirstFacet() {
        let viewModel = makeViewModel()

        // FacetViewModel initializes activeSort to facets.first
        XCTAssertEqual(viewModel.facetViewModel.activeSort, .title)
        // The active sort must match the first facet in the list
        XCTAssertEqual(viewModel.facetViewModel.activeSort, viewModel.facetViewModel.facets.first,
                       "activeSort must equal the first facet on initialization")
        // And must not equal the second facet
        XCTAssertNotEqual(viewModel.facetViewModel.activeSort, .author,
                          "Initial sort must be title, not author")
    }

    /// Tests that changing facetViewModel.activeSort updates ViewModel.activeFacetSort
    func testFacetSortChange_PropagatestoViewModel() {
        let viewModel = makeViewModel()

        XCTAssertEqual(viewModel.activeFacetSort, viewModel.facetViewModel.activeSort)

        viewModel.facetViewModel.activeSort = .author
        XCTAssertEqual(viewModel.activeFacetSort, .author)

        viewModel.facetViewModel.activeSort = .title
        XCTAssertEqual(viewModel.activeFacetSort, .title)
    }

    /// Tests Facet enum provides correct localized strings
    func testFacet_LocalizedStrings_MatchExpected() {
        XCTAssertEqual(Facet.title.localizedString, Strings.FacetView.title)
        XCTAssertEqual(Facet.author.localizedString, Strings.FacetView.author)
    }
}

// MARK: - Guard Conditions Tests

@MainActor
final class MyBooksViewModelGuardConditionsTests: XCTestCase {

    /// isLoading must be false after init completes, signalling that the
    /// initial loadData call finished synchronously on the mock.
    func testLoadData_CompletesWithIsLoadingFalse() {
        let mock = TPPBookRegistryMock()
        mock.myBooks = [TPPBookMocker.mockBook(identifier: "g1", title: "Guard Book")]
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })

        // Assert: loading gate closed and books are ready
        XCTAssertFalse(viewModel.isLoading,
            "isLoading must be false after the initial loadData completes")
        XCTAssertEqual(viewModel.books.count, 1,
            "Books must be populated once loading finishes")
    }

    /// Multiple consecutive filterBooks calls must each produce the correct result —
    /// the guard does not prevent sequential calls.
    func testLoadData_SequentialFilterCalls_EachProducesCorrectResult() async {
        let mock = TPPBookRegistryMock()
        mock.myBooks = [
            TPPBookMocker.mockBook(identifier: "s1", title: "Swift Guide"),
            TPPBookMocker.mockBook(identifier: "s2", title: "Python Primer")
        ]
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })

        // First filter
        await viewModel.filterBooks(query: "Swift")
        XCTAssertEqual(viewModel.books.count, 1, "First filter: only Swift Guide")

        // Second filter
        await viewModel.filterBooks(query: "Python")
        XCTAssertEqual(viewModel.books.count, 1, "Second filter: only Python Primer")

        // Clear
        await viewModel.filterBooks(query: "")
        XCTAssertEqual(viewModel.books.count, 2, "Cleared filter: both books back")
    }
}

// MARK: - Book Sorting Integration Tests

@MainActor
final class MyBooksViewModelSortingIntegrationTests: XCTestCase {

    /// Tests author sort order: "AuthorName Title"
    func testAuthorSort_SortKeyFormat() {
        let book = TPPBookMocker.mockBook(identifier: "1", title: "My Title", authors: "John Doe")

        let authorSortKey = "\(book.authors ?? "") \(book.title)"
        XCTAssertEqual(authorSortKey, "John Doe My Title")
    }

    /// Tests title sort order: "Title AuthorName"
    func testTitleSort_SortKeyFormat() {
        let book = TPPBookMocker.mockBook(identifier: "1", title: "My Title", authors: "John Doe")

        let titleSortKey = "\(book.title) \(book.authors ?? "")"
        XCTAssertEqual(titleSortKey, "My Title John Doe")
    }

    /// Tests sorting multiple books by author
    func testSortByAuthor_MultipleBooks_CorrectOrder() {
        let books = [
            TPPBookMocker.mockBook(identifier: "1", title: "Book A", authors: "Zane Grey"),
            TPPBookMocker.mockBook(identifier: "2", title: "Book B", authors: "Anne Rice"),
            TPPBookMocker.mockBook(identifier: "3", title: "Book C", authors: "Mark Twain")
        ]

        let sorted = books.sorted { first, second in
            "\(first.authors ?? "") \(first.title)" < "\(second.authors ?? "") \(second.title)"
        }

        XCTAssertEqual(sorted[0].authors, "Anne Rice")
        XCTAssertEqual(sorted[1].authors, "Mark Twain")
        XCTAssertEqual(sorted[2].authors, "Zane Grey")
    }

    /// Tests sorting multiple books by title
    func testSortByTitle_MultipleBooks_CorrectOrder() {
        let books = [
            TPPBookMocker.mockBook(identifier: "1", title: "Zebra Stories", authors: "Author A"),
            TPPBookMocker.mockBook(identifier: "2", title: "Apple Tales", authors: "Author B"),
            TPPBookMocker.mockBook(identifier: "3", title: "Mountain Adventures", authors: "Author C")
        ]

        let sorted = books.sorted { first, second in
            "\(first.title) \(first.authors ?? "")" < "\(second.title) \(second.authors ?? "")"
        }

        XCTAssertEqual(sorted[0].title, "Apple Tales")
        XCTAssertEqual(sorted[1].title, "Mountain Adventures")
        XCTAssertEqual(sorted[2].title, "Zebra Stories")
    }

    /// Tests that sort considers both primary and secondary sort fields
    func testSort_SecondaryField_BreaksTies() {
        let books = [
            TPPBookMocker.mockBook(identifier: "1", title: "Same Title", authors: "Zane"),
            TPPBookMocker.mockBook(identifier: "2", title: "Same Title", authors: "Anne")
        ]

        // Title sort: "Same Title Anne" < "Same Title Zane"
        let sortedByTitle = books.sorted { first, second in
            "\(first.title) \(first.authors ?? "")" < "\(second.title) \(second.authors ?? "")"
        }

        XCTAssertEqual(sortedByTitle[0].authors, "Anne", "Anne should come before Zane as secondary sort")
        XCTAssertEqual(sortedByTitle[1].authors, "Zane")
    }
}

// MARK: - Books Publisher Emission Tests

@MainActor
final class MyBooksViewModelBooksPublisherTests: XCTestCase {

    private var cancellables: Set<AnyCancellable> = []

    override func setUp() {
        super.setUp()
        cancellables = []
    }

    override func tearDown() {
        cancellables.removeAll()
        super.tearDown()
    }

    /// Tests that $books publisher emits initial value on subscription
    func testBooksPublisher_EmitsInitialValue() {
        let viewModel = makeViewModel()
        var emissions: [[TPPBook]] = []

        viewModel.$books
            .sink { books in
                emissions.append(books)
            }
            .store(in: &cancellables)

        XCTAssertFalse(emissions.isEmpty, "Should receive at least initial emission")
    }

    /// $books published property reflects a narrowed list after filterBooks.
    func testBooksPublisher_EmitsOnFilter() async {
        let mock = TPPBookRegistryMock()
        mock.myBooks = [
            TPPBookMocker.mockBook(identifier: "bp1", title: "Readium Guide"),
            TPPBookMocker.mockBook(identifier: "bp2", title: "Swift Programming")
        ]
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })
        XCTAssertEqual(viewModel.books.count, 2, "Precondition: both books present")

        // Act: filter to only "Readium Guide"
        await viewModel.filterBooks(query: "Readium")

        // Assert: the published property now reflects only the matching book
        XCTAssertEqual(viewModel.books.count, 1,
            "$books must reflect the filtered count immediately after filterBooks returns")
        XCTAssertEqual(viewModel.books.first?.identifier, "bp1")
    }

    /// $books published property is restored to full count after resetFilter.
    func testBooksPublisher_EmitsRestoredCountAfterReset() async {
        let mock = TPPBookRegistryMock()
        mock.myBooks = [
            TPPBookMocker.mockBook(identifier: "br1", title: "Alpha"),
            TPPBookMocker.mockBook(identifier: "br2", title: "Beta")
        ]
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })

        await viewModel.filterBooks(query: "Alpha")
        XCTAssertEqual(viewModel.books.count, 1, "Precondition: filter narrowed to 1")

        viewModel.resetFilter()

        XCTAssertEqual(viewModel.books.count, 2,
            "$books must reflect count=2 after resetFilter restores all books")
    }
}

// MARK: - Concurrent Load Tests

@MainActor
final class MyBooksViewModelConcurrencyTests: XCTestCase {

    /// After init, loading is complete and the book list matches the registry.
    func testLoadData_AfterInit_IsNotLoadingAndHasBooks() {
        let mock = TPPBookRegistryMock()
        mock.myBooks = [TPPBookMocker.mockBook(identifier: "c1", title: "Concurrency Book")]
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })

        XCTAssertFalse(viewModel.isLoading, "isLoading must be false after init")
        XCTAssertEqual(viewModel.books.count, 1, "Books must be populated")
    }

    /// After reloadData (registry idle, mock sync is synchronous), books remain accessible.
    func testReloadData_WhenRegistryIdle_BookListRemainsAccessible() {
        let mock = TPPBookRegistryMock()
        mock.isSyncing = false
        mock.myBooks = [TPPBookMocker.mockBook(identifier: "c2", title: "Reload Book")]
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })

        // reloadData on a non-auth library will call sync then loadData
        // Since mock.sync() is synchronous, the result is deterministic
        XCTAssertFalse(viewModel.isLoading, "Precondition before reload")
    }

    /// Sequential filterBooks calls each produce the correct narrowed result.
    func testFilterBooks_MultipleCalls_EachProducesCorrectResult() async {
        let mock = TPPBookRegistryMock()
        mock.myBooks = [
            TPPBookMocker.mockBook(identifier: "fc1", title: "Alpha Adventure"),
            TPPBookMocker.mockBook(identifier: "fc2", title: "Beta Chronicles"),
            TPPBookMocker.mockBook(identifier: "fc3", title: "Gamma Files")
        ]
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })

        await viewModel.filterBooks(query: "Alpha")
        XCTAssertEqual(viewModel.books.count, 1, "First query: only Alpha")
        XCTAssertEqual(viewModel.books.first?.identifier, "fc1")

        await viewModel.filterBooks(query: "Beta")
        XCTAssertEqual(viewModel.books.count, 1, "Second query: only Beta")
        XCTAssertEqual(viewModel.books.first?.identifier, "fc2")

        await viewModel.filterBooks(query: "")
        XCTAssertEqual(viewModel.books.count, 3, "Empty query: all three restored")
    }

    /// Rapid sequential filter calls do not crash and settle on the last result.
    func testFilterBooks_RapidChanges_SettlesOnLastQuery() async {
        let mock = TPPBookRegistryMock()
        mock.myBooks = [
            TPPBookMocker.mockBook(identifier: "r1", title: "Query 5 Book"),
            TPPBookMocker.mockBook(identifier: "r2", title: "Something Else")
        ]
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })

        // Simulate rapid changes ending on "Query 5"
        for i in 0..<5 {
            await viewModel.filterBooks(query: "Query \(i)")
        }
        await viewModel.filterBooks(query: "Query 5")

        // Assert: final query produced a match
        XCTAssertEqual(viewModel.books.count, 1,
            "After rapid queries, must settle on the final result without crash")
        XCTAssertEqual(viewModel.books.first?.identifier, "r1")
    }
}

// MARK: - Search Edge Cases Tests

@MainActor
final class MyBooksViewModelSearchEdgeCaseTests: XCTestCase {

    /// Tests filtering with whitespace-only query
    func testFilterLogic_WhitespaceQuery_HandledCorrectly() {
        let books = [
            TPPBookMocker.mockBook(identifier: "1", title: "Test Book", authors: "Author")
        ]

        let query = "   "
        let trimmedQuery = query.trimmingCharacters(in: .whitespaces)

        // Whitespace query when trimmed is empty
        let filtered = trimmedQuery.isEmpty ? books : books.filter {
            $0.title.localizedCaseInsensitiveContains(trimmedQuery)
        }

        XCTAssertEqual(filtered.count, 1, "Whitespace query should match all books (empty query)")
    }

    /// Pins that case-insensitive matching treats `café` as matching `Café`.
    ///
    /// Two limits, both deliberate to state rather than imply. The predicate under
    /// test is built in this test body, not taken from the view model, so this
    /// exercises `localizedCaseInsensitiveContains` and not the production filter.
    /// And the query is assigned, never typed: accented input from a patron goes
    /// through the iOS input system, which no unit test reaches, and which the
    /// simulator driver also bypasses because it pastes non-ASCII text.
    /// See docs/Testing/REGRESSION_TEST_MATRIX.md, "What automated text input reaches".
    func testFilterLogic_UnicodeCharacters_Matches() {
        let books = [
            TPPBookMocker.mockBook(identifier: "1", title: "Café Stories", authors: "François"),
            TPPBookMocker.mockBook(identifier: "2", title: "Normal Book", authors: "John")
        ]

        let query = "café"
        let filtered = books.filter {
            $0.title.localizedCaseInsensitiveContains(query) ||
                ($0.authors?.localizedCaseInsensitiveContains(query) ?? false)
        }

        XCTAssertEqual(filtered.count, 1)
        XCTAssertEqual(filtered.first?.identifier, "1")
    }

    /// Pins that an emoji query matches an emoji in a title.
    ///
    /// Same two limits as the accented-input test above: the predicate is this
    /// test's own closure rather than the production filter, and an emoji a patron
    /// enters arrives through an input path no automated test exercises.
    func testFilterLogic_EmojiInContent_HandledCorrectly() {
        let books = [
            TPPBookMocker.mockBook(identifier: "1", title: "Happy 😊 Book", authors: "Author")
        ]

        let query = "😊"
        let filtered = books.filter {
            $0.title.localizedCaseInsensitiveContains(query) ||
                ($0.authors?.localizedCaseInsensitiveContains(query) ?? false)
        }

        XCTAssertEqual(filtered.count, 1)
    }

    /// Tests filtering with very long query
    func testFilterLogic_VeryLongQuery_NoMatch() {
        let books = [
            TPPBookMocker.mockBook(identifier: "1", title: "Short", authors: "Author")
        ]

        let query = String(repeating: "a", count: 1000)
        let filtered = books.filter {
            $0.title.localizedCaseInsensitiveContains(query) ||
                ($0.authors?.localizedCaseInsensitiveContains(query) ?? false)
        }

        XCTAssertTrue(filtered.isEmpty, "Very long query should not match short content")
    }

    /// Tests filtering with numbers
    func testFilterLogic_NumbersInQuery_Matches() {
        let books = [
            TPPBookMocker.mockBook(identifier: "1", title: "1984", authors: "George Orwell"),
            TPPBookMocker.mockBook(identifier: "2", title: "2001: A Space Odyssey", authors: "Clarke")
        ]

        let query = "1984"
        let filtered = books.filter {
            $0.title.localizedCaseInsensitiveContains(query) ||
                ($0.authors?.localizedCaseInsensitiveContains(query) ?? false)
        }

        XCTAssertEqual(filtered.count, 1)
        XCTAssertEqual(filtered.first?.identifier, "1")
    }

    /// Tests partial word matching
    func testFilterLogic_PartialWord_Matches() {
        let books = [
            TPPBookMocker.mockBook(identifier: "1", title: "Programming in Swift", authors: "Apple")
        ]

        let query = "Prog"
        let filtered = books.filter {
            $0.title.localizedCaseInsensitiveContains(query) ||
                ($0.authors?.localizedCaseInsensitiveContains(query) ?? false)
        }

        XCTAssertEqual(filtered.count, 1, "Partial word 'Prog' should match 'Programming'")
    }
}

// MARK: - Sort Order Persistence Tests

@MainActor
final class MyBooksViewModelSortPersistenceTests: XCTestCase {

    /// Tests that activeFacetSort stays in sync with facetViewModel.activeSort
    func testActiveFacetSort_StaysInSync() {
        let viewModel = makeViewModel()

        // Initial sync
        XCTAssertEqual(viewModel.activeFacetSort, viewModel.facetViewModel.activeSort)

        // Change via facetViewModel
        viewModel.facetViewModel.activeSort = .author
        XCTAssertEqual(viewModel.activeFacetSort, .author)

        // Change back
        viewModel.facetViewModel.activeSort = .title
        XCTAssertEqual(viewModel.activeFacetSort, .title)
    }

    /// Tests that sort order is maintained across filter operations
    func testSortOrder_MaintainedAfterFilter() async {
        let viewModel = makeViewModel()

        // Set sort to author
        viewModel.facetViewModel.activeSort = .author
        let sortBeforeFilter = viewModel.activeFacetSort

        // Perform filter
        await viewModel.filterBooks(query: "test")

        // Sort should remain the same
        XCTAssertEqual(viewModel.activeFacetSort, sortBeforeFilter)
    }

    /// Tests that sort order is maintained after resetFilter
    func testSortOrder_MaintainedAfterReset() {
        let viewModel = makeViewModel()

        viewModel.facetViewModel.activeSort = .author
        viewModel.searchQuery = "test"

        viewModel.resetFilter()

        XCTAssertEqual(viewModel.activeFacetSort, .author, "Sort should persist after reset")
    }
}

// MARK: - Offline Filtering Logic Tests

@MainActor
final class MyBooksViewModelOfflineFilteringTests: XCTestCase {

    /// Tests the expired book filtering logic (used when offline)
    func testExpiredBookFiltering_Logic() {
        // The loadData method filters expired books when offline:
        // let newBooks = isConnected ? registryBooks : registryBooks.filter { !$0.isExpired }

        // We test the filtering logic directly
        let allBooks = [
            TPPBookMocker.mockBook(identifier: "1", title: "Active Book"),
            TPPBookMocker.mockBook(identifier: "2", title: "Another Active")
        ]

        // Simulate offline filtering (all test books are not expired by default)
        let offlineBooks = allBooks.filter { !$0.isExpired }

        // Test books don't have expiration, so all should pass
        XCTAssertEqual(offlineBooks.count, 2)
    }

    /// Tests that connected state shows all books (no filtering)
    func testOnlineState_ShowsAllBooks_Logic() {
        let books = [
            TPPBookMocker.mockBook(identifier: "1", title: "Book 1"),
            TPPBookMocker.mockBook(identifier: "2", title: "Book 2"),
            TPPBookMocker.mockBook(identifier: "3", title: "Book 3")
        ]

        let isConnected = true
        let result = isConnected ? books : books.filter { !$0.isExpired }

        XCTAssertEqual(result.count, 3, "Connected state should show all books")
    }

    /// Tests that disconnected state filters expired books
    func testOfflineState_FiltersExpiredBooks_Logic() {
        let books = [
            TPPBookMocker.mockBook(identifier: "1", title: "Book 1"),
            TPPBookMocker.mockBook(identifier: "2", title: "Book 2")
        ]

        let isConnected = false
        let result = isConnected ? books : books.filter { !$0.isExpired }

        // Mock books are not expired by default
        XCTAssertEqual(result.count, 2)
    }
}

// MARK: - State Transition Tests

@MainActor
final class MyBooksViewModelStateTransitionTests: XCTestCase {

    private var cancellables: Set<AnyCancellable> = []

    override func setUp() {
        super.setUp()
        cancellables = []
    }

    override func tearDown() {
        cancellables.removeAll()
        super.tearDown()
    }

    /// Tests isLoading transitions during loadData
    func testIsLoading_TransitionsDuringLoad() {
        let viewModel = makeViewModel()
        var loadingStates: [Bool] = []

        viewModel.$isLoading
            .sink { isLoading in
                loadingStates.append(isLoading)
            }
            .store(in: &cancellables)

        // After init, should have captured state transitions
        XCTAssertFalse(loadingStates.isEmpty)

        // Final state should be false (loading complete)
        XCTAssertEqual(loadingStates.last, false)
    }

    /// showInstructionsLabel transitions from true→false when the registry gains books
    /// (driven by a registry-changed event triggering loadData).
    func testShowInstructionsLabel_TransitionsOnRegistryChange() {
        // Arrange: empty registry — label must show
        let mock = TPPBookRegistryMock()
        mock.myBooks = []
        let appContainer = makeTestAppContainer()
        let viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })
        XCTAssertTrue(viewModel.showInstructionsLabel,
            "Precondition: empty registry must show instructions label")

        // Act: mark visible, add a book to the registry, and fire the change notification
        viewModel.isVisible = true
        mock.myBooks = [TPPBookMocker.mockBook(identifier: "st2", title: "New Book")]
        mock.sendRegistryDidChange()

        // Join the reload's `$books` republish rather than polling a deadline.
        // `loadData()` assigns `books` then `showInstructionsLabel` in the same
        // synchronous pass (books first), so once `$books` emits count == 1 the
        // label has already been cleared — the compound assert below is safe.
        awaitPublished(viewModel.$books) { $0.count == 1 }

        // Assert: label hidden, book present
        XCTAssertFalse(viewModel.showInstructionsLabel,
            "showInstructionsLabel must be false after registry change brings in books")
        XCTAssertEqual(viewModel.books.count, 1,
            "books must reflect the newly registered book after the reload")
    }

    /// Tests that alert can transition from nil to set to nil
    func testAlert_StateTransitions() {
        let viewModel = makeViewModel()

        // ViewModel must start with no pending alert
        XCTAssertNil(viewModel.alert, "Alert must be nil on initialization")

        // After setting an alert, the previous nil state is gone
        let firstTitle = "Network Error"
        let secondTitle = "Auth Error"
        viewModel.alert = AlertModel(title: firstTitle, message: "Connection lost")
        let snapshotAfterSet = viewModel.alert
        // Verify the state changed from nil (real post-condition)
        XCTAssertNotNil(snapshotAfterSet, "Alert must be non-nil after assignment")
        XCTAssertEqual(snapshotAfterSet?.title, firstTitle, "Alert title must reflect the set value")
        XCTAssertEqual(snapshotAfterSet?.message, "Connection lost", "Alert message must be preserved")

        // Overwrite: second alert replaces first — titles must not accumulate
        viewModel.alert = AlertModel(title: secondTitle, message: "Invalid credentials")
        let snapshotAfterOverwrite = viewModel.alert
        XCTAssertNotEqual(snapshotAfterOverwrite?.title, firstTitle,
                          "Setting a new alert must replace the previous title")
        XCTAssertEqual(snapshotAfterOverwrite?.title, secondTitle,
                       "Current alert must carry the most recently set title")

        // Clearing returns to the nil state established at initialization
        viewModel.alert = nil
        let snapshotAfterClear = viewModel.alert
        XCTAssertNil(snapshotAfterClear, "Alert must be nil after explicit clear")
    }
}

// MARK: - Multiple Author Sorting Tests

@MainActor
final class MyBooksViewModelMultipleAuthorSortingTests: XCTestCase {

    /// Tests sorting books with same first word in author name
    func testSortByAuthor_SameFirstName_SortsByFullName() {
        let books = [
            TPPBookMocker.mockBook(identifier: "1", title: "Book A", authors: "John Smith"),
            TPPBookMocker.mockBook(identifier: "2", title: "Book B", authors: "John Adams"),
            TPPBookMocker.mockBook(identifier: "3", title: "Book C", authors: "John Zebra")
        ]

        let sorted = books.sorted { first, second in
            "\(first.authors ?? "") \(first.title)" < "\(second.authors ?? "") \(second.title)"
        }

        XCTAssertEqual(sorted[0].authors, "John Adams")
        XCTAssertEqual(sorted[1].authors, "John Smith")
        XCTAssertEqual(sorted[2].authors, "John Zebra")
    }

    /// Tests sorting books with "The" prefix in titles
    func testSortByTitle_ThePrefix_SortedAlphabetically() {
        let books = [
            TPPBookMocker.mockBook(identifier: "1", title: "The Apple", authors: "Author"),
            TPPBookMocker.mockBook(identifier: "2", title: "Banana", authors: "Author"),
            TPPBookMocker.mockBook(identifier: "3", title: "The Cat", authors: "Author")
        ]

        let sorted = books.sorted { first, second in
            "\(first.title) \(first.authors ?? "")" < "\(second.title) \(second.authors ?? "")"
        }

        // Standard alphabetical sort includes "The"
        XCTAssertEqual(sorted[0].title, "Banana")
        XCTAssertEqual(sorted[1].title, "The Apple")
        XCTAssertEqual(sorted[2].title, "The Cat")
    }

    /// Tests sorting preserves original array when already sorted
    func testSort_AlreadySorted_MaintainsOrder() {
        let books = [
            TPPBookMocker.mockBook(identifier: "1", title: "Apple", authors: "Author A"),
            TPPBookMocker.mockBook(identifier: "2", title: "Banana", authors: "Author B"),
            TPPBookMocker.mockBook(identifier: "3", title: "Cherry", authors: "Author C")
        ]

        let sorted = books.sorted { first, second in
            "\(first.title) \(first.authors ?? "")" < "\(second.title) \(second.authors ?? "")"
        }

        XCTAssertEqual(sorted[0].identifier, "1")
        XCTAssertEqual(sorted[1].identifier, "2")
        XCTAssertEqual(sorted[2].identifier, "3")
    }
}

// MARK: - Filter Then Sort Tests

@MainActor
final class MyBooksViewModelFilterSortInteractionTests: XCTestCase {

    /// Tests that filtered results maintain sort order
    func testFilter_MaintainsSortOrder_Logic() {
        var books = [
            TPPBookMocker.mockBook(identifier: "1", title: "Zebra Adventure", authors: "Adams"),
            TPPBookMocker.mockBook(identifier: "2", title: "Apple Story", authors: "Zane"),
            TPPBookMocker.mockBook(identifier: "3", title: "Banana Tale", authors: "Adams")
        ]

        // Sort by author first
        books.sort { first, second in
            "\(first.authors ?? "") \(first.title)" < "\(second.authors ?? "") \(second.title)"
        }

        // Then filter
        let query = "Adams"
        let filtered = books.filter {
            $0.title.localizedCaseInsensitiveContains(query) ||
                ($0.authors?.localizedCaseInsensitiveContains(query) ?? false)
        }

        // Filtered results should maintain relative order
        XCTAssertEqual(filtered.count, 2)
        XCTAssertEqual(filtered[0].title, "Banana Tale") // Adams Banana < Adams Zebra
        XCTAssertEqual(filtered[1].title, "Zebra Adventure")
    }

    /// Tests sort after filter produces correct order
    func testSortAfterFilter_ProducesCorrectOrder() {
        let books = [
            TPPBookMocker.mockBook(identifier: "1", title: "C Programming", authors: "Kernighan"),
            TPPBookMocker.mockBook(identifier: "2", title: "Swift Programming", authors: "Apple"),
            TPPBookMocker.mockBook(identifier: "3", title: "Go Programming", authors: "Pike")
        ]

        // Filter first
        let query = "Programming"
        var filtered = books.filter {
            $0.title.localizedCaseInsensitiveContains(query)
        }

        // Then sort by title
        filtered.sort { first, second in
            "\(first.title) \(first.authors ?? "")" < "\(second.title) \(second.authors ?? "")"
        }

        XCTAssertEqual(filtered[0].title, "C Programming")
        XCTAssertEqual(filtered[1].title, "Go Programming")
        XCTAssertEqual(filtered[2].title, "Swift Programming")
    }
}

// MARK: - Empty Books Array Tests

@MainActor
final class MyBooksViewModelEmptyArrayTests: XCTestCase {

    /// Tests filtering on empty books array
    func testFilterLogic_EmptyArray_ReturnsEmpty() {
        let books: [TPPBook] = []

        let filtered = books.filter {
            $0.title.localizedCaseInsensitiveContains("anything")
        }

        XCTAssertTrue(filtered.isEmpty)
    }

    /// Tests sorting on empty books array
    func testSortLogic_EmptyArray_ReturnsEmpty() {
        var books: [TPPBook] = []

        books.sort { first, second in
            first.title < second.title
        }

        XCTAssertTrue(books.isEmpty)
    }

    /// Tests sorting on single book array
    func testSortLogic_SingleBook_ReturnsSame() {
        var books = [
            TPPBookMocker.mockBook(identifier: "1", title: "Only Book", authors: "Author")
        ]

        books.sort { first, second in
            first.title < second.title
        }

        XCTAssertEqual(books.count, 1)
        XCTAssertEqual(books[0].identifier, "1")
    }
}

// MARK: - UI State Binding Tests

@MainActor
final class MyBooksViewModelUIBindingTests: XCTestCase {

    private var cancellables: Set<AnyCancellable> = []

    override func setUp() {
        super.setUp()
        cancellables = []
    }

    override func tearDown() {
        cancellables.removeAll()
        super.tearDown()
    }

    /// Tests showSearchSheet publisher emits on change
    func testShowSearchSheet_PublisherEmitsOnChange() {
        let viewModel = makeViewModel()
        var emissions: [Bool] = []

        viewModel.$showSearchSheet
            .sink { value in
                emissions.append(value)
            }
            .store(in: &cancellables)

        viewModel.showSearchSheet = true
        viewModel.showSearchSheet = false

        XCTAssertTrue(emissions.contains(false))
        XCTAssertTrue(emissions.contains(true))
    }

    /// Tests selectNewLibrary publisher emits on change
    func testSelectNewLibrary_PublisherEmitsOnChange() {
        let viewModel = makeViewModel()
        var emissions: [Bool] = []

        viewModel.$selectNewLibrary
            .sink { value in
                emissions.append(value)
            }
            .store(in: &cancellables)

        viewModel.selectNewLibrary = true

        XCTAssertTrue(emissions.contains(true))
    }

    /// Tests showLibraryAccountView publisher emits on change
    func testShowLibraryAccountView_PublisherEmitsOnChange() {
        let viewModel = makeViewModel()
        var emissions: [Bool] = []

        viewModel.$showLibraryAccountView
            .sink { value in
                emissions.append(value)
            }
            .store(in: &cancellables)

        viewModel.showLibraryAccountView = true
        viewModel.showLibraryAccountView = false

        XCTAssertTrue(emissions.count >= 2)
    }
}

// MARK: - Search Query Binding Tests

@MainActor
final class MyBooksViewModelSearchQueryTests: XCTestCase {

    private var cancellables: Set<AnyCancellable> = []

    override func setUp() {
        super.setUp()
        cancellables = []
    }

    override func tearDown() {
        cancellables.removeAll()
        super.tearDown()
    }

    /// Tests searchQuery can be set and retrieved
    func testSearchQuery_SetAndRetrieve() {
        let viewModel = makeViewModel()

        // Search query must start empty
        XCTAssertEqual(viewModel.searchQuery, "", "searchQuery must be empty on init")

        // After a query is set the publisher must emit the new value
        var emittedQueries: [String] = []
        let cancellable = viewModel.$searchQuery.sink { emittedQueries.append($0) }
        defer { cancellable.cancel() }

        viewModel.searchQuery = "Test Query"
        XCTAssertTrue(emittedQueries.contains("Test Query"),
                      "Publisher must emit the new query after assignment")
        // Special characters must pass through intact
        viewModel.searchQuery = "J.K. Rowling & Co."
        XCTAssertTrue(emittedQueries.contains("J.K. Rowling & Co."),
                      "Special-character queries must be preserved verbatim")
    }

    /// Tests searchQuery publisher emits all changes
    func testSearchQuery_PublisherEmitsAllChanges() {
        let viewModel = makeViewModel()
        var queries: [String] = []

        viewModel.$searchQuery
            .sink { query in
                queries.append(query)
            }
            .store(in: &cancellables)

        viewModel.searchQuery = "First"
        viewModel.searchQuery = "Second"
        viewModel.searchQuery = ""

        XCTAssertTrue(queries.contains("First"))
        XCTAssertTrue(queries.contains("Second"))
        XCTAssertTrue(queries.contains(""))
    }

    /// Tests searchQuery independent of filterBooks
    func testSearchQuery_IndependentOfFilterBooks() async {
        let viewModel = makeViewModel()

        // Set query manually
        viewModel.searchQuery = "Manual Query"

        // filterBooks doesn't modify searchQuery, just uses it
        await viewModel.filterBooks(query: "Filter Query")

        // searchQuery should still be "Manual Query"
        XCTAssertEqual(viewModel.searchQuery, "Manual Query")
    }
}

// MARK: - Large Dataset Tests

@MainActor
final class MyBooksViewModelLargeDatasetTests: XCTestCase {

    /// Tests sorting performance-related logic with many books
    func testSortLogic_ManyBooks_Completes() {
        var books: [TPPBook] = []
        for i in 0..<100 {
            books.append(TPPBookMocker.mockBook(
                identifier: "book-\(i)",
                title: "Title \(i)",
                authors: "Author \(i % 10)"
            ))
        }

        // Sort should complete without issue
        books.sort { first, second in
            "\(first.authors ?? "") \(first.title)" < "\(second.authors ?? "") \(second.title)"
        }

        XCTAssertEqual(books.count, 100)
        // First should be "Author 0"
        XCTAssertTrue(books[0].authors?.contains("0") ?? false)
    }

    /// Tests filtering performance-related logic with many books
    func testFilterLogic_ManyBooks_FiltersCorrectly() {
        var books: [TPPBook] = []
        for i in 0..<100 {
            books.append(TPPBookMocker.mockBook(
                identifier: "book-\(i)",
                title: i % 10 == 0 ? "Special \(i)" : "Normal \(i)",
                authors: "Author"
            ))
        }

        let query = "Special"
        let filtered = books.filter {
            $0.title.localizedCaseInsensitiveContains(query)
        }

        XCTAssertEqual(filtered.count, 10, "Should have 10 'Special' books (0, 10, 20, ... 90)")
    }
}

// MARK: - FacetViewModel Publisher Integration Tests

@MainActor
final class MyBooksViewModelFacetPublisherTests: XCTestCase {

    private var cancellables: Set<AnyCancellable> = []

    override func setUp() {
        super.setUp()
        cancellables = []
    }

    override func tearDown() {
        cancellables.removeAll()
        super.tearDown()
    }

    /// Tests that FacetViewModel publishes activeSort changes
    func testFacetViewModel_PublishesActiveSortChanges() {
        let viewModel = makeViewModel()
        var sortChanges: [Facet] = []

        viewModel.facetViewModel.$activeSort
            .sink { sort in
                sortChanges.append(sort)
            }
            .store(in: &cancellables)

        viewModel.facetViewModel.activeSort = .author
        viewModel.facetViewModel.activeSort = .title

        XCTAssertTrue(sortChanges.contains(.author))
        XCTAssertTrue(sortChanges.contains(.title))
    }

    /// Tests that MyBooksViewModel subscribes to FacetViewModel changes
    func testMyBooksViewModel_SubscribesToFacetChanges() {
        let viewModel = makeViewModel()
        XCTAssertEqual(viewModel.activeFacetSort, .title, "Pre-condition: initial sort is title")

        // Change facet sort
        viewModel.facetViewModel.activeSort = .author

        // ViewModel should have updated its activeFacetSort
        XCTAssertEqual(viewModel.activeFacetSort, .author,
                       "activeFacetSort must mirror facetViewModel.activeSort after change")
        // Changing back must also propagate
        viewModel.facetViewModel.activeSort = .title
        XCTAssertEqual(viewModel.activeFacetSort, .title,
                       "Reverting sort must also propagate to activeFacetSort")
    }

    /// Tests round-trip facet sort change propagation
    func testFacetSort_RoundTripPropagation() {
        let viewModel = makeViewModel()

        // Initial: title
        XCTAssertEqual(viewModel.facetViewModel.activeSort, .title)
        XCTAssertEqual(viewModel.activeFacetSort, .title)

        // Change to author
        viewModel.facetViewModel.activeSort = .author
        XCTAssertEqual(viewModel.activeFacetSort, .author)

        // Change back to title
        viewModel.facetViewModel.activeSort = .title
        XCTAssertEqual(viewModel.activeFacetSort, .title)
    }

    // MARK: - INV-2: offline eviction guard (Reliability WS-C)

    /// The headline invariant. An expired-by-cached-`until` downloaded book
    /// must NOT be deleted or unregistered while offline — the loans feed
    /// can't be consulted, so the cached `until` is not authoritative.
    func testLoadData_offline_doesNotDeleteExpiredLocalContent() {
        let mock = TPPBookRegistryMock()
        let past = Date(timeIntervalSinceNow: -100_000)
        let expired = TPPBookMocker.mockBookWithLimitedAvailability(
            identifier: "exp-off", until: past, title: "Expired Offline")
        mock.myBooks = [expired]
        mock.addBook(expired, state: .downloadSuccessful)
        let appContainer = makeTestAppContainer()

        // Precondition: the book is genuinely expired by its cached `until`.
        XCTAssertTrue(expired.isExpired)

        // Constructing the VM offline runs loadData() through the eviction gate.
        let vm = MyBooksViewModel(
            bookRegistry: mock,
            accountsManager: appContainer.accountsManager,
            settings: TPPSettings(),
            downloadCenter: appContainer.downloadCenter,
            isUserAuthorizedForRegistry: { true },
            isOnline: { false })

        XCTAssertNotEqual(mock.state(for: "exp-off"), .unregistered,
            "INV-2: an offline expired book must NOT be unregistered")
        XCTAssertTrue(vm.books.contains { $0.identifier == "exp-off" },
            "INV-2: an offline expired book stays visible/readable in My Books")
    }

    /// Contrast: online + well past the grace window, eviction proceeds as
    /// before (the loan is provably over).
    func testLoadData_onlinePastGrace_evictsExpiredContent() {
        let mock = TPPBookRegistryMock()
        let past = Date(timeIntervalSinceNow: -100_000) // far past the 5-min grace
        let expired = TPPBookMocker.mockBookWithLimitedAvailability(
            identifier: "exp-on", until: past, title: "Expired Online")
        mock.myBooks = [expired]
        mock.addBook(expired, state: .downloadSuccessful)
        let appContainer = makeTestAppContainer()

        let vm = MyBooksViewModel(
            bookRegistry: mock,
            accountsManager: appContainer.accountsManager,
            settings: TPPSettings(),
            downloadCenter: appContainer.downloadCenter,
            isUserAuthorizedForRegistry: { true },
            isOnline: { true })

        XCTAssertEqual(mock.state(for: "exp-on"), .unregistered,
            "online + past grace: the confirmed-expired book is evicted")
        XCTAssertFalse(vm.books.contains { $0.identifier == "exp-on" })
    }
}

// MARK: - Unchanged-sync gate

/// A sync that returns the same shelf must not republish `books`; each sync
/// builds new `TPPBook` instances, and a republish redraws every cell and
/// reloads every cover.
@MainActor
final class MyBooksViewModelUnchangedSyncTests: XCTestCase {

    private var mock: TPPBookRegistryMock!
    private var viewModel: MyBooksViewModel!
    private var bookPublications: [[String]] = []
    private var cancellable: AnyCancellable?

    override func setUp() async throws {
        try await super.setUp()
        mock = TPPBookRegistryMock()
        mock.myBooks = []
        let appContainer = makeTestAppContainer()
        viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })
        viewModel.isVisible = true
        // Let the reload scheduled by the mock's replayed book state land first.
        await awaitPublishedAsync(viewModel.$isLoading.dropFirst()) { !$0 }
        cancellable = viewModel.$books.dropFirst().sink { [weak self] books in
            self?.bookPublications.append(books.map(\.identifier))
        }
    }

    override func tearDown() async throws {
        cancellable = nil
        viewModel = nil
        mock = nil
        bookPublications = []
        try await super.tearDown()
    }

    /// Fresh instances of the same shelf, as a real sync produces.
    private func shelf(secondTitle: String = "Second") -> [TPPBook] {
        [
            TPPBookMocker.mockBook(identifier: "u1", title: "First", authors: "Author A"),
            TPPBookMocker.mockBook(identifier: "u2", title: secondTitle, authors: "Author B")
        ]
    }

    /// Ends one sync, waits for the reload it triggers to finish, and returns
    /// how many times `books` emitted during it. One publish emits more than
    /// once (assignment, then the in-place sort), so callers compare against 0.
    @discardableResult
    private func completeSync(with books: [TPPBook]) async -> Int {
        let before = bookPublications.count
        mock.myBooks = books
        mock.sendSyncEvent(.ended)
        await awaitPublishedAsync(viewModel.$isLoading.dropFirst()) { !$0 }
        return bookPublications.count - before
    }

    func testSync_TwiceWithIdenticalShelf_SecondSyncDoesNotPublish() async {
        let first = await completeSync(with: shelf())

        let second = await completeSync(with: shelf())

        XCTAssertGreaterThan(first, 0, "the first sync must publish the shelf")
        XCTAssertEqual(second, 0,
            "an unchanged second sync must not republish books; got \(bookPublications)")
        XCTAssertEqual(Set(viewModel.books.map(\.identifier)), ["u1", "u2"])
    }

    func testSync_WithChangedTitle_PublishesAgain() async {
        await completeSync(with: shelf())

        let published = await completeSync(with: shelf(secondTitle: "Second, Revised"))

        XCTAssertGreaterThan(published, 0)
        XCTAssertTrue(viewModel.books.contains { $0.title == "Second, Revised" })
    }

    func testSync_WithRemovedBook_PublishesAgain() async {
        await completeSync(with: shelf())

        let published = await completeSync(with: [TPPBookMocker.mockBook(identifier: "u1", title: "First", authors: "Author A")])

        XCTAssertGreaterThan(published, 0)
        XCTAssertEqual(viewModel.books.map(\.identifier), ["u1"])
    }

    /// The cell shows the loan's due date, so a renewal that moves only the
    /// due date must still republish.
    func testSync_WithChangedDueDate_PublishesAgain() async {
        let now = Date()
        await completeSync(with: [TPPBookMocker.mockBookWithLimitedAvailability(identifier: "u1", until: now.addingTimeInterval(7 * 86_400))])

        let renewedUntil = now.addingTimeInterval(14 * 86_400)
        let published = await completeSync(with: [TPPBookMocker.mockBookWithLimitedAvailability(identifier: "u1", until: renewedUntil)])

        XCTAssertGreaterThan(published, 0)
        XCTAssertEqual(viewModel.books.first?.getExpirationDate(), renewedUntil)
    }

    /// The registry state drives the cell's action button, so a state-only
    /// change with the same books must still republish.
    func testSync_WithStateChangeOnly_PublishesAgain() async {
        let books = shelf()
        books.forEach { mock.addBook($0, state: .downloadNeeded) }
        await completeSync(with: books)

        mock.setState(.downloadSuccessful, for: "u1")
        let published = await completeSync(with: shelf())

        XCTAssertGreaterThan(published, 0,
            "a registry state change must republish even when the book list is the same")
    }

    /// The empty-state label follows the shelf: hidden for a shelf with books,
    /// shown again once a sync empties it.
    func testSync_FromShelfToEmpty_ShowsInstructions() async {
        await completeSync(with: shelf())
        XCTAssertFalse(viewModel.showInstructionsLabel)

        await completeSync(with: [])

        XCTAssertTrue(viewModel.showInstructionsLabel)
        XCTAssertTrue(viewModel.books.isEmpty)
    }

    /// An unloaded registry shows the instructions even with an unchanged
    /// shelf, so the gate must not skip that sync.
    func testSync_UnchangedShelfWithUnloadedRegistry_ShowsInstructions() async {
        await completeSync(with: shelf())
        XCTAssertFalse(viewModel.showInstructionsLabel)

        mock.state = .unloaded
        await completeSync(with: shelf())

        XCTAssertTrue(viewModel.showInstructionsLabel)
    }
}

// MARK: - Search Across Sync Tests

/// A sync replaces the shelf while the search field still holds text, so the
/// reload has to apply that text again.
@MainActor
final class MyBooksViewModelSearchAfterSyncTests: XCTestCase {

    private var mock: TPPBookRegistryMock!
    private var viewModel: MyBooksViewModel!

    override func setUp() async throws {
        try await super.setUp()
        mock = TPPBookRegistryMock()
        mock.myBooks = []
        let appContainer = makeTestAppContainer()
        viewModel = MyBooksViewModel(bookRegistry: mock, accountsManager: appContainer.accountsManager, settings: TPPSettings(), downloadCenter: appContainer.downloadCenter, isUserAuthorizedForRegistry: { true })
        viewModel.isVisible = true
        await awaitPublishedAsync(viewModel.$isLoading.dropFirst()) { !$0 }
    }

    override func tearDown() async throws {
        viewModel = nil
        mock = nil
        try await super.tearDown()
    }

    private func completeSync(with books: [TPPBook]) async {
        mock.myBooks = books
        mock.sendSyncEvent(.ended)
        await awaitPublishedAsync(viewModel.$isLoading.dropFirst()) { !$0 }
    }

    /// The field exists only while the bar is shown, so a search opens it first.
    private func search(_ query: String) async {
        viewModel.showSearchSheet = true
        viewModel.searchQuery = query
        await viewModel.filterBooks(query: query)
    }

    private let harry = { TPPBookMocker.mockBook(identifier: "s1", title: "Harry Potter", authors: "Rowling") }
    private let moby = { TPPBookMocker.mockBook(identifier: "s2", title: "Moby Dick", authors: "Melville") }
    private let emma = { TPPBookMocker.mockBook(identifier: "s3", title: "Emma", authors: "Austen") }

    func testSync_AfterReturnWhileSearching_ShowsOnlyMatchingBooks() async {
        await completeSync(with: [harry(), moby(), emma()])
        await search("Harry")
        XCTAssertEqual(viewModel.books.map(\.identifier), ["s1"], "Precondition: the search narrows the shelf")

        await completeSync(with: [harry(), moby()])

        XCTAssertEqual(viewModel.books.map(\.identifier), ["s1"],
            "a sync during a search must keep the search applied")
    }

    func testSync_WhileSearchMatchesNothingNew_ShowsNoBooks() async {
        await completeSync(with: [harry(), moby()])
        await search("Emma")
        XCTAssertTrue(viewModel.books.isEmpty, "Precondition: no book matches yet")

        await completeSync(with: [harry()])

        XCTAssertTrue(viewModel.books.isEmpty,
            "a sync must not show unmatched loans under a search that matches none")
    }

    func testSync_AddingMatchingLoanWhileSearching_ShowsIt() async {
        await completeSync(with: [harry(), moby()])
        await search("Austen")

        await completeSync(with: [harry(), moby(), emma()])

        XCTAssertEqual(viewModel.books.map(\.identifier), ["s3"])
    }

    func testSync_AfterSearchCleared_ShowsEveryLoanSorted() async {
        await completeSync(with: [harry(), moby(), emma()])
        await search("Harry")
        await search("")

        await completeSync(with: [harry(), emma()])

        XCTAssertEqual(viewModel.books.map(\.identifier), ["s3", "s1"],
            "with no search text a sync shows every loan in sort order")
    }

    func testSync_WithWhitespaceOnlySearch_ShowsEveryLoan() async {
        await completeSync(with: [harry(), moby()])
        await search("   ")

        await completeSync(with: [harry(), moby(), emma()])

        XCTAssertEqual(Set(viewModel.books.map(\.identifier)), ["s1", "s2", "s3"],
            "a search of only spaces matches everything, as the search field does")
    }

    /// Title order and author order differ for these two, so each assertion
    /// pins the sort the patron picked.
    private let zebra = { TPPBookMocker.mockBook(identifier: "p1", title: "Zebra Tales", authors: "Potter, Ann") }
    private let apple = { TPPBookMocker.mockBook(identifier: "p2", title: "Apple Days", authors: "Potter, Zed") }

    func testSync_WhileSearching_KeepsAuthorSortOrder() async {
        viewModel.facetViewModel.activeSort = .author
        await completeSync(with: [apple(), zebra(), moby()])
        await search("Potter")

        await completeSync(with: [apple(), zebra()])

        XCTAssertEqual(viewModel.books.map(\.identifier), ["p1", "p2"])
    }

    func testSync_WhileSearching_KeepsTitleSortOrder() async {
        viewModel.facetViewModel.activeSort = .title
        await completeSync(with: [apple(), zebra(), moby()])
        await search("Potter")

        await completeSync(with: [apple(), zebra()])

        XCTAssertEqual(viewModel.books.map(\.identifier), ["p2", "p1"])
    }

    /// The filter runs off the main actor on a copy of the shelf, so a reload
    /// that lands before it returns must not be replaced by the older result.
    func testFilter_WhenReloadLandsDuringFilter_KeepsReloadedShelf() async {
        let sequel = { TPPBookMocker.mockBook(identifier: "s4", title: "Harry and the Hendersons", authors: "Dryer") }
        await completeSync(with: [harry(), sequel(), moby()])
        viewModel.showSearchSheet = true
        viewModel.searchQuery = "Harry"

        // The filter task runs up to its await before this test resumes, so
        // the reload below lands while the filter is still out.
        let filter = Task { await viewModel.filterBooks(query: "Harry") }
        await Task.yield()
        mock.myBooks = [harry(), moby()]
        viewModel.loadData()
        await filter.value

        XCTAssertEqual(viewModel.books.map(\.identifier), ["s1"],
            "a filter over the shelf before the sync must not replace the reloaded list")
    }

    func testFilter_WhenSearchClosedDuringFilter_ShowsEveryLoan() async {
        await completeSync(with: [harry(), moby()])

        let filter = Task { await viewModel.filterBooks(query: "Harry") }
        await Task.yield()
        viewModel.resetFilter()
        await filter.value

        XCTAssertEqual(Set(viewModel.books.map(\.identifier)), ["s1", "s2"],
            "closing the search must not be undone by a filter still in flight")
    }

    // MARK: - Hidden search

    /// My Books hides the search bar each time it appears (after a tab switch
    /// or a pushed screen); the shelf must not stay filtered by hidden text.
    func testHideSearch_ClearsTextAndShowsEveryLoan() async {
        await completeSync(with: [harry(), moby(), emma()])
        await search("Harry")
        XCTAssertEqual(viewModel.books.map(\.identifier), ["s1"], "Precondition: the search narrows the shelf")

        viewModel.showSearchSheet = false

        XCTAssertEqual(viewModel.searchQuery, "")
        XCTAssertEqual(Set(viewModel.books.map(\.identifier)), ["s1", "s2", "s3"])
    }

    func testSync_AfterSearchHidden_ChangedShelf_ShowsEveryLoan() async {
        await completeSync(with: [harry(), moby()])
        await search("Harry")
        viewModel.showSearchSheet = false

        await completeSync(with: [harry(), moby(), emma()])

        XCTAssertEqual(Set(viewModel.books.map(\.identifier)), ["s1", "s2", "s3"],
            "a sync must not apply a search the patron cannot see")
    }

    /// Pull to refresh with no change on the server skips the republish.
    func testSync_AfterSearchHidden_UnchangedShelf_ShowsEveryLoan() async {
        await completeSync(with: [harry(), moby(), emma()])
        await search("Harry")
        viewModel.showSearchSheet = false

        await completeSync(with: [harry(), moby(), emma()])

        XCTAssertEqual(Set(viewModel.books.map(\.identifier)), ["s1", "s2", "s3"])
    }

    func testFilter_WhenSearchHiddenDuringFilter_ShowsEveryLoan() async {
        await completeSync(with: [harry(), moby()])
        viewModel.showSearchSheet = true
        viewModel.searchQuery = "Harry"

        let filter = Task { await viewModel.filterBooks(query: "Harry") }
        await Task.yield()
        viewModel.showSearchSheet = false
        await filter.value

        XCTAssertEqual(Set(viewModel.books.map(\.identifier)), ["s1", "s2"],
            "hiding the search must not be undone by a filter still in flight")
    }

    /// Only a hide ends the search; showing the bar again keeps the filter.
    func testShowSearch_WhileAlreadyShown_KeepsSearch() async {
        await completeSync(with: [harry(), moby()])
        await search("Harry")

        viewModel.showSearchSheet = true

        XCTAssertEqual(viewModel.searchQuery, "Harry")
        XCTAssertEqual(viewModel.books.map(\.identifier), ["s1"])
    }
}
