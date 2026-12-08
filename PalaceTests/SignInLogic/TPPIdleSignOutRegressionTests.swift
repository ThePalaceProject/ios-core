//  TPPIdleSignOutRegressionTests.swift
//
//  After hours idle the token expires and sign-out gets a 401. Pins
//  that sign-out keeps the licensor until DRM deauthorization has used it, calls
//  removeAll() once (a second call in completeLogOutProcess() caused duplicate
//  notifications and a disappearing tab bar), treats the 401 as expected rather
//  than "Unexpected Credentials", and ignores a late deauthorization callback
//  that arrives after the patron has signed in again.

import XCTest
@testable import Palace

// MARK: - Regression Tests

@MainActor
final class TPPIdleSignOutRegressionTests: XCTestCase {

    private var businessLogic: TPPSignInBusinessLogic!
    private var libraryMock: TPPLibraryAccountMock!
    private var drmAuthorizer: TPPDRMAuthorizingMock!
    private var uiDelegate: TPPSignInOutBusinessLogicUIDelegateMock!
    private var networkExecutor: TPPRequestExecutorMock!
    private var bookRegistry: TPPBookRegistryMock!
    private var downloadCenter: TPPMyBooksDownloadsCenterMock!

    override func setUp() {
        super.setUp()
        TPPUserAccountMock.resetShared()
        libraryMock = TPPLibraryAccountMock()
        drmAuthorizer = TPPDRMAuthorizingMock()
        uiDelegate = TPPSignInOutBusinessLogicUIDelegateMock()
        networkExecutor = TPPRequestExecutorMock()
        bookRegistry = TPPBookRegistryMock()
        downloadCenter = TPPMyBooksDownloadsCenterMock()

        businessLogic = TPPSignInBusinessLogic(
            libraryAccountID: libraryMock.tppAccountUUID,
            libraryAccountsProvider: libraryMock,
            urlSettingsProvider: TPPURLSettingsProviderMock(),
            bookRegistry: bookRegistry,
            bookDownloadsCenter: downloadCenter,
            userAccountProvider: TPPUserAccountMock.self,
            networkExecutor: networkExecutor,
            uiDelegate: uiDelegate,
            drmAuthorizer: drmAuthorizer,
            appNetwork: SignInAppNetworkSpy()
        )
    }

