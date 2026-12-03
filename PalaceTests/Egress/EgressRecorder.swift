//
//  EgressRecorder.swift
//  PalaceTests
//
//  Records every request to a `*.egress.test` host and answers it with a canned
//  response. Installed through the DEBUG `protocolClasses` swizzle, so it also
//  sees sessions production code builds for itself. Call `uninstall()` in
//  tearDown; the registered resetter clears it if a test aborts first.
//  It sees the request before CFNetwork adds its own headers (default
//  User-Agent, cookies, stored credentials): an empty header list means the
//  app set none. Requests and responses are matched on host and exact path.
//

import Foundation
import XCTest
@testable import Palace

final class EgressRecorder: URLProtocol {

    /// What the server saw. Header values stay here for the policy; snapshots
    /// keep names only.
    struct Recorded: Sendable {
        let url: URL?
        let method: String
        let headers: [String: String]

        func header(_ name: String) -> String? {
            headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
        }

        /// The request rebuilt for `EgressPolicy`.
        var urlRequest: URLRequest {
            var request = URLRequest(url: url ?? URL(string: "about:blank")!)
            request.httpMethod = method
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            return request
        }
    }

    struct CannedResponse: Sendable {
        var status: Int = 200
        var headers: [String: String] = [:]
        var body = Data()
        /// Answer a request without Authorization with an HTTP Basic challenge
        /// before this response, as a basic-auth circulation manager does.
        var challengesBasicAuth = false
        /// Answer with `status` and a redirect to this URL. The redirected
        /// request keeps the original's headers, as CFNetwork's does; any
        /// stripping is left to the session delegate.
        var redirectTo: URL?
    }

    /// How the client answered a Basic challenge. Only whether a user name
    /// came back is kept, never the credential.
    enum ChallengeAnswer: String, Sendable {
        case credential
        case noCredential
    }

    static let hostSuffix = ".egress.test"

    private struct State {
        var recorded: [Recorded] = []
        var challengeAnswers: [(path: String, answer: ChallengeAnswer)] = []
        var responses: [(path: String, response: CannedResponse)] = []
        var installedSwizzle = false
    }

    private static let state = LockIsolated(State())

    // MARK: - Install

    @MainActor static func install() {
        reset()
        URLSessionConfiguration.injectedProtocolClasses = [EgressRecorder.self]
        if !URLSessionConfiguration.mockBackend_isSwizzled {
            URLSessionConfiguration.mockBackend_swizzleProtocolClasses()
            state.withValue { $0.installedSwizzle = true }
        }
    }

    /// Removes the recorder and undoes the swizzle only if `install()` made it.
    @MainActor static func uninstall() {
        URLSessionConfiguration.injectedProtocolClasses = []
        let ownsSwizzle = state.withValue { s -> Bool in
            defer { s.installedSwizzle = false }
            return s.installedSwizzle
        }
        if ownsSwizzle {
            URLSessionConfiguration.mockBackend_unswizzleProtocolClasses()
        }
        reset()
    }

    /// Clears the injection and the records without touching the swizzle,
    /// which is inert with nothing injected and no mock scenario.
    static func resetForTesting() {
        URLSessionConfiguration.injectedProtocolClasses = []
        reset()
    }

    private static func reset() {
        state.withValue {
            $0.recorded.removeAll()
            $0.challengeAnswers.removeAll()
            $0.responses.removeAll()
        }
    }

    // MARK: - Responses and records

    /// Host plus exact path, so a late request from an earlier test, whose
    /// path carries another run ID, never matches.
    static func key(for url: URL?) -> String {
        "\(url?.host?.lowercased() ?? "")\(url?.path ?? "")"
    }

    /// Answers requests to `url`'s host and path; the last registration wins.
    static func respond(to url: URL, with response: CannedResponse) {
        state.withValue { $0.responses.append((key(for: url), response)) }
    }

    static var recorded: [Recorded] { state.value.recorded }

    static func challengeAnswer(for url: URL) -> ChallengeAnswer? {
        state.value.challengeAnswers.first { $0.path == key(for: url) }?.answer
    }

