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

  // MARK: - Already-added libraries (PP-5591)

  private func makeAddLibraryAccounts() -> [Account] {
    [
      makeAccount(name: "Palace Bookshelf", uuid: "urn:uuid:national-1"),
      makeAccount(name: "Austin Public Library", uuid: "austin"),
      makeAccount(name: "Baltimore County Library", uuid: "baltimore"),
      makeAccount(name: "Austin Kids Library", uuid: "austin-kids"),
    ]
  }

  /// Libraries the patron already has are left out of both sections.
  func testLoadData_LeavesOutAddedLibraries() {
    let accounts = makeAddLibraryAccounts()
    let dataSource = TPPAccountListDataSource(
      accountsProvider: { accounts },
      nationalAccountUUIDs: ["urn:uuid:national-1"],
      addedAccountUUIDs: { ["austin", "urn:uuid:national-1"] }
    )

    XCTAssertEqual(dataSource.accounts(in: 0), 0)
    XCTAssertEqual(allNames(from: dataSource), ["Austin Kids Library", "Baltimore County Library"])
  }

  /// Search results leave out added libraries too, and keep the search text.
  func testSearch_LeavesOutAddedLibraries() {
    let accounts = makeAddLibraryAccounts()
    let dataSource = TPPAccountListDataSource(
      accountsProvider: { accounts },
      nationalAccountUUIDs: ["urn:uuid:national-1"],
      addedAccountUUIDs: { ["austin"] }
    )

    dataSource.searchBar(UISearchBar(), textDidChange: "austin")
    dataSource.loadData()

    XCTAssertEqual(allNames(from: dataSource), ["Austin Kids Library"])
  }

  /// Each reload reads the added set again: a library added since drops out,
  /// and a library removed since comes back.
  func testLoadData_RereadsAddedLibraries() {
    let accounts = makeAddLibraryAccounts()
    var added: Set<String> = ["austin"]
    let dataSource = TPPAccountListDataSource(
      accountsProvider: { accounts },
      nationalAccountUUIDs: ["urn:uuid:national-1"],
      addedAccountUUIDs: { added }
    )
    XCTAssertFalse(allNames(from: dataSource).contains("Austin Public Library"), "precondition")

    added = ["baltimore"]
    dataSource.loadData()

    XCTAssertTrue(allNames(from: dataSource).contains("Austin Public Library"))
    XCTAssertFalse(allNames(from: dataSource).contains("Baltimore County Library"))
  }
}
