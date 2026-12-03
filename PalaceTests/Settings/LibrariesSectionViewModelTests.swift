//
//  LibrariesSectionViewModelTests.swift
//  PalaceTests
//
//  Covers the MY LIBRARIES view model (PP-917), which PP-5098 relocated from
//  the Settings tab onto the dedicated Libraries screen unchanged:
//  sorted ordering, stale-uuid filter + persistence, current-library
//  deletion guard, secondary-library deletion + FCM token cleanup, and
//  the add-library sheet trigger.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
import Combine
import PalaceCatalog
@testable import Palace

@MainActor
final class LibrariesSectionViewModelTests: XCTestCase {

    private func makeAccount(uuid: String, name: String) -> Account {
        let publication = OPDS2Publication(
            links: [OPDS2Link(href: "https://example.com/\(uuid)/catalog", rel: "http://opds-spec.org/catalog")],
            metadata: OPDS2Publication.Metadata(id: uuid, title: name),
            images: nil
        )
        return Account(publication: publication, imageCache: MockImageCache())
    }

    // MARK: - Current-library changes

    /// A current-library change re-reads the list, so the newly selected
    /// library moves to the top of MY LIBRARIES.
    func test_currentLibraryChange_refreshesWithNewCurrentLibraryFirst() async {
        let alpha = makeAccount(uuid: "alpha", name: "Alpha Library")
        let beta = makeAccount(uuid: "beta", name: "Beta Library")
        let env = FakeLibrariesEnvironment(currentUUID: alpha.uuid, persisted: [alpha, beta])
        env.lookupResponses = [alpha.uuid: alpha, beta.uuid: beta]
        let changes = PassthroughSubject<CurrentLibraryChange, Never>()
        let sut = LibrariesSectionViewModel(environment: env, currentLibraryChanges: changes.eraseToAnyPublisher())
        XCTAssertEqual(sut.accounts.map { $0.uuid }, ["alpha", "beta"], "precondition")

        env.currentUUID = beta.uuid
        changes.send(.selected)
        await drainMainQueueAsync()

        XCTAssertEqual(sut.accounts.map { $0.uuid }, ["beta", "alpha"])
        XCTAssertEqual(sut.currentAccountUUID, "beta")
    }

    // MARK: - refresh()

    func test_refresh_putsCurrentAccountFirstAndSortsOthersByName() {
        let bookshelf = makeAccount(uuid: "bookshelf", name: "Palace Bookshelf")
        let zebra = makeAccount(uuid: "zebra", name: "Zebra Library")
        let alpha = makeAccount(uuid: "alpha", name: "Alpha Library")
        let mid = makeAccount(uuid: "mid", name: "main street")

        let env = FakeLibrariesEnvironment(
            currentUUID: bookshelf.uuid,
            persisted: [zebra, alpha, mid, bookshelf]
        )
        env.lookupResponses = [
            bookshelf.uuid: bookshelf, zebra.uuid: zebra, alpha.uuid: alpha, mid.uuid: mid
        ]

        let sut = LibrariesSectionViewModel(environment: env, currentLibraryChanges: Empty().eraseToAnyPublisher())

        XCTAssertEqual(sut.accounts.map { $0.uuid }, ["bookshelf", "alpha", "mid", "zebra"],
                       "Current account first; remaining sorted case-insensitively by name (Alpha < main street < Zebra).")
        XCTAssertEqual(sut.currentAccountUUID, "bookshelf")
    }

    func test_refresh_filtersUUIDsNotInRegistry_andPersistsCleanedList() {
        let bookshelf = makeAccount(uuid: "bookshelf", name: "Palace Bookshelf")
        let ghost = makeAccount(uuid: "ghost", name: "Ghost Library")
        let kept = makeAccount(uuid: "kept", name: "Kept Library")

        let env = FakeLibrariesEnvironment(
            currentUUID: bookshelf.uuid,
            persisted: [bookshelf, ghost, kept]
        )
        // ghost does NOT resolve via lookup — it's stale.
        env.lookupResponses = [bookshelf.uuid: bookshelf, kept.uuid: kept]

        let sut = LibrariesSectionViewModel(environment: env, currentLibraryChanges: Empty().eraseToAnyPublisher())

        XCTAssertEqual(sut.accounts.map { $0.uuid }, ["bookshelf", "kept"])
        XCTAssertEqual(env.persistedIds, ["bookshelf", "kept"],
                       "Cleaned list must be persisted so the next launch doesn't re-load the ghost UUID.")
    }

