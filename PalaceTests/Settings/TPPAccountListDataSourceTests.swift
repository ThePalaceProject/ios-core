import XCTest
import PalaceCatalog
@testable import Palace

@MainActor
class TPPAccountListDataSourceTests: XCTestCase {
  
  // MARK: - Helpers
  
  /// Creates a test Account with the given name and uuid.
  private func makeAccount(name: String, uuid: String = UUID().uuidString) -> Account {
    let metadata = OPDS2Publication.Metadata(
      updated: Date(),
      description: nil,
      id: uuid,
      title: name
    )
    let publication = OPDS2Publication(
      links: [],
      metadata: metadata,
      images: nil
    )
    return Account(publication: publication, imageCache: MockImageCache())
  }
  
  /// Extracts all account names from the data source in display order (section 0 then section 1).
  private func allNames(from dataSource: TPPAccountListDataSource) -> [String] {
    var names: [String] = []
    for section in 0..<2 {
      let count = dataSource.accounts(in: section)
      for row in 0..<count {
        let account = dataSource.account(at: IndexPath(row: row, section: section))
        names.append(account.name)
      }
    }
    return names
  }
  
  // MARK: - Sorting Tests
  
  /// Regression test for PP-3671: Library names starting with a lowercase letter
  /// (e.g. "eRead Kids") were sorted to the bottom of the list because the sort
  /// was case-sensitive. They should appear in proper alphabetical position.
  func testLoadData_MixedCaseLibraryNames_SortsCaseInsensitively() {
    // Arrange — names deliberately chosen to expose case-sensitive sorting.
    // Case-sensitive sort would produce: Austin, Baltimore, Zion, eRead
    // Case-insensitive sort should produce: Austin, Baltimore, eRead, Zion
    let accounts = [
      makeAccount(name: "Zion Public Library"),
      makeAccount(name: "eRead Kids - Springfield"),
      makeAccount(name: "Austin Public Library"),
      makeAccount(name: "Baltimore County Library"),
    ]
    
    let dataSource = TPPAccountListDataSource(
      accountsProvider: { accounts },
      nationalAccountUUIDs: []
    )
    
    // Act — loadData is called during init, accounts are in section 1 (no nationals)
    let names = allNames(from: dataSource)
    
    // Assert — "eRead" should sort between Baltimore and Zion, not at the end
    XCTAssertEqual(names, [
      "Austin Public Library",
      "Baltimore County Library",
      "eRead Kids - Springfield",
      "Zion Public Library",
    ])
  }
  
  /// Verifies national accounts are separated into section 0 and still sorted case-insensitively.
  func testLoadData_WithNationalAccounts_SeparatesAndSortsCaseInsensitively() {
    let nationalUUID = "urn:uuid:national-1"
    let accounts = [
      makeAccount(name: "Zion Public Library"),
      makeAccount(name: "eRead Kids - Springfield"),
      makeAccount(name: "Palace Bookshelf", uuid: nationalUUID),
      makeAccount(name: "Austin Public Library"),
    ]
    
    let dataSource = TPPAccountListDataSource(
      accountsProvider: { accounts },
      nationalAccountUUIDs: [nationalUUID]
    )
    
    // Section 0 = national accounts
    XCTAssertEqual(dataSource.accounts(in: 0), 1)
    XCTAssertEqual(dataSource.account(at: IndexPath(row: 0, section: 0)).name, "Palace Bookshelf")
    
    // Section 1 = non-national accounts, sorted case-insensitively
    XCTAssertEqual(dataSource.accounts(in: 1), 3)
    let nonNationalNames = (0..<3).map {
      dataSource.account(at: IndexPath(row: $0, section: 1)).name
    }
    XCTAssertEqual(nonNationalNames, [
      "Austin Public Library",
      "eRead Kids - Springfield",
      "Zion Public Library",
    ])
  }
  
  /// Verifies that the search filter works correctly with mixed-case names.
  func testLoadData_WithFilter_FiltersCaseInsensitively() {
    let accounts = [
      makeAccount(name: "eRead Kids - Springfield"),
      makeAccount(name: "Austin Public Library"),
      makeAccount(name: "eRead Illinois"),
    ]
    
    let dataSource = TPPAccountListDataSource(
      accountsProvider: { accounts },
      nationalAccountUUIDs: []
    )
    
    // Act
    dataSource.setFilter("eread")
    
    // Assert — filter is already case-insensitive, both eRead libraries should match
    let names = allNames(from: dataSource)
    XCTAssertEqual(names, [
      "eRead Illinois",
      "eRead Kids - Springfield",
    ])
  }

