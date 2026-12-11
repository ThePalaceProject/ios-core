//
//  QAStateExportTests.swift
//  PalaceTests
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import CryptoKit
import XCTest
@testable import Palace

final class QAStateExportTests: XCTestCase {

    private let bundleID = "org.thepalaceproject.palace"
    private let firstAccount = AccountsManager.TPPAccountUUIDs[0]
    private let secondAccount = "urn:uuid:11111111-2222-3333-4444-555555555555"
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("QAStateExportTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        TPPUserAccountMock.resetShared()
        try super.tearDownWithError()
    }

    // MARK: - Fixture container

    private var documents: URL { root.appendingPathComponent("Documents", isDirectory: true) }
    private var appSupport: URL { root.appendingPathComponent("Library/Application Support", isDirectory: true) }

    private func registryFolder(_ account: String?) -> URL {
        var url = appSupport.appendingPathComponent(bundleID, isDirectory: true)
        if let account { url = url.appendingPathComponent(account, isDirectory: true) }
        return url.appendingPathComponent("registry", isDirectory: true)
    }

    @discardableResult
    private func write(_ text: String, to url: URL) throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func json(_ object: Any) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    private func sources(preferences: [String: Any] = [:]) -> QAStateExportSources {
        QAStateExportSources(documentsDirectory: documents,
                             applicationSupportDirectory: appSupport,
                             bundleIdentifier: bundleID,
                             preferences: preferences,
                             appVersion: "3.5.0",
                             appBuild: "525",
                             now: Date(timeIntervalSince1970: 1_765_465_200)) // 2025-12-11T15:00:00Z
    }

    /// A registry record as the app writes it, with an identifier in every
    /// field that can carry one.
    private func record(id: String, fulfillmentId: Any? = "fulfillment-1", device: String = "device-1") -> [String: Any] {
        var record: [String: Any] = [
            "metadata": ["id": id, "title": "Book \(id)",
                         "acquisitions": [["href": "https://cm.example.org/loans/loan-link-1?token=link-token-1"]],
                         "revokeURL": "https://cm.example.org/revoke/loan-link-2"],
            "state": "download-successful",
            "location": ["locationString": "{\"href\":\"ch1.xhtml\"}", "renderer": "readium"],
            "bookmarks": [["annotationId": "https://cm.example.org/annotations/annotation-1",
                           "href": "ch1.xhtml", "location": "{}", "time": "2026-12-11T10:00:00Z",
                           "progressWithinBook": 0.25, "device": device]],
            "genericBookmarks": [["locationString": "{\"chapter\":1}", "renderer": "audiobook", "device": device]]
        ]
        record["fulfillmentId"] = fulfillmentId
        return record
    }

