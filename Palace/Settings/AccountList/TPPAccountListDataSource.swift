import Foundation

protocol DataSourceDelegate: AnyObject {
  func refresh()
}

class TPPAccountListDataSource: NSObject {

  weak var delegate: DataSourceDelegate?
  var title: String = Strings.TPPAccountListDataSource.addLibrary
  
  private var accounts: [Account]!
  private var nationalAccounts: [Account]!
  private let accountsProvider: () -> [Account]
  private let nationalAccountUUIDs: [String]
  /// The search bar's current text. Every reload applies it, so a refresh or a
  /// finished catalog load does not show the full list under a filled search bar.
  private var filterString = ""
  /// Which libraries the managed configuration lets the list offer. Read on
  /// every reload, so a changed configuration applies without a relaunch.
  private let allowlistProvider: () -> ManagedLibraryAllowlist
  private var allowlist: ManagedLibraryAllowlist = .unrestricted
  private var configurationObserver: NSObjectProtocol?
  private let configurationChanges: NotificationCenter?

  override convenience init() {
    self.init(
      accountsProvider: { AppContainer.production().accountsManager.accounts() },
      nationalAccountUUIDs: AccountsManager.TPPNationalAccountUUIDs,
      allowlistProvider: {
        ManagedAppConfiguration.libraryAllowlist(
          managedDictionary: UserDefaults.standard.dictionary(forKey: ManagedAppConfiguration.userDefaultsKey),
          featureEnabled: AppContainer.production().featureFlags.isManagedLibraryConfigurationEnabled
        )
      },
      configurationChanges: .default,
      configurationSender: UserDefaults.standard
    )
  }
  
  init(
    accountsProvider: @escaping () -> [Account],
    nationalAccountUUIDs: [String],
    allowlistProvider: @escaping () -> ManagedLibraryAllowlist = { .unrestricted },
    configurationChanges: NotificationCenter? = nil,
    configurationSender: AnyObject? = nil
  ) {
    self.accountsProvider = accountsProvider
    self.nationalAccountUUIDs = nationalAccountUUIDs
    self.allowlistProvider = allowlistProvider
    self.configurationChanges = configurationChanges
    super.init()
    loadData()
    // An MDM writes its configuration into UserDefaults, which posts this
    // notification; so does every other defaults write, hence the comparison.
    // The block runs on the posting thread and only schedules the reload: with
    // `queue: .main` a background writer would wait for the main thread, which
    // deadlocks when the main thread is waiting synchronously on that writer.
    let reference = WeakReference(self)
    configurationObserver = configurationChanges?.addObserver(
      forName: UserDefaults.didChangeNotification,
      object: configurationSender,
      queue: nil
    ) { _ in
      DispatchQueue.main.async {
        reference.value?.reloadIfRestrictionChanged()
      }
    }
  }

  deinit {
    if let configurationObserver {
      configurationChanges?.removeObserver(configurationObserver)
    }
  }

  private func reloadIfRestrictionChanged() {
    // Without a delegate nothing would reload the table, and shrinking the
    // rows under it would leave it asking for rows that no longer exist.
    // `TPPAccountList` calls `loadData()` when its catalog load completes,
    // which applies any change made before then.
    guard delegate != nil, allowlistProvider() != allowlist else { return }
    loadData()
  }
  
  /// Sets the search text and reloads the list with it.
  func setFilter(_ filterString: String?) {
    self.filterString = filterString ?? ""
    loadData()
  }

  /// Reloads the accounts and applies the current search text.
  func loadData() {
    allowlist = allowlistProvider()
    let allowlist = allowlist
    accounts = accountsProvider().filter { allowlist.permits($0) }
    accounts.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    
    let filter = filterString
    if !filter.isEmpty {
      nationalAccounts = self.accounts.filter { nationalAccountUUIDs.contains($0.uuid) && $0.name.range(of: filter, options: .caseInsensitive) != nil }
      accounts = self.accounts.filter { !nationalAccountUUIDs.contains($0.uuid) && $0.name.range(of: filter, options: .caseInsensitive) != nil }
    } else {
      nationalAccounts = self.accounts.filter { nationalAccountUUIDs.contains($0.uuid) }
      accounts = self.accounts.filter { !nationalAccountUUIDs.contains($0.uuid) }
    }
    
    delegate?.refresh()
  }
  
  func accounts(in section: Int) -> Int {
    section == .zero ? nationalAccounts.count : accounts.count
  }
  
  func account(at indexPath: IndexPath) -> Account {
    indexPath.section == .zero ? nationalAccounts[indexPath.row] : accounts[indexPath.row]
  }
}

extension TPPAccountListDataSource {
  func indexPath(for account: Account) -> IndexPath? {
    for section in 0..<2 {
      let count = accounts(in: section)
      for row in 0..<count {
        if self.account(at: IndexPath(row: row, section: section)) === account {
          return IndexPath(row: row, section: section)
        }
      }
    }
    return nil
  }
}


extension TPPAccountListDataSource: UISearchBarDelegate {
  func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
    setFilter(searchText)
  }
  
  func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
    setFilter(searchBar.text)
    searchBar.resignFirstResponder()
  }
  
  func searchBarCancelButtonClicked(_ searchBar: UISearchBar) {
    searchBar.text = ""
    setFilter(nil)
    searchBar.resignFirstResponder()
  }
}

/// Lets the observer block reach the data source on the main queue without
/// keeping it alive. Read only on the main queue.
private final class WeakReference: @unchecked Sendable {
  weak var value: TPPAccountListDataSource?
  init(_ value: TPPAccountListDataSource) { self.value = value }
}