    func test_refresh_doesNotPersist_whenNoStaleUUIDs() {
        let a = makeAccount(uuid: "a", name: "A")
        let b = makeAccount(uuid: "b", name: "B")
        let env = FakeLibrariesEnvironment(currentUUID: a.uuid, persisted: [a, b])
        env.lookupResponses = [a.uuid: a, b.uuid: b]

        _ = LibrariesSectionViewModel(environment: env, currentLibraryChanges: Empty().eraseToAnyPublisher())

        XCTAssertNil(env.persistedIds, "No churn → no UserDefaults write.")
    }

    func test_refresh_withNoCurrentAccount_sortsAllAlphabetically() {
        let zebra = makeAccount(uuid: "zebra", name: "Zebra")
        let alpha = makeAccount(uuid: "alpha", name: "Alpha")
        let env = FakeLibrariesEnvironment(currentUUID: nil, persisted: [zebra, alpha])
        env.lookupResponses = [zebra.uuid: zebra, alpha.uuid: alpha]

        let sut = LibrariesSectionViewModel(environment: env, currentLibraryChanges: Empty().eraseToAnyPublisher())

        XCTAssertEqual(sut.accounts.map { $0.uuid }, ["alpha", "zebra"])
        XCTAssertNil(sut.currentAccountUUID)
    }

    // MARK: - isLoading (Settings skeleton gate)

    /// Fresh launch: nothing resolves yet AND the catalog hasn't loaded ⇒ the
    /// MY LIBRARIES skeleton must show instead of a blank list that pops in.
    func test_isLoading_true_whenNoAccountsResolveAndCatalogNotLoaded() {
        let env = FakeLibrariesEnvironment(currentUUID: nil, persisted: [], accountsLoaded: false)

        let sut = LibrariesSectionViewModel(environment: env, currentLibraryChanges: Empty().eraseToAnyPublisher())

        XCTAssertTrue(sut.isLoading,
                      "During hydration (no resolved accounts, catalog not loaded) the section is loading.")
        XCTAssertTrue(sut.accounts.isEmpty)
    }

    /// Once a library resolves, the real row can render — the skeleton must
    /// come down even if the full catalog is still materializing.
    func test_isLoading_false_whenAnAccountResolves_evenIfCatalogNotLoaded() {
        let bookshelf = makeAccount(uuid: "bookshelf", name: "Palace Bookshelf")
        let env = FakeLibrariesEnvironment(currentUUID: bookshelf.uuid,
                                           persisted: [bookshelf],
                                           accountsLoaded: false)
        env.lookupResponses = [bookshelf.uuid: bookshelf]

        let sut = LibrariesSectionViewModel(environment: env, currentLibraryChanges: Empty().eraseToAnyPublisher())

        XCTAssertFalse(sut.isLoading,
                       "A resolved library means real content is available — no skeleton.")
        XCTAssertEqual(sut.accounts.map { $0.uuid }, ["bookshelf"])
    }

    /// Genuinely-empty configuration AFTER the catalog has loaded is NOT a
    /// loading state — the skeleton must not park forever on a user who has no
    /// libraries. Guards the `!accountsHaveLoaded` half of the decision.
    func test_isLoading_false_whenEmptyButCatalogHasLoaded() {
        let env = FakeLibrariesEnvironment(currentUUID: nil, persisted: [], accountsLoaded: true)

        let sut = LibrariesSectionViewModel(environment: env, currentLibraryChanges: Empty().eraseToAnyPublisher())

        XCTAssertFalse(sut.isLoading,
                       "An empty list after the catalog loaded is a real empty state, not a skeleton.")
    }

