//
//  BookCellModelSignInGateTests.swift
//  PalaceTests
//
//  A Borrow or Reserve tap from a signed-out book row opens the sign-in sheet.
//  Cancelling the sheet must give the row back an enabled button.
//

import XCTest
@testable import Palace
import PalaceBookModel

@MainActor
final class BookCellModelSignInGateTests: XCTestCase {

    private var mockRegistry: TPPBookRegistryMock!
    private var mockImageCache: MockImageCache!
    private var mockReachability: MockReachability!
    /// One container per test: each `makeTestAppContainer()` builds an `AccountsManager` that outlives it.
    private var container: AppContainer!

    /// Records the sign-in sheet's use and holds its completion until the test closes the sheet.
    private final class SheetSpy {
        var needsSignIn = true
        var signedIn = false
        private(set) var presentCount = 0
        private var pendingCompletion: (() -> Void)?

        @MainActor
        func gate() -> BookCellSignInGate {
            BookCellSignInGate(
                needsSignIn: { [unowned self] in needsSignIn },
                hasCredentials: { [unowned self] in signedIn },
                present: { [unowned self] completion in
                    presentCount += 1
                    pendingCompletion = completion
                }
            )
        }

        func close(signedIn: Bool) {
            self.signedIn = signedIn
            let completion = pendingCompletion
            pendingCompletion = nil
            completion?()
        }
    }

    override func setUp() {
        super.setUp()
        mockRegistry = TPPBookRegistryMock()
        mockImageCache = MockImageCache()
        mockReachability = MockReachability(initiallyConnected: true)
        container = makeTestAppContainer()
    }

    override func tearDown() {
        container = nil
        mockReachability = nil
        mockImageCache = nil
        mockRegistry = nil
        super.tearDown()
    }

    private func makeModel(state: TPPBookState, spy: SheetSpy, starts: @escaping () -> Void) -> BookCellModel {
        let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
        mockRegistry.addBook(book, state: state)
        let model = BookCellModel(
            book: book,
            imageCache: mockImageCache,
            bookRegistry: mockRegistry,
            downloadCenter: container.downloadCenter,
            accountsManager: container.accountsManager,
            samplePreviewManager: container.samplePreviewManager,
            readerService: container.readerService,
            reachability: mockReachability,
            bookOpenDependencies: .testDouble()
        )
        model.signInGate = spy.gate()
        model.downloadStarter = { _ in starts() }
        return model
    }

    /// Cancelling the sheet opened by Borrow clears the spinner, so the Borrow button is enabled again.
    func testGet_WhenSignInSheetCancelled_ReenablesBorrowWithoutStarting() {
        let spy = SheetSpy()
        var started = 0
        let model = makeModel(state: .unregistered, spy: spy) { started += 1 }
        XCTAssertTrue(model.buttonTypes.contains(.get), "precondition: the row offers Borrow")

        model.callDelegate(for: .get)
        XCTAssertEqual(spy.presentCount, 1)
        XCTAssertTrue(model.isProcessing(for: .get), "the button waits while the sheet is open")

        spy.close(signedIn: false)

        XCTAssertFalse(model.isProcessing(for: .get), "Cancel must leave Borrow enabled, without a spinner")
        XCTAssertFalse(model.isLoading)
        XCTAssertTrue(model.buttonTypes.contains(.get), "the row still offers Borrow")
        XCTAssertEqual(started, 0, "no borrow starts after Cancel")
    }

    /// Signing in from the sheet starts the borrow once and keeps the spinner until the borrow reports back.
    func testGet_WhenSignInSucceeds_StartsBorrowOnce() {
        let spy = SheetSpy()
        var started = 0
        let model = makeModel(state: .unregistered, spy: spy) { started += 1 }

        model.callDelegate(for: .get)
        XCTAssertEqual(started, 0, "nothing starts while the sheet is open")
        spy.close(signedIn: true)

        XCTAssertEqual(started, 1)
        XCTAssertTrue(model.isLoading, "the borrow is running")
    }

    /// A signed-in patron borrows without a sheet.
    func testGet_WhenNoSignInNeeded_StartsWithoutSheet() {
        let spy = SheetSpy()
        spy.needsSignIn = false
        var started = 0
        let model = makeModel(state: .unregistered, spy: spy) { started += 1 }

        model.callDelegate(for: .get)

        XCTAssertEqual(spy.presentCount, 0)
        XCTAssertEqual(started, 1)
    }

    /// Download of an existing loan goes through the same sheet; Cancel clears its spinner too.
    func testDownload_WhenSignInSheetCancelled_ClearsSpinner() {
        let spy = SheetSpy()
        var started = 0
        let model = makeModel(state: .downloadNeeded, spy: spy) { started += 1 }

        model.callDelegate(for: .download)
        spy.close(signedIn: false)

        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(started, 0)
    }

    /// Reserve already cleared its spinner on Cancel; this keeps it that way.
    func testReserve_WhenSignInSheetCancelled_ClearsSpinner() {
        let spy = SheetSpy()
        let model = makeModel(state: .unregistered, spy: spy) {}

        model.callDelegate(for: .reserve)
        XCTAssertEqual(spy.presentCount, 1)
        spy.close(signedIn: false)

        XCTAssertFalse(model.isLoading)
    }

    /// The sheet opens only for a library that wants sign-in and a patron without credentials.
    func testNeedsSignIn_OnlyWhenAuthNeededAndNoCredentials() {
        XCTAssertTrue(BookCellSignInGate.needsSignIn(needsAuth: true, hasCredentials: false))
        XCTAssertFalse(BookCellSignInGate.needsSignIn(needsAuth: true, hasCredentials: true))
        XCTAssertFalse(BookCellSignInGate.needsSignIn(needsAuth: false, hasCredentials: false))
        XCTAssertFalse(BookCellSignInGate.needsSignIn(needsAuth: false, hasCredentials: true))
    }
}