  // MARK: - Reload Tests

  /// PP-5542: a pull-to-refresh or a finished catalog load reloads the list while the
  /// patron's search text is still in the search bar; the reload must keep that search.
  func testLoadData_AfterSearchTyped_KeepsSearchFilter() {
    let accounts = [
      makeAccount(name: "eRead Kids - Springfield"),
      makeAccount(name: "Austin Public Library"),
    ]
    let dataSource = TPPAccountListDataSource(
      accountsProvider: { accounts },
      nationalAccountUUIDs: []
    )
    let searchBar = UISearchBar()
    searchBar.text = "eread"
    dataSource.searchBar(searchBar, textDidChange: "eread")

    // Act — the reload the account list makes on refresh and on catalog load.
    dataSource.loadData()

    XCTAssertEqual(allNames(from: dataSource), ["eRead Kids - Springfield"])
  }

  /// PP-5542: a reload also picks up libraries the catalog added, filtered by the search.
  func testLoadData_AfterSearchSubmitted_FiltersNewlyLoadedAccounts() {
    var accounts = [makeAccount(name: "Austin Public Library")]
    let dataSource = TPPAccountListDataSource(
      accountsProvider: { accounts },
      nationalAccountUUIDs: []
    )
    let searchBar = UISearchBar()
    searchBar.text = "eread"
    dataSource.searchBarSearchButtonClicked(searchBar)
    accounts.append(makeAccount(name: "eRead Illinois"))
    accounts.append(makeAccount(name: "Zion Public Library"))

    dataSource.loadData()

    XCTAssertEqual(allNames(from: dataSource), ["eRead Illinois"])
  }

  /// PP-5542: after the patron cancels the search, a reload shows every library again.
  func testLoadData_AfterSearchCancelled_ShowsAllAccounts() {
    let accounts = [
      makeAccount(name: "eRead Kids - Springfield"),
      makeAccount(name: "Austin Public Library"),
    ]
    let dataSource = TPPAccountListDataSource(
      accountsProvider: { accounts },
      nationalAccountUUIDs: []
    )
    let searchBar = UISearchBar()
    searchBar.text = "eread"
    dataSource.searchBar(searchBar, textDidChange: "eread")
    dataSource.searchBarCancelButtonClicked(searchBar)

    dataSource.loadData()

    XCTAssertEqual(searchBar.text, "")
    XCTAssertEqual(allNames(from: dataSource), ["Austin Public Library", "eRead Kids - Springfield"])
  }

  /// PP-5542: the search bar's clear button sends empty text; a reload after it shows every library.
  func testLoadData_AfterSearchCleared_ShowsAllAccounts() {
    let accounts = [
      makeAccount(name: "eRead Kids - Springfield"),
      makeAccount(name: "Austin Public Library"),
    ]
    let dataSource = TPPAccountListDataSource(
      accountsProvider: { accounts },
      nationalAccountUUIDs: []
    )
    let searchBar = UISearchBar()
    dataSource.searchBar(searchBar, textDidChange: "eread")
    dataSource.searchBar(searchBar, textDidChange: "")

    dataSource.loadData()

    XCTAssertEqual(allNames(from: dataSource), ["Austin Public Library", "eRead Kids - Springfield"])
  }

  /// PP-5542: a reload applies the search to the national section too, so only
  /// matching national libraries stay at the top of the list.
  func testLoadData_AfterSearchTyped_FiltersNationalAccounts() {
    let accounts = [
      makeAccount(name: "Palace Bookshelf", uuid: "urn:uuid:national-1"),
      makeAccount(name: "Open eBooks", uuid: "urn:uuid:national-2"),
      makeAccount(name: "Palace Public Library"),
      makeAccount(name: "Austin Public Library"),
    ]
    let dataSource = TPPAccountListDataSource(
      accountsProvider: { accounts },
      nationalAccountUUIDs: ["urn:uuid:national-1", "urn:uuid:national-2"]
    )
    dataSource.searchBar(UISearchBar(), textDidChange: "palace")

    dataSource.loadData()

    XCTAssertEqual(dataSource.accounts(in: 0), 1)
    XCTAssertEqual(dataSource.account(at: IndexPath(row: 0, section: 0)).name, "Palace Bookshelf")
    XCTAssertEqual(dataSource.accounts(in: 1), 1)
    XCTAssertEqual(dataSource.account(at: IndexPath(row: 0, section: 1)).name, "Palace Public Library")
  }

  // MARK: - Managed configuration restriction

