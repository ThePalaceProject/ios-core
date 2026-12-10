//
//  BookListRowAccessibilityTests.swift
//  PalaceTests
//
//  A book row is one VoiceOver element. Its action buttons are not swipe
//  stops, so each one must be offered as a named custom action (the
//  VoiceOver Actions rotor), read here from the hosted row's element.
//

import XCTest
import SwiftUI
import UIKit
@testable import Palace
import PalaceBookModel
import PalaceCatalog

@MainActor
final class BookListRowAccessibilityTests: XCTestCase {

    private var mockRegistry: TPPBookRegistryMock!
    private var mockImageCache: MockImageCache!
    private var mockReachability: MockReachability!
    private var container: AppContainer!
    private var host: AccessibilityAuditHost?

    override class func tearDown() {
        MainActor.assumeIsolated { AccessibilityRuntime.restore() }
        super.tearDown()
    }

    override func setUp() {
        super.setUp()
        mockRegistry = TPPBookRegistryMock()
        mockImageCache = MockImageCache()
        mockReachability = MockReachability(initiallyConnected: true)
        container = makeTestAppContainer()
    }

    override func tearDown() {
        host?.tearDown()
        host = nil
        container = nil
        mockReachability = nil
        mockImageCache = nil
        mockRegistry = nil
        super.tearDown()
    }

    // MARK: - Fixtures

    private func makeBook(
        _ type: DistributorType,
        hasSample: Bool = false,
        availability: TPPOPDSAcquisitionAvailability = TPPOPDSAcquisitionAvailabilityUnlimited()
    ) -> TPPBook {
        let identifier = UUID().uuidString
        let acquisition = TPPOPDSAcquisition(
            relation: .openAccess,
            type: type.rawValue,
            hrefURL: URL(string: "http://example.com/\(identifier)")!,
            indirectAcquisitions: [],
            availability: availability
        )
        return makeBook(acquisition: acquisition, identifier: identifier, hasSample: hasSample)
    }

    /// A streaming-HTML loan: its buttons are Read and Return whatever the
    /// account's auth type is, so it gives this suite a Return action.
    private func makeStreamingBook() -> TPPBook {
        let identifier = UUID().uuidString
        let acquisition = TPPOPDSAcquisition(
            relation: .borrow,
            type: ContentTypeOPDSPublication,
            hrefURL: URL(string: "https://example.com/streaming/\(identifier)")!,
            indirectAcquisitions: [TPPOPDSIndirectAcquisition(type: ContentTypeStreamingHTML, indirectAcquisitions: [])],
            availability: TPPOPDSAcquisitionAvailabilityUnlimited()
        )
        return makeBook(acquisition: acquisition, identifier: identifier, hasSample: false)
    }

    private func makeBook(acquisition: TPPOPDSAcquisition, identifier: String, hasSample: Bool) -> TPPBook {
        TPPBook(
            acquisitions: [acquisition],
            authors: [TPPBookAuthor(authorName: "Row Author", relatedBooksURL: nil)],
            categoryStrings: ["Fiction"],
            distributor: nil,
            identifier: identifier,
            imageURL: nil,
            imageThumbnailURL: nil,
            published: Date(),
            publisher: nil,
            subtitle: nil,
            summary: nil,
            title: "Row Title \(identifier.prefix(6))",
            updated: Date(),
            annotationsURL: nil,
            analyticsURL: nil,
            alternateURL: nil,
            relatedWorksURL: nil,
            previewLink: hasSample ? acquisition : nil,
            seriesURL: nil,
            revokeURL: nil,
            reportURL: nil,
            timeTrackingURL: nil,
            contributors: [:],
            bookDuration: nil,
            imageCache: mockImageCache
        )
    }

    /// The loan's last button, Return or Remove: which one depends on the
    /// current account's auth type, which this suite does not control.
    private func loanEndTitle(_ book: TPPBook, _ state: BookButtonState) -> String {
        state.buttonTypes(book: book, previewEnabled: false).last?.title ?? ""
    }

