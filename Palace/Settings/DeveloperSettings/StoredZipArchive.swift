//
//  StoredZipArchive.swift
//  Palace
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import Foundation

/// Writes a zip whose entries are stored without compression. The app links no
/// zip library, and the QA state export is small text, so compression is not
/// worth a dependency. The archive is read by any standard zip reader.
enum StoredZipArchive {
    struct Entry {
        let name: String
        let data: Data
    }

    enum Failure: Error, Equatable {
        case tooLarge
    }

    /// General-purpose flag bit 11: names are UTF-8.
    private static let utf8NamesFlag: UInt16 = 0x0800
    private static let version: UInt16 = 20

    /// Classic zip records sizes and offsets in 32 bits; `sizeLimit` is
    /// lowered only by tests.
    static func make(entries: [Entry], modified: Date, sizeLimit: Int = Int(UInt32.max)) throws -> Data {
        let names = entries.map { Data($0.name.utf8) }
        // Each entry: a 30-byte local header and a 46-byte central header, each
        // followed by the name; then the data. The end record is 22 bytes.
        let archiveSize = zip(entries, names).reduce(22) { $0 + 76 + 2 * $1.1.count + $1.0.data.count }
        guard archiveSize < sizeLimit, entries.count <= Int(UInt16.max),
              names.allSatisfy({ $0.count <= Int(UInt16.max) }) else {
            throw Failure.tooLarge
        }
        let (dosTime, dosDate) = dosDateTime(modified)
        var archive = Data()
        var centralDirectory = Data()
        for (entry, name) in zip(entries, names) {
            let crc = crc32(entry.data)
            let size = UInt32(entry.data.count)
            let offset = UInt32(archive.count)

            archive.append(le32: 0x0403_4b50)
            archive.append(le16: version)
            archive.append(le16: utf8NamesFlag)
            archive.append(le16: 0)               // stored
            archive.append(le16: dosTime)
            archive.append(le16: dosDate)
            archive.append(le32: crc)
            archive.append(le32: size)            // compressed size
            archive.append(le32: size)
            archive.append(le16: UInt16(name.count))
            archive.append(le16: 0)               // extra field length
            archive.append(name)
            archive.append(entry.data)

            centralDirectory.append(le32: 0x0201_4b50)
            centralDirectory.append(le16: version) // made by
            centralDirectory.append(le16: version) // needed to extract
            centralDirectory.append(le16: utf8NamesFlag)
            centralDirectory.append(le16: 0)
            centralDirectory.append(le16: dosTime)
            centralDirectory.append(le16: dosDate)
            centralDirectory.append(le32: crc)
            centralDirectory.append(le32: size)
            centralDirectory.append(le32: size)
            centralDirectory.append(le16: UInt16(name.count))
            centralDirectory.append(le16: 0)      // extra field length
            centralDirectory.append(le16: 0)      // comment length
            centralDirectory.append(le16: 0)      // disk number
            centralDirectory.append(le16: 0)      // internal attributes
            centralDirectory.append(le32: 0)      // external attributes
            centralDirectory.append(le32: offset)
            centralDirectory.append(name)
        }
        let directoryOffset = UInt32(archive.count)
        archive.append(centralDirectory)
        archive.append(le32: 0x0605_4b50)
        archive.append(le16: 0)                   // this disk
        archive.append(le16: 0)                   // disk with the directory
        archive.append(le16: UInt16(entries.count))
        archive.append(le16: UInt16(entries.count))
        archive.append(le32: UInt32(centralDirectory.count))
        archive.append(le32: directoryOffset)
        archive.append(le16: 0)                   // comment length
        return archive
    }

    private static let crcTable: [UInt32] = (0..<256).map { index in
        (0..<8).reduce(UInt32(index)) { crc, _ in
            crc & 1 == 1 ? 0xEDB8_8320 ^ (crc >> 1) : crc >> 1
        }
    }

    /// CRC-32 (IEEE 802.3), as zip requires.
    static func crc32(_ data: Data) -> UInt32 {
        ~data.reduce(~UInt32(0)) { crc, byte in
            crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
    }

    /// MS-DOS time and date fields, in UTC.
    private static func dosDateTime(_ date: Date) -> (time: UInt16, date: UInt16) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = max((c.year ?? 1980) - 1980, 0)
        let time = UInt16((c.hour ?? 0) << 11 | (c.minute ?? 0) << 5 | (c.second ?? 0) / 2)
        let day = UInt16(year << 9 | (c.month ?? 1) << 5 | (c.day ?? 1))
        return (time, day)
    }
}

private extension Data {
    mutating func append(le16 value: UInt16) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    mutating func append(le32 value: UInt32) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
