//
//  AccountDetailAgeCheckTests.swift
//  PalaceTests
//
//  The Age Verification row in Settings acts on how the age check ended.
//  Closing the sheet without an answer must leave the patron's downloads and
//  shelf alone; only an under-age answer removes them.
//

import XCTest
import Combine
import PalaceCatalog
@testable import Palace

@MainActor
final class AccountDetailAgeCheckTests: PalaceTestCase {

    private var appContainer: AppContainer!
    private var libraryID = ""
    private var seedCleanup: (() -> Void)?
    private var ageCheck: AgeCheckOutcomeSpy!
    private var resetLibraries: [String] = []
    private var savedUserAboveAgeLimit = false

    override func setUpWithError() throws {
        try super.setUpWithError()
        appContainer = makeTestAppContainer()
        let (account, cleanup) = seedAccountIfNeeded(on: appContainer.accountsManager,
                                                     fixtureId: "pp5723-age-check-row")
        libraryID = account.uuid
        seedCleanup = cleanup
        XCTAssertEqual(libraryID, "pp5723-age-check-row", "premise: a fresh fixture library, not a shared one")
        // An age-gated authentication document gives the library details to record the answer on.
        let authDocURL = try XCTUnwrap(Bundle(for: TPPLibraryAccountMock.self)
            .url(forResource: "simplye_authentication_document", withExtension: "json"))
        account.authenticationDocument = try OPDS2AuthenticationDocument.fromData(Data(contentsOf: authDocURL))
        savedUserAboveAgeLimit = account.details?.userAboveAgeLimit ?? false
        account.details?.userAboveAgeLimit = false
        ageCheck = AgeCheckOutcomeSpy()
        resetLibraries = []
    }

    override func tearDown() {
        appContainer.accountsManager.account(libraryID)?.details?.userAboveAgeLimit = savedUserAboveAgeLimit
        seedCleanup?()
        seedCleanup = nil
        #if DEBUG
        AccountStateStore.shared._resetAllForTesting()
        #endif
        ageCheck = nil
        appContainer = nil
        super.tearDown()
    }

    func testPerformAgeCheck_WhenSheetIsDismissed_KeepsDownloadsAndShelf() async throws {
        let viewModel = makeViewModel()
        viewModel.performAgeCheck()

        try ageCheck.finish(with: .unanswered)
        await drainMainActor()

        XCTAssertEqual(resetLibraries, [])
    }

    func testPerformAgeCheck_WhenAnsweredUnderAge_RemovesThatLibrarysDownloadsAndShelf() async throws {
        let viewModel = makeViewModel()
        viewModel.performAgeCheck()

        try ageCheck.finish(with: .belowAgeLimit)
        await drainMainActor()

        XCTAssertEqual(resetLibraries, [libraryID])
    }

    func testPerformAgeCheck_WhenAnsweredOfAge_KeepsDownloadsAndShelf() async throws {
        let viewModel = makeViewModel()
        viewModel.performAgeCheck()

        try ageCheck.finish(with: .aboveAgeLimit)
        await drainMainActor()

        XCTAssertEqual(resetLibraries, [])
        XCTAssertEqual(viewModel.selectedAccount?.details?.userAboveAgeLimit, true)
    }

    /// With the real age check: the library's details never become ready, the
    /// check gives up, and the shelf stays. No sheet was answered.
    func testPerformAgeCheck_WhenLibraryDetailsTimeOut_KeepsDownloadsAndShelf() async throws {
        let account = try XCTUnwrap(appContainer.accountsManager.account(libraryID))
        account._setState(.detailsLoading)
        let presenter = AgeVerificationPresenterSpy()
        let realAgeCheck = TPPAgeCheck(ageCheckChoiceStorage: TPPAgeCheckChoiceStorageMock(),
                                       presentAgeVerification: presenter.present,
                                       readinessTimeout: 0.05)
        let viewModel = makeViewModel(ageCheck: realAgeCheck)

        viewModel.performAgeCheck()
        try await Task.sleep(nanoseconds: 500_000_000)
        realAgeCheck.flushPendingForTests()
        await drainMainQueueAsync()
        await drainMainActor()

        XCTAssertEqual(presenter.presented.count, 0, "premise: the check ends before any sheet")
        XCTAssertEqual(resetLibraries, [])
    }

