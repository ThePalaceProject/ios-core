import Foundation
import PalaceFeatureFlags
import Combine
import PalaceUtilities

/// List of available Libraries/Accounts to select as patron's primary
/// when going through Welcome Screen flow.
@objc final class TPPAccountList: UIViewController {

    private let completion: (Account) -> Void
    private var loadingView: UIActivityIndicatorView?
    private let accountsManager: AccountsManager

    var datasource = TPPAccountListDataSource()
    var searchBar: UISearchBar!
    var tableView: UITableView!

    private var numberOfSections = 2
    private var estimatedRowHeight: CGFloat = 100
    private var sectionHeaderSize: CGFloat = 20

    var requiresSelectionBeforeDismiss: Bool = false

    private var accountsLoadingLogos = Set<String>()
    private var catalogLoadSubscription: AnyCancellable?

    @objc required init(completion: @escaping (Account) -> Void, accountsManager: AccountsManager = AppContainer.production().accountsManager) {
        self.completion = completion
        self.accountsManager = accountsManager
        super.init(nibName: nil, bundle: nil)
        catalogLoadSubscription = accountsManager.catalogLoadedPublisher
            .sink { [weak self] in self?.catalogDidLoad() }
    }

    /// The Add Library list, without the libraries in `addedAccountUUIDs` and
    /// limited by the managed configuration when it restricts them.
    convenience init(
        addedAccountUUIDs: Set<String>,
        accountsManager: AccountsManager,
        featureFlags: FeatureFlagProviding,
        completion: @escaping (Account) -> Void
    ) {
        self.init(completion: completion, accountsManager: accountsManager)
        datasource = TPPAccountListDataSource(
            addLibraryListWith: { accountsManager.accounts() },
            addedAccountUUIDs: { addedAccountUUIDs },
            featureFlags: featureFlags
        )
    }

    /// The Add Library sheet: the list in a navigation controller, so its
    /// title shows and a Close button closes it without adding a library.
    /// A swipe alone is hard to find and to perform with VoiceOver or Switch
    /// Control.
    static func makeAddLibrarySheet(
        addedAccountUUIDs: Set<String>,
        accountsManager: AccountsManager,
        featureFlags: FeatureFlagProviding,
        onClose: @escaping () -> Void,
        onSelect: @escaping (Account) -> Void
    ) -> UINavigationController {
        let list = TPPAccountList(
            addedAccountUUIDs: addedAccountUUIDs,
            accountsManager: accountsManager,
            featureFlags: featureFlags,
            completion: onSelect
        )
        list.onClose = onClose
        let closeButton = UIBarButtonItem(
            title: Strings.Generic.close,
            style: .plain,
            target: list,
            action: #selector(TPPAccountList.closeTapped)
        )
        closeButton.accessibilityLabel = Strings.Generic.close
        closeButton.accessibilityIdentifier = AccessibilityID.Libraries.addLibraryCloseButton
        list.navigationItem.leftBarButtonItem = closeButton
        return UINavigationController(rootViewController: list)
    }

    private var onClose: (() -> Void)?

    @objc private func closeTapped() {
        onClose?()
    }

    @available(*, unavailable)
    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = TPPConfiguration.backgroundColor()
        title = datasource.title

