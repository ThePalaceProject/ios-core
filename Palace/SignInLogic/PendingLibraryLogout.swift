//
//  PendingLibraryLogout.swift
//  Palace
//
//  Library logouts (OIDC end-session, SAML logout) that sign-out could not
//  send because the device had no connection. Sign-out removes the token from
//  the account whatever the library answers, so without a record the library
//  session stays active. The request is sent again at the next launch and when
//  the device comes back online.
//

import Combine
import Foundation
import PalaceKeychain
import PalaceLogging
import PalaceNetwork

/// A logout request to send again. It holds the bearer token, so it is stored
/// only in the keychain, and it is never logged.
struct PendingLibraryLogout: Codable, Equatable, Sendable {
    let libraryUUID: String
    let url: URL
    let authorization: String
    /// Sends since sign-out that still could not reach the library. The record
    /// is dropped at `PendingLibraryLogoutLedger.maxFailedSends`.
    var failedSends = 0

    func isSameLogout(as other: PendingLibraryLogout) -> Bool {
        libraryUUID == other.libraryUUID && url == other.url && authorization == other.authorization
    }

    var request: URLRequest {
        var request = URLRequest(url: url, applyingCustomUserAgent: true)
        request.addValue(authorization, forHTTPHeaderField: "Authorization")
        return request
    }
}

/// Where the pending logouts are kept, as one encoded value.
protocol PendingLibraryLogoutStoring: Sendable {
    func load() -> Data?
    func save(_ data: Data?)
}

/// One keychain item. `TPPKeychainVariable` is the app's; tests pass a fake,
/// so the store is tested without the real keychain.
protocol PendingLibraryLogoutKeychainItem: AnyObject {
    func read() -> Data?
    func write(_ newValue: Data?)
    func invalidateCache()
}

extension TPPKeychainVariable: PendingLibraryLogoutKeychainItem where VariableType == Data {}

/// The keychain, because each record carries a bearer token. A fresh install
/// removes every keychain item at launch, so a record does not outlive the app.
final class KeychainPendingLibraryLogoutStore: PendingLibraryLogoutStoring, @unchecked Sendable {
    static let key = "TPPPendingLibraryLogouts"

    /// The app's item serializes reads and writes on its own queue.
    private let item: PendingLibraryLogoutKeychainItem

    init(item: PendingLibraryLogoutKeychainItem = TPPKeychainVariable<Data>(
        key: key, accountInfoQueue: DispatchQueue(label: "org.thepalaceproject.pendingLibraryLogouts"))) {
        self.item = item
    }

    func load() -> Data? {
        // Another store instance may have written the item since this one cached it.
        item.invalidateCache()
        return item.read()
    }

    func save(_ data: Data?) {
        item.write(data)
    }
}

/// Records logouts that could not be sent and sends them again.
///
/// One record per library: a later sign-out to the same library replaces it.
final class PendingLibraryLogoutLedger: @unchecked Sendable {

    /// A logout whose library stays unreachable for this many sends is
    /// dropped, so a host that is gone is not called at every launch.
    static let maxFailedSends = 10

    static let standard = PendingLibraryLogoutLedger(store: KeychainPendingLibraryLogoutStore())

    private let store: PendingLibraryLogoutStoring
    private let lock = NSLock()
    private var isSending = false
    private var connectivitySubscription: AnyCancellable?

    init(store: PendingLibraryLogoutStoring) {
        self.store = store
    }

    var records: [PendingLibraryLogout] {
        lock.withLock { load() }
    }

    /// Whether a logout that ended with `result` must be sent again. Only a
    /// connection failure qualifies: any answer from the library (a 401 or 404
    /// included) is final, and the callback-scheme redirect that ends a
    /// successful logout arrives as a non-connection error.
    static func needsRetry(_ result: NYPLResult<Data>) -> Bool {
        guard case let .failure(error, response) = result, response == nil else { return false }
        return (error as NSError).isConnectivityError
    }

    /// Keeps `request` for a later send when `result` says the library could
    /// not be reached.
    func recordIfUnreachable(_ request: URLRequest, libraryUUID: String, result: NYPLResult<Data>) {
        guard Self.needsRetry(result),
              let url = request.url,
              let authorization = request.value(forHTTPHeaderField: "Authorization") else { return }
        Log.info(#file, "Library logout could not reach the library — kept to send when online")
        let record = PendingLibraryLogout(libraryUUID: libraryUUID, url: url, authorization: authorization)
        update { $0.filter { $0.libraryUUID != libraryUUID } + [record] }
    }

    /// Drops the record for `libraryUUID`. A new sign-in to that library is
    /// using the library session again, so the old logout must not be sent.
    func remove(libraryUUID: String) {
        update { $0.filter { $0.libraryUUID != libraryUUID } }
    }

    /// Sends one kept logout for its library and returns the result.
    typealias Sender = @Sendable (URLRequest, _ libraryUUID: String) async -> SendableNetworkResult

    /// The app's sender: no token refresh, and a 401 is a plain answer, never
    /// a sign-in prompt, because nobody is waiting on this request.
    static func sender(_ executor: TPPNetworkExecutor) -> Sender {
        { request, libraryUUID in
            await withCheckedContinuation { continuation in
                executor.executeWithoutAuthRecovery(request, accountId: libraryUUID, storesResponse: false) {
                    continuation.resume(returning: SendableNetworkResult(result: $0))
                }
            }
        }
    }

    /// Sends every recorded logout once. A record stays only while the library
    /// still cannot be reached. A call made while a send is running returns.
    func sendPending(using send: Sender) async {
        let pending: [PendingLibraryLogout]? = lock.withLock {
            guard !isSending else { return nil }
            let records = load()
            isSending = !records.isEmpty
            return records
        }
        guard let pending, !pending.isEmpty else { return }
        defer { lock.withLock { isSending = false } }

        for record in pending {
            let sent = await send(record.request, record.libraryUUID)
            if Self.needsRetry(sent.result) {
                update { records in
                    records.compactMap { kept in
                        guard kept.isSameLogout(as: record) else { return kept }
                        var updated = kept
                        updated.failedSends += 1
                        return updated.failedSends >= Self.maxFailedSends ? nil : updated
                    }
                }
            } else {
                Log.info(#file, "Kept library logout sent")
                update { $0.filter { !$0.isSameLogout(as: record) } }
            }
        }
    }

    /// Sends the recorded logouts now and each time the device comes online.
    func startSending(using send: @escaping Sender,
                      connectivity: AnyPublisher<Bool, Never> = Reachability.connectivityChanges) {
        Task { await sendPending(using: send) }
        let subscription = connectivity
            .filter { $0 }
            .sink { [weak self] _ in
                guard let self else { return }
                Task { await self.sendPending(using: send) }
            }
        lock.withLock { connectivitySubscription = subscription }
    }

    private func update(_ change: ([PendingLibraryLogout]) -> [PendingLibraryLogout]) {
        lock.withLock {
            let before = load()
            let after = change(before)
            guard after != before else { return }
            store.save(after.isEmpty ? nil : try? JSONEncoder().encode(after))
        }
    }

    private func load() -> [PendingLibraryLogout] {
        guard let data = store.load() else { return [] }
        return (try? JSONDecoder().decode([PendingLibraryLogout].self, from: data)) ?? []
    }
}