    /// Hydration completes mid-session: a re-`refresh()` (fired by the Settings
    /// view on appear / current-account change) must flip the skeleton off once
    /// an account resolves. Drives the flag through the production seam
    /// (`refresh`), not by writing it directly.
    func test_isLoading_flipsFalse_onRefresh_afterAccountBecomesResolvable() {
        let bookshelf = makeAccount(uuid: "bookshelf", name: "Palace Bookshelf")
        let env = FakeLibrariesEnvironment(currentUUID: bookshelf.uuid,
                                           persisted: [bookshelf],
                                           accountsLoaded: false)
        // Account is persisted but does NOT resolve yet (pre-hydration).
        let sut = LibrariesSectionViewModel(environment: env, currentLibraryChanges: Empty().eraseToAnyPublisher())
        XCTAssertTrue(sut.isLoading, "Sanity: persisted account not yet resolvable ⇒ loading.")

        // Hydration completes: the lookup now resolves.
        env.lookupResponses = [bookshelf.uuid: bookshelf]
        env.accountsLoaded = true
        sut.refresh()

        XCTAssertFalse(sut.isLoading, "Once the account resolves, the skeleton must come down.")
        XCTAssertEqual(sut.accounts.map { $0.uuid }, ["bookshelf"])
    }

    // MARK: - shouldShowSkeleton (pure decision)

    func test_shouldShowSkeleton_onlyWhenEmptyAndNotLoaded() {
        // The one true case: nothing resolved AND catalog still loading.
        XCTAssertTrue(LibrariesSectionViewModel.shouldShowSkeleton(
            resolvedAccountCount: 0, accountsHaveLoaded: false))

        // Any resolved account ⇒ no skeleton (real content exists).
        XCTAssertFalse(LibrariesSectionViewModel.shouldShowSkeleton(
            resolvedAccountCount: 1, accountsHaveLoaded: false))
        // Catalog loaded ⇒ empty is a real empty state, not a skeleton.
        XCTAssertFalse(LibrariesSectionViewModel.shouldShowSkeleton(
            resolvedAccountCount: 0, accountsHaveLoaded: true))
        XCTAssertFalse(LibrariesSectionViewModel.shouldShowSkeleton(
            resolvedAccountCount: 3, accountsHaveLoaded: true))
    }

    // MARK: - deleteSecondary

    func test_deleteSecondary_callsTokenDeleter_andRemovesAccount_andPersists() {
        let bookshelf = makeAccount(uuid: "bookshelf", name: "Palace Bookshelf")
        let toDelete = makeAccount(uuid: "to_delete", name: "To Delete")
        let env = FakeLibrariesEnvironment(currentUUID: bookshelf.uuid, persisted: [bookshelf, toDelete])
        env.lookupResponses = [bookshelf.uuid: bookshelf, toDelete.uuid: toDelete]
        let sut = LibrariesSectionViewModel(environment: env, currentLibraryChanges: Empty().eraseToAnyPublisher())
        env.persistedIds = nil // reset after the initial refresh churn

        sut.deleteSecondary(toDelete)

        XCTAssertEqual(env.tokensDeleted, ["to_delete"],
                       "deleteToken(for:) must be called BEFORE the account is dropped — otherwise the FCM endpoint is unknowable.")
        XCTAssertEqual(sut.accounts.map { $0.uuid }, ["bookshelf"])
        XCTAssertEqual(env.persistedIds, ["bookshelf"])
    }

    func test_deleteSecondary_noOpsOnCurrentAccount() {
        let bookshelf = makeAccount(uuid: "bookshelf", name: "Palace Bookshelf")
        let other = makeAccount(uuid: "other", name: "Other")
        let env = FakeLibrariesEnvironment(currentUUID: bookshelf.uuid, persisted: [bookshelf, other])
        env.lookupResponses = [bookshelf.uuid: bookshelf, other.uuid: other]
        let sut = LibrariesSectionViewModel(environment: env, currentLibraryChanges: Empty().eraseToAnyPublisher())
        env.persistedIds = nil
        env.tokensDeleted = []

        sut.deleteSecondary(bookshelf)

        XCTAssertEqual(env.tokensDeleted, [], "Active library must not have its FCM token deleted via swipe.")
        XCTAssertEqual(sut.accounts.map { $0.uuid }, ["bookshelf", "other"],
                       "Active library row stays even if the user somehow triggers delete on it.")
        XCTAssertNil(env.persistedIds, "No churn → no UserDefaults write.")
    }

