//
//  TPPSignInDeselectedLibraryTests.swift
//  PalaceTests
//
//  Settings signs in and out for ANY library, not only the selected one. A
//  library the patron switched away from is pinned at `.detailsEvicted`, so
//  these pin the request and the auth-method selection against that state.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
import PalaceCatalog
@testable import Palace

@MainActor
final class TPPSignInDeselectedLibraryTests: XCTestCase {

    private var businessLogic: TPPSignInBusinessLogic!
    private var libraryAccountMock: TPPLibraryAccountMock!

    override func setUpWithError() throws {
        try super.setUpWithError()
        TPPUserAccountMock.resetShared()
        libraryAccountMock = TPPLibraryAccountMock()
        businessLogic = TPPSignInBusinessLogic(
            libraryAccountID: libraryAccountMock.tppAccountUUID,
            libraryAccountsProvider: libraryAccountMock,
            urlSettingsProvider: TPPURLSettingsProviderMock(),
            bookRegistry: TPPBookRegistryMock(),
            bookDownloadsCenter: TPPMyBooksDownloadsCenterMock(),
            userAccountProvider: TPPUserAccountMock.self,
            networkExecutor: TPPRequestExecutorMock(),
            uiDelegate: nil,
            drmAuthorizer: nil,
            appNetwork: SignInAppNetworkSpy()
        )
    }

    override func tearDownWithError() throws {
        try super.tearDownWithError()
        businessLogic.userAccount.removeAll()
        businessLogic = nil
        libraryAccountMock = nil
        #if DEBUG
        AccountStateStore.shared._resetAllForTesting()
        #endif
    }

    /// The marker a library switch leaves on the library it switched away from.
    private func deselectLibrary() {
        libraryAccountMock.tppAccount._setState(
            .detailsEvicted(.libraryDeselected(uuid: libraryAccountMock.tppAccountUUID))
        )
    }