  private let lowerId = "urn:uuid:681710a7-d1c2-4649-a29d-4fbd08e8861e"
  private let middleId = "urn:uuid:2b4f1a40-5c3e-4d8e-9f0a-1b2c3d4e5f60"
  private let otherId = "urn:uuid:9e8d7c6b-5a49-4382-a716-151413121110"

  /// The managed configuration and feature flag the list reads, standing in for
  /// `UserDefaults` and remote config.
  private final class ManagedSource {
    var managed: [String: Any]?
    var featureEnabled = true
    func allowlist() -> ManagedLibraryAllowlist {
      ManagedAppConfiguration.libraryAllowlist(managedDictionary: managed, featureEnabled: featureEnabled)
    }
  }

  private final class RefreshSpy: DataSourceDelegate {
    var onRefresh: (() -> Void)?
    func refresh() { onRefresh?() }
  }

  private func schoolAccounts() -> [Account] {
    [
      makeAccount(name: "Lower School", uuid: lowerId),
      makeAccount(name: "Middle School", uuid: middleId),
      makeAccount(name: "Other Public Library", uuid: otherId),
    ]
  }

  private func makeRestrictableDataSource(
    source: ManagedSource,
    accounts: [Account],
    center: NotificationCenter? = nil,
    sender: AnyObject? = nil
  ) -> TPPAccountListDataSource {
    TPPAccountListDataSource(
      accountsProvider: { accounts },
      nationalAccountUUIDs: [],
      allowlistProvider: { source.allowlist() },
      configurationChanges: center,
      configurationSender: sender
    )
  }

  private func makeAccount(name: String, uuid: String, catalog: String) -> Account {
    Account(
      publication: OPDS2Publication(
        links: [OPDS2Link(href: catalog, rel: "http://opds-spec.org/catalog")],
        metadata: OPDS2Publication.Metadata(id: uuid, title: name),
        images: nil
      ),
      imageCache: MockImageCache()
    )
  }

  func testLoadData_WhenRestrictionOff_ShowsEveryLibrary() {
    let source = ManagedSource()
    source.managed = ["defaultLibraryId": lowerId, "restrictToConfiguredLibraries": false]

    let dataSource = makeRestrictableDataSource(source: source, accounts: schoolAccounts())

    XCTAssertEqual(allNames(from: dataSource), ["Lower School", "Middle School", "Other Public Library"])
  }

  func testLoadData_WhenRestrictionNotSet_ShowsEveryLibrary() {
    let source = ManagedSource()
    source.managed = ["defaultLibraryId": lowerId, "additionalLibraryIds": [middleId]]

    let dataSource = makeRestrictableDataSource(source: source, accounts: schoolAccounts())

    XCTAssertEqual(allNames(from: dataSource), ["Lower School", "Middle School", "Other Public Library"])
  }

  func testLoadData_WhenRestrictionOn_ShowsOnlyConfiguredLibraries() {
    let source = ManagedSource()
    source.managed = [
      "defaultLibraryId": lowerId,
      "additionalLibraryIds": [middleId],
      "restrictToConfiguredLibraries": true
    ]

    let dataSource = makeRestrictableDataSource(source: source, accounts: schoolAccounts())

    XCTAssertEqual(allNames(from: dataSource), ["Lower School", "Middle School"])
  }

  func testLoadData_WhenRestrictionOnButFeatureFlagOff_ShowsEveryLibrary() {
    let source = ManagedSource()
    source.featureEnabled = false
    source.managed = ["defaultLibraryId": lowerId, "restrictToConfiguredLibraries": true]

    let dataSource = makeRestrictableDataSource(source: source, accounts: schoolAccounts())

    XCTAssertEqual(allNames(from: dataSource), ["Lower School", "Middle School", "Other Public Library"])
  }

  func testLoadData_WhenRestrictionOnAndNoConfiguredLibraryInRegistry_ShowsNoLibraries() {
    let source = ManagedSource()
    source.managed = ["defaultLibraryId": lowerId, "restrictToConfiguredLibraries": true]
    let accounts = [makeAccount(name: "Other Public Library", uuid: otherId)]

    let dataSource = makeRestrictableDataSource(source: source, accounts: accounts)

    XCTAssertEqual(dataSource.accounts(in: 0), 0)
    XCTAssertEqual(dataSource.accounts(in: 1), 0)
  }

