//
//  AccountDetailViewModel.swift
//  Palace
//
//  Copyright © 2025 The Palace Project. All rights reserved.
//

import SwiftUI
import PalacePreferences
import Combine
import LocalAuthentication
import PalaceLogging
import PalaceNetwork
import PalaceAuth
import PalaceBookRegistry
import os

@MainActor
class AccountDetailViewModel: NSObject, ObservableObject {
    typealias DisplayStrings = Strings.Settings

    // MARK: - Constants

    private enum Constants {
        // Timeout for DRM processing AFTER WebView dismisses (not during WebView display)
        static let drmProcessingTimeoutSeconds: UInt64 = 60_000_000_000 // 60 seconds
        static let maxUsernameLength = 25
    }

    /// Task for tracking sign-in timeout (can be cancelled when WebView is still displayed)
    private var signInTimeoutTask: Task<Void, Never>?

    // MARK: - Published Properties

    @Published var usernameText = "" {
        didSet {
            let typed = usernameText.trimmingCharacters(in: .whitespacesAndNewlines)
            typedCredentials.withLock { $0.username = typed }
        }
    }
    @Published var pinText = "" {
        didSet {
            let typed = pinText.trimmingCharacters(in: .whitespacesAndNewlines)
            typedCredentials.withLock { $0.pin = typed }
        }
    }

    /// Copy of the two fields above for `NYPLBasicAuthCredentialsProvider`,
    /// whose getters URLSession calls off the main thread. Sign-in reads the
    /// barcode and PIN only from here, both to send and to store, so the
    /// surrounding whitespace a paste brings is trimmed once, here. The fields
    /// keep the text as typed.
    private nonisolated let typedCredentials = OSAllocatedUnfairLock(
        initialState: (username: "", pin: ""))
    @Published var isLoading = false
    @Published var isLoadingAuth = false
    @Published var isPINHidden = true
    @Published var isSyncEnabled = false
    @Published var showAgeVerification = false
    @Published var errorMessage: String?
    @Published var showingAlert = false
    @Published var alertTitle = ""
    @Published var alertMessage = ""
    @Published var tableData: [[CellType]] = []
    @Published var barcodeImage: UIImage?
    @Published var showBarcode = false
    @Published var isSigningOut = false

    // MARK: - Properties

    var businessLogic: TPPSignInBusinessLogic
    var frontEndValidator: TPPUserAccountFrontEndValidation?
    private let libraryAccountID: String
    private let accountsManager: AccountsManager
    private let bookRegistry: TPPBookRegistryProvider
    private let downloadCenter: MyBooksDownloadCenter
    private let settings: TPPSettings
    private let userAccountPublisher: UserAccountPublisher
    private let drmAuthorizerProvider: () -> TPPDRMAuthorizing?
    /// The age check behind the Age Verification row; defaults to the manager's.
    private let ageCheck: TPPAgeCheckVerifying
    /// Removes a library's downloads and shelf after an under-age answer.
    private let resetLibraryContent: (String) -> Void
    /// Source of the credential snapshot read by `accountDidChange()` and init.
    /// Defaults to the live keychain-backed path
    /// (`accountsManager.userAccount(for:).credentialSnapshot()`); injectable so
    /// the signed-in derivation can be exercised without keychain. Mirrors
    /// `drmAuthorizerProvider`.
    private let credentialSnapshotProvider: (String) -> TPPUserAccount.CredentialSnapshot
    private var cancellables = Set<AnyCancellable>()
    var forceEditability = false

    // MARK: - Computed Properties

    var selectedAccount: Account? {
        businessLogic.libraryAccount
    }

    /// Caller-snapshotted context for the report-issue composer.
    var problemReportContext: SupportReportContext {
        accountsManager.problemReportContext(forLibrary: selectedAccount?.uuid)
    }

    var selectedUserAccount: TPPUserAccount {
        businessLogic.userAccount
    }

    @Published var isSignedIn: Bool = false

