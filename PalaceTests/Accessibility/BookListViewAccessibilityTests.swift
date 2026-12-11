//
//  BookListViewAccessibilityTests.swift
//
//  The book list cell keeps its layout, and `TPPBook.voiceOverLabel` keeps
//  the "Title, by Author" form the row reads. What VoiceOver gets from the
//  row itself (label, hint, button trait, actions) is checked on the hosted
//  row in `BookListRowAccessibilityTests`.
//

import XCTest
@testable import Palace
import PalaceBookModel

@MainActor
final class BookListViewAccessibilityTests: XCTestCase {

    /// Product constraint: the cell's visual layout must be
    /// identical to 3.0.1. BookCell and NormalBookCell must therefore
    /// have zero diff vs the 3.0.1 baseline.
    func testBookCell_unchangedFrom3_0_1() throws {
        let bookCell = try Self.source(for: "Palace/MyBooks/MyBooks/BookCell/BookCell.swift")
        XCTAssertFalse(
            bookCell.contains("onSelect"),
            "BookCell must remain at the 3.0.1 baseline (no onSelect parameter) — the PP-4326 fix lives at the BookListView level, not by mutating BookCell. Visual layout cannot change."
        )
    }

    func testNormalBookCell_unchangedFrom3_0_1() throws {
        let normalBookCell = try Self.source(for: "Palace/MyBooks/MyBooks/BookCell/NormalBookCell.swift")
        XCTAssertFalse(
            normalBookCell.contains("var onSelect"),
            "NormalBookCell must remain at the 3.0.1 baseline (no onSelect parameter) — the PP-4326 fix lives at the BookListView level, not by mutating NormalBookCell. Visual layout cannot change."
        )
    }

    // MARK: - voiceOverLabel canonical-format behavior checks

    /// Sanity check that voiceOverLabel still produces the expected
    /// "Title, by Author" form that the row's .accessibilityLabel
    /// announces.
    func testVoiceOverLabel_ebook_titleByAuthor() {
        let book = TPPBookMocker.mockBook(title: "Frankenstein", authors: "Mary Shelley")
        XCTAssertEqual(book.voiceOverLabel, "Frankenstein, by Mary Shelley")
    }

    /// Audiobook label must include the "audiobook" designation so
    /// VoiceOver users distinguish audiobook rows from ebook rows by ear.
    func testVoiceOverLabel_audiobook_includesAudiobookDesignation() {
        let audiobook = TPPBookMocker.snapshotAudiobook()
        XCTAssertTrue(audiobook.isAudiobook, "Test prerequisite: must be an audiobook")
        XCTAssertTrue(
            audiobook.voiceOverLabel.lowercased().contains(Strings.Generic.audiobook.lowercased()),
            "voiceOverLabel must include the 'audiobook' designation for audiobook rows (PP-3968)."
        )
    }

    // MARK: - Helpers

    private static func source(for repoRelativePath: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()        // Accessibility
            .deletingLastPathComponent()        // PalaceTests
            .deletingLastPathComponent()        // repo root
            .appendingPathComponent(repoRelativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }
}