    private func makeModel(book: TPPBook, state: TPPBookState) -> BookCellModel {
        mockRegistry.addBook(book, state: state)
        return BookCellModel(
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
    }

    private func hostRow(_ model: BookCellModel, previewEnabled: Bool = true, onSelect: @escaping () -> Void = {}) {
        let row = BookListRow(
            model: model,
            samplePreviewManager: container.samplePreviewManager,
            previewEnabled: previewEnabled,
            onSelect: onSelect
        )
        host = AccessibilityAuditHost(UIHostingController(rootView: row))
    }

    /// Runs the main run loop until `condition` holds or `timeout` passes. The
    /// model's button state reaches the view through a throttled publisher.
    @discardableResult
    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            host?.window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        return true
    }

    /// The row element VoiceOver lands on, found by the row's spoken label.
    private func findRow(for model: BookCellModel) -> NSObject? {
        guard let host else { return nil }
        return AccessibilityTraversalAudit.traverse(host.window)
            .first { $0.label == model.book.voiceOverLabel }?.object
    }

    private func rowElement(for model: BookCellModel, file: StaticString = #filePath, line: UInt = #line) -> NSObject? {
        waitUntil { findRow(for: model) != nil }
        let row = findRow(for: model)
        if row == nil, let host {
            let elements = AccessibilityTraversalAudit.traverse(host.window)
            XCTFail("no element labelled \(model.book.voiceOverLabel)\n" + elements.map(\.displayName).joined(separator: "\n"),
                    file: file, line: line)
        }
        return row
    }

    private func names(_ row: NSObject?) -> [String] {
        (row?.accessibilityCustomActions ?? []).map(\.name)
    }

    /// Waits for the row to offer `expected`, then asserts it, so a failure
    /// shows what the row offered at the deadline.
    private func assertActions(_ model: BookCellModel, _ expected: [String],
                               file: StaticString = #filePath, line: UInt = #line) {
        let row = rowElement(for: model, file: file, line: line)
        waitUntil { names(findRow(for: model)) == expected }
        XCTAssertEqual(names(findRow(for: model) ?? row), expected, file: file, line: line)
    }

    private func assertValue(_ model: BookCellModel, _ expected: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        _ = rowElement(for: model, file: file, line: line)
        waitUntil { (findRow(for: model)?.accessibilityValue ?? "") == expected }
        XCTAssertEqual(findRow(for: model)?.accessibilityValue ?? "", expected, file: file, line: line)
    }

    private func action(_ name: String, on model: BookCellModel) throws -> UIAccessibilityCustomAction {
        waitUntil { names(findRow(for: model)).contains(name) }
        return try XCTUnwrap(rowElement(for: model)?.accessibilityCustomActions?.first { $0.name == name },
                             "the row offers no \(name) action: \(names(findRow(for: model)))")
    }

    // MARK: - The row element

    /// The row is one button read as "Title, by Author" with the details hint,
    /// and a double-tap opens the book's details.
    func testRow_IsOneButtonThatOpensDetails() throws {
        var selections = 0
        let model = makeModel(book: makeBook(.EpubZip), state: .downloadSuccessful)
        hostRow(model, onSelect: { selections += 1 })
        let row = try XCTUnwrap(rowElement(for: model))

        _ = row.accessibilityActivate()
        waitUntil { selections > 0 }

        XCTAssertTrue(row.accessibilityTraits.contains(.button))
        XCTAssertEqual(row.accessibilityHint, Strings.Accessibility.opensBookDetails)
        XCTAssertEqual(selections, 1, "a double-tap on the row must open the book's details once")
    }

    // MARK: - Actions per state