    var canSignIn: Bool {
        // Browser-based auths don't collect credentials on-device — the Sign In
        // button just kicks off the WebView / ASWebAuthenticationSession, so
        // canSignIn must be true unconditionally. Missing `.isOidc` here
        // blocks OIDC sign-in; the symmetric check is in
        // AccountDetailView.shouldShowSignInPrompt.
        if businessLogic.selectedAuthentication?.isOauth == true ||
            businessLogic.selectedAuthentication?.isSaml == true ||
            businessLogic.selectedAuthentication?.isOidc == true {
            return true
        }

        let barcodeHasText = !usernameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let pinHasText = !pinText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        let pinIsNotRequired = businessLogic.selectedAuthentication.map { $0.pinKeyboard == .none } ?? true

        let result = (barcodeHasText && pinHasText) || (barcodeHasText && pinIsNotRequired)

        return result
    }

    /// Whether the page shows the single browser sign-in prompt instead of the
    /// account list. Only browser-based auths have that prompt.
    var shouldShowSignInPrompt: Bool {
        !isSignedIn && businessLogic.selectedAuthentication?.isBrowserBased == true
    }

    var libraryName: String {
        selectedAccount?.name ?? ""
    }

    var libraryLogo: UIImage? {
        selectedAccount?.logo
    }

    // MARK: - Initialization

    /// When true, stale credentials count as signed out, so the page offers
    /// sign-in and signIn() proceeds instead of confirming sign-out. Set by
    /// SignInModalView for re-auth flows triggered by 401 responses.
    var forceReauthMode: Bool = false

    /// Called when a sign-in started on this page completes, with the
    /// account's resulting state. The re-auth sheet closes on it.
    var onSignInCompleted: ((TPPAccountAuthState) -> Void)?

    /// Set when a sign-in made on this page completes. Until then the re-auth
    /// sheet keeps its sign-in form (see `displaysSignedIn`).
    private var signInCompletedOnThisPage = false

    convenience init(libraryAccountID: String, appContainer: AppContainer) {
        self.init(
            libraryAccountID: libraryAccountID,
            accountsManager: appContainer.accountsManager,
            bookRegistry: appContainer.bookRegistry,
            downloadCenter: appContainer.downloadCenter,
            settings: appContainer.settings,
            userAccountPublisher: appContainer.userAccountPublisher,
            drmAuthorizerProvider: appContainer.drmAuthorizerProvider,
            signInRedirects: appContainer.signInRedirects.redirects,
            appNetwork: appContainer.networkExecutor
        )
    }

    init(
        libraryAccountID: String,
        accountsManager: AccountsManager,
        bookRegistry: TPPBookRegistryProvider,
        downloadCenter: MyBooksDownloadCenter,
        settings: TPPSettings,
        userAccountPublisher: UserAccountPublisher,
        drmAuthorizerProvider: @escaping () -> TPPDRMAuthorizing?,
        credentialSnapshotProvider: ((String) -> TPPUserAccount.CredentialSnapshot)? = nil,
        signInRedirects: AnyPublisher<URL, Never> = Empty().eraseToAnyPublisher(),
        appNetwork: SignInAppNetworking,
        ageCheck: TPPAgeCheckVerifying? = nil,
        resetLibraryContent: ((String) -> Void)? = nil
    ) {
        self.libraryAccountID = libraryAccountID
        self.ageCheck = ageCheck ?? accountsManager.ageCheck
        self.resetLibraryContent = resetLibraryContent ?? { [downloadCenter, bookRegistry] uuid in
            downloadCenter.reset(uuid)
            (bookRegistry as? TPPBookRegistry)?.reset(uuid)
        }
        self.accountsManager = accountsManager
        self.bookRegistry = bookRegistry
        self.downloadCenter = downloadCenter
        self.settings = settings
        self.userAccountPublisher = userAccountPublisher
        self.drmAuthorizerProvider = drmAuthorizerProvider
        self.credentialSnapshotProvider = credentialSnapshotProvider ?? { [accountsManager] id in
            accountsManager.userAccount(for: id).credentialSnapshot()
        }
        self.businessLogic = TPPSignInBusinessLogic(
            libraryAccountID: libraryAccountID,
            libraryAccountsProvider: accountsManager,
            urlSettingsProvider: settings,
            bookRegistry: (bookRegistry as? TPPBookRegistrySyncing) ?? { preconditionFailure("bookRegistry must conform to TPPBookRegistrySyncing") }(),
            bookDownloadsCenter: downloadCenter,
            userAccountProvider: TPPUserAccount.self,
            uiDelegate: nil,
            drmAuthorizer: nil,
            appNetwork: appNetwork
        )

        let snapshot = self.credentialSnapshotProvider(libraryAccountID)
        self.isSignedIn = Self.showsSignedIn(snapshot, forceReauthMode: false)

        super.init()

        let drmAuthorizer = drmAuthorizerProvider()

        let networkExecutor = TPPNetworkExecutor(
            credentialsProvider: self,
            cachingStrategy: .ephemeral,
            delegateQueue: OperationQueue.main
        )

        self.businessLogic = TPPSignInBusinessLogic(
            libraryAccountID: libraryAccountID,
            libraryAccountsProvider: accountsManager,
            urlSettingsProvider: settings,
            bookRegistry: (bookRegistry as? TPPBookRegistrySyncing) ?? { preconditionFailure("bookRegistry must conform to TPPBookRegistrySyncing") }(),
            bookDownloadsCenter: downloadCenter,
            userAccountProvider: TPPUserAccount.self,
            networkExecutor: networkExecutor,
            uiDelegate: self,
            drmAuthorizer: drmAuthorizer,
            appNetwork: appNetwork
        )
        businessLogic.signInRedirects = { signInRedirects }

        if let account = selectedAccount {
            frontEndValidator = TPPUserAccountFrontEndValidation(
                account: account,
                validationContext: businessLogic,
                inputProvider: self
            )
        }

        setupObservers()
        loadInitialData()
    }

