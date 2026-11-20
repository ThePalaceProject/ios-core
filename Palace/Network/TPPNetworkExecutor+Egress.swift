//
//  TPPNetworkExecutor+Egress.swift
//  Palace
//
//  How the executor builds a library's requests (User-Agent, bearer token or
//  Basic card for that library's own hosts) and the circulation-analytics seam.
//
//  Copyright (c) 2026 The Palace Project. All rights reserved.
//

import Foundation
import PalaceNetwork

extension TPPNetworkExecutor {
    @objc func request(for url: URL, useTokenIfAvailable: Bool = true) -> URLRequest {
        return request(for: url, useTokenIfAvailable: useTokenIfAvailable, accountId: nil)
    }

    func request(for url: URL, useTokenIfAvailable: Bool = true, accountId: String?) -> URLRequest {
        var urlRequest = URLRequest(url: url,
                                    cachePolicy: transport.requestCachePolicy)
        // Don't optimistically try HTTP/3 (QUIC) on first contact with each host.
        // Some library servers advertise h3 but have broken QUIC — iOS retries
        // twice (~260ms wasted) before falling back to h2. With this flag off,
        // first requests use h2; the session upgrades to h3 automatically on
        // subsequent requests if the server confirms working QUIC via Alt-Svc.
        urlRequest.assumesHTTP3Capable = false
        urlRequest.applyCustomUserAgent(clientIdentity)
        // Use per-account instance to prevent TOCTOU races during account switches.
        // Without this, another thread could change libraryUUID between
        // sharedAccount() and the property reads, causing cross-account
        // credential leaks.
        let resolvedId = accountId ?? accountsManager.currentAccountId ?? ""
        let snapshot = accountsManager.userAccount(for: resolvedId).credentialSnapshot()

        // SAML auth uses cookies, not tokens — make sure they are installed in
        // the shared cookie storage before the request goes out. Removing this
        // block silently regresses SAML sign-in.
        if let authDef = snapshot.authDefinition, authDef.isSaml,
           let cookies = snapshot.cookies, !cookies.isEmpty {
            let shared = HTTPCookieStorage.shared
            for cookie in cookies { shared.setCookie(cookie) }
        }

        if let authToken = snapshot.authToken, useTokenIfAvailable {
            urlRequest.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        } else if useTokenIfAvailable,
                  let basic = basicAuthorization(snapshot, for: url, accountId: resolvedId) {
            urlRequest.setValue(basic, forHTTPHeaderField: "Authorization")
        }
        urlRequest.setValue("", forHTTPHeaderField: "Accept-Language")
        return urlRequest
    }

    /// `Basic` credentials for a barcode-and-PIN library, sent up front
    /// instead of in answer to a challenge, which is no longer answered for
    /// other hosts (PP-5639). Only for one of that library's own hosts.
    private func basicAuthorization(_ snapshot: TPPUserAccount.CredentialSnapshot,
                                    for url: URL,
                                    accountId: String) -> String? {
        // Never in clear text; a PIN-less card goes as `barcode:`, as sign-in sends it.
        guard snapshot.authDefinition?.isBasic == true, url.scheme?.lowercased() == "https",
              let barcode = snapshot.barcode, !barcode.isEmpty else {
            return nil
        }
        let pin = snapshot.pin ?? ""
        let libraryHosts = accountsManager.account(accountId).map(EgressHostClassifier.libraryServiceHosts(of:)) ?? []
        guard EgressHostClassifier(libraryServiceHosts: { libraryHosts }).role(for: url) == .libraryService,
              let encoded = "\(barcode):\(pin)".data(using: .utf8)?.base64EncodedString() else {
            return nil
        }
        return "Basic \(encoded)"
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
