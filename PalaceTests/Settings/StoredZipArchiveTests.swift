//
//  StoredZipArchiveTests.swift
//  PalaceTests
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
@testable import Palace

final class StoredZipArchiveTests: XCTestCase {

    /// The check value every CRC-32 (IEEE) implementation must give.
    func testCRC32_StandardCheckInput_GivesTheStandardCheckValue() {
        XCTAssertEqual(StoredZipArchive.crc32(Data("123456789".utf8)), 0xCBF4_3926)
    }

    func testCRC32_EmptyInput_IsZero() {
        XCTAssertEqual(StoredZipArchive.crc32(Data()), 0)
    }

    /// A reader that walks the central directory finds every entry, in order,
    /// with its bytes and a CRC that matches them.
    func testMake_ThreeEntries_ReadBackByTheirCentralDirectory() throws {
        let entries = [
            StoredZipArchive.Entry(name: "manifest.json", data: Data("{}".utf8)),
            StoredZipArchive.Entry(name: "container/Documents/Logs/palace_error.log", data: Data("line\n".utf8)),
            StoredZipArchive.Entry(name: "empty.json", data: Data())
        ]

        let zip = try StoredZipArchive.make(entries: entries, modified: Date(timeIntervalSince1970: 1_765_465_200))

        let read = try StoredZipReader.entries(in: zip)
        XCTAssertEqual(read.map(\.name), entries.map(\.name))
        XCTAssertEqual(read.map(\.data), entries.map(\.data))
        XCTAssertEqual(read.map(\.crc), entries.map { StoredZipArchive.crc32($0.data) })
    }

    /// The archive must stay below the 32-bit size limit; one byte short of it
    /// is written, exactly at it is refused.
    func testMake_SizeLimit_RefusesAnArchiveThatReachesIt() throws {
        let entries = [StoredZipArchive.Entry(name: "a.json", data: Data("{}".utf8))]
        let size = try StoredZipArchive.make(entries: entries, modified: Date()).count

        XCTAssertNoThrow(try StoredZipArchive.make(entries: entries, modified: Date(), sizeLimit: size + 1))
        XCTAssertThrowsError(try StoredZipArchive.make(entries: entries, modified: Date(), sizeLimit: size)) {
            XCTAssertEqual($0 as? StoredZipArchive.Failure, .tooLarge)
        }
    }

    /// Header times are UTC whatever the device time zone, so two exports of
    /// one moment carry the same bytes.
    func testMake_HeaderTime_IsUTCInAnotherTimeZone() throws {
        let original = NSTimeZone.default
        NSTimeZone.default = TimeZone(identifier: "America/New_York") ?? original
        defer { NSTimeZone.default = original }
        let entries = [StoredZipArchive.Entry(name: "a", data: Data())]

        let zip = try StoredZipArchive.make(entries: entries, modified: Date(timeIntervalSince1970: 1_765_465_200)) // 2025-12-11 15:00:00Z

        let header = [UInt8](zip.prefix(14))
        XCTAssertEqual(UInt16(header[10]) | UInt16(header[11]) << 8, 15 << 11, "15:00:00 as an MS-DOS time")
        XCTAssertEqual(UInt16(header[12]) | UInt16(header[13]) << 8, (45 << 9) | (12 << 5) | 11, "2025-12-11 as an MS-DOS date")
    }

    func testMake_NoEntries_IsAnEmptyArchive() throws {
        let zip = try StoredZipArchive.make(entries: [], modified: Date())

        XCTAssertEqual(try StoredZipReader.entries(in: zip).count, 0)
        XCTAssertEqual(zip.count, 22, "an empty zip is the end-of-central-directory record alone")
    }
}

/// Reads a zip whose entries are stored (method 0) through its central
/// directory, checking each local header on the way. Every read is bounds
/// checked, so a malformed archive throws instead of trapping the test run.
enum StoredZipReader {
    struct ReadEntry {
        let name: String
        let data: Data
        let crc: UInt32
    }

    enum Failure: Error { case malformed(String) }

    static func entries(in zip: Data) throws -> [ReadEntry] {
        let bytes = [UInt8](zip)
        guard bytes.count >= 22, try u32(bytes, bytes.count - 22) == 0x0605_4b50 else {
            throw Failure.malformed("no end-of-central-directory record at the end")
        }
        let eocd = bytes.count - 22
        let count = Int(try u16(bytes, eocd + 10))
        var cursor = Int(try u32(bytes, eocd + 16))
        var result: [ReadEntry] = []
        for _ in 0..<count {
            guard try u32(bytes, cursor) == 0x0201_4b50 else { throw Failure.malformed("central header") }
            let method = try u16(bytes, cursor + 10)
            let crc = try u32(bytes, cursor + 16)
            let size = Int(try u32(bytes, cursor + 20))
            let nameLength = Int(try u16(bytes, cursor + 28))
            let extraLength = Int(try u16(bytes, cursor + 30))
            let commentLength = Int(try u16(bytes, cursor + 32))
            let localOffset = Int(try u32(bytes, cursor + 42))
            let name = String(decoding: try slice(bytes, cursor + 46, nameLength), as: UTF8.self)
            guard method == 0 else { throw Failure.malformed("\(name) is compressed") }
            guard try u32(bytes, localOffset) == 0x0403_4b50 else { throw Failure.malformed("local header of \(name)") }
            let localName = Int(try u16(bytes, localOffset + 26))
            let localExtra = Int(try u16(bytes, localOffset + 28))
            let start = localOffset + 30 + localName + localExtra
            result.append(ReadEntry(name: name, data: Data(try slice(bytes, start, size)), crc: crc))
            cursor += 46 + nameLength + extraLength + commentLength
        }
        return result
    }

    private static func slice(_ b: [UInt8], _ start: Int, _ length: Int) throws -> ArraySlice<UInt8> {
        guard start >= 0, length >= 0, start + length <= b.count else { throw Failure.malformed("read past the end") }
        return b[start..<(start + length)]
    }

    private static func u16(_ b: [UInt8], _ i: Int) throws -> UInt16 {
        let s = try slice(b, i, 2)
        return UInt16(s[i]) | UInt16(s[i + 1]) << 8
    }

    private static func u32(_ b: [UInt8], _ i: Int) throws -> UInt32 {
        let s = try slice(b, i, 4)
        return UInt32(s[i]) | UInt32(s[i + 1]) << 8 | UInt32(s[i + 2]) << 16 | UInt32(s[i + 3]) << 24
    }
}