    /// Each state offers the row's usable buttons as actions, once each, in the
    /// order the buttons show (Read before Return).
    func testRow_ActionsPerState_FollowTheButtonsInOrder() {
        let readyHold = TPPOPDSAcquisitionAvailabilityReady(since: Date(), until: Date().addingTimeInterval(86400 * 3))
        let noCopies = TPPOPDSAcquisitionAvailabilityUnavailable(copiesHeld: 5, copiesTotal: 5)
        let epub = makeBook(.EpubZip)
        let usedEpub = makeBook(.EpubZip)
        let audiobook = makeBook(.OpenAccessAudiobook)
        let pending = makeBook(.EpubZip)
        let cases: [(name: String, book: TPPBook, state: TPPBookState, previewEnabled: Bool, expected: [String])] = [
            ("downloaded EPUB", epub, .downloadSuccessful, true,
             [Strings.BookButton.read, loanEndTitle(epub, .downloadSuccessful)]),
            ("used EPUB", usedEpub, .used, true,
             [Strings.BookButton.read, loanEndTitle(usedEpub, .used)]),
            ("downloaded audiobook", audiobook, .downloadSuccessful, true,
             [Strings.BookButton.listen, loanEndTitle(audiobook, .downloadSuccessful)]),
            ("download needed", pending, .downloadNeeded, true,
             [Strings.BookButton.download, loanEndTitle(pending, .downloadNeeded)]),
            ("streaming loan", makeStreamingBook(), .downloadNeeded, true,
             [Strings.BookButton.readStreaming, Strings.BookButton.return]),
            ("failed download", makeBook(.EpubZip), .downloadFailed, true,
             [Strings.BookButton.cancel, Strings.BookButton.retry]),
            ("no copies, with a sample", makeBook(.EpubZip, hasSample: true, availability: noCopies), .unregistered, true,
             [Strings.BookButton.placeHold, Strings.BookButton.preview]),
            ("hold waiting", TPPBookMocker.snapshotReservedBook(identifier: UUID().uuidString), .holding, false,
             [Strings.BookButton.manageHold]),
            ("hold ready", makeBook(.EpubZip, availability: readyHold), .holding, false,
             [Strings.BookButton.borrow]),
            ("available, with a sample", makeBook(.EpubZip, hasSample: true), .unregistered, true,
             [Strings.BookButton.borrow, Strings.BookButton.preview]),
            ("available, previews off", makeBook(.EpubZip, hasSample: true), .unregistered, false,
             [Strings.BookButton.borrow]),
        ]
        for c in cases {
            let model = makeModel(book: c.book, state: c.state)
            hostRow(model, previewEnabled: c.previewEnabled)

            waitUntil { names(findRow(for: model)) == c.expected }
            XCTAssertEqual(names(findRow(for: model)), c.expected, c.name)

            host?.tearDown()
            host = nil
        }
    }

    /// A download in progress offers Cancel and says it is downloading.
    func testRow_Downloading_OffersCancelAndSaysDownloading() {
        let model = makeModel(book: makeBook(.EpubZip), state: .downloading)
        hostRow(model)

        assertActions(model, [Strings.BookButton.cancel])
        assertValue(model, Strings.BookCell.downloading)
    }

    /// While a return is in flight the visible button reads "Returning" and is not
    /// a second Return: the row offers no action and says it is returning.
    func testRow_Returning_OffersNoActionAndSaysReturning() {
        let model = makeModel(book: makeBook(.EpubZip), state: .returning)
        hostRow(model)

        assertValue(model, Strings.BookDetailView.returning)
        assertActions(model, [])
    }

    /// While the row is busy its buttons are disabled, so no action is offered.
    func testRow_Processing_OffersNoActionAndSaysLoading() {
        let model = makeModel(book: makeBook(.EpubZip), state: .downloadSuccessful)
        hostRow(model)
        assertActions(model, [Strings.BookButton.read, loanEndTitle(model.book, .downloadSuccessful)])

        // The flag a tapped button raises while its request is in flight.
        model.isLoading = true

        assertValue(model, Strings.BookCell.loading)
        assertActions(model, [])
    }

    /// An idle row has no value, so VoiceOver reads only title, author and hint.
    func testRow_Idle_HasNoValue() {
        let model = makeModel(book: makeBook(.EpubZip), state: .downloadSuccessful)
        hostRow(model)

        assertActions(model, [Strings.BookButton.read, loanEndTitle(model.book, .downloadSuccessful)])
        XCTAssertEqual(findRow(for: model)?.accessibilityValue ?? "", "")
    }

    // MARK: - Actions follow state and run the button's handler

