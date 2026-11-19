import Foundation
import os
import PalaceLogging
import PalaceNetwork
import PalaceBookModel

/// Reports circulation analytics events (such as `open_book`) for a book.
/// Fire-and-forget: the call returns before the request is built or sent.
protocol CirculationAnalyticsSending {
    /// - Parameter libraryAccountID: the library the book belongs to; its
    ///   credentials authorize the event. nil sends nothing.
    func postEvent(_ event: String, for book: TPPBook, libraryAccountID: String?)
}

/// Sends analytics events through the app's network layer and queues an
/// event for offline retry when it never left the device.
///
/// A circulation-domain network client, so it lives under OPDS2 rather than
/// Logging.
final class TPPCirculationAnalytics: CirculationAnalyticsSending, Sendable {

    /// Nothing waits on the event; the limit only bounds how long a stalled
    /// request holds a connection.
    static let requestTimeout: TimeInterval = 10

    /// Failures that show the request never reached a server. A timeout or a
    /// dropped connection may follow delivery, and a retry would count the
    /// open twice.
    static let retryableErrorCodes: Set<Int> = [NSURLErrorNotConnectedToInternet,
                                                NSURLErrorCannotFindHost,
                                                NSURLErrorCannotConnectToHost,
                                                NSURLErrorDNSLookupFailed,
                                                NSURLErrorInternationalRoamingOff,
                                                NSURLErrorCallIsActive,
                                                NSURLErrorDataNotAllowed]

    private let network: CirculationRequestSending
    private let offlineQueue: OfflineRequestEnqueuing

    private static let isRunningUnderXCTest =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    /// Send tasks, retained only under XCTest so a test can join a send
    /// instead of waiting on a wall-clock deadline. Empty in the app.
    private let sendTasksForTesting = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])

    init(network: CirculationRequestSending, offlineQueue: OfflineRequestEnqueuing) {
        self.network = network
        self.offlineQueue = offlineQueue
    }

    func postEvent(_ event: String, for book: TPPBook, libraryAccountID: String?) {
        // Without a library there are no credentials to send and no queue to
        // retry under, so the event is dropped.
        guard let libraryAccountID,
              let url = book.analyticsURL?.appendingPathComponent(event) else { return }
        // Building the request reads the credential store; keep it off the
        // thread that is opening the book.
        let task = Task.detached(priority: .utility) { [self] in
            await send(event, url: url, libraryAccountID: libraryAccountID)
        }
        if Self.isRunningUnderXCTest {
            sendTasksForTesting.withLock { $0.append(task) }
        }
    }

    /// Test-only join: returns once every event posted so far has been sent
    /// and its outcome handled (including any offline enqueue).
    func _awaitPendingSendsForTesting() async {
        while let next = sendTasksForTesting.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) {
            await next.value
        }
    }

    /// Ends when the send's completion has run, so the task spans the whole
    /// send. The completion is guarded so a repeated call cannot resume twice.
    private func send(_ event: String, url: URL, libraryAccountID: String) async {
        var request = network.authorizedRequest(for: url, accountId: libraryAccountID)
        request.httpMethod = "GET"
        request.timeoutInterval = Self.requestTimeout
        // Every open is a separate event; a cached response would drop it.
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let network = self.network
        let offlineQueue = self.offlineQueue
        let resumed = OSAllocatedUnfairLock(initialState: false)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            network.send(request, accountId: libraryAccountID) { statusCode, error in
                Self.handleOutcome(event, url: url, libraryAccountID: libraryAccountID,
                                   statusCode: statusCode, error: error,
                                   network: network, offlineQueue: offlineQueue)
                let first = resumed.withLock { wasResumed in
                    defer { wasResumed = true }
                    return !wasResumed
                }
                if first { done.resume() }
            }
        }
    }

    private static func handleOutcome(_ event: String, url: URL, libraryAccountID: String,
                                      statusCode: Int?, error: Error?,
                                      network: CirculationRequestSending,
                                      offlineQueue: OfflineRequestEnqueuing) {
        if error == nil {
            Log.info(#file, "Analytics Upload: Success for event \(event)")
            return
        }
        guard shouldQueueForRetry(statusCode: statusCode, error: error) else {
            Log.debug(#file, "Analytics event \(event) not delivered (status \(statusCode.map(String.init) ?? "none"))")
            return
        }
        addToOfflineAnalyticsQueue(event, url,
                                   libraryAccountID: libraryAccountID,
                                   requestProvider: network,
                                   offlineQueue: offlineQueue)
    }

    /// Whether a failed event is queued for retry: only when no response
    /// arrived and the error shows the request did not leave the device.
    static func shouldQueueForRetry(statusCode: Int?, error: Error?) -> Bool {
        guard statusCode == nil, let error = error as NSError?,
              error.domain == NSURLErrorDomain else { return false }
        return retryableErrorCodes.contains(error.code)
    }

    /// The offline-retry enqueue: a GET of the event URL with the headers
    /// `requestProvider` builds for the book's library. `internal` so
    /// PalaceTests/Decomp/TPPCirculationAnalyticsRequestShapeContractTests can
    /// pin its shape.
    static func addToOfflineAnalyticsQueue(
        _ event: String,
        _ bookURL: URL,
        libraryAccountID: String?,
        requestProvider: AuthorizedRequestProviding,
        offlineQueue: OfflineRequestEnqueuing
    ) {
        let headers = requestProvider.authorizedRequest(for: bookURL, accountId: libraryAccountID).allHTTPHeaderFields
        offlineQueue.enqueueOfflineRequest(
            libraryID: libraryAccountID ?? "",
            updateID: nil,
            url: bookURL,
            method: .GET,
            parameters: nil,
            headers: headers
        )
    }
}