    // MARK: - Setup

    private func setupObservers() {
        // `.receive(on: RunLoop.main)` is REQUIRED, not cosmetic: this sink
        // closure is `@MainActor`-isolated (the view model is `@MainActor`), and
        // the account sends its changes on WHATEVER thread `setAuthToken` runs
        // on — notably a BACKGROUND queue during the token-refresh-before-
        // playback path (`TPPNetworkExecutor.executeTokenRefresh` →
        // `TPPUserAccount.notifyAccountDidChange`). Without the hop, Combine runs
        // the `@MainActor` closure on that background queue and Swift 6 traps
        // (`dispatch_assert_queue_fail`) — it crashed audiobook startup. The
        // subscription is to this library's account only, so a token refresh
        // in another library does not redraw the page. Sign-out is one of
        // these changes.
        accountsManager.userAccount(for: libraryAccountID).changes
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.accountDidChange() }
            .store(in: &cancellables)

        // Listen for account switches to refresh sign-in state
        accountsManager.currentLibraryChangePublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.accountDidChange() }
            .store(in: &cancellables)

        // A second refresh signal. The account change depends on the full
        // sign-in or sign-out pipeline completing; if that pipeline stops (or
        // lengthens, as SAML SLO does), `UserAccountPublisher.$hasCredentials`,
        // the @Published source of truth for credential state, still
        // refreshes the page.
        userAccountPublisher.$hasCredentials
            .receive(on: RunLoop.main)
            .removeDuplicates()
            .sink { [weak self] _ in self?.accountDidChange() }
            .store(in: &cancellables)
    }

    private func loadInitialData() {
        isLoadingAuth = true

        if businessLogic.libraryAccount?.details != nil {
            // [weak self]: this init Task must not keep the view-model alive past
            // its own scope (defense-in-depth alongside the responder
            // weak-credentialsProvider cycle break).
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.setupViews()
                self.accountDidChange()
                self.isLoadingAuth = false
            }
        } else {
            businessLogic.ensureAuthenticationDocumentIsLoaded { [weak self] success in
                Task { @MainActor in
                    guard let self else { return }
                    self.isLoadingAuth = false

                    if success {
                        self.setupViews()
                        self.accountDidChange()
                    } else {
                        self.showError(
                            title: Strings.Error.connectionFailed,
                            message: NSLocalizedString("Please check your connection and try again.", comment: "")
                        )
                    }
                }
            }
        }
    }

    private func setupViews() {
        isSyncEnabled = selectedAccount?.details?.syncPermissionGranted ?? false
        // For multi-auth libraries (e.g. SAML + basic-auth fallback), prefer
        // the WebView-based auth as the default so the sign-in prompt shows
        // the single IdP button instead of inline credential fields.
        businessLogic.selectPreferredAuthIfNeeded()
        setupTableData()
        loadBarcodeIfNeeded()
    }

    private func loadBarcodeIfNeeded() {
        guard businessLogic.librarySupportsBarcodeDisplay(),
              isSignedIn,
              let libraryName = selectedAccount?.name,
              let identifier = selectedUserAccount.authorizationIdentifier else {
            barcodeImage = nil
            return
        }

        let barcode = TPPBarcode(library: libraryName)
        barcodeImage = barcode.image(fromString: identifier)
    }

    // MARK: - Table Data Setup

    private func setupTableData() {
        let section0 = accountInfoSection()
        var sections: [[CellType]] = [section0]

        if businessLogic.shouldShowSyncButton() {
            sections.append([.syncButton])
        }

        if businessLogic.registrationIsPossible() {
            sections.insert([.registration], at: 1)
        }

        var aboutSection: [CellType] = []
        if selectedAccount?.details?.getLicenseURL(.privacyPolicy) != nil {
            aboutSection.append(.privacyPolicy)
        }
        if selectedAccount?.details?.getLicenseURL(.contentLicenses) != nil {
            aboutSection.append(.contentLicense)
        }
        if businessLogic.shouldShowSyncButton() {
            aboutSection.append(.advancedSettings)
        }

        if selectedAccount?.hasSupportOption == true {
            sections.append([.reportIssue])
        }

        if !aboutSection.isEmpty {
            sections.append(aboutSection)
        }

        tableData = sections.filter { !$0.isEmpty }
    }

    private func accountInfoSection() -> [CellType] {
        var workingSection: [CellType] = []

        if businessLogic.selectedAuthentication?.needsAgeCheck == true {
            return [.ageCheck]
        }

        guard businessLogic.selectedAuthentication?.needsAuth != false else {
            return []
        }

        if let selectedAuth = businessLogic.selectedAuthentication, isSignedIn {
            workingSection = cellsForAuthMethod(selectedAuth)
        } else if !isSignedIn && businessLogic.libraryCollectsCredentials {
            // Whether to offer credential fields is a question about the
            // LIBRARY this page is bound to, which Settings opens for any
            // library the patron taps. `TPPUserAccount.needsAuth` answered it
            // from the auth definition stored at sign-in, so it was false for
            // exactly the libraries the form exists for: the ones the patron
            // has not signed into yet. A library the patron HAS
            // signed into already took this arm, so the rows below — the
            // method list, the password-reset link — are what that page has
            // always shown; they now appear on a first sign-in too.
            if businessLogic.isSamlPossible() {
                workingSection.append(.infoHeader(Strings.AccountDetail.signInMessage(libraryName: libraryName)))
            }

            if let details = businessLogic.libraryAccount?.details,
               details.auths.count > 1,
               details.defaultAuth?.isToken == false {
                for auth in details.auths {
                    workingSection.append(.authMethod(auth))
                    if auth.methodDescription == businessLogic.selectedAuthentication?.methodDescription {
                        workingSection.append(contentsOf: cellsForAuthMethod(auth))
                    }
                }
            } else if let firstAuth = businessLogic.libraryAccount?.details?.auths.first {
                workingSection.append(contentsOf: cellsForAuthMethod(firstAuth))
            } else if let selectedAuth = businessLogic.selectedAuthentication {
                workingSection.append(contentsOf: cellsForAuthMethod(selectedAuth))
            }

            if businessLogic.canResetPassword {
                workingSection.append(.passwordReset)
            }
        } else if let selectedAuth = businessLogic.selectedAuthentication {
            workingSection.append(contentsOf: cellsForAuthMethod(selectedAuth))
        }

        if businessLogic.librarySupportsBarcodeDisplay() {
            workingSection.insert(.barcodeImage, at: 0)
        }

        return workingSection
    }

    private func cellsForAuthMethod(_ auth: AccountDetails.Authentication) -> [CellType] {
        // Browser-based auths (OAuth, OIDC): no on-device credentials to show.
        // Sign-in happens in a WebView / ASWebAuthenticationSession; the
        // account detail list only needs the Sign In / Sign Out button.
        // OIDC was missing here, so signed-in OIDC accounts were rendering
        // the barcode/PIN/sign-in cells inappropriately.
        if auth.isOauth || auth.isOidc {
            return [.logInSignOut]
        }

        if auth.isSaml && isSignedIn {
            return [.logInSignOut]
        }

        if auth.isSaml {
            return (auth.samlIdps ?? []).map { CellType.samlIDP($0) }
        }

        if auth.pinKeyboard != .none {
            return [.barcode, .pin, .logInSignOut]
        }

        return [.barcode, .logInSignOut]
    }

    // Reset moved to Developer Settings → Support tier (was Firebase-gated reset_account_enabled).

    // MARK: - Actions

    func signIn() {
        // Allow re-auth when credentials are stale (e.g., OIDC token expired).
        // Without forceReauthMode, tapping "Sign In" with stale credentials
        // would show sign-out confirmation instead of the auth flow.
        let isReauth = forceReauthMode && selectedUserAccount.authState == .credentialsStale
        guard !isSignedIn || isReauth else {
            isSigningOut = true
            confirmSignOut()
            return
        }

        isSigningOut = false

        // Browser-based auth (OAuth, OIDC) opens directly without
        // on-device credential collection. SAML goes through samlHelper
        // (also a WebView, but routed via the default logIn() switch).
        // This view model is the outermost UI boundary: SwiftUI actions are
        // synchronous closures, so the sign-in is started in a `Task` here
        // rather than pushing `async` further out into the views. Inside the
        // Task the work runs on the main actor by construction.
        if businessLogic.selectedAuthentication?.isOauth == true ||
           businessLogic.selectedAuthentication?.isOidc == true {
            Task { await businessLogic.logIn() }
            return
        }

        guard canSignIn else { return }

        if let tokenURL = selectedUserAccount.authDefinition?.tokenURL {
            Task { await businessLogic.logIn(with: tokenURL) }
        } else {
            Task { await businessLogic.logIn() }
        }
    }

    func signOut() {
        isSigningOut = true
        guard let alert = businessLogic.logOutOrWarn() else { return }
        TPPPresentationUtils.safelyPresent(alert, animated: true)
    }

    /// Entry point for the Sign Out button. Presents a confirmation alert so
    /// the user does not get signed out by an accidental tap.
    /// Confirmed sign-outs route through signOut() → logOutOrWarn(), which
    /// preserves the secondary sync/DRM-in-progress warning.
    func confirmSignOut() {
        TPPPresentationUtils.safelyPresent(makeSignOutConfirmationAlert(), animated: true)
    }

    func makeSignOutConfirmationAlert() -> UIAlertController {
        let alert = UIAlertController(
            title: DisplayStrings.signOut,
            message: nil,
            preferredStyle: .alert
        )

        alert.addAction(UIAlertAction(
            title: DisplayStrings.signOut,
            style: .destructive,
            handler: { [weak self] _ in self?.signOut() }
        ))

        alert.addAction(UIAlertAction(
            title: Strings.Generic.cancel,
            style: .cancel
        ))

        return alert
    }

    func togglePINVisibility() {
        guard !pinText.isEmpty && isPINHidden else {
            isPINHidden.toggle()
            return
        }

        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
            isPINHidden.toggle()
            return
        }

        context.evaluatePolicy(
            .deviceOwnerAuthentication,
            localizedReason: DisplayStrings.authenticateToRevealPIN
        ) { [weak self] success, error in
            Task { @MainActor in
                if success {
                    self?.isPINHidden.toggle()
                } else if let error {
                    TPPErrorLogger.logError(error, summary: "Error while trying to show/hide the PIN", metadata: nil)
                }
            }
        }
    }

    func updateSync(enabled: Bool) {
        selectedAccount?.details?.syncPermissionGranted = enabled
    }

    func scanBarcode() {
        #if !OPENEBOOKS
        TPPBarcode.presentScanner { [weak self] resultString in
            Task { @MainActor in
                self?.usernameText = resultString ?? ""
            }
        }
        #endif
    }

    func resetPassword() {
        businessLogic.resetPassword()
    }

    func performAgeCheck() {
        guard let account = selectedAccount else { return }

        ageCheck.checkCurrentAccountAge(
            userAccountProvider: selectedUserAccount,
            currentLibraryAccountProvider: businessLogic,
            outcome: { [weak self] outcome in
                Task { @MainActor in
                    // No answer (sheet closed, or the check could not run):
                    // keep the patron's downloads and shelf, row unverified.
                    guard outcome != .unanswered else { return }
                    let aboveAgeLimit = outcome == .aboveAgeLimit
                    account.details?.userAboveAgeLimit = aboveAgeLimit
                    if !aboveAgeLimit {
                        self?.resetLibraryContent(account.uuid)
                    }
                    self?.setupTableData()
                    self?.accountsManager.requestCurrentLibraryRefresh()
                }
            }
        )
    }

    func selectAuthMethod(_ auth: AccountDetails.Authentication) {
        businessLogic.selectedIDP = nil
        businessLogic.selectedAuthentication = auth
        setupTableData()
    }

    func selectSAMLIDP(_ idp: OPDS2SamlIDP) {
        businessLogic.selectedIDP = idp
        Task { await businessLogic.logIn() }
    }

    func openRegistration() {
        businessLogic.startRegularCardCreation { [weak self] navVC, error in
            Task { @MainActor in
                if let error {
                    self?.showError(
                        title: Strings.Generic.error,
                        message: error.localizedDescription
                    )
                    return
                }

                guard let navVC else { return }

                navVC.navigationBar.topItem?.leftBarButtonItem = UIBarButtonItem(
                    title: Strings.Generic.back,
                    style: .plain,
                    target: self,
                    action: #selector(self?.dismissRegistration)
                )
                navVC.modalPresentationStyle = .formSheet
                TPPPresentationUtils.safelyPresent(navVC, animated: true)
            }
        }
    }

    @objc private func dismissRegistration() {
        guard let presented = UIApplication.shared.mainKeyWindow?.rootViewController?.presentedViewController else {
            return
        }
        presented.dismiss(animated: true)
    }

    /// While signed out the fields hold what the patron is typing, so they are
    /// rewritten only when the signed-in state changes. While signed in they
    /// show the stored credentials and follow every change.
    private func accountDidChange() {
        let snapshot = credentialSnapshotProvider(libraryAccountID)

        let newSignedIn = displaysSignedIn(snapshot)

        let stateChanged = isSignedIn != newSignedIn
        if stateChanged {
            Log.debug(#file, "isSignedIn: \(isSignedIn)->\(newSignedIn), authState=\(snapshot.authState)")
        }

        if stateChanged || newSignedIn {
            applySignedInState(newSignedIn, snapshot: snapshot)
        } else {
            setupTableData()
            loadBarcodeIfNeeded()
        }
    }

    /// Whether the page presents the stored credentials as a signed-in account.
    /// In the re-auth sheet, credentials the server refused count as signed out
    /// so the patron gets an editable form. Elsewhere they still show
    /// as signed in so Sign Out stays reachable.
    static func showsSignedIn(_ snapshot: TPPUserAccount.CredentialSnapshot, forceReauthMode: Bool) -> Bool {
        guard snapshot.hasCredentials, snapshot.authState != .loggedOut else { return false }
        return !(forceReauthMode && snapshot.authState == .credentialsStale)
    }

    /// `showsSignedIn` for this page. Once the re-auth sheet offers its form,
    /// it keeps the form until a sign-in made on it completes: another request
    /// the server accepts can mark the refused credentials signed in again,
    /// and the patron must still be able to enter new ones.
    private func displaysSignedIn(_ snapshot: TPPUserAccount.CredentialSnapshot) -> Bool {
        let signedIn = Self.showsSignedIn(snapshot, forceReauthMode: forceReauthMode)
        if forceReauthMode, signedIn, !isSignedIn, !signInCompletedOnThisPage {
            return false
        }
        return signedIn
    }

    private func applySignedInState(_ signedIn: Bool, snapshot: TPPUserAccount.CredentialSnapshot) {
        isSignedIn = signedIn

        if isSignedIn {
            usernameText = snapshot.barcode ?? ""
            pinText = snapshot.pin ?? ""
        } else {
            usernameText = ""
            pinText = ""
        }

        setupTableData()
        loadBarcodeIfNeeded()
    }

    private func showError(title: String, message: String) {
        alertTitle = title
        alertMessage = message
        showingAlert = true
    }

    /// Re-reads the credentials when the page appears and applies them only
    /// if the signed-in state changed; otherwise the page is left as it is.
    func refreshSignInState() {
        let snapshot = credentialSnapshotProvider(libraryAccountID)
        let signedIn = displaysSignedIn(snapshot)

        if signedIn != isSignedIn {
            applySignedInState(signedIn, snapshot: snapshot)
        }
    }
}