    private func makeArchive(preferences: [String: Any] = [:]) throws -> (QAStateArchive, [String: Data]) {
        let archive = try QAStateExport.makeArchive(from: sources(preferences: preferences))
        let entries = try StoredZipReader.entries(in: archive.data)
        return (archive, Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0.data) }))
    }

    private func object(_ data: Data?) throws -> [String: Any] {
        let data = try XCTUnwrap(data)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: - Contents

    /// The zip carries the log files, the registry files of each account
    /// (first account in the root folder, others in their id folder) and
    /// nothing else from the container.
    func testArchive_FullContainer_HoldsExactlyLogRegistryAndPreferenceFiles() throws {
        let logs = documents.appendingPathComponent("Logs", isDirectory: true)
        try write("2026-12-11 [ERROR] a: one\n", to: logs.appendingPathComponent("palace_error.log"))
        try write("older\n", to: logs.appendingPathComponent("palace_error.1.log"))
        try write("not a log\n", to: logs.appendingPathComponent("notes.txt"))
        try write("book bytes", to: documents.appendingPathComponent("book.epub"))
        let first = registryFolder(nil)
        try write(json(["records": [record(id: "urn:book:1")], "schemaVersion": 1]), to: first.appendingPathComponent("registry.json"))
        try write(json(["records": [record(id: "urn:book:1")]]), to: first.appendingPathComponent("registry.json.bak"))
        try write(json(["appVersion": "3.5.0", "attempts": 1, "verified": true, "registrySequence": 4]),
                  to: first.appendingPathComponent("books-state.json"))
        try write(json(["identifier": "urn:book:1", "record": record(id: "urn:book:1"), "sequence": 3]),
                  to: first.appendingPathComponent("books/aa11.json"))
        try write(json(["identifier": "urn:book:1", "location": ["locationString": "{}"], "sequence": 4]),
                  to: first.appendingPathComponent("books.migrating/bb22.json"))
        try write("stray", to: first.appendingPathComponent("stray.txt"))
        try write(json(["records": []]), to: registryFolder(secondAccount).appendingPathComponent("registry.json"))
        try write("book bytes", to: appSupport.appendingPathComponent("\(bundleID)/\(secondAccount)/content/book.epub"))
        try write(json(["records": []]), to: appSupport.appendingPathComponent("\(bundleID)/not-an-account/registry/registry.json"))
        try write("cookies", to: root.appendingPathComponent("Library/Cookies/Cookies.binarycookies"))

        let (_, entries) = try makeArchive()

        let support = "container/Library/Application Support/\(bundleID)"
        XCTAssertEqual(Set(entries.keys), [
            "manifest.json",
            "preferences.json",
            "container/Documents/Logs/palace_error.log",
            "container/Documents/Logs/palace_error.1.log",
            "\(support)/registry/registry.json",
            "\(support)/registry/registry.json.bak",
            "\(support)/registry/books-state.json",
            "\(support)/registry/books/aa11.json",
            "\(support)/registry/books.migrating/bb22.json",
            "\(support)/\(secondAccount)/registry/registry.json"
        ])
        XCTAssertEqual(entries["container/Documents/Logs/palace_error.1.log"], Data("older\n".utf8))
    }

    func testArchive_EmptyContainer_HoldsManifestAndPreferencesOnly() throws {
        let (_, entries) = try makeArchive()

        XCTAssertEqual(Set(entries.keys), ["manifest.json", "preferences.json"])
    }

    /// A registry file the export cannot parse could hold identifiers it
    /// cannot remove, so it is left out.
    func testArchive_UnparseableRegistry_IsLeftOut() throws {
        try write("{ not json fulfillment-raw", to: registryFolder(nil).appendingPathComponent("registry.json"))
        try write("[1, 2]", to: registryFolder(nil).appendingPathComponent("books/cc33.json"))

        let (archive, entries) = try makeArchive()

        XCTAssertEqual(Set(entries.keys), ["manifest.json", "preferences.json"])
        XCTAssertNil(archive.data.range(of: Data("fulfillment-raw".utf8)))
    }

    // MARK: - Privacy

    /// Values that sign-in, the DRM connector and the registry hold must not
    /// reach the zip. The export has no keychain input; the seeded account
    /// stands for the keychain, and the same values are planted where the app
    /// keeps identifiers on disk and in defaults. The zip stores its entries
    /// uncompressed, so a byte search over it finds any copy.
    func testArchive_CanaryCredentialsTokensAndIdentifiers_NeverReachTheZip() throws {
        let canaries = [
            "canary-barcode-31", "canary-pin-31", "canary-auth-token-31", "canary-patron-id-31",
            "canary-adobe-user-31", "canary-adobe-device-31", "canary-fulfillment-31",
            "canary-annotation-31", "canary-loan-link-31", "canary-link-token-31", "canary-device-identifier-31",
            "canary-feed-31", "canary-managed-31"
        ]
        let account = TPPUserAccountMock.sharedAccount(libraryUUID: firstAccount) as! TPPUserAccountMock
        account.setAuthToken("canary-auth-token-31", barcode: "canary-barcode-31", pin: "canary-pin-31", expirationDate: nil)
        account.setPatron(["identifier": "canary-patron-id-31"])
        account.setUserID("canary-adobe-user-31")
        account.setDeviceID("canary-adobe-device-31")

        var planted = record(id: "urn:book:canary", fulfillmentId: "canary-fulfillment-31", device: "canary-adobe-device-31")
        planted["metadata"] = ["id": "urn:book:canary", "title": "Canary",
                               "acquisitions": [["href": "https://cm.example.org/canary-loan-link-31?token=canary-link-token-31"]]]
        planted["bookmarks"] = [["annotationId": "https://cm.example.org/annotations/canary-annotation-31",
                                 "href": "ch1", "location": "{}", "time": "t", "device": "canary-adobe-user-31"]]
        planted["patron"] = ["barcode": "canary-barcode-31", "pin": "canary-pin-31"]
        let registry = json(["records": [planted]])
        try write(registry, to: registryFolder(nil).appendingPathComponent("registry.json"))
        try write(registry, to: registryFolder(secondAccount).appendingPathComponent("registry.json.bak"))
        try write(json(["identifier": "urn:book:canary", "record": planted, "sequence": 1, "token": "canary-auth-token-31"]),
                  to: registryFolder(nil).appendingPathComponent("books/dd44.json"))
        let preferences: [String: Any] = [
            "TPPCurrentAccountIdentifier": firstAccount,
            "TPPDeviceIdentifier": "canary-device-identifier-31",
            "NYPLSettingsCustomMainFeedURL": "https://canary-feed-31.example.org",
            "TPPSettingsCustomLibraryRegistryKey": "https://canary-feed-31.example.org/registry",
            "com.apple.configuration.managed": ["library": "canary-managed-31"],
            "NYPLAccountBarcode": "canary-barcode-31",
            "AdobeUserID": "canary-adobe-user-31",
            "RemoteFeatureFlags.patronTokenLocalOverride": "canary-auth-token-31",
            "RemoteFeatureFlags.sideLoadingLocalOverride": true
        ]
        let fixture = registry + json(preferences) + account.authToken! + account.barcode! + account.PIN!
            + account.userID! + account.deviceID! + "canary-patron-id-31"
        for canary in canaries {
            XCTAssertTrue(fixture.contains(canary), "the fixture must hold \(canary), or this test cannot fail")
        }

        let (archive, entries) = try makeArchive(preferences: preferences)

        XCTAssertGreaterThan(entries.count, 3, "registry files were exported, so the search covered them")
        for canary in canaries {
            XCTAssertNil(archive.data.range(of: Data(canary.utf8)), "\(canary) reached the zip")
        }
        // Saved for the toolkit's parser check (docs/architecture/qa-state-export.md).
        let fixtureFolder = FileManager.default.temporaryDirectory.appendingPathComponent("qa-state-export-fixture", isDirectory: true)
        _ = try? QAStateExport.writeArchive(archive, to: fixtureFolder)
    }

    func testArchive_RegistryRecord_RedactsIdentifiersAndKeepsStateAndPosition() throws {
        try write(json(["records": [record(id: "urn:book:1")], "schemaVersion": 1, "unknown": "x"]),
                  to: registryFolder(nil).appendingPathComponent("registry.json"))

        let (_, entries) = try makeArchive()

        let registry = try object(entries["container/Library/Application Support/\(bundleID)/registry/registry.json"])
        XCTAssertEqual(Set(registry.keys), ["records", "schemaVersion"])
        XCTAssertEqual(registry["schemaVersion"] as? Int, 1)
        let exported = try XCTUnwrap((registry["records"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(exported.keys), ["metadata", "state", "location", "fulfillmentId", "bookmarks", "genericBookmarks"])
        XCTAssertEqual(exported["metadata"] as? [String: String], ["id": "urn:book:1", "title": "Book urn:book:1"])
        XCTAssertEqual(exported["state"] as? String, "download-successful")
        XCTAssertEqual(exported["location"] as? [String: String], ["locationString": "{\"href\":\"ch1.xhtml\"}", "renderer": "readium"])
        XCTAssertEqual(exported["fulfillmentId"] as? String, "redacted")
        let bookmark = try XCTUnwrap((exported["bookmarks"] as? [[String: Any]])?.first)
        XCTAssertEqual(bookmark["device"] as? String, "redacted")
        XCTAssertNil(bookmark["annotationId"])
        XCTAssertEqual(bookmark["href"] as? String, "ch1.xhtml")
        XCTAssertEqual(bookmark["progressWithinBook"] as? Double, 0.25)
        let generic = try XCTUnwrap((exported["genericBookmarks"] as? [[String: Any]])?.first)
        XCTAssertEqual(generic["device"] as? String, "redacted")
        XCTAssertEqual(generic["renderer"] as? String, "audiobook")
    }

    /// A book with no fulfillment id or bookmark device gets no "redacted"
    /// marker, so the zip does not claim an identifier that was never there.
    func testArchive_RecordWithoutIdentifiers_GetsNoRedactedMarker() throws {
        var bare = record(id: "urn:book:2", fulfillmentId: NSNull(), device: "")
        bare["bookmarks"] = [["href": "ch2", "location": "{}", "time": "t"]]
        try write(json(["records": [bare]]), to: registryFolder(nil).appendingPathComponent("registry.json"))

        let (_, entries) = try makeArchive()

        let registry = try object(entries["container/Library/Application Support/\(bundleID)/registry/registry.json"])
        let exported = try XCTUnwrap((registry["records"] as? [[String: Any]])?.first)
        XCTAssertNil(exported["fulfillmentId"])
        XCTAssertNil((exported["bookmarks"] as? [[String: Any]])?.first?["device"])
        XCTAssertEqual((exported["genericBookmarks"] as? [[String: Any]])?.first?["device"] as? String, "")
    }

    func testArchive_PerBookFile_RedactsItsRecordAndKeepsPosition() throws {
        try write(json(["identifier": "urn:book:1", "record": record(id: "urn:book:1"), "sequence": 3, "extra": "x"]),
                  to: registryFolder(nil).appendingPathComponent("books/aa11.json"))
        try write(json(["identifier": "urn:book:1", "location": ["locationString": "{\"p\":2}"], "sequence": 4]),
                  to: registryFolder(nil).appendingPathComponent("books.migrating/bb22.json"))

        let (_, entries) = try makeArchive()

        let support = "container/Library/Application Support/\(bundleID)/registry"
        let recordFile = try object(entries["\(support)/books/aa11.json"])
        XCTAssertEqual(Set(recordFile.keys), ["identifier", "record", "sequence"])
        XCTAssertEqual((recordFile["record"] as? [String: Any])?["fulfillmentId"] as? String, "redacted")
        let positionFile = try object(entries["\(support)/books.migrating/bb22.json"])
        XCTAssertEqual(positionFile["location"] as? [String: String], ["locationString": "{\"p\":2}"])
        XCTAssertEqual(positionFile["sequence"] as? Int, 4)
    }

    /// Only the toolkit's allow-list leaves the phone: library ids, settings
    /// switches and feature-flag overrides. A key naming a credential is
    /// refused even when it looks like an override.
    func testArchive_Preferences_KeepOnlyAllowListedKeys() throws {
        let preferences: [String: Any] = [
            "TPPCurrentAccountIdentifier": firstAccount,
            "NYPLSettingsLibraryAccountsKey": [firstAccount, secondAccount],
            "NYPLUseBetaLibrariesKey": true,
            "showDeveloperSettings": false,
            "RemoteFeatureFlags.sideLoadingLocalOverride": true,
            "RemoteFeatureFlags.carPlayEnabled": true,
            "debug.coverFormatAndDRMLabels": true,
            "RemoteFeatureFlags.authStubLocalOverride": true,
            "RemoteFeatureFlags.chapterScrubberOverride": true,
            "TPPDeviceIdentifier": "device",
            "NYPLSettingsCustomMainFeedURL": "https://feed.example.org",
            "AppleLanguages": ["en"],
            "NYPLSettingsLastSeenDate": Date()
        ]

        let (_, entries) = try makeArchive(preferences: preferences)

        let exported = try object(entries["preferences.json"])
        XCTAssertEqual(Set(exported.keys), [
            "TPPCurrentAccountIdentifier", "NYPLSettingsLibraryAccountsKey", "NYPLUseBetaLibrariesKey",
            "showDeveloperSettings", "RemoteFeatureFlags.sideLoadingLocalOverride",
            "RemoteFeatureFlags.carPlayEnabled", "debug.coverFormatAndDRMLabels"
        ])
        XCTAssertEqual(exported["NYPLSettingsLibraryAccountsKey"] as? [String], [firstAccount, secondAccount])
        let manifest = try object(entries["manifest.json"])
        XCTAssertEqual(manifest["preferences_keys"] as? [String], exported.keys.sorted())
    }

    // MARK: - Manifest and name

    func testArchive_Manifest_NamesAppAndListsEveryFileWithItsSHA256AndSize() throws {
        try write("line one\n", to: documents.appendingPathComponent("Logs/palace_error.log"))
        try write(json(["records": [record(id: "urn:book:1")]]), to: registryFolder(secondAccount).appendingPathComponent("registry.json"))

        let (_, entries) = try makeArchive()

        let manifest = try object(entries["manifest.json"])
        XCTAssertEqual(manifest["format"] as? String, "palace-qa-export")
        XCTAssertEqual(manifest["version"] as? Int, 1)
        XCTAssertEqual(manifest["created"] as? String, "2025-12-11T15:00:00Z")
        XCTAssertEqual(manifest["app"] as? [String: String], ["bundle_id": bundleID, "version": "3.5.0", "build": "525"])
        let files = try XCTUnwrap(manifest["files"] as? [[String: Any]])
        XCTAssertEqual(Set(files.compactMap { $0["path"] as? String }), Set(entries.keys).subtracting(["manifest.json"]))
        for file in files {
            let path = try XCTUnwrap(file["path"] as? String)
            let data = try XCTUnwrap(entries[path])
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(file["sha256"] as? String, digest, path)
            XCTAssertEqual(file["size"] as? Int, data.count, path)
        }
    }

    func testArchive_FileName_NamesVersionBuildAndUTCTime() throws {
        let (archive, _) = try makeArchive()

        XCTAssertEqual(archive.fileName, "palace-qa-export-3.5.0-525-20251211T150000Z.zip")
    }

    /// The share sheet gets a fresh file; an earlier export in the folder is
    /// removed so exports do not pile up in the app's temporary folder.
    func testWriteArchive_EarlierExportInFolder_IsReplaced() throws {
        let folder = root.appendingPathComponent("share", isDirectory: true)
        try write("old", to: folder.appendingPathComponent("palace-qa-export-3.5.0-524-20251210T000000Z.zip"))
        try write("keep", to: folder.appendingPathComponent("other.txt"))
        let archive = QAStateArchive(fileName: "palace-qa-export-3.5.0-525-20251211T150000Z.zip", data: Data("new".utf8))

        let url = try QAStateExport.writeArchive(archive, to: folder)

        XCTAssertEqual(try Data(contentsOf: url), Data("new".utf8))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)),
                       ["palace-qa-export-3.5.0-525-20251211T150000Z.zip", "other.txt"])
    }
}
