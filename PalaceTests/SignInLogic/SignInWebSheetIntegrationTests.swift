//  SignInWebSheetIntegrationTests.swift
//
//  Drives a real WKWebView through SignInWebViewCoordinator to cover the wiring
//  that SignInWebSheetViewModelTests cannot: navigation delegate ->
//  `decideAction` -> `.cancel` -> async cookie query -> `recordLoginCompletion`,
//  including decisionHandler/cookie-fetch deadlocks and mid-flight
//  deallocation. A data: URL fixture redirects to a fake universal link via JS,
//  since WKNavigationAction has no public initializer. No sleeps, no network.

import XCTest
import WebKit
import SwiftUI
import Combine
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
        // present on the coordinator (PP-5251's sibling hazard, #1205).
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
        // ARRANGE: prime two cookies; verify both end up in the WKWebView's
        // cookie store when the initial request fires. This covers the
        // injectCookiesAndLoad seam that replaces the legacy "cookiesLeft"
        // counter loop.
        let cookie1 = HTTPCookie(properties: [
            .domain: "idp.test.local",
            .path: "/",
            .name: "session",
            .value: "v1",
        ])!
        let cookie2 = HTTPCookie(properties: [
            .domain: "idp.test.local",
            .path: "/",
            .name: "csrf",
            .value: "v2",
        ])!

        let viewModel = SignInWebSheetViewModel(
            cookies: [cookie1, cookie2],
            request: URLRequest(url: initialPage),
            universalLinksURL: universalLinks
        )

        let webView = WKWebView(frame: window.bounds)
        let injector = webView.configuration.websiteDataStore.httpCookieStore

        var loadFired = false
        await viewModel.injectCookiesAndLoad(into: injector) { _ in
            loadFired = true
        }

        // ASSERT: load fired exactly once after both cookies were placed
        //
        // KNOWN FLAKY, DELIBERATELY NOT "FIXED". This failed at 10.770s in run
        // 32988283084 (PR #1422), and the failing line was a cookie assertion,
        // not `loadFired` — `injectCookiesAndLoad` calls `loadHandler`
        // synchronously after awaiting every `setCookie`, so `loadFired` is
        // deterministic by construction.
        //
        // That means the ordering did not hold in that run. At least three
        // candidate causes, with very different stakes:
        //
        //   1. WebKit's store lagging behind an honest continuation — test-only.
        //   2. `allCookies()` is a SEPARATE round trip, so a stale READ can
        //      report absence for a cookie that is committed — also test-only.
        //   3. `WKHTTPCookieStore.setCookie`'s `withCheckedContinuation` bridge
        //      resuming BEFORE the cookie is committed — a real sign-in-path
        //      race, in which the initial SAML request goes out uncredentialed.
        //
        // Do NOT read the 10.770s duration as "a contended machine". This class
        // is in xcode-test-optimized.sh's ISOLATED_SERIAL_TESTS, so every CI
        // result for it comes from the SERIAL pass with
        // `-parallel-testing-enabled NO` — there were no competing clones.
        //
        // THE SHARPEST DATUM, and the one that narrows the space: in run
        // 32988283084 the `contains("session")` assertion errored and the
        // `contains("csrf")` one did not. So `session` — written FIRST — was
        // absent while `csrf`, written second, was present. (Cited by assertion
        // rather than by line number: this comment block itself moved those
        // lines from 148/149 to 200/201, so a line citation was stale the
        // moment it was written.)
        //
        // That is not consistent with everything:
        //   * a read that snapshotted before both writes would miss BOTH;
        //   * a uniformly lagging store would not preferentially miss the
        //     EARLIER write.
        // It IS consistent with per-cookie commit lag — which (1) and (3) BOTH
        // produce, so it narrows the space without picking a winner. The
        // earlier "nothing separates them" was wrong; "points at the expensive
        // cause" would be equally wrong in the other direction.
        //
        // A fourth candidate is live and worth naming: this test uses the
        // shared `.default()` persistent data store and neither setUp nor
        // tearDown clears cookies, so cross-test residue can populate or
        // shadow the store independently of this seam.
        //
        // A local probe over 25 iterations found the loaded page's
        // document.cookie carrying both cookies every time (storeMisses=0,
        // pageMisses=0). That FAILS TO REPRODUCE on a quiet machine; it does
        // not refute (3), and should not be cited as if it did.
        //
        // An earlier version of this branch made the read wait until the cookies
        // appeared. That removes the flake and ALSO removes the signal: a bridge
        // that resumes early and lands 50ms later would then pass. Since this
        // test cannot fully separate them, it is left asserting strictly and
        // flaking rather than made quiet. This test keeps the default
        // persistent store on purpose, although the sheet itself now uses a
        // `.nonPersistent()` store (`SignInWebView.makeWebView`): it records
        // the persistent-store behaviour, and the end-to-end test above covers
        // inject -> login completion on the private store.
        //
        // Do not "de-flake" this by waiting. Answer which cause it is first.
        // Registered as `deflake-destroys-the-signal` in
        // docs/regressions/recurrence-classes.md — cite that id when fixing it.
        XCTAssertTrue(loadFired)
        let allCookies = await injector.allCookies()
        let cookieNames = Set(allCookies.map { $0.name })
        XCTAssertTrue(cookieNames.contains("session"))
        XCTAssertTrue(cookieNames.contains("csrf"))
    }

    // The standalone real-WKWebView overlay test that lived here was removed in
    // PP-5297. It waited on a fresh navigation purely to observe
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