        if #available(iOS 13.0, *) {
            isModalInPresentation = requiresSelectionBeforeDismiss
        }

        setupUI()

        if accountsManager.accountsHaveLoaded {
            finishConfiguration()
        } else {
            showLoading()
        }

        // Always call loadCatalogs: if data is already in memory this returns immediately
        // and triggers a silent background refresh when the cache is stale (>5 min).
        accountsManager.loadCatalogs { [weak self] success in
            DispatchQueue.main.async {
                guard let self else { return }
                self.hideLoading()
                success ? self.finishConfiguration() : self.showLoadingFailureAlert()
                self.datasource.loadData()
                self.tableView.reloadData()
            }
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        attachPullToRefreshIfNeeded()
    }

    /// Attaching a refresh control starts a UIKit reveal animation. When the
    /// view loads inside a sheet's presentation (a navigation controller in a
    /// SwiftUI sheet loads it while sizing), that animation also takes the
    /// sheet's own transition animation, and the sheet ignores touches until it
    /// ends. After the list has appeared no transition is in flight.
    private func attachPullToRefreshIfNeeded() {
        guard tableView.refreshControl == nil else { return }
        let refreshControl = UIRefreshControl()
        refreshControl.addTarget(self, action: #selector(pullToRefresh), for: .valueChanged)
        tableView.refreshControl = refreshControl
    }

    private func catalogDidLoad() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isViewLoaded else { return }
            self.datasource.loadData()
            self.tableView.reloadData()
        }
    }

    @objc private func pullToRefresh() {
        accountsManager.clearCache()
        accountsManager.loadCatalogs { [weak self] success in
            DispatchQueue.main.async {
                guard let self else { return }
                self.tableView.refreshControl?.endRefreshing()
                if success {
                    self.datasource.loadData()
                    self.tableView.reloadData()
                } else {
                    self.showLoadingFailureAlert()
                }
            }
        }
    }

    private func setupUI() {
        let stackView = UIStackView()
        stackView.axis = .vertical
        stackView.translatesAutoresizingMaskIntoConstraints = false

        searchBar = Self.makeSearchBar(delegate: datasource)

        tableView = UITableView(frame: .zero, style: .grouped)
        tableView.delegate = self
        tableView.dataSource = self
        tableView.estimatedRowHeight = estimatedRowHeight
        tableView.backgroundColor = TPPConfiguration.backgroundColor()
        tableView.register(TPPAccountListCell.self, forCellReuseIdentifier: TPPAccountListCell.reuseIdentifier)

        stackView.addArrangedSubview(searchBar)
        stackView.addArrangedSubview(tableView)
        view.addSubview(stackView)

        stackView.autoPinEdge(toSuperviewMargin: .top)
        stackView.autoPinEdgesToSuperviewEdges(with: .zero, excludingEdge: .top)
    }

    /// The search bar above the library list.
    static func makeSearchBar(delegate: UISearchBarDelegate) -> UISearchBar {
        let searchBar = UISearchBar()
        searchBar.backgroundColor = TPPConfiguration.backgroundColor()
        searchBar.delegate = delegate
        searchBar.placeholder = Strings.Generic.search
        searchBar.searchTextField.accessibilityLabel = Strings.TPPWelcomeScreenViewController.findYourLibrary
        return searchBar
    }

    private func finishConfiguration() {
        datasource.delegate = self
        tableView.reloadData()
    }

    private func showLoading() {
        let spinner = UIActivityIndicatorView(style: .large)
        spinner.startAnimating()
        spinner.center = view.center
        view.addSubview(spinner)
        loadingView = spinner
    }

    private func hideLoading() {
        loadingView?.stopAnimating()
        loadingView?.removeFromSuperview()
        loadingView = nil
    }

    private func showLoadingFailureAlert() {
        let alert = TPPAlertUtils.alert(
            title: nil,
            message: "We can’t get your library right now. Please close and reopen the app to try again.",
            style: .cancel
        )
        present(alert, animated: true)
    }
}

// MARK: - UITableViewDelegate/DataSource
extension TPPAccountList: UITableViewDelegate, UITableViewDataSource {
    func numberOfSections(in tableView: UITableView) -> Int {
        numberOfSections
    }

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        UITableView.automaticDimension
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        let selectedAccount = datasource.account(at: indexPath)
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.completion(selectedAccount)
        }
    }

    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        UIView()
    }

    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        section == 0 ? 0 : sectionHeaderSize
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        datasource.accounts(in: section)
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        guard let cell = tableView.dequeueReusableCell(withIdentifier: TPPAccountListCell.reuseIdentifier, for: indexPath) as? TPPAccountListCell else {
            return UITableViewCell()
        }
        let account = datasource.account(at: indexPath)

        // Check cache synchronously and set image directly on cell to prevent gaps
        if let cachedImage = account.imageCache.get(for: account.uuid) {
            // Update account's logo if needed for consistency
            if account.logo.size != cachedImage.size {
                account.logo = cachedImage
            }
            cell.customImageView.image = cachedImage
        } else {
            // Set default logo while loading
            cell.customImageView.image = account.logo
            // Trigger async loading if not already in progress
            loadLogoIfNeeded(for: account, at: indexPath)
        }

        cell.customTextlabel.text = account.name
        cell.customDetailLabel.text = account.subtitle

        if let subtitle = account.subtitle, !subtitle.isEmpty {
            cell.accessibilityLabel = "\(account.name). \(subtitle)"
        } else {
            cell.accessibilityLabel = account.name
        }

        return cell
    }

    private func loadLogoIfNeeded(for account: Account, at indexPath: IndexPath) {
        guard !accountsLoadingLogos.contains(account.uuid) else { return }
        guard account.logoUrl != nil else { return }

        accountsLoadingLogos.insert(account.uuid)
        account.logoDelegate = self
        account.loadLogo()
    }
}

// MARK: - DataSourceDelegate
extension TPPAccountList: @preconcurrency DataSourceDelegate {
    func refresh() {
        tableView.reloadData()
    }
}

extension TPPAccountList: @preconcurrency AccountLogoDelegate {
    func logoDidUpdate(in account: Account, to newLogo: UIImage) {
        accountsLoadingLogos.remove(account.uuid)
        if let indexPath = datasource.indexPath(for: account),
           tableView.indexPathsForVisibleRows?.contains(indexPath) == true {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                // Only update if cell is still visible
                if let cell = self.tableView.cellForRow(at: indexPath) as? TPPAccountListCell {
                    cell.customImageView.image = newLogo
                }
            }
        }
    }
}
