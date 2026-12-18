//
//  RegistryResetPositionTests.swift
//  PalaceTests
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
@testable import Palace
import PalaceBookModel
import PalaceBookRegistry

/// The audiobook player stops a moment after a sign-out, so one more position
/// save for the signed-out library can arrive after `reset(_:)`. It must not
/// bring the book back, in memory or in that library's files.
@MainActor
final class RegistryResetPositionTests: PerBookRegistryTestCase {

    func testPositionSave_AfterTheLibraryIsReset_LeavesNoTraceOfTheBook() async throws {
        let registry = await launch()
        let audiobook = book("signed-out-audiobook")
        registry.addBook(audiobook, location: nil, state: .downloadSuccessful,
                         fulfillmentId: nil, readiumBookmarks: nil, genericBookmarks: nil)
        await settle(registry)
        let primary = try String(contentsOf: primaryURL, encoding: .utf8)
        XCTAssertTrue(primary.contains(audiobook.identifier), "PRECONDITION: the book is in the library's file")

        registry.reset(account)
        registry.setLocation(TPPBookLocation(locationString: "{\"timestamp\":42}", renderer: "PalaceAudiobookToolkit"),
                             forIdentifier: audiobook.identifier, account: account)
        await settle(registry)

        XCTAssertNil(registry.location(forIdentifier: audiobook.identifier))
        XCTAssertTrue(registry.allBooks.isEmpty)
        let files = (FileManager.default.enumerator(at: registryDirectory, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL } ?? [])
            .filter { !$0.hasDirectoryPath }
        for file in files {
            let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            XCTAssertFalse(text.contains(audiobook.identifier), "\(file.lastPathComponent) still names the book")
        }
    }
}
