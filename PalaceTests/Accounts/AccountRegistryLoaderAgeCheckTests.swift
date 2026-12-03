//
//  AccountRegistryLoaderAgeCheckTests.swift
//
//  A registry load for an age-gated (COPPA) library waits for the age check
//  inside a DispatchGroup. Closing the age-check sheet must still end that wait,
//  or the library list and catalog never finish loading.
//

import XCTest
import PalaceCatalog
import PalacePreferences
@testable import Palace
import PalaceUtilities
import PalaceAccounts

final class AccountRegistryLoaderAgeCheckTests: PalaceWiringTestCase {

    private var suiteName: String!
    private var settings: TPPSettings!
    private var libraryProvider: TPPCurrentLibraryAccountProviderMock!
    private var choiceStorage: TPPAgeCheckChoiceStorageMock!
    private var presenter: AgeVerificationPresenterSpy!
    private var ageCheck: TPPAgeCheck!
    private var savedUserAboveAgeLimit: Bool?

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "RegistryAgeCheck-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set([String](), forKey: TPPSettings.settingsLibraryAccountsKey)
        settings = TPPSettings(defaults: defaults)

        libraryProvider = TPPCurrentLibraryAccountProviderMock()
        // `userAboveAgeLimit` is persisted per library; pin it so the gate is shown.
        savedUserAboveAgeLimit = libraryProvider.currentAccount?.details?.userAboveAgeLimit
        libraryProvider.currentAccount?.details?.userAboveAgeLimit = false

        choiceStorage = TPPAgeCheckChoiceStorageMock()
        presenter = AgeVerificationPresenterSpy()
        ageCheck = TPPAgeCheck(ageCheckChoiceStorage: choiceStorage,
                               presentAgeVerification: presenter.present)
    }

    override func tearDownWithError() throws {
        if let saved = savedUserAboveAgeLimit {
            libraryProvider.currentAccount?.details?.userAboveAgeLimit = saved
        }
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        #if DEBUG
        AccountStateStore.shared._resetAllForTesting()
        #endif
        ageCheck = nil
        presenter = nil
        choiceStorage = nil
        libraryProvider = nil
        settings = nil
        try super.tearDownWithError()
    }

    /// Closing the age-check sheet without answering ends the load: the
    /// completion runs and the current library is announced as refreshed.
    func testLoadAccountSets_WhenAgeCheckIsDismissed_StillCompletes() async throws {
        let completed = expectation(description: "registry load completes")
        let refreshed = expectation(description: "current library refresh announced")
        let loader = try makeLoader(announceCurrentLibraryRefresh: { refreshed.fulfill() })
        let feed = try feedData(uuids: ["a"])

        loader.loadAccountSetsAndAuthDoc(fromCatalogData: feed, key: "h", isCompleteFeed: true) { success in
            XCTAssertTrue(success)
            completed.fulfill()
        }
        try await waitForPresentation()

        ageCheck.didFailAgeCheck()

        await fulfillment(of: [completed, refreshed], timeout: 5)
    }

    /// An answer through the sheet ends the load as well (unchanged behavior).
    func testLoadAccountSets_WhenAgeCheckIsAnswered_Completes() async throws {
        let completed = expectation(description: "registry load completes")
        let loader = try makeLoader()
        let feed = try feedData(uuids: ["a"])

        loader.loadAccountSetsAndAuthDoc(fromCatalogData: feed, key: "h", isCompleteFeed: true) { _ in
            completed.fulfill()
        }
        try await waitForPresentation()

        ageCheck.didCompleteAgeCheck(Calendar.current.component(.year, from: Date()) - 30)

        await fulfillment(of: [completed], timeout: 5)
    }

    // MARK: - Helpers

    /// The sheet is presented on main after the serial queue queues the handler;
    /// polling main keeps the test independent of that hop's timing.
    private func waitForPresentation() async throws {
        for _ in 0..<200 where presenter.presented.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(presenter.presented.count, 1, "premise: the age check must be presented")
    }

    private func makeLoader(announceCurrentLibraryRefresh: @escaping () -> Void = {}) throws -> AccountRegistryLoader {
        let account = try XCTUnwrap(libraryProvider.currentAccount)
        XCTAssertEqual(account.details?.needsAgeCheck, true, "premise: the fixture library is age-gated")
        let store = AccountRegistryStore<Account>(currentHash: "h")
        // No current library before the load, one after: the load fetches its
        // details and runs the age check, as on first launch.
        let accountCalls = CallCounter()
        let userAccount = TPPUserAccountMock()
        let provider = libraryProvider!
        let loader = AccountRegistryLoader(
            registryCache: FixedRegistryCache(data: nil),
            registryStore: store,
            crawlScheduler: .production,
            settings: settings,
            imageCache: MockImageCache(),
            accountStateStore: AccountStateStore(),
            ageCheck: ageCheck,
            networkExecutorProvider: { ScriptedNetworking(body: nil) },
            currentAccountProvider: { accountCalls.next() == 0 ? nil : account },
            currentAccountIdProvider: { account.uuid },
            accountsForKeyProvider: { store.accounts(forKey: $0) },
            accountProvider: { store.account($0) },
            currentUserAccountProvider: { userAccount },
            driveCurrentAccountAuthDoc: {},
            fetchAuthDocumentWithStateMachine: { _, completion in completion(true) },
            currentLibraryAccountProvider: { provider },
            announceCurrentLibraryRefresh: announceCurrentLibraryRefresh,
            announceCatalogLoaded: {}
        )
        loader.snapshotResourceResolver = NoBundledSnapshot()
        loader.crawlerFetcher = FailingFetcher()
        return loader
    }

    private func feedData(uuids: [String]) throws -> Data {
        try XCTUnwrap(LibraryCatalogMerger.serializeAsCatalogsFeed(
            publications: uuids.map {
                OPDS2Publication(links: [], metadata: .init(id: $0, title: "Library \($0)"), images: nil)
            },
            metadata: OPDS2CatalogsFeed.Metadata(
                adobe_vendor_id: "ThePalaceProject",
                title: "Libraries",
                numberOfItems: uuids.count
            )
        ))
    }
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { defer { count += 1 }; return count } }
}
