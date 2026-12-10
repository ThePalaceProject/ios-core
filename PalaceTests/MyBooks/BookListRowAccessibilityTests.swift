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

    private func makeBook(_ type: DistributorType, hasSample: Bool = false) -> TPPBook {
        let identifier = UUID().uuidString
        let acquisition = TPPOPDSAcquisition(
            relation: .openAccess,
            type: type.rawValue,
            hrefURL: URL(string: "http://example.com/\(identifier)")!,
            indirectAcquisitions: [],
            availability: TPPOPDSAcquisitionAvailabilityUnlimited()
        )
        return TPPBook(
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
        host?.settle()
    }

    /// The row element VoiceOver lands on, found by the row's spoken label.
    private func rowElement(for model: BookCellModel, file: StaticString = #filePath, line: UInt = #line) -> NSObject? {
        guard let host else { return nil }
        let elements = AccessibilityTraversalAudit.traverse(host.window)
        let row = elements.first { $0.label == model.book.voiceOverLabel }?.object
        if row == nil {
            XCTFail("no element labelled \(model.book.voiceOverLabel)\n" + elements.map(\.displayName).joined(separator: "\n"),
                    file: file, line: line)
        }
        return row
    }

    private func actionNames(for model: BookCellModel, file: StaticString = #filePath, line: UInt = #line) -> [String] {
        (rowElement(for: model, file: file, line: line)?.accessibilityCustomActions ?? []).map(\.name)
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
        host?.settle(0.2)

        XCTAssertTrue(row.accessibilityTraits.contains(.button))
        XCTAssertEqual(row.accessibilityHint, Strings.Accessibility.opensBookDetails)
        XCTAssertEqual(selections, 1, "a double-tap on the row must open the book's details once")
    }

    // MARK: - Actions per state

    /// A downloaded EPUB offers Read and Return (or Remove) in the Actions rotor.
    func testRow_DownloadedEPUB_OffersReadAndReturnActions() {
        let book = makeBook(.EpubZip)
        let model = makeModel(book: book, state: .downloadSuccessful)
        hostRow(model)

        XCTAssertEqual(actionNames(for: model), [Strings.BookButton.read, loanEndTitle(book, .downloadSuccessful)])
    }

    /// A downloaded audiobook offers Listen and Return.
    func testRow_DownloadedAudiobook_OffersListenAndReturnActions() {
        let book = makeBook(.OpenAccessAudiobook)
        let model = makeModel(book: book, state: .downloadSuccessful)
        hostRow(model)

        XCTAssertEqual(actionNames(for: model), [Strings.BookButton.listen, loanEndTitle(book, .downloadSuccessful)])
    }

    /// A loan not yet downloaded offers Download and Return.
    func testRow_DownloadNeeded_OffersDownloadAndReturnActions() {
        let book = makeBook(.EpubZip)
        let model = makeModel(book: book, state: .downloadNeeded)
        hostRow(model)

        XCTAssertEqual(actionNames(for: model), [Strings.BookButton.download, loanEndTitle(book, .downloadNeeded)])
    }

    /// A failed download offers Cancel and Retry, in the order the buttons show.
    func testRow_DownloadFailed_OffersCancelAndRetryActions() {
        let model = makeModel(book: makeBook(.EpubZip), state: .downloadFailed)
        hostRow(model)

        XCTAssertEqual(actionNames(for: model), [Strings.BookButton.cancel, Strings.BookButton.retry])
    }

    /// A download in progress offers Cancel and says it is downloading.
    func testRow_Downloading_OffersCancelAndSaysDownloading() {
        let model = makeModel(book: makeBook(.EpubZip), state: .downloading)
        hostRow(model)

        let row = rowElement(for: model)
        XCTAssertEqual((row?.accessibilityCustomActions ?? []).map(\.name), [Strings.BookButton.cancel])
        XCTAssertEqual(row?.accessibilityValue, Strings.BookCell.downloading)
    }

    /// A hold not yet ready offers Manage Hold.
    func testRow_Holding_OffersManageHoldAction() {
        let book = TPPBookMocker.snapshotReservedBook(identifier: UUID().uuidString)
        let model = makeModel(book: book, state: .holding)
        hostRow(model, previewEnabled: false)

        XCTAssertEqual(actionNames(for: model), [Strings.BookButton.manageHold])
    }

    /// A book with a sample offers Preview, unless the list turns previews off.
    func testRow_PreviewDisabled_LeavesOutThePreviewAction() {
        let book = makeBook(.EpubZip, hasSample: true)
        let model = makeModel(book: book, state: .unregistered)
        hostRow(model, previewEnabled: true)
        XCTAssertEqual(actionNames(for: model), [Strings.BookButton.borrow, Strings.BookButton.preview])

        host?.tearDown()
        hostRow(model, previewEnabled: false)
        XCTAssertEqual(actionNames(for: model), [Strings.BookButton.borrow])
    }

    /// While a return is in flight the visible button reads "Returning" and is not
    /// a second Return: the row offers no action and says it is returning.
    func testRow_Returning_OffersNoActionAndSaysReturning() {
        let model = makeModel(book: makeBook(.EpubZip), state: .returning)
        hostRow(model)

        let row = rowElement(for: model)
        XCTAssertEqual((row?.accessibilityCustomActions ?? []).map(\.name), [])
        XCTAssertEqual(row?.accessibilityValue, Strings.BookDetailView.returning)
    }

    /// While the row is busy its buttons are disabled, so no action is offered.
    func testRow_Processing_OffersNoActionAndSaysLoading() {
        let model = makeModel(book: makeBook(.EpubZip), state: .downloadSuccessful)
        hostRow(model)

        // The flag a tapped button raises while its request is in flight.
        model.isLoading = true
        host?.settle()

        let row = rowElement(for: model)
        XCTAssertEqual((row?.accessibilityCustomActions ?? []).map(\.name), [])
        XCTAssertEqual(row?.accessibilityValue, Strings.BookCell.loading)
    }

    /// An idle row has no value, so VoiceOver reads only title, author and hint.
    func testRow_Idle_HasNoValue() {
        let model = makeModel(book: makeBook(.EpubZip), state: .downloadSuccessful)
        hostRow(model)

        XCTAssertEqual(rowElement(for: model)?.accessibilityValue ?? "", "")
    }

    // MARK: - Actions follow state and run the button's handler

    /// When the download finishes, the actions change from Download to Read.
    func testRow_StateChanges_ActionsFollow() {
        let book = makeBook(.EpubZip)
        let model = makeModel(book: book, state: .downloadNeeded)
        hostRow(model)
        XCTAssertEqual(actionNames(for: model).first, Strings.BookButton.download)

        mockRegistry.setState(.downloadSuccessful, for: book.identifier)
        host?.settle()

        XCTAssertEqual(actionNames(for: model), [Strings.BookButton.read, loanEndTitle(book, .downloadSuccessful)])
    }

    /// The Download action runs the Download button's handler: offline, it shows
    /// the no-connection alert instead of starting a download.
    func testRow_DownloadActionOffline_ShowsTheButtonsOfflineAlert() throws {
        mockReachability = MockReachability(initiallyConnected: false)
        let model = makeModel(book: makeBook(.EpubZip), state: .downloadNeeded)
        hostRow(model)
        let action = try XCTUnwrap(rowElement(for: model)?.accessibilityCustomActions?.first { $0.name == Strings.BookButton.download })

        _ = action.actionHandler?(action)

        XCTAssertNotNil(model.showAlert, "Download offline must show the no-connection alert")
        XCTAssertFalse(model.isLoading, "Download offline must not start the spinner")
    }

    /// The Manage Hold action opens the hold sheet, as the button does.
    func testRow_ManageHoldAction_OpensTheHoldSheet() throws {
        let book = TPPBookMocker.snapshotReservedBook(identifier: UUID().uuidString)
        let model = makeModel(book: book, state: .holding)
        hostRow(model, previewEnabled: false)
        let action = try XCTUnwrap(rowElement(for: model)?.accessibilityCustomActions?.first { $0.name == Strings.BookButton.manageHold })

        _ = action.actionHandler?(action)
        host?.settle(0.8)

        XCTAssertNotNil(host?.window.rootViewController?.presentedViewController, "Manage Hold must present the hold sheet")
    }
}