    /// When the download finishes, the actions change from Download to Read.
    func testRow_StateChanges_ActionsFollow() {
        let book = makeBook(.EpubZip)
        let model = makeModel(book: book, state: .downloadNeeded)
        hostRow(model)
        assertActions(model, [Strings.BookButton.download, loanEndTitle(book, .downloadNeeded)])

        mockRegistry.setState(.downloadSuccessful, for: book.identifier)

        assertActions(model, [Strings.BookButton.read, loanEndTitle(book, .downloadSuccessful)])
    }

    /// The Return action asks for confirmation, as the Return button does, and
    /// does not start the return by itself.
    func testRow_ReturnAction_AsksForConfirmation() throws {
        let model = makeModel(book: makeStreamingBook(), state: .downloadNeeded)
        hostRow(model)
        let returnAction = try action(Strings.BookButton.return, on: model)

        _ = returnAction.actionHandler?(returnAction)

        XCTAssertEqual(model.showAlert?.title, Strings.BookCell.return, "Return must show the return confirmation")
        XCTAssertNotEqual(model.bookState, .returning, "the return must wait for the confirmation")
        XCTAssertFalse(model.isLoading)
    }

    /// The Download action runs the Download button's handler: offline, it shows
    /// the no-connection alert instead of starting a download.
    func testRow_DownloadActionOffline_ShowsTheButtonsOfflineAlert() throws {
        mockReachability = MockReachability(initiallyConnected: false)
        let model = makeModel(book: makeBook(.EpubZip), state: .downloadNeeded)
        hostRow(model)
        let download = try action(Strings.BookButton.download, on: model)

        _ = download.actionHandler?(download)

        XCTAssertNotNil(model.showAlert, "Download offline must show the no-connection alert")
        XCTAssertFalse(model.isLoading, "Download offline must not start the spinner")
    }

    /// The Manage Hold action opens the hold sheet, as the button does.
    func testRow_ManageHoldAction_OpensTheHoldSheet() throws {
        let book = TPPBookMocker.snapshotReservedBook(identifier: UUID().uuidString)
        let model = makeModel(book: book, state: .holding)
        hostRow(model, previewEnabled: false)
        let manageHold = try action(Strings.BookButton.manageHold, on: model)

        _ = manageHold.actionHandler?(manageHold)
        waitUntil { host?.window.rootViewController?.presentedViewController != nil }

        XCTAssertNotNil(host?.window.rootViewController?.presentedViewController, "Manage Hold must present the hold sheet")
    }

    // MARK: - Which buttons stay in the tree

    private func buttonLabels(hidingUnusable: Bool, model: BookCellModel) -> [String] {
        let buttons = BookButtonsView(provider: model, hidesUnusableButtonsFromAccessibility: hidingUnusable)
        host = AccessibilityAuditHost(UIHostingController(rootView: buttons))
        waitUntil { host.map { !AccessibilityTraversalAudit.traverse($0.window).isEmpty } ?? false }
        return host.map { AccessibilityTraversalAudit.traverse($0.window).map(\.label) } ?? []
    }

    /// In a row, usable buttons stay separate elements (Voice Control, Full
    /// Keyboard Access, UI tests); a busy row's disabled buttons are hidden.
    func testButtons_InARow_HideOnlyUnusableButtons() {
        let model = makeModel(book: makeBook(.EpubZip), state: .downloadSuccessful)
        XCTAssertTrue(buttonLabels(hidingUnusable: true, model: model).contains(Strings.BookButton.read))
        host?.tearDown()

        model.isLoading = true

        XCTAssertFalse(buttonLabels(hidingUnusable: true, model: model).contains(Strings.BookButton.read))
    }

    /// Outside a row (book detail, the borrow sheet) a disabled button stays in the tree.
    func testButtons_OutsideARow_KeepDisabledButtons() {
        let model = makeModel(book: makeBook(.EpubZip), state: .downloadSuccessful)
        model.isLoading = true

        XCTAssertTrue(buttonLabels(hidingUnusable: false, model: model).contains(Strings.BookButton.read))
    }
}
