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
@testable import Palace

@MainActor
final class LoanSheetSmallPhoneLayoutTests: XCTestCase {

    /// The screen of the smallest supported phone (iPhone SE).
    private let smallPhone = CGSize(width: 375, height: 667)
    private let oneLineTitle = "The Widgets"
    private let twoLineTitle = "Advanced Accessibility Tests: Media Overlays"

    private var registry: TPPBookRegistryMock!
    private var appContainer: AppContainer!
    private var window: UIWindow?

    override class func tearDown() {
        MainActor.assumeIsolated { AccessibilityRuntime.restore() }
        super.tearDown()
    }

    override func setUp() {
        super.setUp()
        // SwiftUI builds the accessibility tree these frames are read from only
        // while the accessibility runtime is on; a fresh simulator has it off.
        XCTAssertTrue(AccessibilityRuntime.enable(), "could not enable the accessibility runtime")
        UIView.setAnimationsEnabled(false)
        registry = TPPBookRegistryMock()
        appContainer = makeTestAppContainer(bookRegistry: registry)
    }

    override func tearDown() {
        UIView.setAnimationsEnabled(true)
        registry = nil
        appContainer = nil
        super.tearDown()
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

    /// The borrow sheet offers its buttons without scrolling too, while the book downloads and after.
    func testBorrowSheet_OnSmallPhoneAtDefaultSize_ShowsTitleAndButtonWithoutScrolling() throws {
        for loan in loans {
            for content in [SheetContent.downloading, .borrowed] {
                defer { closeSheet() }
                let sheet = try openSheet(content, for: loan, at: .large)

                try assertVisible([loan.title] + content.buttonLabels, in: sheet, "\(loan), \(content)")
            }
        }
    }

    /// The Manage Hold sheet offers its buttons without scrolling, for a hold that is still waiting
    /// and for one that is ready to borrow.
    func testManageHoldSheet_OnSmallPhoneAtDefaultSize_ShowsHeadingTitleAndButtonsWithoutScrolling() throws {
        for title in [oneLineTitle, twoLineTitle] {
            let loan = Loan(title: title, dueDate: nil)
            for content in [SheetContent.holdWaiting, .holdReady] {
                defer { closeSheet() }
                let sheet = try openSheet(content, for: loan, at: .large)

                try assertVisible([manageHoldHeading, title] + content.buttonLabels, in: sheet, "\(loan), \(content)")
            }
        }
    }

    /// At larger text sizes the sheet may scroll, but its first text shows when it opens, the
    /// button can be scrolled fully into view, and nothing runs past the sides.
    func testLoanSheets_OnSmallPhoneAtLargerSizes_ReachTheButtonByScrolling() throws {
        for size in [DynamicTypeSize.xxxLarge, .accessibility5] {
            for loan in loans {
                for content in SheetContent.allCases {
                    let context = "\(loan), \(content), \(size)"
                    defer { closeSheet() }
                    let sheet = try openSheet(content, for: loan, at: size)
                    let firstText = heading(of: content) ?? loan.title
                    let firstFrame = try frame(of: firstText, in: sheet)
                    XCTAssertGreaterThanOrEqual(firstFrame.minY, sheetFrame(sheet).minY, "\(firstText) is above the sheet: \(context)")
                    XCTAssertLessThan(firstFrame.minY, smallPhone.height, "\(firstText) is below the screen: \(context)")

                    try scrollToBottom(of: sheet)

                    try assertVisible(content.buttonLabels, in: sheet, context)
                    for label in [firstText, loan.title] + content.buttonLabels {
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
        let presenter = try present(Text("medium").presentationDetents([.medium]), on: largePhone)
        let medium = try settledSheet(of: presenter, showing: ["medium"])
        let mediumHeight = sheetFrame(medium).height
        closeSheet()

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

    private var returningHeading: String { Strings.BookDetailView.returning.uppercased() }
    private var manageHoldHeading: String { Strings.BookDetailView.manageHold.uppercased() }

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
        let sheet = HalfSheetView(
            viewModel: model,
            backgroundColor: .white,
            coverImage: .constant(nil),
            accountsManager: appContainer.accountsManager,
            bookRegistry: registry
        )
        .environment(\.appContainer, appContainer)
        .environment(\.dynamicTypeSize, size)

        return try settledSheet(of: present(sheet, on: phone ?? smallPhone), showing: [loan.title] + content.buttonLabels)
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
        throw SheetDidNotSettle("the sheet did not settle showing \(labels); last frames \(lastFrames)")
    }

    private struct SheetDidNotSettle: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private func closeSheet() {
        window?.rootViewController?.dismiss(animated: false)
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
    }

    private func sheetFrame(_ sheet: UIViewController) -> CGRect {
        sheet.view.convert(sheet.view.bounds, to: nil)
    }

    private func frame(of label: String, in sheet: UIViewController) throws -> CGRect {
        try XCTUnwrap(accessibilityFrame(of: label, in: sheet.view), "no \"\(label)\" in the sheet")
    }

    private func assertVisible(_ labels: [String], in sheet: UIViewController, _ context: String) throws {
        for label in labels {
            let found = try frame(of: label, in: sheet)
            XCTAssertGreaterThanOrEqual(found.minY, sheetFrame(sheet).minY, "\(label) is above the sheet's top: \(context)")
            XCTAssertLessThanOrEqual(found.maxY, smallPhone.height, "\(label) is below the screen: \(context)")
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
