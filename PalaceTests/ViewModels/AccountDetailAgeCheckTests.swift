//
//  AccountDetailAgeCheckTests.swift
//  PalaceTests
//
//  The Age Verification row in Settings acts on how the age check ended.
//  Closing the sheet without an answer must leave the patron's downloads and
//  shelf alone; only an under-age answer removes them.
//

import XCTest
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
        ageCheck = nil
        appContainer = nil
        super.tearDown()
    }

    func testPerformAgeCheck_WhenSheetIsDismissed_KeepsDownloadsAndShelf() async throws {
        let viewModel = makeViewModel()
        viewModel.performAgeCheck()

        try ageCheck.finish(with: .dismissed)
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

    // MARK: - Helpers

    private func makeViewModel() -> AccountDetailViewModel {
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
            ageCheck: ageCheck,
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
