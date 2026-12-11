//
//  LoanSheetSmallPhoneLayoutTests.swift
//  PalaceTests
//
//  The borrow and return sheet keeps its heading and the book title inside
//  the sheet on a 375 by 667 point phone at every text size.
//

import SwiftUI
import XCTest
@testable import Palace

@MainActor
final class LoanSheetSmallPhoneLayoutTests: XCTestCase {

    /// Width of a 375 by 667 point phone (iPhone SE).
    private let smallPhoneWidth: CGFloat = 375
    /// Height of the phone sheet's medium detent on that phone, measured on an
    /// iPhone SE (3rd generation) simulator: the sheet's top edge is at 316 points.
    private let smallPhoneMediumSheetHeight: CGFloat = 351

    private var registry: TPPBookRegistryMock!
    private var appContainer: AppContainer!

    override class func tearDown() {
        MainActor.assumeIsolated { AccessibilityRuntime.restore() }
        super.tearDown()
    }

    override func setUp() {
        super.setUp()
        // SwiftUI builds the accessibility tree these frames are read from only
        // while the accessibility runtime is on; a fresh simulator has it off.
        XCTAssertTrue(AccessibilityRuntime.enable(), "could not enable the accessibility runtime")
        registry = TPPBookRegistryMock()
        appContainer = makeTestAppContainer(bookRegistry: registry)
    }

    override func tearDown() {
        registry = nil
        appContainer = nil
        super.tearDown()
    }

    /// The returning sheet is the tallest phone sheet; its heading and title stay inside
    /// the medium sheet at the default and larger text sizes, where the sheet does not open full height.
    func testReturningSheet_OnSmallPhone_KeepsHeadingAndTitleInsideTheSheet() throws {
        for size in [DynamicTypeSize.large, .xLarge, .xxLarge, .xxxLarge] {
            let frames = try sheetFrames(at: size, sheetHeight: smallPhoneMediumSheetHeight)

            XCTAssertGreaterThanOrEqual(frames.heading.minY, 0, "the RETURNING heading is above the sheet's top at \(size)")
            XCTAssertGreaterThanOrEqual(frames.title.minY, 0, "the book title is above the sheet's top at \(size)")
            XCTAssertLessThanOrEqual(frames.title.maxY, smallPhoneMediumSheetHeight, "the book title is below the sheet at \(size)")
        }
    }

    /// At accessibility sizes the sheet opens full height; the heading and title still start inside it.
    func testReturningSheet_OnSmallPhoneAtLargestTextSize_KeepsHeadingAndTitleInsideTheSheet() throws {
        let fullHeightSheet: CGFloat = 667 - 20 - 10
        let frames = try sheetFrames(at: .accessibility5, sheetHeight: fullHeightSheet)

        XCTAssertGreaterThanOrEqual(frames.heading.minY, 0, "the RETURNING heading is above the sheet's top")
        XCTAssertGreaterThanOrEqual(frames.title.minY, 0, "the book title is above the sheet's top")
        XCTAssertLessThanOrEqual(frames.title.minY, fullHeightSheet, "the book title starts below the sheet")
    }

    // MARK: - Helpers

    /// Lays out the real sheet for a loan that is being returned in a window the size of the
    /// sheet, and reads the heading's and title's frames from the accessibility tree.
    private func sheetFrames(at size: DynamicTypeSize, sheetHeight: CGFloat) throws -> (heading: CGRect, title: CGRect) {
        let book = TPPBookMocker.mockBook(title: "Advanced Accessibility Tests: Media Overlays", authors: "The DAISY Consortium")
        registry.addBook(book, state: .downloadSuccessful)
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
        model.bookState = .returning
        let sheet = HalfSheetView(
            viewModel: model,
            backgroundColor: .white,
            coverImage: .constant(nil),
            accountsManager: appContainer.accountsManager,
            bookRegistry: registry
        )
        .environment(\.appContainer, appContainer)
        .environment(\.dynamicTypeSize, size)

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: smallPhoneWidth, height: sheetHeight))
        defer { window.isHidden = true }
        let host = UIHostingController(rootView: sheet)
        window.rootViewController = host
        window.isHidden = false
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        let heading = try XCTUnwrap(accessibilityFrame(of: Strings.BookDetailView.returning.uppercased(), in: host.view),
                                    "no RETURNING heading in the sheet at \(size)")
        let title = try XCTUnwrap(accessibilityFrame(of: book.title, in: host.view), "no book title in the sheet at \(size)")
        return (window.convert(heading, from: nil), window.convert(title, from: nil))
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