    /// Business logic bound to a deselected library carrying `document`. The
    /// shared mock is the four-method NYPL fixture; single-method and age-gated
    /// libraries need their own documents.
    private func businessLogic(forDocument document: String,
                               uiDelegate: TPPSignInOutBusinessLogicUIDelegate? = nil,
                               networkExecutor: TPPRequestExecutorMock = TPPRequestExecutorMock()) throws -> TPPSignInBusinessLogic {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: document, withExtension: "json"))
        return try businessLogic(documentData: try Data(contentsOf: url), named: document,
                                 uiDelegate: uiDelegate, networkExecutor: networkExecutor)
    }

    /// A library advertising a token method first and a basic method second,
    /// the shape of the test library in the report. The page shows the first
    /// method's fields and no chooser, because the default method is a token.
    private static let tokenFirstDocument = """
    {
      "id": "token-first",
      "title": "Token First Library",
      "links": [
        {"href": "https://example.com/patrons/me/", "type": "vnd.librarysimplified/user-profile+json",
         "rel": "http://librarysimplified.org/terms/rel/user-profile"}
      ],
      "authentication": [
        {"type": "http://thepalaceproject.org/authtype/basic-token", "description": "Library Barcode + Token",
         "labels": {"login": "Library Card", "password": "Password"},
         "links": [{"rel": "authenticate", "href": "https://example.com/patrons/me/token/"}]},
        {"type": "http://opds-spec.org/auth/basic", "description": "Millenium",
         "labels": {"login": "Library Card", "password": "Password"}}
      ]
    }
    """

    private func businessLogic(documentData: Data,
                               named document: String,
                               uiDelegate: TPPSignInOutBusinessLogicUIDelegate? = nil,
                               networkExecutor: TPPRequestExecutorMock = TPPRequestExecutorMock(),
                               appNetwork: SignInAppNetworkSpy = SignInAppNetworkSpy(),
                               isSelected: Bool = false,
                               userAccount: TPPUserAccount? = nil) throws -> TPPSignInBusinessLogic {
        let uuid = "urn:uuid:pp5390-\(document)-\(UUID().uuidString)"
        let metadata = OPDS2Publication.Metadata(id: uuid, title: "Deselected \(document)")
        let publication = OPDS2Publication(links: [], metadata: metadata, images: nil)
        let account = Account(publication: publication, imageCache: MockImageCache())
        account.authenticationDocument = try OPDS2AuthenticationDocument.fromData(documentData)
        if isSelected, let details = account.details {
            account._setState(.detailsLoaded(details))
        } else {
            account._setState(.detailsEvicted(.libraryDeselected(uuid: uuid)))
        }

        let provider = SingleDocumentAccountsProviderMock(account: account, userAccount: userAccount)
        return TPPSignInBusinessLogic(
            libraryAccountID: uuid,
            libraryAccountsProvider: provider,
            urlSettingsProvider: TPPURLSettingsProviderMock(),
            bookRegistry: TPPBookRegistryMock(),
            bookDownloadsCenter: TPPMyBooksDownloadsCenterMock(),
            userAccountProvider: TPPUserAccountMock.self,
            networkExecutor: networkExecutor,
            uiDelegate: uiDelegate,
            drmAuthorizer: nil,
            appNetwork: appNetwork
        )
    }

    // MARK: - Where the credentials are posted

    /// A sign-in started from a deselected library's Account page must post to
    /// THAT library's user-profile URL. The request used to come back nil,
    /// because the profile URL was read through the account state machine and
    /// only the selected library is driven to `.detailsLoaded`.
    func testMakeSignInRequest_WhenLibraryIsDeselected_TargetsThatLibrarysProfileURL() throws {
        deselectLibrary()
        businessLogic.selectedAuthentication = libraryAccountMock.barcodeAuthentication
        let expectedURL = try XCTUnwrap(libraryAccountMock.tppAccount.details?.userProfileUrl)

        let request = businessLogic.makeRequest(for: .signIn, context: "deselected library sign-in")

        XCTAssertEqual(request?.url?.absoluteString, expectedURL,
                       "Sign-in must post to the user-profile URL of the library the page is bound to.")
    }

    /// Sign-out from the same page has to reach the same library, or a patron
    /// who signs out of a deselected library is signed out only locally.
    func testMakeSignOutRequest_WhenLibraryIsDeselected_TargetsThatLibrarysProfileURL() throws {
        deselectLibrary()
        businessLogic.selectedAuthentication = libraryAccountMock.barcodeAuthentication
        let expectedURL = try XCTUnwrap(libraryAccountMock.tppAccount.details?.userProfileUrl)

        let request = businessLogic.makeRequest(for: .signOut, context: "deselected library sign-out")

        XCTAssertEqual(request?.url?.absoluteString, expectedURL,
                       "Sign-out must post to the user-profile URL of the library the page is bound to.")
    }

    /// The fallback is scoped to the eviction marker. While a fetch is in
    /// flight the request must still be refused, so a stale document cannot be
    /// used to post credentials mid-load.
    func testMakeSignInRequest_WhileDetailsAreLoading_IsRefused() {
        libraryAccountMock.tppAccount._setState(.detailsLoading)
        businessLogic.selectedAuthentication = libraryAccountMock.barcodeAuthentication

        XCTAssertNil(businessLogic.makeRequest(for: .signIn, context: "loading library sign-in"),
                     "A request must not be built from a document whose fetch is still in flight.")
    }

    // MARK: - Which auth method the tap uses

    /// `logIn()` drops the tap when no auth method is named: it parks on the
    /// readiness gate, which a deselected library never passes. Loading the
    /// page must name one.
    func testSelectPreferredAuthIfNeeded_WhenLibraryIsDeselected_NamesAnAuthMethod() {
        deselectLibrary()
        XCTAssertNil(businessLogic.selectedAuthentication, "Precondition: nothing selected yet")

        businessLogic.selectPreferredAuthIfNeeded()

        XCTAssertNotNil(businessLogic.selectedAuthentication,
                        "A deselected library's page must name an auth method, or the Sign in tap is dropped on the readiness gate.")
    }

    /// The preference order is unchanged: a browser-based method still wins
    /// over the basic-auth fields on a multi-auth library.
    func testSelectPreferredAuthIfNeeded_WhenLibraryIsDeselected_KeepsTheBrowserBasedPreference() {
        deselectLibrary()

        businessLogic.selectPreferredAuthIfNeeded()

        XCTAssertTrue(businessLogic.selectedAuthentication?.isSaml ?? false,
                      "SAML must still be preferred on a multi-auth library — the deselected path must not change which method is chosen.")
    }

    /// The libraries in the report advertise ONE method. Without this the sole
    /// method is never named on a deselected library and the Sign in tap is
    /// dropped — the multi-auth fixture above cannot see it, because a SAML
    /// method is named there whatever the count.
    func testSelectPreferredAuthIfNeeded_WhenASingleAuthLibraryIsDeselected_NamesItsOnlyMethod() throws {
        let logic = try businessLogic(forDocument: "acl_authentication_document")

        logic.selectPreferredAuthIfNeeded()

        XCTAssertEqual(logic.selectedAuthentication?.authType, .basic,
                       "A library advertising one basic method must have it named while deselected.")
    }

    /// An age gate is not a sign-in method. Naming it would put the age-check
    /// row on a deselected library's page, where the picker cannot be presented
    /// and the check answers `false` — which resets that library's downloads
    /// and registry.
    func testSelectPreferredAuthIfNeeded_WhenAnAgeGatedLibraryIsDeselected_NamesNothing() throws {
        let logic = try businessLogic(forDocument: "simplye_authentication_document")

        logic.selectPreferredAuthIfNeeded()

        XCTAssertNil(logic.selectedAuthentication,
                     "An age gate must not be named on a deselected library — the age check cannot be presented there and answering it discards the library's content.")
    }

    /// A page opened while signed in names no method: the stored definition
    /// answers instead. Sign-out removes that definition, so the page must
    /// still name one, or the next Sign in tap ends in "Login Failed".
    func testSignIn_AfterSignOutOnADeselectedLibrarysPage_PostsToThatLibrary() async throws {
        let uiDelegate = TPPSignInOutBusinessLogicUIDelegateMock()
        let executor = TPPRequestExecutorMock()
        let logic = try businessLogic(forDocument: "acl_authentication_document",
                                      uiDelegate: uiDelegate,
                                      networkExecutor: executor)
        let user = try XCTUnwrap(logic.userAccount as? TPPUserAccountMock)
        let soleMethod = try XCTUnwrap(logic.signInTargetDetails?.auths.first)
        let profileURL = try XCTUnwrap(logic.signInTargetDetails?.userProfileUrl.flatMap(URL.init(string:)))
        user.authDefinition = soleMethod
        user.credentials = .barcodeAndPin(barcode: "23333000000001", pin: "1234")
        logic.selectPreferredAuthIfNeeded()

        await logic.performLogOut()
        XCTAssertTrue(uiDelegate.didCallDidFinishDeauthorizing, "Precondition: the sign-out finished")
        XCTAssertNil(user.authDefinition, "Precondition: sign-out removed the stored definition")
        let requestsBeforeSignIn = executor.executedRequestURLs.filter { $0 == profileURL }.count

        await logic.logIn()
        await logic.readinessRetryTask?.value

        XCTAssertNotEqual(uiDelegate.validationErrorMessage, Strings.MyDownloadCenter.libraryLoadError,
                          "Signing back in on the same page must not report that the library could not be loaded.")
        XCTAssertEqual(executor.executedRequestURLs.filter { $0 == profileURL }.count, requestsBeforeSignIn + 1,
                       "The Sign in tap must post the credentials to that library's profile URL.")
    }

    /// A library whose default method is a token gets no chooser: the page
    /// shows its first method's fields. That method must be named too, or the
    /// Sign in tap ends in "Login Failed" while the library is not selected.
    func testSelectPreferredAuthIfNeeded_WhenADeselectedLibraryDefaultsToAToken_NamesItsFirstMethod() throws {
        let logic = try businessLogic(documentData: Data(Self.tokenFirstDocument.utf8), named: "token-first")

        logic.selectPreferredAuthIfNeeded()

        XCTAssertEqual(logic.selectedAuthentication?.authType, .token,
                       "The method whose fields the page shows must be the one the Sign in tap uses.")
    }

    /// Two credential methods with no token default get the method chooser, so
    /// nothing is named for the patron: they pick a method on the page.
    func testSelectPreferredAuthIfNeeded_WhenADeselectedLibraryOffersAChooser_NamesNothing() throws {
        let document = """
        {"id": "two-basic", "title": "Two Methods Library",
         "authentication": [
           {"type": "http://opds-spec.org/auth/basic", "description": "Library Barcode",
            "labels": {"login": "Barcode", "password": "PIN"}},
           {"type": "http://opds-spec.org/auth/basic", "description": "Staff Login",
            "labels": {"login": "Username", "password": "Password"}}]}
        """
        let logic = try businessLogic(documentData: Data(document.utf8), named: "two-basic")

        logic.selectPreferredAuthIfNeeded()

        XCTAssertNil(logic.selectedAuthentication,
                     "A library whose page offers a method chooser must leave the choice to the patron.")
    }

    /// The token default need not be the first method. The page then shows the
    /// first method's controls, so that is the method named.
    func testSelectPreferredAuthIfNeeded_WhenTheTokenDefaultIsNotFirst_NamesTheFirstMethod() throws {
        let document = """
        {"id": "clever-then-token", "title": "Clever Then Token Library",
         "authentication": [
           {"type": "http://librarysimplified.org/authtype/OAuth-with-intermediary", "description": "Clever",
            "links": [{"rel": "authenticate", "href": "https://example.com/oauth_authenticate?provider=Clever"}]},
           {"type": "http://thepalaceproject.org/authtype/basic-token", "description": "Library Barcode + Token",
            "links": [{"rel": "authenticate", "href": "https://example.com/patrons/me/token/"}]}]}
        """
        let logic = try businessLogic(documentData: Data(document.utf8), named: "clever-then-token")
        XCTAssertEqual(logic.signInTargetDetails?.defaultAuth?.authType, .token,
                       "Precondition: the default method is the token, which is second")

        logic.selectPreferredAuthIfNeeded()

        XCTAssertEqual(logic.selectedAuthentication?.authType, .oauthIntermediary,
                       "The named method must be the one whose controls the page shows: the first.")
    }

    /// The report's path: a token-first library, not the selected one, signed
    /// out and then signed in again on the same page.
    func testSignIn_AfterSignOutOnADeselectedTokenFirstLibrary_StartsTheSignIn() async throws {
        let uiDelegate = TPPSignInOutBusinessLogicUIDelegateMock()
        let appNetwork = SignInAppNetworkSpy()
        let logic = try businessLogic(documentData: Data(Self.tokenFirstDocument.utf8), named: "token-first",
                                      uiDelegate: uiDelegate, appNetwork: appNetwork)
        let user = try XCTUnwrap(logic.userAccount as? TPPUserAccountMock)
        user.authDefinition = try XCTUnwrap(logic.signInTargetDetails?.auths.first)
        user.credentials = .barcodeAndPin(barcode: "23333000000001", pin: "1234")
        logic.selectPreferredAuthIfNeeded()

        await logic.performLogOut()
        XCTAssertNil(user.authDefinition, "Precondition: sign-out removed the stored definition")

        await logic.logIn()
        await logic.readinessRetryTask?.value

        XCTAssertNotEqual(uiDelegate.validationErrorMessage, Strings.MyDownloadCenter.libraryLoadError,
                          "Signing back in must not report that the library could not be loaded.")
        XCTAssertTrue(uiDelegate.didCallWillSignIn, "The Sign in tap must start a sign-in.")
        XCTAssertEqual(appNetwork.tokenRequests.map(\.tokenURL.absoluteString), ["https://example.com/patrons/me/token/"],
                       "A token method must fetch its token from the URL its document names, not validate without one.")
    }

    /// Sign-out removes the stored definition before the identity-provider
    /// logout runs. On a library that is not the selected one nothing else
    /// names the method, so the circulation manager logout must still be sent
    /// for the method the patron was signed in with.
    func testSignOut_OnADeselectedOIDCLibrarysPageOpenedSignedIn_SendsTheOIDCLogout() async throws {
        let document = """
        {"id": "oidc-library", "title": "OIDC Library",
         "links": [{"href": "https://cm.example.com/LIB/patrons/me/", "type": "vnd.librarysimplified/user-profile+json",
                    "rel": "http://librarysimplified.org/terms/rel/user-profile"}],
         "authentication": [{"type": "http://palaceproject.io/authtype/OpenIDConnect", "description": "SSO",
           "links": [{"rel": "authenticate", "href": "https://cm.example.com/LIB/oidc/authenticate"},
                     {"rel": "logout", "href": "https://cm.example.com/LIB/oidc/logout"}]}]}
        """
        let uiDelegate = TPPSignInOutBusinessLogicUIDelegateMock()
        let executor = TPPRequestExecutorMock()
        let logic = try businessLogic(documentData: Data(document.utf8), named: "oidc",
                                      uiDelegate: uiDelegate, networkExecutor: executor)
        let user = try XCTUnwrap(logic.userAccount as? TPPUserAccountMock)
        user.authDefinition = try XCTUnwrap(logic.signInTargetDetails?.auths.first)
        user.setAuthToken("idp-token", barcode: nil, pin: nil, expirationDate: Date().addingTimeInterval(3600))
        logic.selectPreferredAuthIfNeeded()

        let finished = expectation(description: "sign-out finished")
        uiDelegate.didFinishDeauthorizingHandler = { finished.fulfill() }
        await logic.performLogOut()
        await fulfillment(of: [finished], timeout: 5)

        XCTAssertTrue(executor.executedRequestURLs.contains { $0.absoluteString == "https://cm.example.com/LIB/oidc/logout" },
                      "The circulation manager OIDC logout must be sent for the method the patron signed in with.")
    }

    /// On the selected library the stored-definition fallback answers with the
    /// first method once sign-out clears the stored one. The SAML logout must
    /// still be sent for the SAML method the patron signed in with.
    func testSignOut_OnTheSelectedLibraryWithSAMLSecond_SendsTheSAMLLogout() async throws {
        let document = """
        {"id": "basic-then-saml", "title": "Basic Then SAML Library",
         "links": [{"href": "https://cm.example.com/LIB/patrons/me/", "type": "vnd.librarysimplified/user-profile+json",
                    "rel": "http://librarysimplified.org/terms/rel/user-profile"}],
         "authentication": [
           {"type": "http://opds-spec.org/auth/basic", "description": "Library Barcode",
            "labels": {"login": "Barcode", "password": "PIN"}},
           {"type": "http://librarysimplified.org/authtype/SAML-2.0", "description": "SSO",
            "links": [{"rel": "authenticate", "href": "https://cm.example.com/LIB/saml_authenticate?provider=SAML"},
                      {"rel": "logout", "href": "https://cm.example.com/LIB/saml/logout?provider=SAML"}]}]}
        """
        let uiDelegate = TPPSignInOutBusinessLogicUIDelegateMock()
        let executor = TPPRequestExecutorMock()
        let user = FirstMethodFallbackUserAccountMock(libraryUUID: "urn:uuid:pp5805-basic-then-saml")
        let logic = try businessLogic(documentData: Data(document.utf8), named: "basic-then-saml",
                                      uiDelegate: uiDelegate, networkExecutor: executor,
                                      isSelected: true, userAccount: user)
        let auths = try XCTUnwrap(logic.signInTargetDetails?.auths)
        user.fallback = auths.first
        user.authDefinition = try XCTUnwrap(auths.first(where: { $0.isSaml }))
        user.setAuthToken("idp-token", barcode: nil, pin: nil, expirationDate: Date().addingTimeInterval(3600))
        XCTAssertTrue(logic.selectedAuthentication?.isSaml ?? false, "Precondition: signed in with SAML")

        let finished = expectation(description: "sign-out finished")
        uiDelegate.didFinishDeauthorizingHandler = { finished.fulfill() }
        await logic.performLogOut()
        await fulfillment(of: [finished], timeout: 5)

        XCTAssertTrue(executor.executedRequestURLs.contains { $0.absoluteString.hasPrefix("https://cm.example.com/LIB/saml/logout") },
                      "The circulation manager SAML logout must be sent for the method the patron signed in with.")
    }

    /// The definition stored at sign-in can be older than the library's
    /// current document. Sign-out must use the current document's version of
    /// the same method, so the logout goes to the URL the library names now.
    func testSignOut_WhenTheStoredMethodIsOlderThanTheDocument_UsesTheDocumentsLogout() async throws {
        func document(logout: String) -> String {
            """
            {"id": "oidc-library", "title": "OIDC Library",
             "links": [{"href": "https://cm.example.com/LIB/patrons/me/", "type": "vnd.librarysimplified/user-profile+json",
                        "rel": "http://librarysimplified.org/terms/rel/user-profile"}],
             "authentication": [
               {"type": "http://opds-spec.org/auth/basic", "description": "SSO",
                "labels": {"login": "Barcode", "password": "PIN"}},
               {"type": "http://palaceproject.io/authtype/OpenIDConnect", "description": "Staff",
                "links": [{"rel": "authenticate", "href": "https://cm.example.com/LIB/oidc/staff/authenticate"},
                          {"rel": "logout", "href": "https://cm.example.com/LIB/oidc/staff/logout"}]},
               {"type": "http://palaceproject.io/authtype/OpenIDConnect", "description": "SSO",
                "links": [{"rel": "authenticate", "href": "https://cm.example.com/LIB/oidc/authenticate"},
                          {"rel": "logout", "href": "\(logout)"}]}]}
            """
        }
        // A basic method shares the stored method's description and another
        // OIDC method shares its type, so only a match on both finds it.
        let stored = try XCTUnwrap(OPDS2AuthenticationDocument
            .fromData(Data(document(logout: "https://cm.example.com/LIB/oidc/old-logout").utf8))
            .authentication?.last)
        let uiDelegate = TPPSignInOutBusinessLogicUIDelegateMock()
        let executor = TPPRequestExecutorMock()
        let logic = try businessLogic(documentData: Data(document(logout: "https://cm.example.com/LIB/oidc/logout").utf8),
                                      named: "oidc-current", uiDelegate: uiDelegate, networkExecutor: executor)
        let user = try XCTUnwrap(logic.userAccount as? TPPUserAccountMock)
        user.authDefinition = AccountDetails.Authentication(auth: stored)
        user.setAuthToken("idp-token", barcode: nil, pin: nil, expirationDate: Date().addingTimeInterval(3600))

        let finished = expectation(description: "sign-out finished")
        uiDelegate.didFinishDeauthorizingHandler = { finished.fulfill() }
        await logic.performLogOut()
        await fulfillment(of: [finished], timeout: 5)

        let urls = executor.executedRequestURLs.map(\.absoluteString)
        XCTAssertTrue(urls.contains("https://cm.example.com/LIB/oidc/logout"),
                      "Sign-out must use the logout URL in the library's current document.")
        XCTAssertFalse(urls.contains("https://cm.example.com/LIB/oidc/old-logout"),
                       "Sign-out must not use the logout URL stored at sign-in when the document names another.")
        XCTAssertFalse(urls.contains("https://cm.example.com/LIB/oidc/staff/logout"),
                       "Sign-out must not log out of another method of the same type.")
    }

    /// A SAML method stored without a logout link can gain one in the current
    /// document. The logout needs the patron's token, so it must be captured
    /// for the method actually used.
    func testSignOut_WhenTheDocumentAddsASAMLLogout_SendsItWithTheToken() async throws {
        func document(withLogout: Bool) -> String {
            let logout = withLogout
                ? #",{"rel": "logout", "href": "https://cm.example.com/LIB/saml/logout?provider=SAML"}"#
                : ""
            return """
            {"id": "saml-library", "title": "SAML Library",
             "links": [{"href": "https://cm.example.com/LIB/patrons/me/", "type": "vnd.librarysimplified/user-profile+json",
                        "rel": "http://librarysimplified.org/terms/rel/user-profile"}],
             "authentication": [{"type": "http://librarysimplified.org/authtype/SAML-2.0", "description": "SSO",
               "links": [{"rel": "authenticate", "href": "https://cm.example.com/LIB/saml_authenticate?provider=SAML"}\(logout)]}]}
            """
        }
        let stored = try XCTUnwrap(OPDS2AuthenticationDocument
            .fromData(Data(document(withLogout: false).utf8)).authentication?.first)
        let uiDelegate = TPPSignInOutBusinessLogicUIDelegateMock()
        let executor = TPPRequestExecutorMock()
        let requests = LockIsolated<[URLRequest]>([])
        executor.onExecuteRequest = { request in requests.withValue { $0.append(request) } }
        let logic = try businessLogic(documentData: Data(document(withLogout: true).utf8),
                                      named: "saml-current", uiDelegate: uiDelegate, networkExecutor: executor)
        let user = try XCTUnwrap(logic.userAccount as? TPPUserAccountMock)
        user.authDefinition = AccountDetails.Authentication(auth: stored)
        user.setAuthToken("idp-token", barcode: nil, pin: nil, expirationDate: Date().addingTimeInterval(3600))

        let finished = expectation(description: "sign-out finished")
        uiDelegate.didFinishDeauthorizingHandler = { finished.fulfill() }
        await logic.performLogOut()
        await fulfillment(of: [finished], timeout: 5)

        let logout = requests.value.first { $0.url?.absoluteString.hasPrefix("https://cm.example.com/LIB/saml/logout") == true }
        XCTAssertEqual(logout?.value(forHTTPHeaderField: "Authorization"), "Bearer idp-token",
                       "The SAML logout the document now names must go out with the patron's token.")
    }

    /// Whatever the patron already chose wins over the preference.
    func testSelectPreferredAuthIfNeeded_WhenLibraryIsDeselected_DoesNotClobberAChoice() {
        deselectLibrary()
        businessLogic.selectedAuthentication = libraryAccountMock.barcodeAuthentication

        businessLogic.selectPreferredAuthIfNeeded()

        XCTAssertEqual(businessLogic.selectedAuthentication?.methodDescription,
                       libraryAccountMock.barcodeAuthentication.methodDescription,
                       "An auth method the patron picked must survive a later call.")
    }
}

