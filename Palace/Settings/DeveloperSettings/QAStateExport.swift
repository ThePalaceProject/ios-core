//
//  QAStateExport.swift
//  Palace
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//
//  The Testing menu's "Export QA State" zip: the app's log, each account's
//  registry files with identifiers removed, and allow-listed preferences.
//  Format and privacy rules: docs/architecture/qa-state-export.md.
//

import CryptoKit
import Foundation
import PalaceLogging

/// What the export reads. Production reads the app's own container; tests
/// pass a fixture container.
struct QAStateExportSources {
    var documentsDirectory: URL
    var applicationSupportDirectory: URL
    var bundleIdentifier: String
    var preferences: [String: Any]
    var accounts: [QAStateExportAccount] = []
    var appVersion: String
    var appBuild: String
    var now: Date

    static func live(now: Date = Date()) -> QAStateExportSources? {
        let fileManager = FileManager.default
        guard let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first,
              let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              let bundleID = Bundle.main.bundleIdentifier else {
            return nil
        }
        let info = Bundle.main.infoDictionary ?? [:]
        return QAStateExportSources(documentsDirectory: documents,
                                    applicationSupportDirectory: support,
                                    bundleIdentifier: bundleID,
                                    preferences: UserDefaults.standard.dictionaryRepresentation(),
                                    appVersion: info["CFBundleShortVersionString"] as? String ?? "0",
                                    appBuild: info["CFBundleVersion"] as? String ?? "0",
                                    now: now)
    }
}

/// One library the app lists, as `accounts.json` carries it. `signedIn` says
/// only whether credentials are present; no credential value is read.
struct QAStateExportAccount: Equatable {
    let id: String
    let name: String
    let signedIn: Bool
}

struct QAStateArchive {
    let fileName: String
    let data: Data
}

/// Builds the zip. The format is shared with the QA toolkit's parser, which
/// refuses a zip with a file, key or identifier outside these rules; see
/// docs/architecture/qa-state-export.md before adding anything.
enum QAStateExport {
    static let formatName = "palace-qa-export"
    static let formatVersion = 1
    static let redacted = "redacted"

    private static let fileNamePrefix = "palace-qa-export-"
    private static let perBookFolders = ["books", "books.migrating"]

    // MARK: - Allow-lists

    /// Registry record fields; everything else in a record is dropped.
    private static let metadataKeys: Set<String> = ["id", "title"]
    private static let bookmarkKeys: Set<String> = [
        "href", "location", "time", "chapter", "page", "progressWithinChapter", "progressWithinBook",
        "readingOrderItem", "readingOrderItemOffsetMilliseconds", "locationString", "renderer"
    ]
    private static let bookmarkListKeys = ["bookmarks", "genericBookmarks"]
    private static let perBookKeys: Set<String> = ["identifier", "sequence", "location"]
    private static let booksStateKeys: Set<String> = ["appVersion", "attempts", "verified", "registryDigest", "registrySequence"]

    static let allowedPreferenceKeys: Set<String> = [
        "TPPCurrentAccountIdentifier", "NYPLSettingsLibraryAccountsKey", "NYPLUseBetaLibrariesKey",
        "NYPLSettingsUserAcceptedEULA", "NYPLSettingsVersionKey", "TPPSettingsDownloadOnlyOnWiFi",
        "TPPSettingsEnterLCPPassphraseManually", "showDeveloperSettings",
        "RemoteFeatureFlags.carPlayEnabled", "debug.coverFormatAndDRMLabels",
        // Override keys that do not end in "LocalOverride", listed by name.
        "RemoteFeatureFlags.appRatingForceEligibleOverride", "RemoteFeatureFlags.oidcStubCallbackOverride",
        "RemoteFeatureFlags.chapterScrubberOverride"
    ]
    /// Never exported, even if a later key matched the override pattern.
    static let forbiddenPreferenceKeys: Set<String> = [
        "TPPDeviceIdentifier", "NYPLSettingsCustomMainFeedURL", "NYPLSettingsAccountMainFeedURL",
        "TPPSettingsCustomLibraryRegistryKey", "com.apple.configuration.managed"
    ]
    private static let forbiddenKeyWords = [
        "token", "password", "passphrase", "barcode", "credential", "cookie", "patron",
        "username", "auth", "secret", "email", "udid", "serial"
    ]
    private static let overridePrefix = "RemoteFeatureFlags."
    private static let overrideSuffix = "LocalOverride"
    /// App-rating counters: session count, books completed, prompt counts, opt-out.
    private static let appRatingPrefix = "TPPAppRating"
    static let maxLibraryNameLength = 100

