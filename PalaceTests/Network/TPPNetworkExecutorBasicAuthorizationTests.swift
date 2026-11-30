//
//  TPPNetworkExecutorBasicAuthorizationTests.swift
//  PalaceTests
//
//  PP-5639. A barcode-and-PIN library's card is sent up front, and only to
//  that library's own hosts, because a Basic challenge from any other host
//  is no longer answered.
//

import XCTest
import PalaceAuth
@testable import Palace

final class TPPNetworkExecutorBasicAuthorizationTests: XCTestCase {

    private var library: TPPLibraryAccountMock!
    private var executor: TPPNetworkExecutor!
    private var account: TPPUserAccountMock!
    private var libraryHost = ""

    override func setUpWithError() throws {
        try super.setUpWithError()
        library = TPPLibraryAccountMock()
        account = TPPUserAccountMock()
        let resolved: TPPUserAccountMock = account
        library.userAccountResolver = { _ in resolved }
        executor = TPPNetworkExecutor(cachingStrategy: .ephemeral, accountsManager: library, delegateQueue: nil)
        libraryHost = try XCTUnwrap(EgressHostClassifier.libraryServiceHosts(of: library.tppAccount).sorted().first)
    }

    override func tearDown() {
        executor = nil
        account = nil
        library = nil
        super.tearDown()
    }

    func testRequest_BasicLibrary_OwnHost_CarriesBasicCredentials() {
        signInWithCard(barcode: "23456789012345", pin: "1234")

        let request = executor.request(for: libraryURL("loans"), accountId: library.tppAccountUUID)

        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), Self.basic("23456789012345", "1234"))
    }

    /// The selected library is used when the caller names none.
    func testRequest_BasicLibrary_NoAccountId_UsesTheSelectedLibrary() {
        signInWithCard(barcode: "23456789012345", pin: "1234")

        let request = executor.request(for: libraryURL("loans"))

        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), Self.basic("23456789012345", "1234"))
    }

    func testRequest_BasicLibrary_ThirdPartyHost_CarriesNoAuthorization() {
        signInWithCard(barcode: "23456789012345", pin: "1234")

        let request = executor.request(for: URL(string: "https://cdn.vendor.test/book.epub")!,
                                       accountId: library.tppAccountUUID)

        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    /// Only the named library's hosts count: the selected library's host is
    /// another library's server for a request built for "another-library".
    func testRequest_BasicLibrary_HostOfADifferentLibrary_CarriesNoAuthorization() {
        signInWithCard(barcode: "23456789012345", pin: "1234")

        let request = executor.request(for: libraryURL("loans"), accountId: "another-library")

        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testRequest_BasicLibrary_WithoutTokenUse_CarriesNoAuthorization() {
        signInWithCard(barcode: "23456789012345", pin: "1234")

        let request = executor.request(for: libraryURL("catalog"), useTokenIfAvailable: false,
                                       accountId: library.tppAccountUUID)

        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testRequest_BasicLibrary_WithoutBarcode_CarriesNoAuthorization() {
        account._authDefinition = library.barcodeAuthentication
        account._credentials = .barcodeAndPin(barcode: "", pin: "1234")

        let request = executor.request(for: libraryURL("loans"), accountId: library.tppAccountUUID)

        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    /// A token library keeps its bearer and never sends the card.
    func testRequest_TokenLibrary_OwnHost_CarriesBearerNotBasic() {
        account._authDefinition = library.oauthAuthentication
        account._credentials = .token(authToken: "library-token", barcode: "23456789012345", pin: "1234",
                                      expirationDate: Date().addingTimeInterval(3600))

        let request = executor.request(for: libraryURL("loans"), accountId: library.tppAccountUUID)

        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer library-token")
    }

    /// A library that signs in another way and holds a card gets no Basic.
    func testRequest_NonBasicLibraryWithCardAndNoToken_CarriesNoAuthorization() {
        account._authDefinition = library.samlAuthentication
        account._credentials = .barcodeAndPin(barcode: "23456789012345", pin: "1234")

        let request = executor.request(for: libraryURL("loans"), accountId: library.tppAccountUUID)

        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    /// The card never travels in clear text, even to the library's own host.
    func testRequest_BasicLibrary_PlainHTTPOwnHost_CarriesNoAuthorization() {
        signInWithCard(barcode: "23456789012345", pin: "1234")

        let request = executor.request(for: URL(string: "http://\(libraryHost)/loans")!,
                                       accountId: library.tppAccountUUID)

        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    /// A PIN-less library stores an empty PIN; the card is sent as
    /// `barcode:`, as sign-in sends it.
    func testRequest_BasicLibrary_EmptyPIN_SendsBarcodeWithEmptyPassword() {
        account._authDefinition = library.barcodeAuthentication
        account._credentials = .barcodeAndPin(barcode: "23456789012345", pin: "")

        let request = executor.request(for: libraryURL("loans"), accountId: library.tppAccountUUID)

        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), Self.basic("23456789012345", ""))
    }

    /// A basic library that also holds a token sends the token, not the card.
    func testRequest_BasicLibraryWithToken_CarriesBearerNotBasic() {
        account._authDefinition = library.barcodeAuthentication
        account._credentials = .token(authToken: "basic-library-token", barcode: "23456789012345", pin: "1234",
                                      expirationDate: Date().addingTimeInterval(3600))

        let request = executor.request(for: libraryURL("loans"), accountId: library.tppAccountUUID)

        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer basic-library-token")
    }

    // MARK: - Helpers

    private func signInWithCard(barcode: String, pin: String) {
        account._authDefinition = library.barcodeAuthentication
        account._credentials = .barcodeAndPin(barcode: barcode, pin: pin)
        account.markLoggedIn()
    }

    private func libraryURL(_ path: String) -> URL {
        URL(string: "https://\(libraryHost)/\(path)")!
    }

    private static func basic(_ user: String, _ password: String) -> String {
        "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
    }
}
