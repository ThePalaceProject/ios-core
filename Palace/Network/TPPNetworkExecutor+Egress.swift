//
//  TPPNetworkExecutor+Egress.swift
//  Palace
//
//  Requests the executor builds for callers outside the network layer: the
//  credentialed renew request and the circulation-analytics seam.
//
//  Copyright (c) 2026 The Palace Project. All rights reserved.
//

import Foundation
import PalaceNetwork

extension TPPNetworkExecutor {
    /// `request(for:accountId:)`, plus HTTP Basic credentials for a library
    /// that signs in with barcode and PIN, so the first send authenticates
    /// instead of waiting for a 401 challenge. The card goes only to one of
    /// that library's own hosts; any other host is left to the challenge.
    func credentialedRequest(for url: URL, accountId: String?) -> URLRequest {
        var urlRequest = request(for: url, useTokenIfAvailable: true, accountId: accountId)
        guard urlRequest.value(forHTTPHeaderField: "Authorization") == nil else { return urlRequest }
        let resolvedId = accountId ?? accountsManager.currentAccountId ?? ""
        let libraryHosts = accountsManager.account(resolvedId).map(EgressHostClassifier.libraryServiceHosts(of:)) ?? []
        guard EgressHostClassifier(libraryServiceHosts: { libraryHosts }).role(for: url) == .libraryService else {
            return urlRequest
        }
        let snapshot = accountsManager.userAccount(for: resolvedId).credentialSnapshot()
        guard snapshot.authDefinition?.isBasic == true,
              let barcode = snapshot.barcode, !barcode.isEmpty,
              let pin = snapshot.pin,
              let encoded = "\(barcode):\(pin)".data(using: .utf8)?.base64EncodedString() else {
            return urlRequest
        }
        urlRequest.setValue("Basic \(encoded)", forHTTPHeaderField: "Authorization")
        return urlRequest
    }
}

// Package-protocol seam for circulation analytics. Distinct name:
// `request(for:)`'s defaulted `useTokenIfAvailable` param means it cannot
// witness a protocol requirement directly.
extension TPPNetworkExecutor: CirculationRequestSending {
    func authorizedRequest(for url: URL, accountId: String?) -> URLRequest {
        request(for: url, accountId: accountId)
    }

    func send(_ request: URLRequest,
              accountId: String?,
              completion: @escaping @Sendable (_ statusCode: Int?, _ error: Error?) -> Void) {
        // Sent once with no auth recovery, and its outcome does not change
        // credential state: no refresh, stale mark, stale reset or sign-in
        // prompt. Each event is separate, so its response is not cached.
        executeWithoutAuthRecovery(request, accountId: accountId, storesResponse: false) { result in
            switch result {
            case let .success(_, response):
                completion((response as? HTTPURLResponse)?.statusCode, nil)
            case let .failure(error, response):
                completion((response as? HTTPURLResponse)?.statusCode, error)
            }
        }
    }
}
