//
//  CirculationOfflineSupport.swift
//  PalaceNetwork
//
//  Seams for circulation analytics, declared here so TPPCirculationAnalytics
//  (in OPDS2) names no app-target Network type, which would create a folder
//  dependency cycle. App-side conformances: NetworkQueue and
//  TPPNetworkExecutor (Palace/Network/).
//

import Foundation

/// Enqueues a request into the offline retry queue. Its replay never refreshes
/// a token or marks credentials stale; a 401 drops it.
public protocol OfflineRequestEnqueuing: Sendable {
    func enqueueOfflineRequest(
        libraryID: String,
        updateID: String?,
        url: URL,
        method: HTTPMethod,
        parameters: Data?,
        headers: [String: String]?
    )
}

/// Builds an authorized URLRequest (app User-Agent and the credentials of
/// library `accountId`; nil means the selected library) for a URL.
public protocol AuthorizedRequestProviding: Sendable {
    func authorizedRequest(for url: URL, accountId: String?) -> URLRequest
}

/// Sends a request once on the app's network layer: no token refresh, and a
/// 401 is a plain failure. `completion` gets the HTTP status (nil when no
/// response arrived) and the error, and may run on any thread.
// PUBLIC_INTENT: package seam the app target conforms TPPNetworkExecutor to.
public protocol CirculationRequestSending: AuthorizedRequestProviding {
    func send(_ request: URLRequest,
              accountId: String?,
              completion: @escaping @Sendable (_ statusCode: Int?, _ error: Error?) -> Void)
}
