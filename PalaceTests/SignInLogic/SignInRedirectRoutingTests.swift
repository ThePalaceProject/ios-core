//
//  SignInRedirectRoutingTests.swift
//  PalaceTests
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
import Combine
import PalaceCatalog
@testable import Palace

/// PP-5473 — a browser sign-in (Clever and other OAuth intermediaries) ends
/// when the app receives a universal link on the redirect host. The scene
/// delegate hands it to the relay, and the sign-in that opened the browser
/// takes the next one.
@MainActor
final class SignInRedirectRoutingTests: XCTestCase {

    private var businessLogic: TPPSignInBusinessLogic!
    private var relay: SignInRedirectRelay!
    private var browser: BrowserRecorder!
    private var openedPages: [URL] { browser.pages }
    private var cancellables = Set<AnyCancellable>()
    private let universalLinksURL = TPPURLSettingsProviderMock().universalLinksURL

    override func setUpWithError() throws {
        try super.setUpWithError()
        TPPUserAccountMock.resetShared()
        let libraryAccountMock = TPPLibraryAccountMock()
        businessLogic = TPPSignInBusinessLogic(
            libraryAccountID: libraryAccountMock.tppAccountUUID,
            libraryAccountsProvider: libraryAccountMock,
            urlSettingsProvider: TPPURLSettingsProviderMock(),
            bookRegistry: TPPBookRegistryMock(),
            bookDownloadsCenter: TPPMyBooksDownloadsCenterMock(),
            userAccountProvider: TPPUserAccountMock.self,
            networkExecutor: TPPRequestExecutorMock(),
            uiDelegate: TPPSignInOutBusinessLogicUIDelegateMock(),
            drmAuthorizer: TPPDRMAuthorizingMock(),
            appNetwork: SignInAppNetworkSpy()
        )
        businessLogic.selectedAuthentication = try Self.oauthMethod()
        relay = SignInRedirectRelay()
        businessLogic.signInRedirects = { [relay] in relay!.redirects }
        browser = BrowserRecorder()
        businessLogic.openInBrowser = { [browser] url in browser?.pages.append(url) }
    }

    override func tearDownWithError() throws {
        cancellables.removeAll()
        businessLogic.userAccount.removeAll()
        businessLogic = nil
        relay = nil
        try super.tearDownWithError()
    }

    /// An OAuth intermediary method as the circulation manager describes it.
    nonisolated static func oauthMethod() throws -> AccountDetails.Authentication {
        let json = """
        {"type": "http://librarysimplified.org/authtype/OAuth-with-intermediary",
         "description": "Clever",
         "links": [{"rel": "authenticate", "href": "https://cm.example.org/oauth_authenticate?provider=Clever"}]}
        """
        let auth = try JSONDecoder().decode(OPDS2AuthenticationDocument.Authentication.self,
                                            from: Data(json.utf8))
        return AccountDetails.Authentication(auth: auth)
    }

    private func redirect(token: String) -> URL {
        let patron = "%7B%22name%22%3A%22Carol%22%7D"
        return URL(string: "\(universalLinksURL.absoluteString)#access_token=\(token)&patron_info=\(patron)")!
    }

    // MARK: - Sign-in

    func testOAuthSignIn_OpensTheIntermediaryWithTheRedirectAddress() throws {
        businessLogic.oauthLogIn()

        let page = try XCTUnwrap(openedPages.first)
        let redirectParam = URLComponents(url: page, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "redirect_uri" }?.value
        XCTAssertEqual(redirectParam, universalLinksURL.absoluteString)
        XCTAssertEqual(openedPages.count, 1)
    }

    func testOAuthSignIn_AppliesTheRedirectThatFollows() {
        businessLogic.oauthLogIn()

        relay.deliver(redirect(token: "clever-token"))

        XCTAssertEqual(businessLogic.authToken, "clever-token")
    }

