//
//  CatalogSearchLayoutTests.swift
//  PalaceTests
//

import SwiftUI
import XCTest
import PalaceCatalog
@testable import Palace

/// The search field, the format choice and the results share one column, so a field that is as wide as
/// its text pushes all of them off the screen.
@MainActor
final class CatalogSearchLayoutTests: XCTestCase {

    private let phone = CGRect(x: 0, y: 0, width: 375, height: 667)
    private let longQuery = "a history of the united states and the people who lived there"

    func testSearch_WithALongQuery_StaysOnTheScreen() async throws {
        let window = try await showSearch(textSize: .large)
        let field = try XCTUnwrap(views(UITextField.self, in: window).first)

        field.text = longQuery
        field.sendActions(for: .editingChanged)

        try await assertStaysOnTheScreen(window, field: field)
        XCTAssertEqual(field.text, longQuery)
    }

    func testSearch_AtTheLargestTextSize_StaysOnTheScreen() async throws {
        let window = try await showSearch(textSize: .accessibility5)
        let field = try XCTUnwrap(views(UITextField.self, in: window).first)

        XCTAssertGreaterThan(field.font?.pointSize ?? 0, 40, "the field does not use the largest text size")
        try await assertStaysOnTheScreen(window, field: field)

        let symbol = UIImage(
            systemName: "xmark.circle.fill",
            withConfiguration: UIImage.SymbolConfiguration(font: try XCTUnwrap(field.font))
        )
        let clearButtonStart = phone.maxX - 24 - (try XCTUnwrap(symbol).size.width)
        XCTAssertLessThanOrEqual(field.convert(field.bounds, to: window).maxX, clearButtonStart, "the clear button covers the text")
    }

    func testFormatChoice_ShowsTheAppsWordsForTheServersFormats() async throws {
        let window = try await showSearch(textSize: .large)
        let formats = try XCTUnwrap(views(UISegmentedControl.self, in: window).first)

        let titles = (0..<formats.numberOfSegments).map { formats.titleForSegment(at: $0) }

        XCTAssertEqual(titles, ["All", "Ebooks", "Audiobooks"])
    }

    // MARK: - Helpers

    /// Shows the search screen with three formats whose server titles differ from the app's words.
    private func showSearch(textSize: DynamicTypeSize) async throws -> UIWindow {
        let repository = CatalogRepositoryMock()
        repository.fetchSearchEntryPointsResult = try [("All", "All titles"), ("Book", "Server books"), ("Audio", "Server audio")].map {
            SearchFormatEntry(
                id: $0.0, title: $0.1,
                groupsFeedURL: try XCTUnwrap(URL(string: "https://library.test/groups/?entrypoint=\($0.0)")),
                searchDescriptorURL: nil, isActive: $0.0 == "All"
            )
        }
        let view = CatalogSearchView(
            repository: repository,
            baseURL: { URL(string: "https://library.test/groups/") },
            books: [],
            onBookSelected: { _ in },
            appContainer: makeTestAppContainer(bookRegistry: TPPBookRegistryMock())
        )
        let host = AccessibilityAuditHost(
            UIHostingController(rootView: view.environment(\.dynamicTypeSize, textSize)), size: phone.size
        )
        addTeardownBlock { @MainActor in host.tearDown() }
        let window = host.window
        await awaitConditionAsync { !self.views(UISegmentedControl.self, in: window).isEmpty }
        return window
    }

    private func assertStaysOnTheScreen(
        _ window: UIWindow, field: UITextField, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let formats = try XCTUnwrap(views(UISegmentedControl.self, in: window).first, file: file, line: line)
        // The field's size follows its text one layout pass later, so look until the frames no longer change.
        var frames: [CGRect] = []
        await awaitConditionAsync(pollInterval: 0.2, file: file, line: line) {
            window.layoutIfNeeded()
            let last = frames
            frames = [field, formats].map { $0.convert($0.bounds, to: window) }
            return frames == last
        }
        for frame in frames {
            XCTAssertGreaterThan(frame.width, 200, "\(frames)", file: file, line: line)
            XCTAssertGreaterThanOrEqual(frame.minX, 0, "\(frames)", file: file, line: line)
            XCTAssertLessThanOrEqual(frame.maxX, phone.maxX, "\(frames)", file: file, line: line)
        }
    }

    private func views<V: UIView>(_ type: V.Type, in root: UIView) -> [V] {
        root.subviews.flatMap { ($0 as? V).map { [$0] } ?? views(type, in: $0) }
    }
}
