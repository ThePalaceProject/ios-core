//
//  AccountDetailBasicChallengeTests.swift
//  PalaceTests
//
//  The Account screen is the credentials provider for its sign-in
//  requests, and URLSession asks for those credentials off the main thread.
//  These drive the network layer's challenge callback from a detached task
//  with a real AccountDetailViewModel as the provider.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
import PalaceNetwork
@testable import Palace

@MainActor
final class AccountDetailBasicChallengeTests: PalaceTestCase {

    private var viewModel: AccountDetailViewModel!
    private var responder: TPPNetworkResponder!
    /// The library the sign-in request is sent for; the responder reads its
    /// hosts through `executor`, which it holds weakly.
    private var library: TPPLibraryAccountMock!
    private var executor: TPPNetworkExecutor!
    private var libraryHost = ""

    override func setUp() {
        super.setUp()
        library = TPPLibraryAccountMock()
        executor = TPPNetworkExecutor(cachingStrategy: .ephemeral, accountsManager: library, delegateQueue: nil)
        libraryHost = EgressHostClassifier.libraryServiceHosts(of: library.tppAccount).sorted().first ?? ""
        let appContainer = makeTestAppContainer()
        let signedOut = TPPUserAccount.CredentialSnapshot(
            hasCredentials: false,
            hasAuthToken: false,
            authState: .loggedOut,
            barcode: nil,
            pin: nil,
            authToken: nil,
            authDefinition: nil,
            cookies: nil
        )
        viewModel = AccountDetailViewModel(
            libraryAccountID: "pp5465-basic-challenge",
            accountsManager: appContainer.accountsManager,
            bookRegistry: appContainer.bookRegistry,
            downloadCenter: appContainer.downloadCenter,
            settings: appContainer.settings,
            userAccountPublisher: appContainer.userAccountPublisher,
            drmAuthorizerProvider: { nil },
            credentialSnapshotProvider: { _ in signedOut },
            appNetwork: SignInAppNetworkSpy()
        )
        // The responder holds its provider weakly; the test owns the view model.
        responder = TPPNetworkResponder(credentialsProvider: viewModel,
                                        useFallbackCaching: false,
                                        fallbackCredentialsProvider: { MockCredentialsProvider() })
        responder.bind(to: executor)
    }

    override func tearDown() {
        responder = nil
        executor = nil
        library = nil
        viewModel = nil
        super.tearDown()
    }

    /// The sign-in request's 401 + `WWW-Authenticate: Basic` is answered with the
    /// barcode and PIN the patron typed, from off the main thread.
    func testBasicChallenge_offMainThread_answersWithTypedCredentials() async {
        viewModel.usernameText = "23456789012345"
        viewModel.pinText = "1234"

        let (disposition, credential) = await respondOffMain(to: basicAuthChallenge())

        XCTAssertEqual(disposition, .useCredential)
        XCTAssertEqual(credential?.user, "23456789012345")
        XCTAssertEqual(credential?.password, "1234")
    }

    /// An edit after the first value must reach the next challenge, so the
    /// off-main copy cannot go stale behind the text field.
    func testBasicChallenge_afterEditingCredentials_answersWithTheLatestValues() async {
        viewModel.usernameText = "11111111111111"
        viewModel.pinText = "0000"
        _ = await respondOffMain(to: basicAuthChallenge())

        viewModel.usernameText = "22222222222222"
        viewModel.pinText = "9999"
        let (disposition, credential) = await respondOffMain(to: basicAuthChallenge())

        XCTAssertEqual(disposition, .useCredential)
        XCTAssertEqual(credential?.user, "22222222222222")
        XCTAssertEqual(credential?.password, "9999")
    }

    /// An empty barcode field means no username, so the challenge is declined
    /// rather than answered with an empty user.
    func testBasicChallenge_withEmptyBarcode_cancels() async {
        viewModel.usernameText = ""
        viewModel.pinText = "1234"

        let (disposition, credential) = await respondOffMain(to: basicAuthChallenge())

        XCTAssertEqual(disposition, .cancelAuthenticationChallenge)
        XCTAssertNil(credential)
    }