    /// Removing a library drops its queued offline actions, so a later re-add
    /// cannot run a stale return or borrow against the patron's current shelf.
    func test_deleteSecondary_removesThatLibrarysQueuedOfflineActions() {
        let bookshelf = makeAccount(uuid: "bookshelf", name: "Palace Bookshelf")
        let toDelete = makeAccount(uuid: "to_delete", name: "To Delete")
        let env = FakeLibrariesEnvironment(currentUUID: bookshelf.uuid, persisted: [bookshelf, toDelete])
        env.lookupResponses = [bookshelf.uuid: bookshelf, toDelete.uuid: toDelete]
        let sut = LibrariesSectionViewModel(environment: env, currentLibraryChanges: Empty().eraseToAnyPublisher())

        sut.deleteSecondary(toDelete)

        XCTAssertEqual(env.queuedActionsRemoved, ["to_delete"])
    }

    /// The active library cannot be removed here, so its queue is untouched.
    func test_deleteSecondary_onCurrentAccount_keepsItsQueuedOfflineActions() {
        let bookshelf = makeAccount(uuid: "bookshelf", name: "Palace Bookshelf")
        let other = makeAccount(uuid: "other", name: "Other")
        let env = FakeLibrariesEnvironment(currentUUID: bookshelf.uuid, persisted: [bookshelf, other])
        env.lookupResponses = [bookshelf.uuid: bookshelf, other.uuid: other]
        let sut = LibrariesSectionViewModel(environment: env, currentLibraryChanges: Empty().eraseToAnyPublisher())

        sut.deleteSecondary(bookshelf)

        XCTAssertEqual(env.queuedActionsRemoved, [])
    }

    /// The production environment hands the removed library's ID to the queue remover.
    func test_productionEnvironment_removeQueuedActions_passesTheLibraryID() {
        let container = makeTestAppContainer()
        let removed = LockIsolated<[String]>([])
        let env = ProductionLibrariesSectionEnvironment(
            accountsManager: container.accountsManager,
            settings: container.settings,
            tokenDeleter: { _ in },
            queuedActionRemover: { id in removed.withValue { $0.append(id) } }
        )

        env.removeQueuedActions(for: makeAccount(uuid: "removed-library", name: "Removed"))

        XCTAssertEqual(removed.value, ["removed-library"])
    }

    // MARK: - switchToAccount

    func test_switchToAccount_callsEnvironment_andUpdatesCurrentUUID_andResortsAccounts() {
        let bookshelf = makeAccount(uuid: "bookshelf", name: "Palace Bookshelf")
        let other = makeAccount(uuid: "other", name: "Other Library")
        let env = FakeLibrariesEnvironment(currentUUID: bookshelf.uuid, persisted: [bookshelf, other])
        env.lookupResponses = [bookshelf.uuid: bookshelf, other.uuid: other]
        let sut = LibrariesSectionViewModel(environment: env, currentLibraryChanges: Empty().eraseToAnyPublisher())
        XCTAssertEqual(sut.accounts.first?.uuid, "bookshelf", "Sanity: bookshelf starts on top.")

        sut.switchToAccount(other)

        XCTAssertEqual(env.switchedTo, ["other"], "Environment switch must be invoked.")
        XCTAssertEqual(sut.currentAccountUUID, "other", "View model updates currentAccountUUID optimistically.")
        XCTAssertEqual(sut.accounts.first?.uuid, "other",
                       "After switch the new active library must be the first row so the checkmark moves immediately.")
        XCTAssertTrue(sut.isSwitching,
                      "isSwitching stays true until the environment fires its completion (drives the loading overlay).")
    }

    func test_switchToAccount_firesCompletion_andClearsIsSwitching_whenEnvironmentReportsReady() {
        let bookshelf = makeAccount(uuid: "bookshelf", name: "Palace Bookshelf")
        let other = makeAccount(uuid: "other", name: "Other Library")
        let env = FakeLibrariesEnvironment(currentUUID: bookshelf.uuid, persisted: [bookshelf, other])
        env.lookupResponses = [bookshelf.uuid: bookshelf, other.uuid: other]
        let sut = LibrariesSectionViewModel(environment: env, currentLibraryChanges: Empty().eraseToAnyPublisher())

        let exp = expectation(description: "switch completion fires once auth doc reports ready")
        sut.switchToAccount(other) { exp.fulfill() }

        XCTAssertTrue(sut.isSwitching, "Overlay drives off this flag while we wait for the env callback.")
        env.fireSwitchCompletion(for: "other")
        wait(for: [exp], timeout: 1.0)
        XCTAssertFalse(sut.isSwitching, "Overlay must come down once the auth doc finishes.")
    }

