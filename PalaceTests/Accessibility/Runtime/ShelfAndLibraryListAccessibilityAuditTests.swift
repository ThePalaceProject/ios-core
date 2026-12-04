//
//  ShelfAndLibraryListAccessibilityAuditTests.swift
//  PalaceTests
//
//  Runtime audit of two controls Apple's accessibility audit flagged: the sort
//  and filter buttons above My Books and a catalog lane, and the search field
//  on the Add Library list.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
import SwiftUI
import UIKit
@testable import Palace

@MainActor
final class ShelfAndLibraryListAccessibilityAuditTests: XCTestCase {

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

    /// The sort and filter buttons are at least 44x44 pt and a double-tap on each runs its action.
    func testFacetToolbar_sortAndFilterButtons_meetTheTouchTargetMinimumAndActivate() {
        var sorts = 0
        var filters = 0
        let toolbar = FacetToolbarView(
            title: nil,
            showFilter: true,
            onSort: { sorts += 1 },
            onFilter: { filters += 1 },
            currentSortTitle: "Title"
        )
        let host = AccessibilityAuditHost(UIHostingController(rootView: toolbar))
        self.host = host

        let report = AccessibilityTraversalAudit.audit(screen: "facet_toolbar", root: host.window,
                                                       window: host.window, checkTouchTargets: true,
                                                       afterEachActivation: { _ in host.settle(0.2) })

        XCTAssertEqual(report.violations, [], report.dump)
        XCTAssertNotNil(report.element(labeled: String(format: Strings.Generic.sortByFormat, "Title")), report.dump)
        XCTAssertNotNil(report.element(labeled: Strings.Generic.filter), report.dump)
        XCTAssertEqual(sorts, 1, "a double-tap on Sort must run the sort action once")
        XCTAssertEqual(filters, 1, "a double-tap on Filter must run the filter action once")
    }

    /// VoiceOver names the Add Library search field instead of reading only "search field".
    func testAddLibrarySearchBar_searchFieldHasALabel() {
        let delegate = SearchBarDelegateStub()
        let searchBar = TPPAccountList.makeSearchBar(delegate: delegate)
        let controller = UIViewController()
        controller.view.backgroundColor = .white
        searchBar.frame = CGRect(x: 0, y: 100, width: 402, height: 56)
        controller.view.addSubview(searchBar)
        let host = AccessibilityAuditHost(controller)
        self.host = host

        let elements = AccessibilityTraversalAudit.traverse(host.window)
        let field = elements.first { $0.object === searchBar.searchTextField }

        XCTAssertNotNil(field, "the search field must be reachable by VoiceOver\n" + elements.map(\.path).joined(separator: "\n"))
        XCTAssertEqual(field?.label, Strings.TPPWelcomeScreenViewController.findYourLibrary)
        XCTAssertEqual(searchBar.placeholder, Strings.Generic.search)
    }

    /// Text typed into the field reaches the list's delegate, which filters the libraries.
    func testAddLibrarySearchBar_typedText_reachesTheDelegate() {
        let delegate = SearchBarDelegateStub()
        let searchBar = TPPAccountList.makeSearchBar(delegate: delegate)
        let controller = UIViewController()
        searchBar.frame = CGRect(x: 0, y: 100, width: 402, height: 56)
        controller.view.addSubview(searchBar)
        let host = AccessibilityAuditHost(controller)
        self.host = host

        searchBar.searchTextField.insertText("A1")

        XCTAssertEqual(delegate.texts, ["A1"])
    }
}

private final class SearchBarDelegateStub: NSObject, UISearchBarDelegate {
    private(set) var texts: [String] = []

    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        texts.append(searchText)
    }
}