// MARK: - CellType Enum

enum CellType: Hashable {
    case advancedSettings
    case ageCheck
    case barcodeImage
    case barcode
    case pin
    case logInSignOut
    case registration
    case syncButton
    case about
    case privacyPolicy
    case contentLicense
    case reportIssue
    case passwordReset
    case authMethod(AccountDetails.Authentication)
    case samlIDP(OPDS2SamlIDP)
    case infoHeader(String)

    func hash(into hasher: inout Hasher) {
        switch self {
        case .advancedSettings:
            hasher.combine("advancedSettings")
        case .ageCheck:
            hasher.combine("ageCheck")
        case .barcodeImage:
            hasher.combine("barcodeImage")
        case .barcode:
            hasher.combine("barcode")
        case .pin:
            hasher.combine("pin")
        case .logInSignOut:
            hasher.combine("logInSignOut")
        case .registration:
            hasher.combine("registration")
        case .syncButton:
            hasher.combine("syncButton")
        case .about:
            hasher.combine("about")
        case .privacyPolicy:
            hasher.combine("privacyPolicy")
        case .contentLicense:
            hasher.combine("contentLicense")
        case .reportIssue:
            hasher.combine("reportIssue")
        case .passwordReset:
            hasher.combine("passwordReset")
        case .authMethod(let auth):
            hasher.combine("authMethod-\(auth.methodDescription ?? "")")
        case .samlIDP(let idp):
            hasher.combine("samlIDP-\(idp.displayName ?? "")")
        case .infoHeader(let text):
            hasher.combine("infoHeader-\(text)")
        }
    }