  /// The restriction filters the national section too, so a national library
  /// outside the configuration is not offered at the top of the list.
  func testLoadData_WhenRestrictionOn_HidesNationalLibrariesOutsideTheConfiguration() {
    let source = ManagedSource()
    source.managed = ["defaultLibraryId": lowerId, "restrictToConfiguredLibraries": true]
    let accounts = schoolAccounts() + [makeAccount(name: "Palace Bookshelf", uuid: "urn:uuid:national-1")]
    let dataSource = TPPAccountListDataSource(
      accountsProvider: { accounts },
      nationalAccountUUIDs: ["urn:uuid:national-1"],
      allowlistProvider: { source.allowlist() },
      configurationChanges: nil
    )

    XCTAssertEqual(dataSource.accounts(in: 0), 0)
    XCTAssertEqual(allNames(from: dataSource), ["Lower School"])
  }

  func testLoadData_WhenRestrictionOnAndSearching_AppliesBoth() {
    let source = ManagedSource()
    source.managed = [
      "defaultLibraryId": lowerId,
      "additionalLibraryIds": [middleId],
      "restrictToConfiguredLibraries": true
    ]
    let dataSource = makeRestrictableDataSource(source: source, accounts: schoolAccounts())

    dataSource.setFilter("o")
    XCTAssertEqual(allNames(from: dataSource), ["Lower School", "Middle School"])

    dataSource.setFilter("mid")
    XCTAssertEqual(allNames(from: dataSource), ["Middle School"])
  }

  func testConfigurationChange_WhenRestrictionTurnedOnWhileListIsOpen_ReloadsWithOnlyConfiguredLibraries() {
    let source = ManagedSource()
    source.managed = ["defaultLibraryId": lowerId]
    let center = NotificationCenter()
    let dataSource = makeRestrictableDataSource(source: source, accounts: schoolAccounts(), center: center)
    let spy = RefreshSpy()
    dataSource.delegate = spy
    let reloaded = expectation(description: "list reloaded")
    spy.onRefresh = { reloaded.fulfill() }

    source.managed = ["defaultLibraryId": lowerId, "restrictToConfiguredLibraries": true]
    center.post(name: UserDefaults.didChangeNotification, object: nil)

    wait(for: [reloaded], timeout: 2)
    XCTAssertEqual(allNames(from: dataSource), ["Lower School"])
  }

  func testConfigurationChange_WhenRestrictionTurnedOffWhileListIsOpen_ReloadsWithEveryLibrary() {
    let source = ManagedSource()
    source.managed = ["defaultLibraryId": lowerId, "restrictToConfiguredLibraries": true]
    let center = NotificationCenter()
    let dataSource = makeRestrictableDataSource(source: source, accounts: schoolAccounts(), center: center)
    let spy = RefreshSpy()
    dataSource.delegate = spy
    let reloaded = expectation(description: "list reloaded")
    spy.onRefresh = { reloaded.fulfill() }

    source.managed = ["defaultLibraryId": lowerId, "restrictToConfiguredLibraries": false]
    center.post(name: UserDefaults.didChangeNotification, object: nil)

    wait(for: [reloaded], timeout: 2)
    XCTAssertEqual(allNames(from: dataSource), ["Lower School", "Middle School", "Other Public Library"])
  }

  /// Every defaults write posts the change notification; one that leaves the
  /// restriction as it was must not reload the list under the patron.
  func testConfigurationChange_WhenRestrictionUnchanged_DoesNotReload() {
    let source = ManagedSource()
    source.managed = ["defaultLibraryId": lowerId, "restrictToConfiguredLibraries": true]
    let center = NotificationCenter()
    let dataSource = makeRestrictableDataSource(source: source, accounts: schoolAccounts(), center: center)
    let spy = RefreshSpy()
    dataSource.delegate = spy
    let reloaded = expectation(description: "list reloaded")
    reloaded.isInverted = true
    spy.onRefresh = { reloaded.fulfill() }

    center.post(name: UserDefaults.didChangeNotification, object: nil)

    wait(for: [reloaded], timeout: 0.5)
  }

  func testLoadData_WhenRestrictionOnAndConfiguredByCatalogURL_ShowsTheMatchingLibrary() {
    let source = ManagedSource()
    source.managed = [
      "defaultLibraryCatalogUrl": "https://il.thepalaceproject.org/00351977/",
      "restrictToConfiguredLibraries": true
    ]
    let accounts = [
      makeAccount(name: "Lower School", uuid: lowerId, catalog: "https://il.thepalaceproject.org/00351977/"),
      makeAccount(name: "Middle School", uuid: middleId, catalog: "https://il.thepalaceproject.org/00351977b/"),
    ]

    let dataSource = makeRestrictableDataSource(source: source, accounts: accounts)

    XCTAssertEqual(allNames(from: dataSource), ["Lower School"])
  }

