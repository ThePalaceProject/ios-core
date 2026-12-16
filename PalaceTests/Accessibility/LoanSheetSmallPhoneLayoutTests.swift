//
//  LoanSheetSmallPhoneLayoutTests.swift
//  PalaceTests
//
//  The borrow, return and hold sheet shows its heading, the book title and its
//  buttons without scrolling on a 375 by 667 point phone at the default text
//  size, and lets the patron scroll to all of them at larger sizes.
//

import SwiftUI
import XCTest
import PalaceBookModel
import PalaceCatalog
@testable import Palace

@MainActor
final class LoanSheetSmallPhoneLayoutTests: XCTestCase {

    /// The screen of the smallest supported phone (iPhone SE).
    private let smallPhone = CGSize(width: 375, height: 667)
    private let oneLineTitle = "The Widgets"
    private let twoLineTitle = "Advanced Accessibility Tests: Media Overlays"

    private var registry: TPPBookRegistryMock!
    private var appContainer: AppContainer!
    private var removeLibrary: (() -> Void)?
    private var window: UIWindow?
    private var model: BookCellModel?

    override class func tearDown() {
        MainActor.assumeIsolated { AccessibilityRuntime.restore() }
        super.tearDown()
    }

    override func setUp() {
        super.setUp()
        // On an iPad the sheet has a fixed height that holds this content in any case.
        XCTAssertEqual(UIDevice.current.userInterfaceIdiom, .phone, "these tests need an iPhone simulator")
        // SwiftUI builds the accessibility tree these frames are read from only
        // while the accessibility runtime is on; a fresh simulator has it off.
        XCTAssertTrue(AccessibilityRuntime.enable(), "could not enable the accessibility runtime")
        UIView.setAnimationsEnabled(false)
        registry = TPPBookRegistryMock()
        appContainer = makeTestAppContainer(bookRegistry: registry)
        // The sheet shows the library's name above the book.
        let publication = OPDS2Publication(
            links: [],
            metadata: OPDS2Publication.Metadata(id: "urn:uuid:loan-sheet-library", title: "Fixture Public Library"),
            images: nil
        )
        removeLibrary = appContainer.accountsManager._seedAccountForTesting(
            Account(publication: publication, imageCache: MockImageCache())
        )
    }

    override func tearDown() async throws {
        closeSheet()
        UIView.setAnimationsEnabled(true)
        removeLibrary?()
        removeLibrary = nil
        registry = nil
        appContainer = nil
        try await super.tearDown()
    }

    /// The patron sees what is being returned and the button that finishes it as soon as the
    /// sheet opens, with or without a due date and with a one-line or two-line title.
    func testReturnSheet_OnSmallPhoneAtDefaultSize_ShowsHeadingTitleAndButtonWithoutScrolling() throws {
        for loan in loans {
            defer { closeSheet() }
            let sheet = try openSheet(.returning, for: loan, at: .large)

            try assertVisible([returningHeading, loan.title, Strings.BookButton.returnLoan], in: sheet, "\(loan)")
        }
    }

    /// Tapping Return in an open borrow sheet adds the heading, so the sheet grows and Return Loan
    /// is on screen. On a 667 point phone the sheet is taller than medium before the tap, so this phone
    /// is tall enough for the borrow content in a medium sheet, but not for the return content.
    func testBorrowSheet_WhenReturnIsTapped_GrowsToShowReturnLoan() throws {
        let phone = CGSize(width: 375, height: 740)
        let mediumHeight = try mediumSheetHeight(on: phone)
        for loan in loans {
            defer { closeSheet() }
            let sheet = try openSheet(.borrowed, for: loan, at: .large, on: phone)
            XCTAssertEqual(sheetFrame(sheet).height, mediumHeight, accuracy: 0.5, "before the tap: \(loan)")
            let presenter = try XCTUnwrap(sheet.presentingViewController)
            let labels = [returningHeading, loan.title, Strings.BookButton.returnLoan]

            try XCTUnwrap(model).bookState = .returning

            let returnSheet = try settledSheet(of: presenter, showing: labels)
            XCTAssertGreaterThan(sheetFrame(returnSheet).height, mediumHeight + 1, "after the tap: \(loan)")
            try assertVisible(labels, in: returnSheet, "\(loan)")
        }
    }