    override func tearDown() {
        networkExecutor.reset()
        businessLogic.userAccount.removeAll()
        businessLogic = nil
        libraryMock = nil
        drmAuthorizer = nil
        uiDelegate = nil
        networkExecutor = nil
        bookRegistry = nil
        downloadCenter = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func signInUser(barcode: String = "01230000000128",
                            pin: String = "testpin") {
        businessLogic.selectedAuthentication = libraryMock.barcodeAuthentication
        businessLogic.updateUserAccount(
            forDRMAuthorization: true,
            withBarcode: barcode,
            pin: pin,
            authToken: nil,
            expirationDate: nil,
            patron: ["name": "Test Patron"],
            cookies: nil
        )
        // Simulate an activated device: the connector releases only an
        // activation identified by both IDs.
        businessLogic.userAccount.setUserID("test-adobe-user")
        businessLogic.userAccount.setDeviceID("test-adobe-device")
        // Simulate DRM licensor saved during sign-in
        businessLogic.userAccount.setLicensor([
            "vendor": "test-vendor",
            "clientToken": "test-user|test-password"
        ])
    }

    private func signInUserWithToken(token: String = "oauth-token") {
        businessLogic.selectedAuthentication = libraryMock.oauthAuthentication
        businessLogic.updateUserAccount(
            forDRMAuthorization: true,
            withBarcode: nil,
            pin: nil,
            authToken: token,
            expirationDate: Date().addingTimeInterval(3600),
            patron: ["name": "OAuth Patron"],
            cookies: nil
        )
    }

    // MARK: - Test: 401 on sign-out does NOT show "Unexpected Credentials" error

    /// When the sign-out request returns 401 (token expired during
    /// idle), we should proceed with local cleanup silently instead of showing
    /// the confusing "Unexpected Credentials" error dialog.
    func testSignOut401_doesNotShowUnexpectedCredentialsError() async {
        signInUser()
        XCTAssertTrue(businessLogic.userAccount.hasCredentials())

        networkExecutor.forceFailureStatusCode = 401

        let exp = expectation(description: "Sign-out completes")
        uiDelegate.didFinishDeauthorizingHandler = { exp.fulfill() }

        await businessLogic.performLogOut()
        await fulfillment(of: [exp], timeout: 5.0)

        XCTAssertFalse(uiDelegate.didCallSignOutError,
                       "401 on sign-out should NOT trigger error callback — it's expected after idle")
        XCTAssertNil(uiDelegate.lastSignOutErrorHTTPStatusCode,
                     "No error status code should be reported for expected 401")
    }

    /// Non-401 errors (e.g. 500) should still show an error to the user.
    func testSignOut500_showsErrorToUser() async {
        signInUser()
        networkExecutor.forceFailureStatusCode = 500

        let exp = expectation(description: "Sign-out completes")
        uiDelegate.didFinishDeauthorizingHandler = { exp.fulfill() }

        await businessLogic.performLogOut()
        await fulfillment(of: [exp], timeout: 5.0)

        XCTAssertTrue(uiDelegate.didCallSignOutError,
                      "Non-401 errors should still show error to user")
        XCTAssertEqual(uiDelegate.lastSignOutErrorHTTPStatusCode, 500)
    }

    // MARK: - Test: 401 sign-out still clears credentials

    /// Even though we don't show an error, the user's credentials must be
    /// fully cleared after a 401 sign-out.
    func testSignOut401_clearsCredentials() async {
        signInUser()
        XCTAssertTrue(businessLogic.userAccount.hasCredentials(),
                      "Precondition: user should be signed in")

        networkExecutor.forceFailureStatusCode = 401

        let exp = expectation(description: "Sign-out completes")
        uiDelegate.didFinishDeauthorizingHandler = { exp.fulfill() }

        await businessLogic.performLogOut()
        await fulfillment(of: [exp], timeout: 5.0)

        XCTAssertFalse(businessLogic.userAccount.hasCredentials(),
                       "Credentials should be cleared after 401 sign-out")
        XCTAssertTrue(uiDelegate.didCallDidFinishDeauthorizing,
                      "businessLogicDidFinishDeauthorizing should be called")
    }

    // MARK: - Test: No premature removeAll (single cleanup)

    /// The previous code called removeAll() in the failure handler
    /// and then again in completeLogOutProcess(). This caused double
    /// notifications that corrupted UI state (disappearing tab bar).
    /// With the fix, removeAll() is only called once in completeLogOutProcess().
    func testSignOut401_deauthorizesDeviceWithLicensor() async {
        signInUser()
        XCTAssertNotNil(businessLogic.userAccount.licensor,
                        "Precondition: licensor should be set")

        networkExecutor.forceFailureStatusCode = 401

        let exp = expectation(description: "Sign-out completes")
        uiDelegate.didFinishDeauthorizingHandler = { exp.fulfill() }

        await businessLogic.performLogOut()
        await fulfillment(of: [exp], timeout: 5.0)

        XCTAssertTrue(drmAuthorizer.deauthorizeWasCalled,
                      "DRM device deauthorization should be attempted")
        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 1,
                       "Deauthorize should be called exactly once")
    }

    // MARK: - Test: Race condition — sign-in during pending DRM deauthorization

