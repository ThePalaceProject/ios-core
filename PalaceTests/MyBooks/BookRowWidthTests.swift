//
//  BookRowWidthTests.swift
//  PalaceTests
//
//  A book row stays inside a 375-point phone screen in every shipped language:
//  two long button titles stack instead of widening the row.
//

import PalaceBookModel
import PalaceCatalog
import SwiftUI
import XCTest
@testable import Palace

@MainActor
final class BookRowWidthTests: XCTestCase {

    /// A row on a 375-point screen after the list's 12-point margins.
    private let rowWidth: CGFloat = 351
    /// The part of that row beside the cover: the row without its 5-point
    /// padding, the 135-point badge and cover, and the 15-point gap.
    private let columnWidth: CGFloat = 191
    /// How far a button's border reaches outside the button.
    private let borderWidth: CGFloat = 1

    private var host: AccessibilityAuditHost?

    override class func tearDown() {
        MainActor.assumeIsolated { AccessibilityRuntime.restore() }
        super.tearDown()
    }

    override func tearDown() {
        host?.tearDown()
        host = nil
        super.tearDown()
    }

    // MARK: - The whole row

    /// "Manage Hold" and "Preview" are wider than the space beside the cover. A row that grows
    /// with them is centered, which moves its content to the left; the row must stay in place.
    func testHoldRowWithSample_OnSmallPhone_StaysInPlace() throws {
        let model = makeHoldModel()
        XCTAssertEqual(model.buttonTypes, [.manageHold, .sample])

        for textSize in [DynamicTypeSize.large, .xxxLarge] {
            let alone = try XCTUnwrap(rowButtonFrames(model, previewEnabled: false, at: textSize).first)
            let pair = rowButtonFrames(model, previewEnabled: true, at: textSize)

            XCTAssertEqual(pair.count, 2, "\(textSize)")
            XCTAssertEqual(pair.first?.minX ?? 0, alone.minX, accuracy: 0.5, "\(textSize): the row moved")
            XCTAssertLessThanOrEqual(pair.map(\.maxX).max() ?? 0, rowWidth, "\(textSize)")
        }
    }

    /// The place in the queue and the copies in use are not cut at the largest text size.
    func testHoldRow_AtLargestTextSize_ShowsTheWholeQueueText() {
        let text = NormalBookCell(model: makeHoldModel(), previewEnabled: true).borrowedInfoView

        let offered = size(of: text, width: rowWidth, at: .accessibility5)
        let squeezed = size(of: text, width: rowWidth, height: 1, at: .accessibility5)

        XCTAssertEqual(squeezed.height, offered.height, accuracy: 0.5, "the text loses lines when the row is short of height")
    }

    /// At the largest text size a button in the row is as tall as it is on its own, so its text stays inside it.
    func testHoldRow_AtLargestTextSize_KeepsTheButtonsHeight() throws {
        let model = makeHoldModel()
        let contentWidth = rowWidth - 10
        let buttons = BookButtonsView(provider: model, size: .medium, stacksWhenTooWide: true)
        let alone = frames(of: model, in: buttons, width: contentWidth, alignment: .leading, at: .accessibility5)

        let inRow = rowButtonFrames(model, previewEnabled: true, at: .accessibility5)

        XCTAssertGreaterThan(try XCTUnwrap(alone.first).height, 44)
        XCTAssertEqual(inRow.count, alone.count)
        for (row, own) in zip(inRow, alone) {
            XCTAssertEqual(row.height, own.height, accuracy: 0.5)
        }
    }