    /// The borrow sheet offers its buttons without scrolling too, while the book downloads and after.
    func testBorrowSheet_OnSmallPhoneAtDefaultSize_ShowsTitleAndButtonWithoutScrolling() throws {
        for loan in loans {
            for content in [SheetContent.downloading, .borrowed] {
                defer { closeSheet() }
                let sheet = try openSheet(content, for: loan, at: .large)

                try assertVisible([loan.title] + buttonLabels(of: content), in: sheet, "\(loan), \(content)")
            }
        }
    }

    /// The Manage Hold sheet offers its buttons without scrolling, for a hold that is still waiting
    /// and for one that is ready to borrow.
    func testManageHoldSheet_OnSmallPhoneAtDefaultSize_ShowsHeadingTitleAndButtonsWithoutScrolling() throws {
        for content in [SheetContent.holdWaiting, .holdReady] {
            for loan in loans(for: content) {
                defer { closeSheet() }
                let sheet = try openSheet(content, for: loan, at: .large)

                try assertVisible([manageHoldHeading, loan.title] + buttonLabels(of: content), in: sheet, "\(loan), \(content)")
            }
        }
    }

    /// At larger text sizes the sheet may scroll, but its first text shows when it opens, the
    /// button can be scrolled fully into view, and nothing runs past the sides.
    func testLoanSheets_OnSmallPhoneAtLargerSizes_ReachTheButtonByScrolling() throws {
        for size in [DynamicTypeSize.xxxLarge, .accessibility5] {
            for content in SheetContent.allCases {
                for loan in loans(for: content) {
                    let context = "\(loan), \(content), \(size)"
                    defer { closeSheet() }
                    let sheet = try openSheet(content, for: loan, at: size)
                    let firstText = heading(of: content) ?? loan.title
                    let firstFrame = try frame(of: firstText, in: sheet)
                    XCTAssertGreaterThanOrEqual(firstFrame.minY, sheetFrame(sheet).minY, "\(firstText) is above the sheet: \(context)")
                    XCTAssertLessThan(firstFrame.minY, smallPhone.height, "\(firstText) is below the screen: \(context)")

                    try scrollToBottom(of: sheet)

                    try assertVisible(buttonLabels(of: content), in: sheet, context)
                    for label in [firstText, loan.title] + buttonLabels(of: content) {
                        let found = try frame(of: label, in: sheet)
                        XCTAssertGreaterThanOrEqual(found.minX, 0, "\(label) is cut off at the left: \(context)")
                        XCTAssertLessThanOrEqual(found.maxX, smallPhone.width, "\(label) is cut off at the right: \(context)")
                    }
                }
            }
        }
    }

    /// A phone whose medium sheet already holds the content keeps the medium height.
    func testReturnSheet_OnLargePhoneAtDefaultSize_KeepsTheMediumHeight() throws {
        let largePhone = CGSize(width: 440, height: 956)
        let mediumHeight = try mediumSheetHeight(on: largePhone)

        let sheet = try openSheet(.returning, for: loans[0], at: .large, on: largePhone)

        XCTAssertEqual(sheetFrame(sheet).height, mediumHeight, accuracy: 0.5)
    }

    // MARK: - Helpers

    private struct Loan: CustomStringConvertible {
        let title: String
        let dueDate: Date?
        var description: String { "\"\(title)\", \(dueDate == nil ? "no due date" : "due date")" }
    }

    /// What the sheet shows, with the labels of the buttons the patron needs there.
    private enum SheetContent: CaseIterable {
        case downloading, borrowed, returning, holdWaiting, holdReady

        var isHold: Bool { self == .holdWaiting || self == .holdReady }