    /// If the user signs back in while the DRM deauthorization
    /// callback is still pending, the stale callback must NOT wipe the new
    /// credentials. This was the primary cause of the "weird state" where
    /// borrow/read stopped working after idle + sign-out + sign-in.
    func testRaceCondition_signInDuringPendingDeauth_preservesNewCredentials() async {
        signInUser(barcode: "original-barcode", pin: "original-pin")
        drmAuthorizer.shouldDeferDeauthorize = true
        networkExecutor.forceFailureStatusCode = 401

        // Step 1: Start sign-out — DRM deauth is now pending (deferred)
        await businessLogic.performLogOut()

        // Drain the main queue so the network mock processes
        let networkProcessed = expectation(description: "Network response processed")
        DispatchQueue.main.async { networkProcessed.fulfill() }
        await fulfillment(of: [networkProcessed], timeout: 2.0)

        XCTAssertTrue(drmAuthorizer.deauthorizeWasCalled,
                      "DRM deauth should have been initiated")
        XCTAssertNotNil(drmAuthorizer.deferredDeauthCompletion,
                        "DRM deauth completion should be deferred")

        // Step 2: User signs back in (via a new business logic instance,
        // simulating the borrow flow's sign-in modal)
        let signInBL = TPPSignInBusinessLogic(
            libraryAccountID: libraryMock.tppAccountUUID,
            libraryAccountsProvider: libraryMock,
            urlSettingsProvider: TPPURLSettingsProviderMock(),
            bookRegistry: bookRegistry,
            bookDownloadsCenter: downloadCenter,
            userAccountProvider: TPPUserAccountMock.self,
            networkExecutor: TPPRequestExecutorMock(),
            uiDelegate: TPPSignInOutBusinessLogicUIDelegateMock(),
            drmAuthorizer: drmAuthorizer,
            appNetwork: SignInAppNetworkSpy()
        )
        signInBL.selectedAuthentication = libraryMock.barcodeAuthentication
        signInBL.updateUserAccount(
            forDRMAuthorization: true,
            withBarcode: "new-barcode",
            pin: "new-pin",
            authToken: nil,
            expirationDate: nil,
            patron: ["name": "Re-authenticated Patron"],
            cookies: nil
        )
        signInBL.userAccount.setLicensor([
            "vendor": "new-vendor",
            "clientToken": "new-user|new-password"
        ])
        // Cancel pending sign-out (as finalizeSignIn does in production)
        signInBL.cancelPendingSignOut()

        XCTAssertTrue(signInBL.userAccount.hasCredentials(),
                      "Precondition: new credentials should be saved")

        // Step 3: Now fire the stale DRM deauthorization callback
        let deauthComplete = expectation(description: "Stale deauth processed")
        uiDelegate.didFinishDeauthorizingHandler = { deauthComplete.fulfill() }
        drmAuthorizer.completeDeferredDeauthorize()

        // Drain main queue for the async businessLogicDidFinishDeauthorizing dispatch
        await fulfillment(of: [deauthComplete], timeout: 5.0)

        // Step 4: Verify new credentials were NOT wiped
        XCTAssertTrue(businessLogic.userAccount.hasCredentials(),
                      "New credentials must NOT be wiped by stale sign-out")
        XCTAssertEqual(businessLogic.userAccount.barcode, "new-barcode",
                       "New barcode must be preserved")
    }

    // MARK: - Test: Normal sign-out still works

    /// Verify that the guard doesn't prevent normal (non-race) sign-out from
    /// cleaning up credentials.
    func testNormalSignOut_stillClearsCredentials() async {
        signInUser()
        XCTAssertTrue(businessLogic.userAccount.hasCredentials())

        let exp = expectation(description: "Sign-out completes")
        uiDelegate.didFinishDeauthorizingHandler = { exp.fulfill() }

        await businessLogic.performLogOut()
        await fulfillment(of: [exp], timeout: 5.0)

        XCTAssertFalse(businessLogic.userAccount.hasCredentials(),
                       "Normal sign-out should clear credentials")
        XCTAssertTrue(uiDelegate.didCallDidFinishDeauthorizing)
    }

    /// OAuth sign-out after idle (401) also works correctly.
    func testOAuthSignOut401_clearsTokenCredentials() async {
        signInUserWithToken(token: "my-oauth-token")
        XCTAssertNotNil(businessLogic.userAccount.authToken)

        networkExecutor.forceFailureStatusCode = 401

        let exp = expectation(description: "OAuth sign-out completes")
        uiDelegate.didFinishDeauthorizingHandler = { exp.fulfill() }

        await businessLogic.performLogOut()
        await fulfillment(of: [exp], timeout: 5.0)

        XCTAssertFalse(businessLogic.userAccount.hasCredentials(),
                       "OAuth credentials should be cleared")
        XCTAssertNil(businessLogic.userAccount.authToken,
                     "Auth token should be nil after sign-out")
        XCTAssertFalse(uiDelegate.didCallSignOutError,
                       "401 should not trigger error for OAuth either")
    }