    /// A redirect that arrived before the sign-in started is not replayed to
    /// it; the sign-in takes the next one.
    func testRedirectBeforeSignInStarts_IsNotReplayed() {
        relay.deliver(redirect(token: "stray-token"))

        businessLogic.oauthLogIn()
        XCTAssertNil(businessLogic.authToken)
        relay.deliver(redirect(token: "real-token"))

        XCTAssertEqual(businessLogic.authToken, "real-token")
    }

    /// The sign-in takes one redirect; a second link must not sign in again.
    func testSecondRedirect_IsIgnored() {
        businessLogic.oauthLogIn()
        relay.deliver(redirect(token: "first-token"))
        businessLogic.dispatch(.userAccountUpdated)

        relay.deliver(redirect(token: "second-token"))

        XCTAssertNil(businessLogic.authToken)
    }

    // MARK: - Scene delegate

    private func browserActivity(_ url: URL) -> NSUserActivity {
        let activity = NSUserActivity(activityType: NSUserActivityTypeBrowsingWeb)
        activity.webpageURL = url
        return activity
    }

    private func makeSceneDelegate() -> SceneDelegate {
        let sceneDelegate = SceneDelegate()
        let target = (universalLinksURL: universalLinksURL, relay: relay!)
        sceneDelegate.signInRedirectTarget = { target }
        return sceneDelegate
    }

    /// UIKit sends a universal link to the scene delegate in this scene-based
    /// app; the browser sign-in completes only if that link reaches it.
    func testUniversalLinkToTheScene_CompletesTheBrowserSignIn() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first)
        let sceneDelegate = makeSceneDelegate()
        businessLogic.oauthLogIn()

        sceneDelegate.scene(scene, continue: browserActivity(redirect(token: "scene-token")))

        XCTAssertEqual(businessLogic.authToken, "scene-token")
    }

    func testUniversalLinkToTheScene_OnAnotherHost_DoesNotSignIn() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first)
        let sceneDelegate = makeSceneDelegate()
        businessLogic.oauthLogIn()

        sceneDelegate.scene(scene, continue: browserActivity(
            try XCTUnwrap(URL(string: "https://elsewhere.example.org/books#access_token=tok&patron_info=%7B%7D"))))

        XCTAssertNil(businessLogic.authToken)
    }

    func testUniversalLinkOnTheRedirectHost_IsDeliveredToTheRelay() {
        var delivered: [URL] = []
        relay.redirects.sink { delivered.append($0) }.store(in: &cancellables)
        let url = redirect(token: "tok")

        let handled = SceneDelegate.routeSignInRedirect(browserActivity(url),
                                                        universalLinksURL: universalLinksURL,
                                                        to: relay)

        XCTAssertTrue(handled)
        XCTAssertEqual(delivered, [url])
    }

    /// Only a browsing activity is a universal link; Handoff and other
    /// activity types carrying the same address are not a sign-in redirect.
    func testNonBrowsingActivityOnTheRedirectHost_IsNotDelivered() {
        var delivered: [URL] = []
        relay.redirects.sink { delivered.append($0) }.store(in: &cancellables)
        let activity = NSUserActivity(activityType: "org.thepalaceproject.handoff")
        activity.webpageURL = redirect(token: "tok")

        let handled = SceneDelegate.routeSignInRedirect(activity,
                                                        universalLinksURL: universalLinksURL,
                                                        to: relay)

        XCTAssertFalse(handled)
        XCTAssertEqual(delivered, [])
    }

    func testUniversalLinkOnAnotherHost_IsNotDelivered() throws {
        var delivered: [URL] = []
        relay.redirects.sink { delivered.append($0) }.store(in: &cancellables)

        let handled = SceneDelegate.routeSignInRedirect(
            browserActivity(try XCTUnwrap(URL(string: "https://elsewhere.example.org/books#access_token=tok"))),
            universalLinksURL: universalLinksURL,
            to: relay)

        XCTAssertFalse(handled)
        XCTAssertEqual(delivered, [])
    }
}

@MainActor
private final class BrowserRecorder {
    var pages: [URL] = []
}