    /// The list gives a row with stacked buttons the height for its whole loan line and failure text.
    /// The narrow screen makes the English buttons stack, as the German ones do at 375 points.
    func testRowInTheList_WithStackedButtons_ShowsItsTextsAtFullHeight() throws {
        for state in [TPPBookState.downloadNeeded, .downloadFailed] {
            for screenWidth in [CGFloat(375), 320] {
                for textSize in [DynamicTypeSize.large, .xxxLarge] {
                    let name = "\(state) \(screenWidth) \(textSize)"
                    let (book, container) = makeLoan(in: state)
                    let model = container.bookCellModelCache.model(for: book)
                    let row = try listRowFrame(book, container, screenWidth: screenWidth, at: textSize)

                    // The list shows a row as one element, so its parts are read from a row of the same size
                    // and compared with a row that has height to spare.
                    let cell = NormalBookCell(model: model, previewEnabled: true)
                    let roomy = labeledFrames(in: cell.frame(height: row.height + 200), width: row.width, at: textSize)
                    let listed = labeledFrames(in: cell.frame(height: row.height), width: row.width, at: textSize)

                    let buttons = model.buttonTypes.compactMap { listed[model.buttonTitle(for: $0)] }
                    XCTAssertEqual(buttons.count, 2, name)
                    if screenWidth == 320 {
                        XCTAssertGreaterThanOrEqual(buttons.last?.minY ?? 0, buttons.first?.maxY ?? .infinity, "\(name): not stacked")
                    }
                    XCTAssertEqual(roomy[Strings.BookCell.downloadFailedMessage] != nil, state == .downloadFailed, name)
                    XCTAssertGreaterThanOrEqual(roomy.count, state == .downloadFailed ? 7 : 6, "\(name): \(roomy.keys)")
                    for (text, frame) in roomy {
                        XCTAssertEqual(listed[text]?.height ?? 0, frame.height, accuracy: 0.5, "\(name): \(text)")
                    }
                }
            }
        }
    }

    // MARK: - The buttons in each language

    /// Every loan and hold button lies inside the space beside the cover, in the order shown, in each language.
    func testRowButtons_InEveryLanguage_StayBesideTheCoverInOrder() throws {
        for language in ["de", "es", "it", "fr"] {
            for types in [[BookButtonType.download, .return], [.manageHold, .sample]] {
                let provider = StubTitleProvider(types: types, titles: try titles(for: types, in: language))
                // A frame leaves out the padding of a button without a border,
                // so the width of the whole group is checked too.
                let frames = hostedFrames(of: provider, at: .large)
                let name = "\(language) \(types.map(\.rawValue))"

                XCTAssertEqual(frames.count, types.count, name)
                for frame in frames {
                    XCTAssertGreaterThanOrEqual(frame.minX, -borderWidth, name)
                    XCTAssertLessThanOrEqual(frame.maxX, columnWidth + borderWidth, name)
                }
                XCTAssertLessThanOrEqual(size(of: rowButtons(provider), width: columnWidth).width, columnWidth, name)
                assertInReadingOrder(frames, name)
            }
        }
    }

    /// One title wider than the space wraps at the largest size that keeps the cover beside the text.
    func testRowButton_WithLongTitleAtXXXLarge_WrapsInsideTheSpace() throws {
        let types = [BookButtonType.manageHold]
        for language in ["de", "es", "it"] {
            let provider = StubTitleProvider(types: types, titles: try titles(for: types, in: language))

            let wrapped = size(of: rowButtons(provider), width: columnWidth, at: .xxxLarge)
            let oneLine = size(of: rowButtons(provider), width: 1_000, at: .xxxLarge)

            XCTAssertLessThanOrEqual(wrapped.width, columnWidth + 0.5, language)
            XCTAssertGreaterThan(wrapped.height, oneLine.height, "\(language): the title did not use a second line")
        }
    }

    /// Three buttons that do not fit stack in order, without overlap.
    func testRowButtons_ThreeThatDoNotFit_StackInOrder() {
        let provider = StubTitleProvider(types: [.return, .cancel, .cancelHold], titles: [:])

        let frames = hostedFrames(of: provider, at: .large)

        XCTAssertEqual(frames.count, 3)
        for (upper, lower) in zip(frames, frames.dropFirst()) {
            XCTAssertEqual(upper.minX, lower.minX, accuracy: 0.5)
            XCTAssertGreaterThanOrEqual(lower.minY, upper.maxY)
        }
    }

    /// Buttons a few points too wide move closer together, down to the stack's gap, before they stack.
    func testRowButtons_ThatNearlyFit_MoveCloserBeforeTheyStack() {
        let provider = StubTitleProvider(types: [.download, .return], titles: [.download: "Download", .return: "Return"])
        let natural = size(of: rowButtons(provider), width: 1_000)
        let closest = natural.width - ButtonSize.medium.buttonSpacing / 2

        let closer = size(of: rowButtons(provider), width: closest)
        let stacked = size(of: rowButtons(provider), width: closest - 1)

        XCTAssertEqual(closer.width, closest, accuracy: 0.5)
        XCTAssertEqual(closer.height, natural.height, accuracy: 0.5)
        XCTAssertGreaterThan(stacked.height, natural.height + 44)
    }