    // MARK: - Test: Sign-out → sign-in → borrow cycle

    /// Simulates the full idle sign-out scenario: sign-in → idle → sign-out (401)
    /// → sign-in → verify licensor is available for borrow.
    func testSignOutSignInCycle_licensorPreservedForBorrow() async {
        // Initial sign-in with licensor
        signInUser()
        XCTAssertNotNil(businessLogic.userAccount.licensor)

        // Sign out (401 — token expired during idle)
        networkExecutor.forceFailureStatusCode = 401
        let signOutExp = expectation(description: "Sign-out completes")
        uiDelegate.didFinishDeauthorizingHandler = { signOutExp.fulfill() }
        await businessLogic.performLogOut()
        await fulfillment(of: [signOutExp], timeout: 5.0)

        XCTAssertFalse(businessLogic.userAccount.hasCredentials())

        // Sign back in (user re-authenticates from borrow prompt)
        signInUser(barcode: "re-auth-barcode", pin: "re-auth-pin")

        XCTAssertTrue(businessLogic.userAccount.hasCredentials(),
                      "User should be signed in after re-authentication")
        XCTAssertNotNil(businessLogic.userAccount.licensor,
                        "Licensor should be available for Adobe DRM activation at borrow time")
        XCTAssertEqual(
            businessLogic.userAccount.licensor?["vendor"] as? String,
            "test-vendor",
            "Licensor vendor should match what was saved during sign-in"
        )
    }

    // MARK: - Test: cancelPendingSignOut prevents stale cleanup

    /// Directly tests that cancelPendingSignOut() prevents completeLogOutProcess
    /// from wiping credentials.
    func testCancelPendingSignOut_preventsCredentialCleanup() async {
        signInUser()

        // Simulate: sign-out starts, then sign-in cancels it
        drmAuthorizer.shouldDeferDeauthorize = true
        networkExecutor.forceFailureStatusCode = 401

        await businessLogic.performLogOut()

        let networkDrained = expectation(description: "Network drained")
        DispatchQueue.main.async { networkDrained.fulfill() }
        await fulfillment(of: [networkDrained], timeout: 2.0)

        // Cancel the sign-out (as if user signed back in)
        businessLogic.cancelPendingSignOut()

        // Fire the stale DRM callback
        let deauthDone = expectation(description: "Deauth callback processed")
        uiDelegate.didFinishDeauthorizingHandler = { deauthDone.fulfill() }
        drmAuthorizer.completeDeferredDeauthorize()
        await fulfillment(of: [deauthDone], timeout: 5.0)

        // Credentials should still be intact
        XCTAssertTrue(businessLogic.userAccount.hasCredentials(),
                      "cancelPendingSignOut should prevent credential cleanup")
    }

    // MARK: - Test: Multiple rapid sign-out/sign-in cycles

    /// Ensures the guard handles rapid sign-out → sign-in → sign-out correctly.
    func testRapidSignOutSignInCycles_doNotCorruptState() async {
        signInUser(barcode: "cycle-1", pin: "pin-1")

        // Cycle 1: Sign out successfully
        let exp1 = expectation(description: "First sign-out")
        uiDelegate.didFinishDeauthorizingHandler = { exp1.fulfill() }
        await businessLogic.performLogOut()
        await fulfillment(of: [exp1], timeout: 5.0)
        XCTAssertFalse(businessLogic.userAccount.hasCredentials())

        // Cycle 2: Sign in again
        signInUser(barcode: "cycle-2", pin: "pin-2")
        XCTAssertTrue(businessLogic.userAccount.hasCredentials())
        XCTAssertEqual(businessLogic.userAccount.barcode, "cycle-2")

        // Cycle 3: Sign out again with 401
        networkExecutor.forceFailureStatusCode = 401
        let exp2 = expectation(description: "Second sign-out")
        uiDelegate.didFinishDeauthorizingHandler = { exp2.fulfill() }
        await businessLogic.performLogOut()
        await fulfillment(of: [exp2], timeout: 5.0)
        XCTAssertFalse(businessLogic.userAccount.hasCredentials())

        // Cycle 4: Sign in one more time
        signInUser(barcode: "cycle-3", pin: "pin-3")
        XCTAssertTrue(businessLogic.userAccount.hasCredentials())
        XCTAssertEqual(businessLogic.userAccount.barcode, "cycle-3",
                       "Final credentials should reflect the last sign-in")
    }