    /// Waits for the first request to `url`'s host and path.
    static func waitForRequest(to url: URL,
                               timeout: TimeInterval = 5,
                               file: StaticString = #filePath,
                               line: UInt = #line) async throws -> Recorded {
        let wanted = key(for: url)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let match = recorded.first(where: { key(for: $0.url) == wanted }) {
                return match
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let seen = recorded.compactMap { $0.url?.absoluteString }
        XCTFail("No request to \(wanted) within \(timeout)s; recorded: \(seen)", file: file, line: line)
        throw URLError(.timedOut)
    }

    // MARK: - URLProtocol

    override static func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host?.lowercased() else { return false }
        return host.hasSuffix(hostSuffix)
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let request = self.request
        let record = Recorded(url: request.url,
                              method: request.httpMethod ?? "GET",
                              headers: request.allHTTPHeaderFields ?? [:])
        let path = Self.key(for: request.url)
        let canned = Self.state.withValue { s -> CannedResponse in
            s.recorded.append(record)
            return s.responses.last { $0.path == path }?.response ?? CannedResponse()
        }
        if let target = canned.redirectTo, let url = request.url {
            var redirected = request
            redirected.url = target
            let response = HTTPURLResponse(url: url, statusCode: canned.status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Location": target.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if canned.challengesBasicAuth, record.header("Authorization") == nil {
            pending = (canned, path, RunLoop.current)
            // Recorded as declined before the client sees the challenge: a
            // cancel completes the task without calling the sender, and
            // stopLoading() can run after the caller's completion handler.
            Self.state.withValue { $0.challengeAnswers.append((path, .noCredential)) }
            let space = URLProtectionSpace(host: request.url?.host ?? "", port: 443, protocol: "https",
                                           realm: "Library card", authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
            let challenge = URLAuthenticationChallenge(protectionSpace: space, proposedCredential: nil,
                                                       previousFailureCount: 0, failureResponse: nil,
                                                       error: nil,
                                                       sender: ChallengeSender { [self] in resolveChallenge($0) })
            client?.urlProtocol(self, didReceive: challenge)
            return
        }
        finish(with: canned)
    }

    /// A challenge still pending here was cancelled, which startLoading()
    /// already recorded as declined.
    override func stopLoading() {
        guard pending != nil else { return }
        pending = nil
    }

    /// The challenge in flight; the client must be called back on the thread
    /// that started loading.
    private var pending: (response: CannedResponse, path: String, runLoop: RunLoop)?

    private func finish(with canned: CannedResponse) {
        let url = request.url ?? URL(string: "about:blank")!
        let response = HTTPURLResponse(url: url, statusCode: canned.status,
                                       httpVersion: "HTTP/1.1", headerFields: canned.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: canned.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func resolveChallenge(_ answer: ChallengeAnswer) {
        guard let pending else { return }
        self.pending = nil
        // Replaces the provisional answer before any response reaches the client.
        Self.state.withValue { s in
            if let index = s.challengeAnswers.lastIndex(where: { $0.path == pending.path }) {
                s.challengeAnswers[index].answer = answer
            } else {
                s.challengeAnswers.append((pending.path, answer))
            }
        }
        var canned = pending.response
        if answer == .noCredential {
            canned.status = 401
            canned.body = Data()
        }
        let box = UncheckedBox(value: (self, canned))
        pending.runLoop.perform { box.value.0.finish(with: box.value.1) }
        CFRunLoopWakeUp(pending.runLoop.getCFRunLoop())
    }
}

/// Receives the client's answer to a challenge. A separate object because
/// `URLProtocol` cannot conform to the `Sendable` sender protocol; it is
/// called once per challenge, so the unchecked conformance is sound.
private final class ChallengeSender: NSObject, URLAuthenticationChallengeSender, @unchecked Sendable {
    private let resolve: (EgressRecorder.ChallengeAnswer) -> Void

    init(resolve: @escaping (EgressRecorder.ChallengeAnswer) -> Void) {
        self.resolve = resolve
    }

    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {
        resolve(credential.user?.isEmpty == false ? .credential : .noCredential)
    }

    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) { resolve(.noCredential) }
    func cancel(_ challenge: URLAuthenticationChallenge) { resolve(.noCredential) }
    func performDefaultHandling(for challenge: URLAuthenticationChallenge) { resolve(.noCredential) }
    func rejectProtectionSpaceAndContinue(with challenge: URLAuthenticationChallenge) { resolve(.noCredential) }
}

/// Carries the protocol instance onto its loading thread's run loop.
private struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
}