    /// PIN-less libraries leave the PIN field empty; the barcode alone still
    /// answers, with an empty password.
    func testBasicChallenge_withEmptyPIN_answersWithEmptyPassword() async {
        viewModel.usernameText = "23456789012345"
        viewModel.pinText = ""

        let (disposition, credential) = await respondOffMain(to: basicAuthChallenge())

        XCTAssertEqual(disposition, .useCredential)
        XCTAssertEqual(credential?.user, "23456789012345")
        XCTAssertEqual(credential?.password, "")
    }

    // MARK: - Pasted whitespace

    /// A pasted PIN with a trailing newline signs in, and borrow later sends the
    /// stored copy, so the challenge must answer with the trimmed values.
    func testBasicChallenge_withSurroundingWhitespace_answersWithTrimmedCredentials() async {
        viewModel.usernameText = " \t23456789012345\r\n"
        viewModel.pinText = "1234\n"

        let (disposition, credential) = await respondOffMain(to: basicAuthChallenge())

        XCTAssertEqual(disposition, .useCredential)
        XCTAssertEqual(credential?.user, "23456789012345")
        XCTAssertEqual(credential?.password, "1234")
    }

    /// Only leading and trailing whitespace goes; spaces inside a value are kept.
    func testBasicChallenge_withInnerSpaces_keepsThem() async {
        viewModel.usernameText = " A1 B2 "
        viewModel.pinText = "\t12 34\r"

        let (disposition, credential) = await respondOffMain(to: basicAuthChallenge())

        XCTAssertEqual(disposition, .useCredential)
        XCTAssertEqual(credential?.user, "A1 B2")
        XCTAssertEqual(credential?.password, "12 34")
    }

    /// A barcode of only whitespace is no barcode, so the challenge is declined.
    func testBasicChallenge_withWhitespaceOnlyBarcode_cancels() async {
        viewModel.usernameText = " \r\n\t "
        viewModel.pinText = "1234"

        let (disposition, credential) = await respondOffMain(to: basicAuthChallenge())

        XCTAssertEqual(disposition, .cancelAuthenticationChallenge)
        XCTAssertNil(credential)
    }

    /// A PIN of only whitespace becomes an empty password.
    func testBasicChallenge_withWhitespaceOnlyPIN_answersWithEmptyPassword() async {
        viewModel.usernameText = "23456789012345"
        viewModel.pinText = " \n"

        let (disposition, credential) = await respondOffMain(to: basicAuthChallenge())

        XCTAssertEqual(disposition, .useCredential)
        XCTAssertEqual(credential?.password, "")
    }

    /// The sign-in profile request and the stored credentials read the same
    /// values, so the up-front `Basic` header carries the trimmed pair.
    func testProfileRequestHeader_withPastedNewlines_encodesTrimmedCredentials() {
        viewModel.usernameText = " \t23456789012345\n"
        viewModel.pinText = "\r\n 1234\r\n"

        let header = viewModel.businessLogic.profileRequestBasicAuthorization(for: .signIn)

        let expected = "Basic " + Data("23456789012345:1234".utf8).base64EncodedString()
        XCTAssertEqual(header, expected)
    }

    // MARK: - Helpers

    /// Runs the challenge callback on a detached task, so it never inherits the
    /// main actor from this test — the thread URLSession uses in production.
    private func respondOffMain(
        to challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let responder = self.responder!
        let task = URLSession(configuration: .ephemeral)
            .dataTask(with: URL(string: "https://\(libraryHost)/patrons/me/")!)
        TaskProvenance.setAccount(library.tppAccountUUID, on: task)
        let box = UncheckedBox((challenge, task))
        return await Task.detached {
            XCTAssertFalse(Thread.isMainThread)
            let (challenge, task) = box.value
            let answer = await responder.urlSession(
                URLSession(configuration: .ephemeral),
                task: task,
                didReceive: challenge)
            return UncheckedBox(answer)
        }.value.value
    }

    private func basicAuthChallenge() -> URLAuthenticationChallenge {
        let protectionSpace = URLProtectionSpace(
            host: libraryHost,
            port: 443,
            protocol: "https",
            realm: "Palace",
            authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
        return URLAuthenticationChallenge(
            protectionSpace: protectionSpace,
            proposedCredential: nil,
            previousFailureCount: 0,
            failureResponse: nil,
            error: nil,
            sender: MockChallengeSender())
    }
}

/// Carries non-Sendable Foundation values into and out of the detached task.
private struct UncheckedBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
