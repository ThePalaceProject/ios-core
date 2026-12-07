//
//  ReaderNavigatorTopInsetTests.swift
//  PalaceTests
//
//  Where the EPUB page starts relative to the reader's navigation bar. A link
//  target or chapter start scrolled to the top of the page must not sit under
//  the bar while it is shown, and the page must not move when the bar toggles.
//
//  Copyright (c) 2026 The Palace Project. All rights reserved.
//

import XCTest
import ReadiumNavigator
import ReadiumShared
@testable import Palace

final class ReaderNavigatorTopInsetTests: XCTestCase {

    private typealias Reader = TPPBaseReaderViewController

    private var window: UIWindow?

    override func tearDown() {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        super.tearDown()
    }

    // MARK: - Rule

    /// iPhone 17 Pro: status area 62 pt, bar 54 pt. The page starts at the
    /// bar's bottom edge, not at the 100 pt letterbox inside the bar.
    func testTopInset_WhenStatusAreaAndBarExceedTheLetterbox_StartsBelowTheBar() {
        XCTAssertEqual(Reader.navigatorTopInset(windowSafeAreaTop: 62, navigationBarHeight: 54), 116)
    }

    /// Phones whose status area and bar fit in the letterbox keep its 100 pt,
    /// so the book title still has room above the page.
    func testTopInset_WhenStatusAreaAndBarFitTheLetterbox_KeepsTheLetterbox() {
        XCTAssertEqual(Reader.navigatorTopInset(windowSafeAreaTop: 47, navigationBarHeight: 44), 100)
        XCTAssertEqual(Reader.navigatorTopInset(windowSafeAreaTop: 0, navigationBarHeight: 32), 100)
    }

    func testTopInset_AtTheLetterboxBoundary_TakesTheLarger() {
        XCTAssertEqual(Reader.navigatorTopInset(windowSafeAreaTop: 50, navigationBarHeight: 50), 100)
        XCTAssertEqual(Reader.navigatorTopInset(windowSafeAreaTop: 50, navigationBarHeight: 51), 101)
    }

    // MARK: - Reader layout

    /// The mounted reader with its bar shown: the page's top edge is at or
    /// below the bar's bottom edge. Only a simulator whose status area and bar
    /// exceed 100 pt (an iPhone with the Dynamic Island) can fail it.
    func testReader_WithTheBarShown_PageStartsBelowTheBar() throws {
        let (reader, nav) = try mountReader()

        reader.toggleNavigationBar()
        settle()

        let bar = try XCTUnwrap(nav.navigationBar.superview).convert(nav.navigationBar.frame, to: nil)
        XCTAssertFalse(nav.isNavigationBarHidden, "the reader did not show its bar")
        XCTAssertGreaterThanOrEqual(pageFrame(reader).minY, bar.maxY,
                                    "page \(pageFrame(reader)) starts under the bar \(bar)")
    }

    /// Showing and hiding the bar leaves the page where it was.
    func testReader_WhenTheBarToggles_PageDoesNotMove() throws {
        let (reader, _) = try mountReader()
        let hiddenTop = pageFrame(reader).minY

        reader.toggleNavigationBar()
        settle()
        let shownTop = pageFrame(reader).minY
        reader.toggleNavigationBar()
        settle()

        XCTAssertEqual(shownTop, hiddenTop)
        XCTAssertEqual(pageFrame(reader).minY, hiddenTop)
    }

    // MARK: - Helpers

    private func mountReader() throws -> (TPPEPUBViewController, UINavigationController) {
        let publication = Publication(manifest: Manifest(
            metadata: Metadata(title: "Top Inset Fixture", languages: ["en"]),
            readingOrder: [Link(href: "chapter1.xhtml", mediaType: .xhtml)]
        ))
        let reader = try TPPEPUBViewController(
            publication: publication,
            book: TPPBookMocker.snapshotEPUB(),
            initialLocation: nil,
            preferences: EPUBPreferences(),
            navigationHub: NavigationCoordinatorHub(tabRouterHub: nil)
        )
        let nav = UINavigationController(rootViewController: reader)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = nav
        window.isHidden = false
        self.window = window
        settle()
        return (reader, nav)
    }

    private func pageFrame(_ reader: TPPEPUBViewController) -> CGRect {
        let page = reader.epubNavigator.view!
        return page.superview?.convert(page.frame, to: nil) ?? page.frame
    }

    private func settle() {
        window?.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        window?.layoutIfNeeded()
    }
}
