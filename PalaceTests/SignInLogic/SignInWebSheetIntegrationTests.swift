//  SignInWebSheetIntegrationTests.swift
//
//  Drives a real WKWebView through SignInWebViewCoordinator to cover the wiring
//  that SignInWebSheetViewModelTests cannot: navigation delegate ->
//  `decideAction` -> `.cancel` -> async cookie query -> `recordLoginCompletion`,
//  including decisionHandler/cookie-fetch deadlocks and mid-flight
//  deallocation. A data: URL fixture redirects to a fake universal link via JS,
//  since WKNavigationAction has no public initializer. No sleeps and no
//  outside network; the cookie test serves its page from a loopback socket.

import XCTest
import WebKit
import SwiftUI
import Combine
import Network
import os
@testable import Palace

@MainActor
final class SignInWebSheetIntegrationTests: XCTestCase {

    // Use a non-real domain we can control. The view model's
    // universalLinksURL is configurable in init, so we don't have to
    // hit the real librarysimplified.org callback URL.
    private let universalLinks = URL(string: "https://palace.test/callback/SimplyE")!
    private let initialPage = URL(string: "https://idp.test.local/login")!

    private var window: UIWindow!

    override func setUp() async throws {
        try await super.setUp()
        // WKWebView won't fully wire up navigation delegate calls without a
        // window, so attach one for the test's lifetime.
        window = UIWindow(frame: UIScreen.main.bounds)
        window.makeKeyAndVisible()
    }

    override func tearDown() async throws {
        window.isHidden = true
        window = nil
        try await super.tearDown()
    }

    // MARK: - End-to-end: navigation to universal-links triggers loginCompletion

    func test_navigatingToUniversalLinksURL_firesLoginCompletionWithCookies() async throws {
        // ARRANGE: build a coordinator wrapping a view model whose loginCompletion
        // fulfills our expectation. Stand up a real WKWebView whose data:
        // initial page contains an auto-redirect to the universal-links URL.
        let loginExpectation = expectation(description: "loginCompletion fires")
        var capturedURL: URL?
        var capturedCookies: [HTTPCookie] = []
        let sessionCookie = HTTPCookie(properties: [
            .domain: "idp.test.local",
            .path: "/",
            .name: "idp_session",
            .value: "s1",
        ])!

        let viewModel = SignInWebSheetViewModel(
            cookies: [sessionCookie],
            request: URLRequest(url: initialPage),
            universalLinksURL: universalLinks,
            loginCompletionHandler: { url, cookies in
                capturedURL = url
                capturedCookies = cookies
                loginExpectation.fulfill()
            }
        )

        let coordinator = SignInWebViewCoordinator(viewModel: viewModel)
        // The production factory, so the login completes on the same private
        // data store the sign-in sheet uses.
        let webView = SignInWebView.makeWebView(frame: window.bounds)
        webView.navigationDelegate = coordinator
        coordinator.webView = webView
        window.addSubview(webView)

        // Record whether the overlay ever cleared, rather than sampling it at
        // the end. This navigation already loads a real page before the JS
        // redirect, so `didFinish` fires inside the wait this test performs
        // anyway — the observation is free, and it is what proves the
        // `didFinish` witness is registered with WebKit rather than merely
        // present on the coordinator (the `@objc` witness hazard, #1205).
        // A flag rather than a second expectation: the redirect is cancelled in
        // `decidePolicyFor`, so whether a later navigation re-raises the
        // overlay is a timing detail this test must not depend on.
        XCTAssertTrue(viewModel.isLoading, "Pre-load: overlay must be visible")
        var overlayEverCleared = false
        let overlayObserver = viewModel.$isLoading.sink { isLoading in
            if !isLoading { overlayEverCleared = true }
        }
        defer { overlayObserver.cancel() }

        // The HTML page does a JavaScript-driven location change to the
        // universal-links URL. WebKit will fire decidePolicyFor:navigationAction
        // for that nav, which the Coordinator forwards to the view model.
        let html = """
        <!DOCTYPE html>
        <html><head><meta charset="utf-8"></head>
        <body>
        <script>
        setTimeout(function() {
            window.location.href = '\(universalLinks.absoluteString)?token=test123';
        }, 50);
        </script>
        </body></html>
        """

        // ACT: inject through the web view's store as `makeUIView` does, then
        // load the fixture page in place of the real request.
        await viewModel.injectCookiesAndLoad(into: webView.configuration.websiteDataStore.httpCookieStore) { _ in
            webView.loadHTMLString(html, baseURL: URL(string: "https://idp.test.local"))
        }

        // ASSERT — wait up to 30s for the redirect navigation to be intercepted.
        // 5s wasn't enough on shared GH macOS runners; 15s still intermittently
        // missed (run 26108544964 timed out at 15.0s, 37.97s elapsed). WKWebView
        // cold-starts three helper processes (WebContent, GPU, Networking) and
        // on memory-pressured CI nodes (the same runs report "Skipping image
        // cache due to low memory (49 MB available)") the JS-setTimeout + nav
        // IPC pipeline can stretch into 20s+. 30s tolerates that without making
        // a wedged delegate hide forever.
        await fulfillment(of: [loginExpectation], timeout: 30.0) // FLAKE-003-OK: real WKWebView cold-start (WebContent + GPU + Networking helpers) + JS-setTimeout + nav IPC under memory-pressured CI nodes.
        XCTAssertEqual(capturedURL?.absoluteString, "\(universalLinks.absoluteString)?token=test123")
        XCTAssertTrue(
            capturedCookies.contains { $0.name == "idp_session" && $0.value == "s1" },
            "Cookies injected into the private store must reach the app at login completion"
        )
        XCTAssertTrue(
            overlayEverCleared,
            "didFinish must reach the view model and hide the overlay; a witness "
            + "that WebKit never calls leaves the sheet showing a spinner forever"
        )
    }