    /// The add-library path: LibrariesView's sheet callback hands a
    /// freshly picked account straight to `switchToAccount` — the account
    /// is NOT yet in `accounts`. The optimistic resort must insert it as
    /// the first row, and the completion (which the view uses to jump to
    /// the Catalog tab) must still fire when the environment reports ready.
    func test_switchToAccount_newlyAddedAccount_insertsItFirst_andFiresCompletion() {
        let bookshelf = makeAccount(uuid: "bookshelf", name: "Palace Bookshelf")
        let added = makeAccount(uuid: "added", name: "Freshly Added Library")
        let env = FakeLibrariesEnvironment(currentUUID: bookshelf.uuid, persisted: [bookshelf])
        env.lookupResponses = [bookshelf.uuid: bookshelf]
        let sut = LibrariesSectionViewModel(environment: env, currentLibraryChanges: Empty().eraseToAnyPublisher())
        XCTAssertEqual(sut.accounts.map { $0.uuid }, ["bookshelf"], "Sanity: added isn't in the list yet.")

        let exp = expectation(description: "completion fires so the view can jump to the Catalog tab")
        sut.switchToAccount(added) { exp.fulfill() }

        XCTAssertEqual(env.switchedTo, ["added"], "Environment switch chain must run for the new account.")
        XCTAssertEqual(sut.accounts.first?.uuid, "added",
                       "Account absent from the list must be inserted as the first (active) row.")
        XCTAssertEqual(sut.currentAccountUUID, "added")
        XCTAssertTrue(sut.isSwitching)

        env.fireSwitchCompletion(for: "added")
        wait(for: [exp], timeout: 1.0)
        XCTAssertFalse(sut.isSwitching)
    }

    func test_switchToAccount_isNoOpForCurrentAccount() {
        let bookshelf = makeAccount(uuid: "bookshelf", name: "Palace Bookshelf")
        let env = FakeLibrariesEnvironment(currentUUID: bookshelf.uuid, persisted: [bookshelf])
        env.lookupResponses = [bookshelf.uuid: bookshelf]
        let sut = LibrariesSectionViewModel(environment: env, currentLibraryChanges: Empty().eraseToAnyPublisher())

        let exp = expectation(description: "completion still fires synchronously for the no-op path")
        sut.switchToAccount(bookshelf) { exp.fulfill() }
        wait(for: [exp], timeout: 1.0)

        XCTAssertEqual(env.switchedTo, [],
                       "Already-active library must not re-fire the switch chain (saves a redundant currentAccount didSet).")
        XCTAssertFalse(sut.isSwitching, "Skipping the work should also skip the overlay state.")
    }

    // MARK: - addedLibraryUUIDs (PP-5591)

    /// The Add Library list leaves out every library in MY LIBRARIES.
    func test_addedLibraryUUIDs_isEveryLibraryInTheList() {
        let alpha = makeAccount(uuid: "alpha", name: "Alpha Library")
        let beta = makeAccount(uuid: "beta", name: "Beta Library")
        let env = FakeLibrariesEnvironment(currentUUID: alpha.uuid, persisted: [alpha, beta])
        env.lookupResponses = [alpha.uuid: alpha, beta.uuid: beta]
        let sut = LibrariesSectionViewModel(environment: env, currentLibraryChanges: Empty().eraseToAnyPublisher())

        XCTAssertEqual(sut.addedLibraryUUIDs(), ["alpha", "beta"])
    }

    /// A removed library can be added again.
    func test_addedLibraryUUIDs_afterDeleteSecondary_leavesItOut() {
        let alpha = makeAccount(uuid: "alpha", name: "Alpha Library")
        let beta = makeAccount(uuid: "beta", name: "Beta Library")
        let env = FakeLibrariesEnvironment(currentUUID: alpha.uuid, persisted: [alpha, beta])
        env.lookupResponses = [alpha.uuid: alpha, beta.uuid: beta]
        let sut = LibrariesSectionViewModel(environment: env, currentLibraryChanges: Empty().eraseToAnyPublisher())

        sut.deleteSecondary(beta)

        XCTAssertEqual(sut.addedLibraryUUIDs(), ["alpha"])
    }