        var bookState: TPPBookState {
            switch self {
            case .downloading: .downloading
            case .borrowed: .downloadSuccessful
            case .returning: .returning
            case .holdWaiting, .holdReady: .holding
            }
        }

        var buttonLabels: [String] {
            switch self {
            case .downloading: [Strings.BookButton.cancel]
            case .borrowed: [Strings.BookButton.read]
            case .returning: [Strings.BookButton.returnLoan]
            case .holdWaiting: [Strings.BookButton.cancelHold]
            case .holdReady: [Strings.BookButton.borrow, Strings.BookButton.cancelHold]
            }
        }
    }

    private var loans: [Loan] {
        let dueDate = Date().addingTimeInterval(15 * 24 * 60 * 60)
        return [oneLineTitle, twoLineTitle].flatMap { [Loan(title: $0, dueDate: dueDate), Loan(title: $0, dueDate: nil)] }
    }

    /// A hold sheet does not show a loan's due date, so it needs one loan per title.
    private func loans(for content: SheetContent) -> [Loan] {
        content.isHold ? loans.filter { $0.dueDate == nil } : loans
    }

    private func mediumSheetHeight(on phone: CGSize) throws -> CGFloat {
        defer { closeSheet() }
        let presenter = try present(Text("medium").presentationDetents([.medium]), on: phone)
        return try sheetFrame(settledSheet(of: presenter, showing: ["medium"])).height
    }

    private var returningHeading: String { Strings.BookDetailView.returning.uppercased() }
    private var manageHoldHeading: String { Strings.BookDetailView.manageHold.uppercased() }

    /// The second button of a borrowed book is Return or Remove, after the account the app is signed in to.
    private func buttonLabels(of content: SheetContent) -> [String] {
        guard content == .borrowed, let model else { return content.buttonLabels }
        let giveBack = model.buttonTypes.contains(.return) ? Strings.BookButton.return : Strings.BookButton.remove
        return content.buttonLabels + [giveBack]
    }

    private func heading(of content: SheetContent) -> String? {
        if content.isHold { return manageHoldHeading }
        return content == .returning ? returningHeading : nil
    }

    private func makeBook(_ content: SheetContent, for loan: Loan) -> TPPBook {
        let identifier = UUID().uuidString
        let tomorrow = Date().addingTimeInterval(24 * 60 * 60)
        switch content {
        case .holdWaiting:
            return TPPBookMocker.snapshotReservedBook(identifier: identifier, title: loan.title)
        case .holdReady:
            return TPPBookMocker.snapshotReadyBook(identifier: identifier, title: loan.title, until: tomorrow)
        case .downloading, .borrowed, .returning:
            return loan.dueDate.map {
                TPPBookMocker.mockBookWithLimitedAvailability(identifier: identifier, until: $0, title: loan.title)
            } ?? TPPBookMocker.mockBook(title: loan.title, authors: "Test Author")
        }
    }

    private var libraryName: [String] {
        appContainer.accountsManager.currentAccount.map { [$0.name] } ?? []
    }

    private func openSheet(
        _ content: SheetContent, for loan: Loan, at size: DynamicTypeSize, on phone: CGSize? = nil
    ) throws -> UIViewController {
        let book = makeBook(content, for: loan)
        registry.addBook(book, state: content == .returning ? .downloadSuccessful : content.bookState)
        let model = BookCellModel(
            book: book,
            imageCache: MockImageCache(),
            bookRegistry: registry,
            downloadCenter: appContainer.downloadCenter,
            accountsManager: appContainer.accountsManager,
            samplePreviewManager: appContainer.samplePreviewManager,
            readerService: appContainer.readerService,
            reachability: appContainer.reachability,
            bookOpenDependencies: .testDouble()
        )
        model.bookState = content.bookState
        model.isManagingHold = content.isHold
        self.model = model
        let sheet = HalfSheetView(
            viewModel: model,
            backgroundColor: .white,
            coverImage: .constant(nil),
            accountsManager: appContainer.accountsManager,
            bookRegistry: registry
        )
        .environment(\.appContainer, appContainer)
        .environment(\.dynamicTypeSize, size)

        return try settledSheet(of: present(sheet, on: phone ?? smallPhone), showing: libraryName + [loan.title] + buttonLabels(of: content))
    }