/// Serves one account for every UUID, so a test can bind the business logic to
/// a library whose authentication document it chose.
private final class SingleDocumentAccountsProviderMock: NSObject, TPPLibraryAccountsProvider, @unchecked Sendable {
    func reportSignInProgress(_ progress: SignInProgress) {}
    private let account: Account
    private let fixedUserAccount: TPPUserAccount?

    init(account: Account, userAccount: TPPUserAccount? = nil) {
        self.account = account
        self.fixedUserAccount = userAccount
        super.init()
    }

    var tppAccountUUID: String { account.uuid }
    var currentAccountId: String? { account.uuid }
    var currentAccount: Account? { account }
    func account(_ uuid: String) -> Account? { account }
    func userAccount(for libraryUUID: String) -> TPPUserAccount {
        fixedUserAccount ?? TPPUserAccountMock.sharedAccount(libraryUUID: libraryUUID)
    }
    var currentUserAccount: TPPUserAccount { userAccount(for: account.uuid) }
}

/// A user account whose auth definition falls back to a library's first
/// method once the stored one is cleared, as `TPPUserAccount.authDefinition`
/// does for the selected library.
private final class FirstMethodFallbackUserAccountMock: TPPUserAccountMock, @unchecked Sendable {
    var fallback: AccountDetails.Authentication?

    override var authDefinition: AccountDetails.Authentication? {
        get { _authDefinition ?? fallback }
        set { _authDefinition = newValue }
    }
}
