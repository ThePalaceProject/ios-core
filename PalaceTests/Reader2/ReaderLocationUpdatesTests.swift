//
//  ReaderLocationUpdatesTests.swift
//  PalaceTests
//
//  Two quick page turns must leave the reader showing the second location,
//  even when the first one's positions lookup finishes later.
//

import XCTest
import ReadiumNavigator
import ReadiumShared
import PalaceBookModel
@testable import Palace

@MainActor
final class ReaderLocationUpdatesTests: XCTestCase {

    /// The older change, still awaiting its lookup, is dropped once a newer
    /// change arrives, so it cannot overwrite the newer page label.
    func testSubmit_WhenOlderChangeFinishesLast_AppliesOnlyNewest() async {
        let updates = ReaderLocationUpdates()
        var applied: [String] = []

        updates.submit({ () -> String in
            try? await Task.sleep(nanoseconds: 100_000_000)
            return "first"
        }, apply: { applied.append($0) })
        let first = updates.current
        updates.submit({ "second" }, apply: { applied.append($0) })
        let second = updates.current

        await second?.value
        await first?.value

        XCTAssertEqual(applied, ["second"])
    }

    /// Changes that do not overlap are each applied, in order.
    func testSubmit_WhenChangesDoNotOverlap_AppliesEach() async {
        let updates = ReaderLocationUpdates()
        var applied: [String] = []

        updates.submit({ "first" }, apply: { applied.append($0) })
        await updates.current?.value
        updates.submit({ "second" }, apply: { applied.append($0) })
        await updates.current?.value

        XCTAssertEqual(applied, ["first", "second"])
    }

    /// Through the reader: two location changes in a row reach
    /// `didChangeLocation` once, with the newer locator, and both positions
    /// are saved, the newer one last, so a cancelled update loses no position.
    func testReader_WhenTwoLocationChangesArriveTogether_AppliesOnlyTheSecond() async throws {
        let registry = LocationRecordingRegistry()
        let reader = try RecordingEPUBReader(
            publication: Publication(manifest: Manifest(
                metadata: Metadata(title: "Location Fixture", languages: ["en"]),
                readingOrder: [
                    Link(href: "chapter1.xhtml", mediaType: .xhtml),
                    Link(href: "chapter2.xhtml", mediaType: .xhtml)
                ]
            )),
            book: TPPBookMocker.snapshotEPUB(),
            initialLocation: nil,
            preferences: EPUBPreferences(),
            navigationHub: NavigationCoordinatorHub(tabRouterHub: nil),
            bookRegistry: registry
        )
        let first = Locator(href: AnyURL(string: "chapter1.xhtml")!, mediaType: .xhtml, title: "First",
                            locations: Locator.Locations(totalProgression: 0.2))
        let second = Locator(href: AnyURL(string: "chapter2.xhtml")!, mediaType: .xhtml, title: "Second",
                             locations: Locator.Locations(totalProgression: 0.6, position: 2))

        (reader as NavigatorDelegate).navigator(reader.epubNavigator, locationDidChange: first)
        (reader as NavigatorDelegate).navigator(reader.epubNavigator, locationDidChange: second)
        await reader.locationUpdates.current?.value

        XCTAssertEqual(reader.appliedHREFs, ["chapter2.xhtml"])
        XCTAssertEqual(reader.positionLabel.text?.hasSuffix(" (Second)"), true)
        XCTAssertEqual(reader.bookTitleLabel.text, "Location Fixture")
        let saved = registry.savedLocations
        XCTAssertEqual(saved.count, 2, "each location change saves its position")
        XCTAssertEqual(saved.last?.contains("chapter2.xhtml"), true)
        XCTAssertEqual(saved.first?.contains("chapter1.xhtml"), true)
    }
}

/// Records each location the reader applies.
private final class RecordingEPUBReader: TPPEPUBViewController {
    private(set) var appliedHREFs: [String] = []

    override func didChangeLocation(_ locator: Locator) {
        appliedHREFs.append(locator.href.string)
        super.didChangeLocation(locator)
    }
}

/// Records the location string of every saved position. Every access holds `lock`.
private final class LocationRecordingRegistry: TPPBookRegistryMock {
    private let lock = NSLock()
    private var saved: [String] = []
    var savedLocations: [String] { lock.withLock { saved } }

    override func setLocation(_ location: TPPBookLocation?, forIdentifier identifier: String) {
        lock.withLock { saved.append(location?.locationString ?? "") }
        super.setLocation(location, forIdentifier: identifier)
    }
}