    /// An answer asks the current library to reload, so the catalog moves to the
    /// feed for that answer.
    func testPerformAgeCheck_WhenAnswered_RefreshesTheLibrary() async throws {
        let viewModel = makeViewModel()
        let recorder = AgeRowEventRecorder(accountsManager: appContainer.accountsManager)
        viewModel.performAgeCheck()

        try ageCheck.finish(with: .aboveAgeLimit)
        await drainMainActor()
        await drainMainQueueAsync()

        XCTAssertTrue(recorder.libraryChanges.contains(.refreshRequested))
    }

    /// An unanswered check does not ask the library to reload.
    func testPerformAgeCheck_WhenUnanswered_DoesNotRefreshTheLibrary() async throws {
        let viewModel = makeViewModel()
        let recorder = AgeRowEventRecorder(accountsManager: appContainer.accountsManager)
        viewModel.performAgeCheck()

        try ageCheck.finish(with: .unanswered)
        await drainMainActor()
        await drainMainQueueAsync()

        XCTAssertFalse(recorder.libraryChanges.contains(.refreshRequested))
    }

    // MARK: - Helpers

    private func makeViewModel(ageCheck: TPPAgeCheckVerifying? = nil) -> AccountDetailViewModel {
        let signedOut = TPPUserAccount.CredentialSnapshot(
            hasCredentials: false, hasAuthToken: false, authState: .loggedOut,
            barcode: nil, pin: nil, authToken: nil, authDefinition: nil, cookies: nil
        )
        return AccountDetailViewModel(
            libraryAccountID: libraryID,
            accountsManager: appContainer.accountsManager,
            bookRegistry: appContainer.bookRegistry,
            downloadCenter: appContainer.downloadCenter,
            settings: appContainer.settings,
            userAccountPublisher: appContainer.userAccountPublisher,
            drmAuthorizerProvider: { nil },
            credentialSnapshotProvider: { _ in signedOut },
            appNetwork: SignInAppNetworkSpy(),
            ageCheck: ageCheck ?? self.ageCheck,
            resetLibraryContent: { [weak self] in self?.resetLibraries.append($0) }
        )
    }

    /// The outcome handler hops to the main actor in a Task; yield until it ran.
    private func drainMainActor() async {
        for _ in 0..<10 { await Task.yield() }
    }
}

/// Records the outcome handler so a test can end the check the way it chooses.
private final class AgeCheckOutcomeSpy: NSObject, TPPAgeCheckVerifying {
    private var pending: ((TPPAgeCheckOutcome) -> Void)?

    func verifyCurrentAccountAgeRequirement(userAccountProvider: TPPUserAccountProvider,
                                            currentLibraryAccountProvider: TPPCurrentLibraryAccountProvider,
                                            completion: ((Bool) -> Void)?) {
        XCTFail("the Settings row must ask for the outcome, not a Bool")
    }

    func checkCurrentAccountAge(userAccountProvider: TPPUserAccountProvider,
                                currentLibraryAccountProvider: TPPCurrentLibraryAccountProvider,
                                outcome: ((TPPAgeCheckOutcome) -> Void)?) {
        pending = outcome
    }

    func finish(with outcome: TPPAgeCheckOutcome) throws {
        let handler = try XCTUnwrap(pending, "premise: performAgeCheck must start an age check")
        pending = nil
        handler(outcome)
    }
}

/// Records current-library events after it is created.
@MainActor
private final class AgeRowEventRecorder {
    private(set) var libraryChanges: [CurrentLibraryChange] = []
    private var cancellables = Set<AnyCancellable>()

    init(accountsManager: AccountsManager) {
        accountsManager.currentLibraryChangePublisher
            .sink { [weak self] change in
                MainActor.assumeIsolated { self?.libraryChanges.append(change) }
            }
            .store(in: &cancellables)
    }
}