    /// Short titles stay side by side.
    func testRowButtons_ThatFit_StayOnOneLine() {
        let provider = StubTitleProvider(types: [.download, .return], titles: [.download: "Download", .return: "Return"])

        let frames = hostedFrames(of: provider, at: .large)

        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames.first?.midY ?? 0, frames.last?.midY ?? 1, accuracy: 0.5)
        XCTAssertEqual((frames.last?.minX ?? 0) - (frames.first?.maxX ?? 0), ButtonSize.medium.buttonSpacing, accuracy: 2 * borderWidth)
    }

    // MARK: - Changes while the row is visible

    /// The buttons move from one line to a stack and back when a title changes.
    func testRowButtons_WhenATitleChanges_StackAndReturnToOneLine() {
        let short: [BookButtonType: String] = [.remove: "Read", .return: "Return"]
        let provider = StubTitleProvider(types: [.remove, .return], titles: short)
        let before = hostedFrames(of: provider, at: .large)
        XCTAssertEqual(before.count, 2)

        provider.titles = [.remove: "Herunterladen", .return: "Zurückgeben"]
        let long = settledFrames(of: provider)
        provider.titles = short
        let after = settledFrames(of: provider)

        XCTAssertEqual(long.count, 2)
        XCTAssertGreaterThanOrEqual(long.last?.minY ?? 0, long.first?.maxY ?? .infinity, "the long titles did not stack")
        XCTAssertEqual(after, before)
    }

    /// The spinner of a button in progress does not move the buttons.
    func testRowButtons_WhileProcessing_StayInPlace() {
        let provider = StubTitleProvider(types: [.download, .return],
                                         titles: [.download: "Herunterladen", .return: "Zurückgeben"])
        let idle = hostedFrames(of: provider, at: .large)
        XCTAssertEqual(idle.count, 2)

        provider.isBusy = true

        XCTAssertEqual(settledFrames(of: provider), idle)
    }

    // MARK: - What stays as it was

    /// At accessibility sizes a row and the other screens lay the buttons out alike.
    func testButtons_AtAccessibilitySizes_AreTheSameInARowAndElsewhere() {
        let provider = StubTitleProvider(types: [.download, .return],
                                         titles: [.download: "Herunterladen", .return: "Zurückgeben"])
        for textSize in [DynamicTypeSize.accessibility1, .accessibility5] {
            let inRow = size(of: rowButtons(provider), width: rowWidth, at: textSize)
            let elsewhere = size(of: BookButtonsView(provider: provider, size: .medium), width: rowWidth, at: textSize)
            XCTAssertEqual(inRow, elsewhere, "\(textSize)")
        }
    }

    /// Only the list row stacks: book detail and the loan sheet size their heights for one line of buttons.
    func testBookDetailAndLoanSheet_TooNarrowForTheButtons_KeepOneLine() {
        let width: CGFloat = 150
        let (book, container) = makeLoan(in: .downloadNeeded)
        let model = container.bookCellModelCache.model(for: book)
        let sheet = HalfSheetView(viewModel: model, backgroundColor: .white, coverImage: .constant(nil))
        let detail = NavigationStack { BookDetailView(book: book) }.environment(\.appContainer, container)

        let sheetFrames = labeledFrames(in: sheet, width: width, at: .large)
        let detailFrames = labeledFrames(in: detail, width: width, at: .large)

        for (name, frames, types) in [("loan sheet", sheetFrames, model.buttonTypes),
                                      ("book detail", detailFrames, [BookButtonType.get, .sample])] {
            let buttons = types.compactMap { frames[$0.title(for: book)] }
            XCTAssertEqual(buttons.count, 2, "\(name): \(frames.keys)")
            XCTAssertGreaterThan((buttons.last?.maxX ?? 0) - (buttons.first?.minX ?? 0), width, "\(name): the buttons fit")
            XCTAssertEqual(buttons.first?.midY ?? 0, buttons.last?.midY ?? 1, accuracy: 0.5, name)
        }
    }

    // MARK: - The layout

    /// Buttons of unequal height are centered on one line; in a stack the smaller gap separates them.
    func testFittingButtonLayout_PlacesButtonsOfUnequalHeight() {
        let buttons = FittingButtonLayout(spacing: 16, stackedSpacing: 8) {
            Color.red.frame(width: 60, height: 20).accessibilityElement().accessibilityLabel("short")
            Color.red.frame(width: 60, height: 44).accessibilityElement().accessibilityLabel("tall")
        }

        let line = labeledFrames(in: buttons, width: 200, at: .large)
        let stack = labeledFrames(in: buttons, width: 100, at: .large)

        XCTAssertEqual(line["short"]?.midY ?? 0, line["tall"]?.midY ?? 1, accuracy: 0.5)
        XCTAssertEqual((stack["tall"]?.minY ?? 0) - (stack["short"]?.maxY ?? 0), 8, accuracy: 0.5)
    }

    /// A container with no width yet gets a stack, not a failure.
    func testFittingButtonLayout_WithZeroWidth_Stacks() {
        let layout = FittingButtonLayout(spacing: 16, stackedSpacing: 8) {
            Color.red.frame(width: 60, height: 20)
            Color.red.frame(width: 60, height: 44)
        }

        XCTAssertEqual(size(of: layout, width: 0), CGSize(width: 60, height: 72))
    }

    // MARK: - Helpers

    private func rowButtons(_ provider: StubTitleProvider) -> BookButtonsView<StubTitleProvider> {
        BookButtonsView(provider: provider, size: .medium, stacksWhenTooWide: true)
    }

    private func size(of view: some View, width: CGFloat, height: CGFloat = .greatestFiniteMagnitude,
                      at textSize: DynamicTypeSize = .large) -> CGSize {
        UIHostingController(rootView: view.environment(\.dynamicTypeSize, textSize))
            .sizeThatFits(in: CGSize(width: width, height: height))
    }

    /// The frames of the buttons of a whole row as wide as the list on a 375-point screen.
    private func rowButtonFrames(_ model: BookCellModel, previewEnabled: Bool, at textSize: DynamicTypeSize) -> [CGRect] {
        frames(of: model, in: NormalBookCell(model: model, previewEnabled: previewEnabled), width: rowWidth,
               alignment: .center, at: textSize)
    }

    /// Each button's frame inside the space beside the cover, in the order the buttons are listed.
    private func hostedFrames(of provider: StubTitleProvider, at textSize: DynamicTypeSize) -> [CGRect] {
        frames(of: provider, in: rowButtons(provider), width: columnWidth, alignment: .leading, at: textSize)
    }

    /// The frame of the book's row in the list on a screen this wide.
    private func listRowFrame(_ book: TPPBook, _ container: AppContainer, screenWidth: CGFloat,
                              at textSize: DynamicTypeSize) throws -> CGRect {
        let list = ScrollView { BookListView(books: [book], isLoading: .constant(false), onSelect: { _ in }) }
            .environment(\.appContainer, container)
        let mounted = mount(list, size: CGSize(width: screenWidth, height: 667), at: textSize)
        // The row appears with an animation that scales its frame.
        mounted.settle(1)
        return try XCTUnwrap(labeledFrames(in: mounted)[book.voiceOverLabel])
    }

    /// The frames of the elements in a view this wide, by label.
    private func labeledFrames(in view: some View, width: CGFloat, at textSize: DynamicTypeSize) -> [String: CGRect] {
        labeledFrames(in: mount(view.frame(width: width), size: CGSize(width: 375, height: 667), at: textSize))
    }

    private func labeledFrames(in host: AccessibilityAuditHost) -> [String: CGRect] {
        let elements = AccessibilityTraversalAudit.traverse(host.window).filter { !$0.label.isEmpty }
        return Dictionary(elements.map { ($0.label, $0.frame) }) { first, _ in first }
    }

    private func mount(_ view: some View, size: CGSize, at textSize: DynamicTypeSize) -> AccessibilityAuditHost {
        host?.tearDown()
        let mounted = AccessibilityAuditHost(UIHostingController(rootView: view.environment(\.dynamicTypeSize, textSize)), size: size)
        host = mounted
        return mounted
    }

    private func frames<Provider: BookButtonProvider>(
        of provider: Provider, in view: some View, width: CGFloat, alignment: Alignment, at textSize: DynamicTypeSize
    ) -> [CGRect] {
        let screen = view
            .frame(width: width, alignment: alignment)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        let mounted = mount(screen, size: CGSize(width: 375, height: 667), at: textSize)
        return buttonFrames(of: provider, in: mounted)
    }

    /// The mounted buttons' frames after SwiftUI has applied a change.
    private func settledFrames(of provider: StubTitleProvider) -> [CGRect] {
        guard let host else { return [] }
        host.settle(1)
        return buttonFrames(of: provider, in: host)
    }

    private func buttonFrames(of provider: some BookButtonProvider, in host: AccessibilityAuditHost) -> [CGRect] {
        let elements = AccessibilityTraversalAudit.traverse(host.window)
        return provider.buttonTypes.compactMap { type in
            elements.first { $0.label == provider.buttonTitle(for: type) }?.frame
        }
    }

    private func assertInReadingOrder(_ frames: [CGRect], _ message: String) {
        for (first, second) in zip(frames, frames.dropFirst()) {
            XCTAssertTrue(second.minX >= first.maxX || second.minY >= first.maxY, message)
        }
    }

    /// The shipped translations of the buttons' titles.
    private func titles(for types: [BookButtonType], in language: String) throws -> [BookButtonType: String] {
        let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"), language)
        let strings = try XCTUnwrap(NSDictionary(contentsOfFile: path + "/Localizable.strings") as? [String: String], language)
        var titles: [BookButtonType: String] = [:]
        for type in types {
            titles[type] = try XCTUnwrap(strings[type.title], "\(language) has no translation of \(type.title)")
        }
        return titles
    }

    /// A book on hold with a sample, so its row shows Manage Hold and Preview.
    private func makeHoldModel() -> BookCellModel {
        let container = makeTestAppContainer()
        let registry = TPPBookRegistryMock()
        let imageCache = MockImageCache()
        let book = makeBook(
            TPPOPDSAcquisitionAvailabilityReserved(holdPosition: 1016, copiesTotal: 5, since: nil, until: nil),
            imageCache: imageCache
        )
        registry.addBook(book, state: .holding)
        return BookCellModel(
            book: book, imageCache: imageCache, bookRegistry: registry, downloadCenter: container.downloadCenter,
            accountsManager: container.accountsManager, samplePreviewManager: container.samplePreviewManager,
            readerService: container.readerService, reachability: MockReachability(initiallyConnected: true),
            bookOpenDependencies: .testDouble()
        )
    }

    /// A loan with 15 days left, and a container whose registry holds it.
    private func makeLoan(in state: TPPBookState) -> (book: TPPBook, container: AppContainer) {
        let until = Date().addingTimeInterval(15.5 * 24 * 60 * 60)
        let book = makeBook(
            TPPOPDSAcquisitionAvailabilityLimited(copiesAvailable: 1, copiesTotal: 5, since: nil, until: until),
            imageCache: MockImageCache()
        )
        let registry = TPPBookRegistryMock()
        registry.addBook(book, state: state)
        return (book, makeTestAppContainer(bookRegistry: registry))
    }

    private func makeBook(_ availability: TPPOPDSAcquisitionAvailability, imageCache: MockImageCache) -> TPPBook {
        let acquisition = TPPOPDSAcquisition(
            relation: .generic,
            type: DistributorType.EpubZip.rawValue,
            hrefURL: URL(string: "https://example.com/book")!,
            indirectAcquisitions: [],
            availability: availability
        )
        return TPPBook(
            acquisitions: [acquisition], authors: [TPPBookAuthor(authorName: "Row Author", relatedBooksURL: nil)],
            categoryStrings: [], distributor: nil, identifier: "row-width-book", imageURL: nil, imageThumbnailURL: nil,
            published: nil, publisher: nil, subtitle: nil, summary: nil, title: "Row Title", updated: Date(),
            annotationsURL: nil, analyticsURL: nil, alternateURL: nil, relatedWorksURL: nil, previewLink: acquisition,
            seriesURL: nil, revokeURL: nil, reportURL: nil, timeTrackingURL: nil, contributors: [:], bookDuration: nil,
            imageCache: imageCache
        )
    }
}

@MainActor
private final class StubTitleProvider: BookButtonProvider {
    let book = TPPBookMocker.mockBook(title: "A Book", authors: "An Author")
    let buttonTypes: [BookButtonType]
    @Published var titles: [BookButtonType: String]
    @Published var isBusy = false

    init(types: [BookButtonType], titles: [BookButtonType: String]) {
        buttonTypes = types
        self.titles = titles
    }

    func handleAction(for type: BookButtonType) {}
    func isProcessing(for type: BookButtonType) -> Bool { isBusy }
    func buttonTitle(for type: BookButtonType) -> String { titles[type] ?? type.title }
}