    static func isAllowedPreferenceKey(_ key: String) -> Bool {
        if forbiddenPreferenceKeys.contains(key) { return false }
        if allowedPreferenceKeys.contains(key) { return true }
        let lowercased = key.lowercased()
        if forbiddenKeyWords.contains(where: { lowercased.contains($0) }) { return false }
        if key.hasPrefix(appRatingPrefix) {
            let rest = key.dropFirst(appRatingPrefix.count)
            return !rest.isEmpty && rest.allSatisfy { $0.isASCII && $0.isLetter }
        }
        guard key.hasPrefix(overridePrefix), key.hasSuffix(overrideSuffix),
              key.count > overridePrefix.count + overrideSuffix.count else { return false }
        let name = key.dropFirst(overridePrefix.count).dropLast(overrideSuffix.count)
        return name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    /// `palace_error.log` and its rotations `palace_error.<n>.log` (`PersistentLogger`).
    static func isLogFileName(_ name: String) -> Bool {
        guard name.hasPrefix("palace_error"), name.hasSuffix(".log") else { return false }
        let middle = name.dropFirst("palace_error".count).dropLast(".log".count)
        if middle.isEmpty { return true }
        return middle.first == "." && middle.count > 1 && middle.dropFirst().allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// A folder named by a library id, `urn:uuid:<uuid>`.
    static func isAccountFolderName(_ name: String) -> Bool {
        name.hasPrefix("urn:uuid:") && UUID(uuidString: String(name.dropFirst("urn:uuid:".count))) != nil
    }

    // MARK: - Accounts

    /// The current library first, then the added ones, each id once.
    static func accounts(currentID: String?, addedIDs: [String],
                         name: (String) -> String?, hasCredentials: (String) -> Bool) -> [QAStateExportAccount] {
        var seen = Set<String>()
        return ([currentID].compactMap { $0 } + addedIDs)
            .filter { seen.insert($0).inserted }
            .map { QAStateExportAccount(id: $0, name: name($0) ?? "", signedIn: hasCredentials($0)) }
    }

    /// The `accounts.json` rows: library ids only, each once, and a name of one
    /// line cut at `maxLibraryNameLength` Unicode scalars (what the reader counts).
    private static func accountRows(_ accounts: [QAStateExportAccount]) -> [[String: Any]] {
        var seen = Set<String>()
        return accounts
            .filter { isAccountFolderName($0.id) && seen.insert($0.id).inserted }
            .map { ["id": $0.id, "name": oneLineName($0.name), "signed_in": $0.signedIn] }
    }

    private static func oneLineName(_ name: String) -> String {
        let scalars = name.unicodeScalars.map { scalar -> Unicode.Scalar in
            scalar.value < 32 || scalar.value == 127 ? " " : scalar
        }
        let words = String(String.UnicodeScalarView(scalars)).split(separator: " ", omittingEmptySubsequences: true)
        let line = words.joined(separator: " ")
        return String(String.UnicodeScalarView(line.unicodeScalars.prefix(maxLibraryNameLength)))
    }

    // MARK: - Archive

    static func makeArchive(from sources: QAStateExportSources) throws -> QAStateArchive {
        var files: [StoredZipArchive.Entry] = []
        let preferences = sources.preferences.filter {
            isAllowedPreferenceKey($0.key) && JSONSerialization.isValidJSONObject([$0.value])
        }
        files.append(.init(name: "preferences.json", data: try encode(preferences)))
        files.append(.init(name: "accounts.json", data: try encode(accountRows(sources.accounts))))
        files += logFiles(in: sources.documentsDirectory)
        files += registryFiles(in: sources.applicationSupportDirectory.appendingPathComponent(sources.bundleIdentifier, isDirectory: true),
                               bundleIdentifier: sources.bundleIdentifier)

        let manifest: [String: Any] = [
            "format": formatName,
            "version": formatVersion,
            "created": timestamp(sources.now, format: "yyyy-MM-dd'T'HH:mm:ss'Z'"),
            "app": ["bundle_id": sources.bundleIdentifier, "version": sources.appVersion, "build": sources.appBuild],
            "files": files.map { ["path": $0.name, "sha256": sha256($0.data), "size": $0.data.count] },
            "preferences_keys": preferences.keys.sorted()
        ]
        let entries = [StoredZipArchive.Entry(name: "manifest.json", data: try encode(manifest))] + files
        let name = "\(fileNamePrefix)\(sources.appVersion)-\(sources.appBuild)-\(timestamp(sources.now, format: "yyyyMMdd'T'HHmmss'Z'")).zip"
        return QAStateArchive(fileName: name, data: try StoredZipArchive.make(entries: entries, modified: sources.now))
    }

    /// Writes the archive into `directory`, removing any earlier export there,
    /// and returns the file's URL for the share sheet.
    static func writeArchive(_ archive: QAStateArchive, to directory: URL) throws -> URL {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
        where name.hasPrefix(fileNamePrefix) && name.hasSuffix(".zip") {
            try? fileManager.removeItem(at: directory.appendingPathComponent(name))
        }
        let url = directory.appendingPathComponent(archive.fileName)
        try archive.data.write(to: url, options: [.atomic, .completeFileProtection])
        return url
    }

    // MARK: - Logs

    /// The persisted log files, passed through the log redaction once more in
    /// case a line was written before it covered that value, then through
    /// `QAStateLogFilter`. A file is left out when the filter is unavailable.
    private static func logFiles(in documents: URL) -> [StoredZipArchive.Entry] {
        let logs = documents.appendingPathComponent("Logs", isDirectory: true)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: logs.path)) ?? [])
            .filter(isLogFileName)
            .sorted()
        return names.compactMap { name in
            guard let data = try? Data(contentsOf: logs.appendingPathComponent(name)),
                  let text = QAStateLogFilter.filter(LogRedaction.redact(String(decoding: data, as: UTF8.self))) else {
                return nil
            }
            return .init(name: "container/Documents/Logs/\(name)", data: Data(text.utf8))
        }
    }

    // MARK: - Registry

    /// The first account keeps its registry in the bundle folder; every other
    /// account in a folder named by its id (`TPPBookContentMetadataFilesHelper.directory(for:)`).
    private static func registryFiles(in bundleFolder: URL, bundleIdentifier: String) -> [StoredZipArchive.Entry] {
        let prefix = "container/Library/Application Support/\(bundleIdentifier)"
        var result = registryFiles(in: bundleFolder.appendingPathComponent("registry", isDirectory: true),
                                   zipFolder: "\(prefix)/registry")
        let accounts = ((try? FileManager.default.contentsOfDirectory(atPath: bundleFolder.path)) ?? [])
            .filter(isAccountFolderName)
            .sorted()
        for account in accounts {
            result += registryFiles(in: bundleFolder.appendingPathComponent(account).appendingPathComponent("registry", isDirectory: true),
                                    zipFolder: "\(prefix)/\(account)/registry")
        }
        return result
    }

    private static func registryFiles(in folder: URL, zipFolder: String) -> [StoredZipArchive.Entry] {
        var result: [StoredZipArchive.Entry] = []
        for name in ["registry.json", "registry.json.bak"] {
            if let data = sanitized(folder.appendingPathComponent(name), sanitizeRegistry) {
                result.append(.init(name: "\(zipFolder)/\(name)", data: data))
            }
        }
        if let data = sanitized(folder.appendingPathComponent("books-state.json"), { $0.filter { booksStateKeys.contains($0.key) } }) {
            result.append(.init(name: "\(zipFolder)/books-state.json", data: data))
        }
        for subfolder in perBookFolders {
            let url = folder.appendingPathComponent(subfolder, isDirectory: true)
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [])
                .filter { $0.hasSuffix(".json") && !$0.contains("/") }
                .sorted()
            for name in names {
                if let data = sanitized(url.appendingPathComponent(name), sanitizePerBookFile) {
                    result.append(.init(name: "\(zipFolder)/\(subfolder)/\(name)", data: data))
                }
            }
        }
        return result
    }

    /// Reads a JSON object file and re-encodes it through `transform`; nil when
    /// the file is missing or is not a JSON object. A file the export cannot
    /// parse is left out: it could hold identifiers that cannot be removed.
    private static func sanitized(_ url: URL, _ transform: ([String: Any]) -> [String: Any]) -> Data? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            Log.warn(#file, "QA state export left out an unreadable file: \(url.lastPathComponent)")
            return nil
        }
        return try? encode(transform(object))
    }

    private static func sanitizeRegistry(_ registry: [String: Any]) -> [String: Any] {
        var result: [String: Any] = [:]
        result["schemaVersion"] = registry["schemaVersion"]
        result["records"] = ((registry["records"] as? [Any]) ?? []).compactMap { ($0 as? [String: Any]).map(sanitizeRecord) }
        return result
    }

    private static func sanitizePerBookFile(_ file: [String: Any]) -> [String: Any] {
        var result = file.filter { perBookKeys.contains($0.key) }
        if let location = file["location"] as? [String: Any] {
            result["location"] = sanitizeLocation(location)
        }
        if let record = file["record"] as? [String: Any] {
            result["record"] = sanitizeRecord(record)
        }
        return result
    }

    /// Keeps what a QA row compares (book id and title, state, position and
    /// bookmark positions) and writes `redacted` where the app keeps a DRM
    /// fulfillment id or a device id. Links, annotation ids and every other
    /// field are dropped.
    static func sanitizeRecord(_ record: [String: Any]) -> [String: Any] {
        var result: [String: Any] = [:]
        if let metadata = record["metadata"] as? [String: Any] {
            result["metadata"] = metadata.filter { metadataKeys.contains($0.key) }
        }
        result["state"] = record["state"]
        result["location"] = (record["location"] as? [String: Any]).map(sanitizeLocation)
        if let fulfillmentId = record["fulfillmentId"], !(fulfillmentId is NSNull) {
            result["fulfillmentId"] = redacted
        }
        for key in bookmarkListKeys {
            guard let marks = record[key] as? [Any] else { continue }
            result[key] = marks.compactMap { ($0 as? [String: Any]).map(sanitizeBookmark) }
        }
        return result
    }

    /// Keys removed from inside a position's JSON string. An audiobook position
    /// (`AudioBookmark`) carries the server annotation id there once it syncs.
    private static let positionIdentifierKeys: Set<String> = ["annotationId", "device"]

    /// A position dictionary (`TPPBookLocation`) with identifiers removed from
    /// its JSON `locationString`.
    private static func sanitizeLocation(_ location: [String: Any]) -> [String: Any] {
        var result = location
        if let string = location["locationString"] as? String {
            result["locationString"] = withoutPositionIdentifiers(string)
        }
        return result
    }

    /// The JSON text without identifier keys at any depth. Text that is not a
    /// JSON object or array is returned unchanged; a position string that is
    /// not JSON holds no key to remove.
    static func withoutPositionIdentifiers(_ json: String) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)),
              let data = try? JSONSerialization.data(withJSONObject: removingPositionIdentifiers(object), options: [.sortedKeys]) else {
            return json
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func removingPositionIdentifiers(_ value: Any) -> Any {
        if let dictionary = value as? [String: Any] {
            return dictionary.filter { !positionIdentifierKeys.contains($0.key) }.mapValues(removingPositionIdentifiers)
        }
        if let array = value as? [Any] {
            return array.map(removingPositionIdentifiers)
        }
        return value
    }

    private static func sanitizeBookmark(_ bookmark: [String: Any]) -> [String: Any] {
        var result = bookmark.filter { bookmarkKeys.contains($0.key) }
        for key in ["location", "locationString"] {
            if let string = result[key] as? String {
                result[key] = withoutPositionIdentifiers(string)
            }
        }
        if let device = bookmark["device"] as? String {
            result["device"] = device.isEmpty ? "" : redacted
        }
        return result
    }

    // MARK: - Helpers

    private static func encode(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted])
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func timestamp(_ date: Date, format: String) -> String {
        // formatter-in-function-ok: two calls per export tap; a shared static DateFormatter is not Sendable.
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = format
        return formatter.string(from: date)
    }
}