    static func == (lhs: CellType, rhs: CellType) -> Bool {
        lhs.hashValue == rhs.hashValue
    }
}

// MARK: - NYPLUserAccountInputProvider

extension AccountDetailViewModel: @preconcurrency NYPLUserAccountInputProvider {
    // `@preconcurrency`: this type is @MainActor, but the protocol's requirements
    // are non-isolated, so the @MainActor witnesses 'cross into main actor-isolated
    // code' under Swift 6. The conformance's callers (sign-in business logic / UIKit
    // input providers) deliver on the main thread by contract, so relaxing the
    // isolation check here is behavior-preserving. No logic change.
    var usernameTextField: UITextField? {
        get { nil }
        set { }
    }

    var PINTextField: UITextField? {
        get { nil }
        set { }
    }
}

// MARK: - TPPSignInOutBusinessLogicUIDelegate

extension AccountDetailViewModel: @preconcurrency TPPSignInOutBusinessLogicUIDelegate {
    // `@preconcurrency`: this type is @MainActor, but the protocol's requirements
    // are non-isolated, so the @MainActor witnesses 'cross into main actor-isolated
    // code' under Swift 6. The conformance's callers (sign-in business logic / UIKit
    // input providers) deliver on the main thread by contract, so relaxing the
    // isolation check here is behavior-preserving. No logic change.
    var context: String {
        "Settings Tab"
    }