    /// The current library is left out even when the saved list lacks it.
    func test_addedLibraryUUIDs_includesCurrentLibraryMissingFromSavedList() {
        let alpha = makeAccount(uuid: "alpha", name: "Alpha Library")
        let env = FakeLibrariesEnvironment(currentUUID: "gamma", persisted: [alpha])
        env.lookupResponses = [alpha.uuid: alpha]
        let sut = LibrariesSectionViewModel(environment: env, currentLibraryChanges: Empty().eraseToAnyPublisher())

        XCTAssertEqual(sut.addedLibraryUUIDs(), ["alpha", "gamma"])
    }

    // MARK: - presentAddLibrary

    func test_presentAddLibrary_flipsSheetBool() {
        let env = FakeLibrariesEnvironment(currentUUID: nil, persisted: [])
        let sut = LibrariesSectionViewModel(environment: env, currentLibraryChanges: Empty().eraseToAnyPublisher())

        XCTAssertFalse(sut.showAddLibrarySheet)
        sut.presentAddLibrary()
        XCTAssertTrue(sut.showAddLibrarySheet)
    }
}

// MARK: - Fake environment

@MainActor
private final class FakeLibrariesEnvironment: LibrariesSectionEnvironment {
    var currentUUID: String?
    var persisted: [Account]
    var lookupResponses: [String: Account] = [:]
    var persistedIds: [String]?
    var tokensDeleted: [String] = []
    var queuedActionsRemoved: [String] = []
    var switchedTo: [String] = []
    var accountsLoaded: Bool = true
    // Parked in nonisolated, lock-guarded storage — NOT main-actor state — so the
    // `nonisolated` witness below can stash the (non-Sendable) completion without
    // *sending* it into a `MainActor.assumeIsolated` region, which Swift 6 rejects
    // as a data race. The closure never crosses an isolation boundary: it's stored
    // and later fired from whatever context calls `fireSwitchCompletion`.
    private nonisolated(unsafe) var pendingSwitchCompletions: [String: () -> Void] = [:]
    private let pendingCompletionsLock = NSLock()

    init(currentUUID: String?, persisted: [Account], accountsLoaded: Bool = true) {
        self.currentUUID = currentUUID
        self.persisted = persisted
        self.accountsLoaded = accountsLoaded
    }

    nonisolated func currentAccountUUID() -> String? {
        MainActor.assumeIsolated { self.currentUUID }
    }
    nonisolated func loadPersistedAccounts() -> [Account] {
        MainActor.assumeIsolated { self.persisted }
    }
    nonisolated func lookupAccount(_ uuid: String) -> Account? {
        MainActor.assumeIsolated { self.lookupResponses[uuid] }
    }
    nonisolated func persistAccountIds(_ ids: [String]) {
        MainActor.assumeIsolated { self.persistedIds = ids }
    }
    nonisolated func deleteToken(for account: Account) {
        MainActor.assumeIsolated { self.tokensDeleted.append(account.uuid) }
    }
    nonisolated func removeQueuedActions(for account: Account) {
        MainActor.assumeIsolated { self.queuedActionsRemoved.append(account.uuid) }
    }
    nonisolated func accountsHaveLoaded() -> Bool {
        MainActor.assumeIsolated { self.accountsLoaded }
    }
    nonisolated func switchToAccount(_ account: Account, completion: @escaping () -> Void) {
        MainActor.assumeIsolated {
            self.switchedTo.append(account.uuid)
            self.currentUUID = account.uuid
        }
        // Park the completion so tests can simulate the async auth-doc callback at
        // a deterministic point. Stored in the nonisolated lock-guarded box (see
        // the property) — no isolation boundary is crossed, so no `sending` race.
        pendingCompletionsLock.withLock { pendingSwitchCompletions[account.uuid] = completion }
    }

    func fireSwitchCompletion(for uuid: String) {
        let completion = pendingCompletionsLock.withLock {
            pendingSwitchCompletions.removeValue(forKey: uuid)
        }
        completion?()
    }
}
