//
//  TaskRecordingURLProtocol.swift
//  PalaceTests
//
//  Answers registered URLs with canned responses and records each request
//  with the library its task was dispatched for (`TaskProvenance.account`),
//  which the request alone cannot show. Unregistered URLs fail offline.
//

import Foundation
@testable import Palace

final class TaskRecordingURLProtocol: URLProtocol {

    struct Sent: Sendable {
        let request: URLRequest
        let accountId: String?
    }

    struct Canned: Sendable {
        var status: Int
        var headers: [String: String] = [:]
        var body = Data()
    }

    private struct State {
        var responses: [String: Canned] = [:]
        var sent: [String: [Sent]] = [:]
    }

    private static let state = LockIsolated(State())

    private static func key(_ url: URL?) -> String { url?.absoluteString ?? "" }

    static func respond(to url: URL, with canned: Canned) {
        state.withValue { $0.responses[key(url)] = canned }
    }

    static func sent(to url: URL) -> [Sent] {
        state.value.sent[key(url)] ?? []
    }

    static func reset() {
        state.withValue { $0 = State() }
    }

    /// An ephemeral configuration that routes every request here.
    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TaskRecordingURLProtocol.self]
        return config
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let request = self.request
        let accountId = task.flatMap { TaskProvenance.account(of: $0) }
        let canned = Self.state.withValue { s -> Canned? in
            s.sent[Self.key(request.url), default: []].append(Sent(request: request, accountId: accountId))
            return s.responses[Self.key(request.url)]
        }
        guard let canned, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: canned.status,
                                             httpVersion: "HTTP/1.1", headerFields: canned.headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: canned.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