    func businessLogicWillSignIn(_ businessLogic: TPPSignInBusinessLogic) {
        isLoading = true
        isSigningOut = false

        // Cancel any existing timeout
        signInTimeoutTask?.cancel()
        signInTimeoutTask = nil

        // For browser-based auth (SAML, OAuth, OIDC), don't start a timeout here -
        // the user will be in a WebView / ASWebAuthenticationSession.
        // The timeout starts when the browser session dismisses.
        let isBrowserBasedAuth = businessLogic.selectedAuthentication?.isBrowserBased == true

        if !isBrowserBasedAuth {
            startDRMProcessingTimeout()
        }
    }

    /// Starts a timeout for DRM processing. For SAML/OAuth, this is called after the
    /// WebView dismisses. For username/password, it's called immediately.
    func startDRMProcessingTimeout() {
        signInTimeoutTask?.cancel()
        signInTimeoutTask = Task {
            try? await Task.sleep(nanoseconds: Constants.drmProcessingTimeoutSeconds)
            if !Task.isCancelled && isLoading {
                await MainActor.run {
                    Log.warn(#file, "DRM processing timeout reached after 60 seconds")
                    isLoading = false
                }
            }
        }
    }

    func businessLogicDidCancelSignIn(_ businessLogic: TPPSignInBusinessLogic) {
        signInTimeoutTask?.cancel()
        signInTimeoutTask = nil
        isLoading = false
        isSigningOut = false
    }

    func businessLogicDidReceiveCredentials(_ businessLogic: TPPSignInBusinessLogic) {
        // Credentials received from OAuth/SAML - WebView has dismissed, DRM processing starting
        isLoading = true
        startDRMProcessingTimeout()
    }

    func businessLogicDidCompleteSignIn(_ businessLogic: TPPSignInBusinessLogic) {
        signInTimeoutTask?.cancel()
        signInTimeoutTask = nil
        isLoading = false
        isSigningOut = false
        signInCompletedOnThisPage = true
        accountDidChange()
        onSignInCompleted?(credentialSnapshotProvider(libraryAccountID).authState)
    }

    func businessLogic(_ logic: TPPSignInBusinessLogic, didEncounterValidationError error: Error?, userFriendlyErrorTitle title: String?, andMessage message: String?) {
        signInTimeoutTask?.cancel()
        signInTimeoutTask = nil
        isLoading = false
        isSigningOut = false

        if let error = error as? NSError, error.code == NSURLErrorCancelled {
            pinText = ""
        }

        let errorTitle = title ?? Strings.Error.loginErrorTitle
        let errorMessage = message ?? (error?.localizedDescription ?? Strings.Error.unknownRequestError)
        showError(title: errorTitle, message: errorMessage)
    }

    func businessLogicWillSignOut(_ businessLogic: TPPSignInBusinessLogic) {
        isLoading = true
        isSigningOut = true
    }

    func businessLogic(_ logic: TPPSignInBusinessLogic, didEncounterSignOutError error: Error?, withHTTPStatusCode httpStatusCode: Int) {
        isLoading = false
        isSigningOut = false

        let title: String
        let message: String

        // Each arm resolves its own copy. The title used to be a bare
        // identifier localized below, after the arm was chosen; with no `en`
        // table that lookup returned the identifier, and a lookup on a
        // variable has no literal call site to carry a `value:` fallback. The
        // error arm also localized `error.localizedDescription`, which would
        // translate a system message that happened to match a table key.
        if httpStatusCode == 401 {
            title = Strings.Error.signOutUnexpectedCredentialsTitle
            message = Strings.Error.signOutUnexpectedCredentialsMessage
        } else if let error {
            title = Strings.Error.signOutFailedTitle
            message = error.localizedDescription
        } else {
            title = Strings.Error.signOutFailedTitle
            message = Strings.Error.signOutUnknownError
        }

        showError(title: title, message: message)
    }

    func businessLogicDidFinishDeauthorizing(_ logic: TPPSignInBusinessLogic) {
        isLoading = false
        isSigningOut = false
        setupTableData()
        accountDidChange()
    }

    func dismiss(animated flag: Bool, completion: (() -> Void)?) {
        guard var topVC = UIApplication.shared.mainKeyWindow?.rootViewController else {
            return
        }

        // Walk up the presentation chain to find the topmost presented view controller
        while let presented = topVC.presentedViewController {
            topVC = presented
        }

        topVC.dismiss(animated: flag, completion: completion)
    }

    func present(_ viewControllerToPresent: UIViewController, animated flag: Bool, completion: (() -> Void)?) {
        TPPPresentationUtils.safelyPresent(viewControllerToPresent, animated: flag, completion: completion)
    }
}

// MARK: - NYPLBasicAuthCredentialsProvider

extension AccountDetailViewModel: NYPLBasicAuthCredentialsProvider {
    // `nonisolated`: the network layer answers a basic-auth challenge on a
    // URLSession delegate thread, so these read the lock-protected copy rather
    // than the @MainActor text fields.
    nonisolated var username: String? {
        let typed = typedCredentials.withLock { $0.username }
        return typed.isEmpty ? nil : typed
    }

    nonisolated var pin: String? {
        typedCredentials.withLock { $0.pin }
    }
}
