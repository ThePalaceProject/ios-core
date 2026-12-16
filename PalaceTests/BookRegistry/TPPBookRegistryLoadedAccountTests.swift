//
//  TPPBookRegistryLoadedAccountTests.swift
//  PalaceTests
//
//  The registry reports which library's records it holds. The offline queue
//  compares it with the current library, so an absent book is never read as a
//  confirmed return before that library's shelf has loaded.
//

import XCTest
import Combine
@testable import Palace
@testable import PalaceBookRegistry
import PalaceBookModel

private final class SwitchableAccountScope: AccountScopeProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var _current: String?

    init(_ current: String) { _current = current }

    var currentAccountID: String? { lock.withLock { _current } }
    /// Silent: the test drives loads itself rather than through the
    /// registry's run-loop-delivered account-change reload.
    var accountDidChangePublisher: AnyPublisher<Void, Never> { Empty().eraseToAnyPublisher() }
    func hasCredentials(forAccount accountID: String) -> Bool { false }
    func loansURL(forAccount accountID: String, readinessTimeout: TimeInterval) async throws -> URL? { nil }

    func setCurrent(_ accountID: String) {
        lock.withLock { _current = accountID }
    }
}

/// The queue stays offline in these tests, so nothing is sent.
private final class UnusedCirculation: OfflineCirculationPerforming, Sendable {
    func returnQueuedBook(withIdentifier identifier: String,
                          unreachable: @escaping @Sendable () -> Void,
                          completion: (@Sendable () -> Void)?) {
        XCTFail("sent a return while offline")
    }
    func startBorrow(for book: TPPBook, attemptDownload: Bool, borrowCompletion: (() -> Void)?) {
        XCTFail("sent a borrow while offline")
    }
}

@MainActor
final class TPPBookRegistryLoadedAccountTests: XCTestCase {

    private var tempDir: URL!
    private var appContainer: AppContainer!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LoadedAccount-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        appContainer = makeTestAppContainer()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        appContainer = nil
        try super.tearDownWithError()
    }

    private func makeRegistry(scope: SwitchableAccountScope) -> TPPBookRegistry {
        let dir = tempDir!
        let container = appContainer!
        return TPPBookRegistry(
            accountScope: scope,
            imageLoader: MockImageLoader(),
            dependencies: RegistryExternalDependencies(
                downloadService: { container.downloadCenter },
                loansFeedFetcher: { container.opdsFeedService },
                sideloadedIdentifiers: { [] },
                registryDirectory: { dir.appendingPathComponent($0) },
                onAvailabilityChange: { _, _ in }
            )
        )
    }

    private func load(_ registry: TPPBookRegistry) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            registry.load(account: nil) { continuation.resume() }
        }
    }

    func testLoad_recordsTheLoadedLibrary() async {
        let registry = makeRegistry(scope: SwitchableAccountScope("lib-A"))
        XCTAssertNil(registry.loadedAccountID, "precondition: nothing loaded yet")

        await load(registry)

        XCTAssertEqual(registry.loadedAccountID, "lib-A")
    }

    /// After the current library changes, the registry still names the old
    /// library until a load of the new one finishes.
    func testLoadAfterLibrarySwitch_namesTheNewLibraryOnlyOnceLoaded() async {
        let scope = SwitchableAccountScope("lib-A")
        let registry = makeRegistry(scope: scope)
        await load(registry)

        scope.setCurrent("lib-B")
        let beforeReload = registry.loadedAccountID
        await load(registry)

        XCTAssertEqual(beforeReload, "lib-A", "the store still holds A until B loads")
        XCTAssertEqual(registry.loadedAccountID, "lib-B")
    }

    /// A load announces each stored state. That drops the queued return of a book
    /// stored as returned and keeps the one of a book borrowed again since.
    func testLoad_endsOnlyTheQueuedReturnOfAReturnedBook() async {
        let scope = SwitchableAccountScope("lib-A")
        let earlier = makeRegistry(scope: scope)
        await load(earlier)
        let returned = TPPBookMocker.mockBook(distributorType: .EpubZip)
        let borrowedAgain = TPPBookMocker.mockBook(distributorType: .EpubZip)
        for book in [returned, borrowedAgain] {
            earlier.addBook(book, state: .downloadNeeded)
            earlier.setState(.unregistered, for: book.identifier)
        }
        earlier.addBook(borrowedAgain, state: .downloadNeeded)
        earlier.saveSync()

        let suite = "LoadedAccount-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let queue = OfflineQueueService(
            userDefaults: defaults, backoffSleep: { _ in },
            currentLibraryID: { scope.currentAccountID }, monitorsNetwork: false)
        await queue.networkStatusChanged(isAvailable: false)
        for book in [returned, borrowedAgain] {
            await queue.save(OfflineAction(
                type: .return, bookID: book.identifier, bookTitle: book.title, libraryID: "lib-A"))
        }
        let registry = makeRegistry(scope: scope)
        let coordinator = OfflineQueueCoordinator.production(
            queue: queue, downloadCenter: UnusedCirculation(), bookRegistry: registry,
            currentLibraryID: { scope.currentAccountID })
        await coordinator.registerExecutor()
        // Subscribed after the queue, so the queue has seen both states first.
        let announced = expectation(description: "the load announced the states of both stored books")
        let states = registry.bookStatePublisher.collect(2).first().sink { _ in announced.fulfill() }
        registry.load()
        await fulfillment(of: [announced], timeout: 10) // STARVE-001-OK: one read of a two-book local file, no network
        states.cancel()
        await coordinator._awaitTriggeredDrainsForTesting()

        XCTAssertEqual(registry.state(for: returned.identifier), .unregistered, "precondition: the record is kept")
        let pending = await queue.actions(withState: .pending)
        XCTAssertEqual(pending.map(\.bookID), [borrowedAgain.identifier])
    }

    func testReset_ofTheLoadedLibrary_clearsIt() async {
        let registry = makeRegistry(scope: SwitchableAccountScope("lib-A"))
        await load(registry)

        registry.reset("lib-A")

        XCTAssertNil(registry.loadedAccountID)
    }

    func testReset_ofAnotherLibrary_keepsTheLoadedOne() async {
        let registry = makeRegistry(scope: SwitchableAccountScope("lib-A"))
        await load(registry)

        registry.reset("lib-B")

        XCTAssertEqual(registry.loadedAccountID, "lib-A")
    }
}