  /// Only the store the MDM writes to counts; a change posted by any other
  /// defaults object must not reload the list.
  func testConfigurationChange_WhenPostedByAnotherDefaultsObject_DoesNotReload() {
    let source = ManagedSource()
    source.managed = ["defaultLibraryId": lowerId]
    let center = NotificationCenter()
    let managedStore = NSObject()
    let dataSource = makeRestrictableDataSource(
      source: source, accounts: schoolAccounts(), center: center, sender: managedStore
    )
    let spy = RefreshSpy()
    dataSource.delegate = spy
    let reloaded = expectation(description: "list reloaded")
    reloaded.isInverted = true
    spy.onRefresh = { reloaded.fulfill() }

    source.managed = ["defaultLibraryId": lowerId, "restrictToConfiguredLibraries": true]
    center.post(name: UserDefaults.didChangeNotification, object: NSObject())

    wait(for: [reloaded], timeout: 0.5)
    XCTAssertEqual(allNames(from: dataSource).count, 3)
  }

  func testConfigurationChange_WhenPostedByTheManagedStore_Reloads() {
    let source = ManagedSource()
    source.managed = ["defaultLibraryId": lowerId]
    let center = NotificationCenter()
    let managedStore = NSObject()
    let dataSource = makeRestrictableDataSource(
      source: source, accounts: schoolAccounts(), center: center, sender: managedStore
    )
    let spy = RefreshSpy()
    dataSource.delegate = spy
    let reloaded = expectation(description: "list reloaded")
    spy.onRefresh = { reloaded.fulfill() }

    source.managed = ["defaultLibraryId": lowerId, "restrictToConfiguredLibraries": true]
    center.post(name: UserDefaults.didChangeNotification, object: managedStore)

    wait(for: [reloaded], timeout: 2)
    XCTAssertEqual(allNames(from: dataSource), ["Lower School"])
  }

  /// Before the list view attaches its delegate nothing reloads the table, so
  /// the rows must stay as they are until the owner reloads.
  func testConfigurationChange_WhenNoDelegateIsAttached_KeepsTheRowsUntilTheNextLoad() {
    let source = ManagedSource()
    source.managed = ["defaultLibraryId": lowerId]
    let center = NotificationCenter()
    let dataSource = makeRestrictableDataSource(source: source, accounts: schoolAccounts(), center: center)

    source.managed = ["defaultLibraryId": lowerId, "restrictToConfiguredLibraries": true]
    center.post(name: UserDefaults.didChangeNotification, object: nil)
    let drained = expectation(description: "main queue drained")
    DispatchQueue.main.async { drained.fulfill() }
    wait(for: [drained], timeout: 2)
    XCTAssertEqual(allNames(from: dataSource).count, 3)

    dataSource.loadData()
    XCTAssertEqual(allNames(from: dataSource), ["Lower School"])
  }

  private final class RemovalRecordingCenter: NotificationCenter, @unchecked Sendable {
    var removedObservers = 0
    override func removeObserver(_ observer: Any) {
      removedObservers += 1
      super.removeObserver(observer)
    }
  }

  /// The list is created each time it is shown; each instance must stop
  /// observing defaults writes when it goes away.
  func testDeinit_RemovesTheConfigurationObserver() {
    let source = ManagedSource()
    let center = RemovalRecordingCenter()
    var dataSource: TPPAccountListDataSource? = makeRestrictableDataSource(
      source: source, accounts: schoolAccounts(), center: center
    )
    XCTAssertEqual(center.removedObservers, 0)

    dataSource = nil

    XCTAssertEqual(center.removedObservers, 1)
  }

  /// Defaults are written from background queues that the main thread may be
  /// waiting on synchronously; the observer must not make that writer wait for
  /// the main thread.
  func testConfigurationChange_PostedOffMainWhileMainIsBusy_DoesNotBlockThePoster() {
    let source = ManagedSource()
    source.managed = ["defaultLibraryId": lowerId]
    let center = NotificationCenter()
    let dataSource = makeRestrictableDataSource(source: source, accounts: schoolAccounts(), center: center)
    let spy = RefreshSpy()
    dataSource.delegate = spy
    let reloaded = expectation(description: "list reloaded")
    spy.onRefresh = { reloaded.fulfill() }
    source.managed = ["defaultLibraryId": lowerId, "restrictToConfiguredLibraries": true]

    let posted = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
      center.post(name: UserDefaults.didChangeNotification, object: nil)
      posted.signal()
    }
    let postResult = posted.wait(timeout: .now() + 2)

    XCTAssertEqual(postResult, .success)
    wait(for: [reloaded], timeout: 2)
    XCTAssertEqual(allNames(from: dataSource), ["Lower School"])
  }
}