    /// Presents the sheet over a window the size of the phone, so the system applies the
    /// sheet's own detents.
    private func present(_ sheet: some View, on phone: CGSize) throws -> UIViewController {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: phone)
        let presenter = UIHostingController(rootView: Color.clear.sheet(isPresented: .constant(true)) { sheet })
        window.rootViewController = presenter
        window.isHidden = false
        self.window = window
        return presenter
    }

    /// The presented sheet once it shows `labels` and its layout has stopped changing.
    private func settledSheet(of presenter: UIViewController, showing labels: [String]) throws -> UIViewController {
        var lastFrames: [CGRect] = []
        var unchanged = 0
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            guard let sheet = presenter.presentedViewController else { continue }
            let found = labels.compactMap { accessibilityFrame(of: $0, in: sheet.view) }
            guard found.count == labels.count else { continue }
            let frames = [sheetFrame(sheet)] + found
            unchanged = frames == lastFrames ? unchanged + 1 : 0
            if unchanged == 3 { return sheet }
            lastFrames = frames
        }
        XCTFail("the sheet did not settle showing \(labels); last frames \(lastFrames)")
        throw SheetDidNotSettle()
    }

    /// Ends the test: without a settled sheet there is nothing to measure.
    private struct SheetDidNotSettle: Error {}

    private func closeSheet() {
        window?.rootViewController?.dismiss(animated: false)
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        model = nil
    }

    private func sheetFrame(_ sheet: UIViewController) -> CGRect {
        sheet.view.convert(sheet.view.bounds, to: nil)
    }

    private func frame(of label: String, in sheet: UIViewController) throws -> CGRect {
        try XCTUnwrap(accessibilityFrame(of: label, in: sheet.view), "no \"\(label)\" in the sheet")
    }

    private func assertVisible(_ labels: [String], in sheet: UIViewController, _ context: String) throws {
        let screenHeight = try XCTUnwrap(window).frame.height
        for label in labels {
            let found = try frame(of: label, in: sheet)
            XCTAssertGreaterThanOrEqual(found.minY, sheetFrame(sheet).minY, "\(label) is above the sheet's top: \(context)")
            XCTAssertLessThanOrEqual(found.maxY, screenHeight, "\(label) is below the screen: \(context)")
        }
    }

    private func scrollToBottom(of sheet: UIViewController) throws {
        let scrollView = try XCTUnwrap(firstScrollView(in: sheet.view), "the sheet does not scroll")
        let bottom = scrollView.contentSize.height + scrollView.adjustedContentInset.bottom - scrollView.bounds.height
        scrollView.contentOffset.y = max(bottom, -scrollView.adjustedContentInset.top)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }

    private func firstScrollView(in view: UIView) -> UIScrollView? {
        if let scrollView = view as? UIScrollView { return scrollView }
        return view.subviews.lazy.compactMap { self.firstScrollView(in: $0) }.first
    }

    /// The screen frame of the first accessibility element whose label is `label`.
    private func accessibilityFrame(of label: String, in root: UIView) -> CGRect? {
        var queue: [NSObject] = [root]
        var visited = Set<ObjectIdentifier>()
        while !queue.isEmpty {
            let element = queue.removeFirst()
            guard visited.insert(ObjectIdentifier(element)).inserted else { continue }
            if element.accessibilityLabel == label {
                return element.accessibilityFrame
            }
            if let children = element.accessibilityElements as? [NSObject] {
                queue.append(contentsOf: children)
            }
            let count = element.accessibilityElementCount()
            if count != NSNotFound, count > 0 {
                for index in 0..<count {
                    if let child = element.accessibilityElement(at: index) as? NSObject {
                        queue.append(child)
                    }
                }
            }
            if let view = element as? UIView {
                queue.append(contentsOf: view.subviews)
            }
        }
        return nil
    }
}
