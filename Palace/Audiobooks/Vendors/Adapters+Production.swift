//
//  Adapters+Production.swift
//  Palace
//
//  Production conformances for the vendor adapters' collaborator protocols
//  (AudiobookManifestNetworkFetching, BearerTokenManifestFetching,
//  AudiobookFileReading, BearerTokenRefreshing) plus the BearerTokenMIMEGate
//  that controls when BearerTokenAdapter claims a book. The bearer-token
//  manifest fetcher owns its request and is tested directly (ManifestFetchTests);
//  the rest are thin delegating wrappers tested through the adapters.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import Foundation
import PalaceLogging
@preconcurrency import PalaceAudiobookToolkit
import PalaceBookModel

/// Production conformance for `AudiobookManifestNetworkFetching`. Delegates
/// to `TPPNetworkExecutor.GET` with the executor's cache + token defaults.
/// Used by both OpenAccessAdapter (single-leg) and BearerTokenAdapter
/// (first-leg of the two-step wrapper flow).
final class ProductionAudiobookManifestFetcher: AudiobookManifestNetworkFetching {
    private let executor: TPPNetworkExecutor

    init(executor: TPPNetworkExecutor) {
        self.executor = executor
    }

    func fetchData(from url: URL) async throws -> (Data, URLResponse?) {
        // `request(for:)`, not a bare `URLRequest(url:)`. It is what stamps the
        // `Authorization: Bearer` header, the custom User-Agent, the SAML
        // cookies, `Accept-Language` and the HTTP/3 opt-out; the request-taking
        // overload dispatches what it is handed, and `useTokenIfAvailable` only
        // controls the proactive refresh rather than adding the header.
        //
        // What a bare request costs, stated precisely because an earlier
        // version of this comment said "terminal 401" and that is wrong for the
        // common case: the 401 repair is gated on `snapshot.hasCredentials`
        // (`TPPNetworkResponder.swift:615`), not on having sent a header, and
        // the retry is rebuilt through `request(for:)`
        // (`TPPNetworkExecutor.swift:1001`). So for token and OAuth libraries
        // the fetch still succeeds — after a wasted round trip, a spurious
        // token exchange, the per-URL retry budget (`maxRetryAttempts = 1`) and
        // `markCredentialsStale()`, which can surface as an unprompted
        // re-login. It is terminal where the repair declines: basic auth,
        // browser reauth (`TPPNetworkResponder.swift:659`), and — the worst
        // case rather than the mild one — a token or OAuth library missing a
        // `tokenURL`, barcode or pin, because `markCredentialsStale()` fires at
        // `:695` before `canRefreshToken` is evaluated at `:697`, so those land
        // on `return false` with credentials already marked and no retry to
        // heal them.
        try await executor.GET(request: executor.request(for: url),
                               cachePolicy: .useProtocolCachePolicy,
                               useTokenIfAvailable: true)
    }
}

/// Production conformance for `AudiobookFileReading`. Thin wrapper over
/// `FileManager.default` + `Data(contentsOf:)` so the disk-read path stays
/// substitutable in tests.
final class ProductionAudiobookFileReader: AudiobookFileReading {
    func fileExists(atPath path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    func data(at url: URL) throws -> Data {
        try Data(contentsOf: url)
    }
}

/// Production conformance for `BearerTokenRefreshing`: the fulfill call goes
/// through the executor, authorized as the library the book was opened from.
final class ProductionBearerTokenRefresher: BearerTokenRefreshing {
    private let executor: TPPNetworkExecutor
    let accountId: String?

    /// `accountId` is the library the audiobook is opened for; nil means the
    /// library selected when the refresh is sent.
    init(executor: TPPNetworkExecutor, accountId: String?) {
        self.executor = executor
        self.accountId = accountId
    }

    func refreshToken(from fulfillURL: URL) async -> MyBooksSimplifiedBearerToken? {
        await MyBooksSimplifiedBearerToken.refreshToken(from: fulfillURL, executor: executor, accountId: accountId)
    }
}

/// Production conformance for `BearerTokenManifestFetching`: the second leg of
/// the two-step fulfill flow. With the book-specific bearer token from the CM
/// fulfill endpoint, fetch the real audiobook manifest from the token's
/// `location` URL. Any failure (transport, empty body, non-2xx, non-object
/// JSON) yields nil, which `BearerTokenAdapter` maps to `.manifestFetchFailed`.
final class ProductionBearerTokenManifestFetcher: BearerTokenManifestFetching {
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func fetchManifest(
        with token: MyBooksSimplifiedBearerToken,
        for book: TPPBook
    ) async -> [String: Any]? {
        // `[String: Any]` is not `Sendable`, so the continuation carries it in
        // `ManifestJSONBox`; the resumption lands back on this actor.
        let boxed: ManifestJSONBox? = await withCheckedContinuation { continuation in
            fetchManifest(token) { json in
                continuation.resume(returning: json.map(ManifestJSONBox.init))
            }
        }
        return boxed?.value
    }

    private func fetchManifest(
        _ token: MyBooksSimplifiedBearerToken,
        completion: @escaping @Sendable ([String: Any]?) -> Void
    ) {
        var request = URLRequest(url: token.location)
        request.setValue("Bearer \(token.accessToken)", forHTTPHeaderField: "Authorization")
        request.applyCustomUserAgent()
        request.cachePolicy = .reloadIgnoringLocalCacheData

        Log.info(#file, "  📡 Fetching manifest from bearer token location: \(token.location.host ?? "unknown")")

        let task = session.dataTask(with: request) { data, response, error in
            if let error = error {
                Log.error(#file, "  ❌ Network error fetching manifest via bearer token: \(error.localizedDescription)")
                completion(nil)
                return
            }
            guard let data = data, !data.isEmpty else {
                Log.error(#file, "  ❌ No data received from bearer token manifest fetch")
                completion(nil)
                return
            }
            if let httpResponse = response as? HTTPURLResponse, !httpResponse.isSuccess() {
                Log.error(#file, "  ❌ Bearer token manifest fetch failed with HTTP \(httpResponse.statusCode)")
                completion(nil)
                return
            }
            guard let json = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any] else {
                Log.error(#file, "  ❌ Failed to parse bearer token manifest as JSON")
                completion(nil)
                return
            }
            Log.info(#file, "  ✅ Successfully fetched manifest via bearer token (\(data.count) bytes)")
            completion(json)
        }
        task.resume()
    }
}

/// MIME-gated wrapper around BearerTokenAdapter so it only claims books
/// whose `defaultAcquisition.type` advertises the bearer-token wrapper
/// MIME. The underlying adapter's `canHandle` returns true unconditionally;
/// this gate keeps OpenAccessAdapter as the fallback for non-bearer-token
/// books.
final class BearerTokenMIMEGate: AudiobookVendorAdapter {
    static let bearerTokenMIME = "application/vnd.librarysimplified.bearer-token+json"

    private let wrapped: AudiobookVendorAdapter

    init(wrapped: AudiobookVendorAdapter) {
        self.wrapped = wrapped
    }

    func canHandle(_ book: TPPBook) -> Bool {
        guard let type = book.defaultAcquisition?.type else { return false }
        return type == Self.bearerTokenMIME
    }

    func resolveManifest(
        for book: TPPBook
    ) async -> Result<(json: [String: Any], decryptor: DRMDecryptor?), AudiobookLoadError> {
        await wrapped.resolveManifest(for: book)
    }
}
