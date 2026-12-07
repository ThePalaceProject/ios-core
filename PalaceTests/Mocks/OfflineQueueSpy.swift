//
//  Records what `TPPAnnotations` hands to the offline retry queue. Passing the transport error through to the queue made
//  `.queuedForRetry` reachable, and `TPPAnnotations` drops the error report for a queued
//  write on that basis, so tests need to assert the write was stored, not only
//  that nothing was reported. Also keeps the cross-device suite out of the real
//  `simplified.db`.
//

import Foundation
@testable import Palace

final class OfflineQueueSpy: AnnotationOfflineQueueing, @unchecked Sendable {

    struct Enqueued {
        let libraryID: String
        let updateID: String?
        let url: URL
        let method: HTTPMethodType
        let parameters: Data?
        let headers: [String: String]?

        /// The POSTed annotation body, decoded — so tests can assert WHICH
        /// write was stored rather than merely that one was.
        var body: [String: Any]? {
            guard let parameters else { return nil }
            return try? JSONSerialization.jsonObject(with: parameters) as? [String: Any]
        }
    }

    private let lock = NSLock()
    private var _enqueued: [Enqueued] = []

    var enqueued: [Enqueued] { lock.withLock { _enqueued } }
    var count: Int { lock.withLock { _enqueued.count } }

    /// The keys the queue would collapse on. `NetworkQueue.addRequest` UPDATEs
    /// the row matching `(libraryID, updateID)`, so two writes sharing an
    /// updateID overwrite each other — which is correct for reading positions
    /// and data loss for bookmarks.
    var updateIDs: [String?] { lock.withLock { _enqueued.map(\.updateID) } }

    /// A (library, update ID) key the queue was asked to act on.
    struct Key: Equatable {
        let libraryID: String
        let updateID: String
    }

    private var _retried: [Key] = []
    private var _removed: [Key] = []

    /// Rows the queue was asked to send again, in order.
    var retried: [Key] { lock.withLock { _retried } }
    /// Rows the queue was asked to drop, in order.
    var removed: [Key] { lock.withLock { _removed } }

    func retryRequest(_ libraryID: String, _ updateID: String) {
        lock.withLock { _retried.append(Key(libraryID: libraryID, updateID: updateID)) }
    }

    func removeRequest(_ libraryID: String, _ updateID: String) {
        lock.withLock { _removed.append(Key(libraryID: libraryID, updateID: updateID)) }
    }

    func addRequest(_ libraryID: String,
                    _ updateID: String?,
                    _ requestUrl: URL,
                    _ method: HTTPMethodType,
                    _ parameters: Data?,
                    _ headers: [String: String]?) {
        lock.withLock {
            _enqueued.append(Enqueued(libraryID: libraryID,
                                      updateID: updateID,
                                      url: requestUrl,
                                      method: method,
                                      parameters: parameters,
                                      headers: headers))
        }
    }
}