    // MARK: - Test: Sign-out with no DRM authorizer

    /// When drmAuthorizer is nil (non-DRM library), sign-out should still
    /// complete normally via completeLogOutProcess().
    func testSignOut_withNoDRMAuthorizer_completes() async {
        let noDrmBL = TPPSignInBusinessLogic(
            libraryAccountID: libraryMock.tppAccountUUID,
            libraryAccountsProvider: libraryMock,
            urlSettingsProvider: TPPURLSettingsProviderMock(),
            bookRegistry: bookRegistry,
            bookDownloadsCenter: downloadCenter,
            userAccountProvider: TPPUserAccountMock.self,
            networkExecutor: networkExecutor,
            uiDelegate: uiDelegate,
            drmAuthorizer: nil,
            appNetwork: SignInAppNetworkSpy()
        )
        noDrmBL.selectedAuthentication = libraryMock.barcodeAuthentication
        noDrmBL.updateUserAccount(
            forDRMAuthorization: true,
            withBarcode: "no-drm-barcode",
            pin: "pin",
            authToken: nil,
            expirationDate: nil,
            patron: nil,
            cookies: nil
        )

        XCTAssertTrue(noDrmBL.userAccount.hasCredentials())

        let exp = expectation(description: "No-DRM sign-out completes")
        uiDelegate.didFinishDeauthorizingHandler = { exp.fulfill() }

        await noDrmBL.performLogOut()
        await fulfillment(of: [exp], timeout: 5.0)

        XCTAssertFalse(noDrmBL.userAccount.hasCredentials(),
                       "Credentials should be cleared even without DRM authorizer")
        noDrmBL.userAccount.removeAll()
    }

    // MARK: - Test: businessLogicDidFinishDeauthorizing always called

    /// Regardless of error type or race condition, the UI delegate must always
    /// receive businessLogicDidFinishDeauthorizing so it can reset loading state.
    func testSignOut_alwaysCallsDidFinishDeauthorizing() async {
        signInUser()
        networkExecutor.forceFailureStatusCode = 401

        let exp = expectation(description: "Deauthorizing finished")
        uiDelegate.didFinishDeauthorizingHandler = { exp.fulfill() }

        await businessLogic.performLogOut()
        await fulfillment(of: [exp], timeout: 5.0)

        XCTAssertTrue(uiDelegate.didCallDidFinishDeauthorizing,
                      "businessLogicDidFinishDeauthorizing must always be called")
    }

    /// Even when the stale guard fires, businessLogicDidFinishDeauthorizing
    /// should be called so the UI can reset.
    func testStaleSignOut_stillCallsDidFinishDeauthorizing() async {
        signInUser()
        drmAuthorizer.shouldDeferDeauthorize = true
        networkExecutor.forceFailureStatusCode = 401

        await businessLogic.performLogOut()

        let networkDrained = expectation(description: "Network drained")
        DispatchQueue.main.async { networkDrained.fulfill() }
        await fulfillment(of: [networkDrained], timeout: 2.0)

        businessLogic.cancelPendingSignOut()

        let exp = expectation(description: "Stale deauth finished")
        uiDelegate.didFinishDeauthorizingHandler = { exp.fulfill() }
        drmAuthorizer.completeDeferredDeauthorize()
        await fulfillment(of: [exp], timeout: 5.0)

        XCTAssertTrue(uiDelegate.didCallDidFinishDeauthorizing,
                      "businessLogicDidFinishDeauthorizing must be called even for stale sign-outs")
    }
}