    // MARK: - Private data store

    /// Institution sign-in cookies must stay in memory, so they are not left on
    /// a shared device after the sheet closes.
    func test_makeWebView_usesNonPersistentDataStore() {
        let webView = SignInWebView.makeWebView()

        XCTAssertFalse(webView.configuration.websiteDataStore.isPersistent)
    }

    /// The view SwiftUI builds for the sheet must be the private-store web view,
    /// not one created some other way inside `makeUIView`.
    func test_signInWebView_hostedInWindow_usesNonPersistentDataStore() throws {
        let viewModel = SignInWebSheetViewModel(
            cookies: [],
            request: URLRequest(url: URL(string: "about:blank")!),
            universalLinksURL: universalLinks
        )
        let host = UIHostingController(rootView: SignInWebView(viewModel: viewModel))
        window.rootViewController = host
        host.view.frame = window.bounds

        host.view.layoutIfNeeded()

        let webView = try XCTUnwrap(Self.firstWebView(in: host.view))
        XCTAssertFalse(webView.configuration.websiteDataStore.isPersistent)
    }

    private static func firstWebView(in view: UIView) -> WKWebView? {
        if let webView = view as? WKWebView { return webView }
        for subview in view.subviews {
            if let found = firstWebView(in: subview) { return found }
        }
        return nil
    }

    // MARK: - End-to-end: cookies are injected before load fires

    func test_initialLoad_injectsCookiesBeforeLoadingRequest() async throws {
        // ARRANGE: a loopback server stands in for the identity provider, so
        // the test reads the Cookie header WebKit actually sent on the first
        // request. Reading the store back with `allCookies()` could not tell
        // a late store read from a cookie that missed the request, and the
        // shared persistent store carried residue between tests. The sheet's
        // own factory gives this test a fresh `.nonPersistent()` store.
        let server = LoopbackRequestRecorder()
        let port = try await server.start()
        defer { server.stop() }
        let host = "127.0.0.1"
        let loginPage = try XCTUnwrap(URL(string: "http://\(host):\(port)/login"))

        let cookie1 = try XCTUnwrap(HTTPCookie(properties: [
            .domain: host,
            .path: "/",
            .name: "session",
            .value: "v1",
        ]))
        let cookie2 = try XCTUnwrap(HTTPCookie(properties: [
            .domain: host,
            .path: "/",
            .name: "csrf",
            .value: "v2",
        ]))

        let viewModel = SignInWebSheetViewModel(
            cookies: [cookie1, cookie2],
            request: URLRequest(url: loginPage),
            universalLinksURL: universalLinks
        )
        let webView = SignInWebView.makeWebView(frame: window.bounds)
        window.addSubview(webView)
        defer { webView.removeFromSuperview() }

        // ACT: the same call `SignInWebView.makeUIView` makes.
        var loadCount = 0
        await viewModel.injectCookiesAndLoad(into: webView.configuration.websiteDataStore.httpCookieStore) { request in
            loadCount += 1
            webView.load(request)
        }

        // ASSERT: the first request to the login page carried both cookies.
        // The bound only ends a hung test; WebKit's cold start on CI has taken
        // over 20s (see the universal-links test above).
        let first = await server.firstRequest(timeout: 30) // FLAKE-003-OK: real WKWebView cold-start before the first request
        XCTAssertEqual(loadCount, 1)
        let request = try XCTUnwrap(first, "WebKit never requested the login page")
        XCTAssertEqual(request.path, "/login")
        let sent = Set(request.cookies)
        XCTAssertTrue(sent.contains("session=v1"), "first request cookies: \(request.cookies)")
        XCTAssertTrue(sent.contains("csrf=v2"), "first request cookies: \(request.cookies)")
    }

    // The standalone real-WKWebView overlay test that lived here was removed.
    // It waited on a fresh navigation purely to observe
    // `isLoading`, and WebKit's cold start (WebContent + GPU + Networking
    // helpers) landed inside its deadline on CI: 5s, then 15s, then 30s each
    // proved insufficient in turn, and it failed at 27.836s with parallelism
    // off, so contention was not the cause.
    //
    // The same observation now rides on
    // `test_navigatingToUniversalLinksURL_firesLoginCompletionWithCookies`,
    // which loads a real page before its JS redirect and therefore fires
    // `didFinish` inside a wait that test performs regardless. That keeps the
    // end-to-end proof — WebKit really calls the coordinator's `didFinish`
    // witness — while removing one cold-start exposure instead of adding one.
    //
    // `SignInWebSheetViewModelTests` covers the state transitions themselves,
    // so nothing here needed to re-test `didFinishNavigation()` directly.
}

/// Answers HTTP requests on the loopback interface and records the first
/// request's path and cookies. WebKit sends https and http through its own
/// network process, so neither a URL scheme handler nor `URLProtocol` can see
/// the headers of the page load itself.
private final class LoopbackRequestRecorder: @unchecked Sendable {
    struct Request {
        let path: String
        let cookies: [String]
    }

    private let queue = DispatchQueue(label: "LoopbackRequestRecorder")
    private let lock = NSLock()
    private var listener: NWListener?
    private var recorded: Request?
    private var waiters: [CheckedContinuation<Request?, Never>] = []

    /// Starts listening on a free loopback port and returns it. Fails if the
    /// listener is not ready within `timeout` seconds.
    func start(timeout: TimeInterval = 10) async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        return try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            listener.stateUpdateHandler = { state in
                let outcome: Result<UInt16, Error>?
                switch state {
                case .ready: outcome = listener.port.map { .success($0.rawValue) } ?? .failure(URLError(.cannotConnectToHost))
                case .failed(let error): outcome = .failure(error)
                default: outcome = nil
                }
                guard let outcome, resumed.withLock({ was in defer { was = true }; return !was }) else { return }
                continuation.resume(with: outcome)
            }
            queue.asyncAfter(deadline: .now() + timeout) {
                guard resumed.withLock({ was in defer { was = true }; return !was }) else { return }
                listener.cancel()
                continuation.resume(throwing: URLError(.timedOut))
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener?.cancel()
        lock.lock()
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        pending.forEach { $0.resume(returning: nil) }
    }

    /// The first request, or nil if none arrives within `timeout` seconds.
    func firstRequest(timeout: TimeInterval) async -> Request? {
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.stop() }
        return await withCheckedContinuation { continuation in
            lock.lock()
            if let recorded {
                lock.unlock()
                continuation.resume(returning: recorded)
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if isComplete || error != nil {
                    connection.cancel()
                } else {
                    self.receive(on: connection, buffer: buffer)
                }
                return
            }
            self.record(head: String(decoding: buffer[..<end.lowerBound], as: UTF8.self))
            let body = "<html><body>login</body></html>"
            let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n"
                + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private func record(head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let path = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? ""
        let cookies = lines
            .filter { $0.lowercased().hasPrefix("cookie:") }
            .flatMap { $0.dropFirst("cookie:".count).split(separator: ";") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
        lock.lock()
        guard recorded == nil else { lock.unlock(); return }
        let request = Request(path: path, cookies: cookies)
        recorded = request
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        pending.forEach { $0.resume(returning: request) }
    }
}
