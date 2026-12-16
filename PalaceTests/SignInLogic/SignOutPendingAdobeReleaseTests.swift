//  SignOutPendingAdobeReleaseTests.swift
//
//  Sign-out records an Adobe activation it could not release (Adobe error,
//  offline, no licensor, timeout) and records nothing after a release; the
//  next sign-in to the same library releases the recorded activation.

import XCTest
@testable import Palace
import PalaceBookModel
import PalaceLogging
import os

@MainActor
final class SignOutPendingAdobeReleaseTests: XCTestCase {

    private var businessLogic: TPPSignInBusinessLogic!
    private var libraryAccountMock: TPPLibraryAccountMock!
    private var uiDelegate: TPPSignInOutBusinessLogicUIDelegateMock!
    private var networkExecutor: TPPRequestExecutorMock!
    private var drmAuthorizer: TPPDRMAuthorizingMock!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var ledger: AdobePendingReleaseLedger!

    private let adobeUserID = "adobe-user-fixed"
    private let adobeDeviceID = "adobe-device-fixed"

    override func setUpWithError() throws {
        try super.setUpWithError()
        TPPUserAccountMock.resetShared()
        libraryAccountMock = TPPLibraryAccountMock()
        uiDelegate = TPPSignInOutBusinessLogicUIDelegateMock()
        networkExecutor = TPPRequestExecutorMock()
        drmAuthorizer = TPPDRMAuthorizingMock()
        suiteName = "SignOutPendingAdobeReleaseTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        ledger = AdobePendingReleaseLedger(defaults: defaults)
        businessLogic = TPPSignInBusinessLogic(
            libraryAccountID: libraryAccountMock.tppAccountUUID,
            libraryAccountsProvider: libraryAccountMock,
            urlSettingsProvider: TPPURLSettingsProviderMock(),
            bookRegistry: TPPBookRegistryMock(),
            bookDownloadsCenter: TPPMyBooksDownloadsCenterMock(),
            userAccountProvider: TPPUserAccountMock.self,
            networkExecutor: networkExecutor,
            uiDelegate: uiDelegate,
            drmAuthorizer: drmAuthorizer,
            appNetwork: SignInAppNetworkSpy()
        )
        businessLogic.adobePendingReleases = ledger
    }

    override func tearDownWithError() throws {
        networkExecutor.reset()
        drmAuthorizer?.reset()
        businessLogic.userAccount.removeAll()
        defaults.removePersistentDomain(forName: suiteName)
        businessLogic = nil
        libraryAccountMock = nil
        uiDelegate = nil
        networkExecutor = nil
        drmAuthorizer = nil
        ledger = nil
        defaults = nil
        try super.tearDownWithError()
    }

    private var library: String { libraryAccountMock.tppAccountUUID }

    private var expectedRecord: [AdobePendingRelease] {
        [AdobePendingRelease(libraryUUID: library, userID: adobeUserID,
                             deviceID: adobeDeviceID, failedRetries: 0)]
    }

    /// A signed-in basic-auth patron whose device was activated.
    private func seedSignedInWithActivation(licensor: [String: Any]? = ["vendor": "NYPL",
                                                                        "clientToken": "Token|user|password"],
                                            activated: Bool = true) {
        businessLogic.selectedAuthentication = libraryAccountMock.barcodeAuthentication
        businessLogic.updateUserAccount(forDRMAuthorization: true, withBarcode: "1234567890", pin: "0000",
                                        authToken: nil, expirationDate: nil, patron: nil, cookies: nil)
        let account = businessLogic.userAccount as! TPPUserAccountMock
        if activated {
            account.setUserID(adobeUserID)
            account.setDeviceID(adobeDeviceID)
        }
        if let licensor { account.setLicensor(licensor) }
    }

    /// The end of sign-out is a main-actor task; yielding lets it run without
    /// a wall-clock deadline.
    private func awaitSignOutFinished() async {
        for _ in 0..<10_000 where !uiDelegate.didCallDidFinishDeauthorizing {
            await Task.yield()
        }
        XCTAssertTrue(uiDelegate.didCallDidFinishDeauthorizing, "sign-out did not finish")
    }

    // MARK: - Sign-out

    func testSignOut_ReleaseSucceeds_RecordsNothing() async {
        seedSignedInWithActivation()

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 1)
        XCTAssertEqual(ledger.records, [])
    }

    /// A released activation writes one info line to the app's log file that names
    /// the library, so a tester's exported log proves the release per library.
    /// The line carries no Adobe or patron identifier.
    func testSignOut_ReleaseSucceeds_LogsOneLineNamingTheLibrary() async {
        let spy = SignOutLogLineSpy()
        let original = Log.persistentSink
        Log.persistentSink = spy
        defer { Log.persistentSink = original }
        seedSignedInWithActivation()

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        let lines = await spy.lines(startingWith: "Adobe activation released at sign-out")
        XCTAssertEqual(lines.map(\.message),
                       ["Adobe activation released at sign-out for library \"\(libraryAccountMock.tppAccount.name)\""])
        XCTAssertEqual(lines.first?.level, .info, "a success is an info line, kept in the app's log file")
        for identifier in [adobeUserID, adobeDeviceID, "1234567890", library] {
            XCTAssertFalse(lines.contains { $0.message.contains(identifier) }, "\(identifier) is in the line")
        }
    }

    func testSignOut_ReleaseFails_LogsNoReleasedLine() async {
        let spy = SignOutLogLineSpy()
        let original = Log.persistentSink
        Log.persistentSink = spy
        defer { Log.persistentSink = original }
        seedSignedInWithActivation()
        drmAuthorizer.deauthorizeResult = (false, NSError(domain: "AdobeDRM", code: 1))

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        let failure = await spy.lines(startingWith: "Adobe did not confirm the activation release at sign-out")
        XCTAssertEqual(failure.count, 1, "the failure line is written, so the spy saw this sign-out")
        let released = await spy.lines(startingWith: "Adobe activation released at sign-out")
        XCTAssertEqual(released.count, 0)
    }

    func testSignOut_AdobeUnreachable_RecordsTheActivationAndStillSignsOut() async {
        seedSignedInWithActivation()
        drmAuthorizer.deauthorizeResult = (false, NSError(domain: NSURLErrorDomain,
                                                          code: NSURLErrorNotConnectedToInternet))

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(ledger.records, expectedRecord)
        XCTAssertNil(businessLogic.userAccount.userID, "sign-out still removes the account's identifiers")
        XCTAssertFalse(businessLogic.userAccount.hasCredentials())
    }

    /// The connector's "not activated" answer also comes when RMSDK cannot read
    /// its list, for example while the phone is locked.
    func testSignOut_ActivationIsNotListed_RecordsTheActivation() async {
        seedSignedInWithActivation()
        drmAuthorizer.deauthorizeResult = (false, NSError(domain: "org.nypl.labs.ADEPTErrorDomain", code: 3))

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(ledger.records, expectedRecord)
    }

    /// Offline, the patron is signed out on the device and the release waits
    /// for the next sign-in, so the sign-out is not reported as failed.
    func testSignOut_Offline_ShowsNoFailureAndRecordsTheActivation() async {
        seedSignedInWithActivation()
        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        networkExecutor.forceTransportError = offline
        drmAuthorizer.deauthorizeResult = (false, offline)

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(uiDelegate.signOutErrorCallCount, 0)
        XCTAssertFalse(businessLogic.userAccount.hasCredentials())
        XCTAssertEqual(ledger.records, expectedRecord)
    }

    /// An unreachable or slow library server is a connection error too: the
    /// sign-out completes on the device, so no failure is shown.
    func testSignOut_LibraryTimesOut_ShowsNoFailure() async {
        seedSignedInWithActivation()
        networkExecutor.forceTransportError = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(uiDelegate.signOutErrorCallCount, 0)
        XCTAssertFalse(businessLogic.userAccount.hasCredentials())
    }

    /// A transport failure that is not a lost connection is still reported.
    func testSignOut_NonConnectivityTransportError_StillShowsTheFailure() async {
        seedSignedInWithActivation()
        networkExecutor.forceTransportError = NSError(domain: NSURLErrorDomain,
                                                      code: NSURLErrorBadServerResponse)

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(uiDelegate.signOutErrorCallCount, 1)
        XCTAssertFalse(businessLogic.userAccount.hasCredentials())
    }

    func testSignOut_UnparseableClientToken_RecordsTheActivation() async {
        seedSignedInWithActivation(licensor: ["vendor": "NYPL", "clientToken": "no-separator"])
        // A 401 keeps the stored licensor; a profile answer would replace it.
        networkExecutor.forceFailureStatusCode = 401
        // ADEPT reports failure for a release it cannot authenticate.
        drmAuthorizer.deauthorizeResult = (false, nil)

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(drmAuthorizer.deauthorizeArgs.first?.username, "")
        XCTAssertEqual(ledger.records, expectedRecord)
    }

    func testSignOut_NoLicensor_RecordsTheActivationWithoutCallingAdobe() async {
        seedSignedInWithActivation(licensor: nil)
        networkExecutor.forceFailureStatusCode = 401

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 0)
        XCTAssertEqual(ledger.records, expectedRecord)
    }

    /// The connector releases only an activation it can match by both
    /// identifiers, so without them a call could only report a release that
    /// did not happen.
    func testSignOut_NeverActivated_DoesNotAskAdobeToRelease() async {
        seedSignedInWithActivation(activated: false)

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 0)
        XCTAssertEqual(ledger.records, [])
        XCTAssertFalse(businessLogic.userAccount.hasCredentials(), "sign-out still completes")
    }

    func testSignOut_OnlyTheUserIDIsStored_DoesNotAskAdobeToRelease() async {
        seedSignedInWithActivation(activated: false)
        (businessLogic.userAccount as! TPPUserAccountMock).setUserID(adobeUserID)

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 0)
        XCTAssertEqual(ledger.records, [], "an activation without its device ID cannot be retried")
    }

    func testSignOut_NoAnswerBeforeTheTimeout_RecordsTheActivation() async {
        seedSignedInWithActivation()
        drmAuthorizer.shouldDeferDeauthorize = true
        businessLogic.deauthorizationTimeoutScheduler = { _, work in work() }

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(ledger.records, expectedRecord)
    }

    func testSignOut_ReleaseAnswersAfterTheTimeout_ClearsTheRecord() async {
        seedSignedInWithActivation()
        drmAuthorizer.shouldDeferDeauthorize = true
        businessLogic.deauthorizationTimeoutScheduler = { _, work in work() }
        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        drmAuthorizer.completeDeferredDeauthorize(success: true)

        XCTAssertEqual(ledger.records, [])
    }

    func testSignOut_FailureAnswersAfterTheTimeout_KeepsOneRecord() async {
        seedSignedInWithActivation()
        drmAuthorizer.shouldDeferDeauthorize = true
        businessLogic.deauthorizationTimeoutScheduler = { _, work in work() }
        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        drmAuthorizer.completeDeferredDeauthorize(success: false)

        XCTAssertEqual(ledger.records, expectedRecord)
    }

    // MARK: - Account with no stored activation record

    /// A second library account on the device, returned for every UUID other
    /// than the signed-out library.
    private func addOtherLibrary(licensor: [String: Any]?, userID: String?, deviceID: String?,
                                 signedIn: Bool = true) {
        let own = businessLogic.userAccount
        let other = TPPUserAccountMock(libraryUUID: "other-library")
        if signedIn { other.setAuthToken("other-token", barcode: "222", pin: "2222", expirationDate: nil) }
        if let licensor { other.setLicensor(licensor) }
        if let userID { other.setUserID(userID) }
        if let deviceID { other.setDeviceID(deviceID) }
        let library = self.library
        libraryAccountMock.userAccountResolver = { $0 == library ? own : other }
        businessLogic.adobeUnrecordedRelease.libraryIDsOnDevice = { [library, "other-library"] }
    }

    func testSignOut_UpdatedAccountWithoutRecord_ReleasesTheDevicesOnlyActivation() async {
        seedSignedInWithActivation(activated: false)
        businessLogic.adobeUnrecordedRelease.libraryIDsOnDevice = { [] }
        drmAuthorizer.soleActivation = (userID: adobeUserID, deviceID: adobeDeviceID)

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(drmAuthorizer.deauthorizeArgs.map(\.userID), [adobeUserID])
        XCTAssertEqual(drmAuthorizer.deauthorizeArgs.map(\.deviceID), [adobeDeviceID])
        XCTAssertEqual(ledger.records, [])
    }

    func testSignOut_UpdatedAccountWithoutRecordOffline_RecordsTheActivationForTheRetry() async {
        seedSignedInWithActivation(activated: false)
        businessLogic.adobeUnrecordedRelease.libraryIDsOnDevice = { [] }
        drmAuthorizer.soleActivation = (userID: adobeUserID, deviceID: adobeDeviceID)
        drmAuthorizer.deauthorizeResult = (false, NSError(domain: NSURLErrorDomain,
                                                          code: NSURLErrorNotConnectedToInternet))

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(ledger.records, expectedRecord)
    }

    func testSignOut_UpdatedAccountAndAnotherLibraryRecordsTheActivation_ReleasesNothing() async {
        seedSignedInWithActivation(activated: false)
        addOtherLibrary(licensor: ["vendor": "NYPL", "clientToken": "Other|user|password"],
                        userID: adobeUserID, deviceID: adobeDeviceID)
        drmAuthorizer.soleActivation = (userID: adobeUserID, deviceID: adobeDeviceID)

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 0)
        XCTAssertEqual(ledger.records, [])
    }

    func testSignOut_UpdatedAccountAndAnotherAdobeLibraryWithoutRecord_ReleasesNothing() async {
        seedSignedInWithActivation(activated: false)
        addOtherLibrary(licensor: ["vendor": "NYPL", "clientToken": "Other|user|password"],
                        userID: nil, deviceID: nil)
        drmAuthorizer.soleActivation = (userID: adobeUserID, deviceID: adobeDeviceID)

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 0)
    }

    func testSignOut_UpdatedAccountAndAnotherLibraryWithoutAdobe_ReleasesTheOnlyActivation() async {
        seedSignedInWithActivation(activated: false)
        addOtherLibrary(licensor: nil, userID: nil, deviceID: nil)
        drmAuthorizer.soleActivation = (userID: adobeUserID, deviceID: adobeDeviceID)

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(drmAuthorizer.deauthorizeArgs.map(\.userID), [adobeUserID])
    }

    /// Sign-out keeps the licensor, so a signed-out Adobe library still holds
    /// one; it does not block the release.
    func testSignOut_UpdatedAccountAndASignedOutAdobeLibrary_ReleasesTheOnlyActivation() async {
        seedSignedInWithActivation(activated: false)
        addOtherLibrary(licensor: ["vendor": "NYPL", "clientToken": "Other|user|password"],
                        userID: nil, deviceID: nil, signedIn: false)
        drmAuthorizer.soleActivation = (userID: adobeUserID, deviceID: adobeDeviceID)

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(drmAuthorizer.deauthorizeArgs.map(\.userID), [adobeUserID])
    }

    func testSignOut_UpdatedAccountAndAnotherLibrarysPendingRelease_ReleasesNothing() async {
        seedSignedInWithActivation(activated: false)
        businessLogic.adobeUnrecordedRelease.libraryIDsOnDevice = { [] }
        ledger.recordSignOutNotReleased(libraryUUID: "other-library", userID: adobeUserID, deviceID: adobeDeviceID)
        drmAuthorizer.soleActivation = (userID: adobeUserID, deviceID: adobeDeviceID)

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 0)
        XCTAssertEqual(ledger.records.map(\.libraryUUID), ["other-library"])
    }

    func testSignOut_UpdatedAccountWhileTheConnectorIsBusy_ReleasesNothing() async {
        seedSignedInWithActivation(activated: false)
        businessLogic.adobeUnrecordedRelease.libraryIDsOnDevice = { [] }
        drmAuthorizer.soleActivation = (userID: adobeUserID, deviceID: adobeDeviceID)
        drmAuthorizer.workflowsInProgress = true

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 0)
        XCTAssertEqual(drmAuthorizer.soleActivationQueryCount, 0, "a running workflow is not read")
        let decision = await businessLogic.adobeReleaseDecision(
            .init(recordedUserID: nil, recordedDeviceID: nil, holdsLicensor: true))
        XCTAssertEqual(decision, .declined(.connectorBusy))
    }

    /// A second Sign Out tap while the device is being read is ignored, so the
    /// activation is released once.
    func testSignOut_SecondTapWhileTheDeviceIsRead_ReleasesOnce() async {
        seedSignedInWithActivation(activated: false)
        businessLogic.adobeUnrecordedRelease.libraryIDsOnDevice = { [] }
        drmAuthorizer.soleActivation = (userID: adobeUserID, deviceID: adobeDeviceID)

        let logic: TPPSignInBusinessLogic = businessLogic
        async let first: Void = logic.performLogOut()
        async let second: Void = logic.performLogOut()
        _ = await (first, second)
        await awaitSignOutFinished()

        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 1)
    }

    func testSignOut_NoConnector_DeclinesWithItsOwnReason() {
        let logic = TPPSignInBusinessLogic(
            libraryAccountID: library,
            libraryAccountsProvider: libraryAccountMock,
            urlSettingsProvider: TPPURLSettingsProviderMock(),
            bookRegistry: TPPBookRegistryMock(),
            bookDownloadsCenter: TPPMyBooksDownloadsCenterMock(),
            userAccountProvider: TPPUserAccountMock.self,
            networkExecutor: networkExecutor,
            uiDelegate: uiDelegate,
            drmAuthorizer: nil,
            appNetwork: SignInAppNetworkSpy())

        let decision = logic.adobeReleaseDecisionWithoutReading(
            .init(recordedUserID: nil, recordedDeviceID: nil, holdsLicensor: true))

        XCTAssertEqual(decision, .declined(.noConnector))
    }

    /// The current library is part of the census even when the library list
    /// does not name it.
    func testSignOut_UpdatedAccountAndTheCurrentLibraryHoldsTheActivation_ReleasesNothing() async {
        let own = TPPUserAccountMock(libraryUUID: "signing-out-library")
        own.setAuthToken("token", barcode: "111", pin: "1111", expirationDate: nil)
        own.setLicensor(["vendor": "NYPL", "clientToken": "Token|user|password"])
        let current = TPPUserAccountMock(libraryUUID: library)
        current.setUserID(adobeUserID)
        current.setDeviceID(adobeDeviceID)
        libraryAccountMock.userAccountResolver = { $0 == "signing-out-library" ? own : current }
        let logic = TPPSignInBusinessLogic(
            libraryAccountID: "signing-out-library",
            libraryAccountsProvider: libraryAccountMock,
            urlSettingsProvider: TPPURLSettingsProviderMock(),
            bookRegistry: TPPBookRegistryMock(),
            bookDownloadsCenter: TPPMyBooksDownloadsCenterMock(),
            userAccountProvider: TPPUserAccountMock.self,
            networkExecutor: networkExecutor,
            uiDelegate: uiDelegate,
            drmAuthorizer: drmAuthorizer,
            appNetwork: SignInAppNetworkSpy())
        logic.adobePendingReleases = ledger
        logic.adobeUnrecordedRelease.libraryIDsOnDevice = { [] }
        drmAuthorizer.soleActivation = (userID: adobeUserID, deviceID: adobeDeviceID)

        let decision = await logic.adobeReleaseDecision(logic.adobeReleaseInputs())

        XCTAssertEqual(decision, .declined(.recordedByAnotherLibrary))
    }

    func testSignOut_UpdatedAccountWithoutLicensor_ReleasesNothing() async {
        seedSignedInWithActivation(licensor: nil, activated: false)
        networkExecutor.forceFailureStatusCode = 401
        businessLogic.adobeUnrecordedRelease.libraryIDsOnDevice = { [] }
        drmAuthorizer.soleActivation = (userID: adobeUserID, deviceID: adobeDeviceID)

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 0)
        XCTAssertEqual(ledger.records, [])
        XCTAssertEqual(drmAuthorizer.soleActivationQueryCount, 0, "no licensor: the device is not read")
    }

    /// A stored record decides the release without reading the device's
    /// activations, which enters the non-thread-safe RMSDK.
    func testSignOut_RecordedActivation_ReleasesItWithoutReadingTheDevice() async {
        seedSignedInWithActivation()
        drmAuthorizer.soleActivation = (userID: "another-user", deviceID: "another-device")

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(drmAuthorizer.deauthorizeArgs.map(\.userID), [adobeUserID])
        XCTAssertEqual(drmAuthorizer.soleActivationQueryCount, 0)
    }

    func testSignOut_OnlyTheUserIDIsStoredAndOneActivation_ReleasesThatActivation() async {
        seedSignedInWithActivation(activated: false)
        (businessLogic.userAccount as! TPPUserAccountMock).setUserID(adobeUserID)
        businessLogic.adobeUnrecordedRelease.libraryIDsOnDevice = { [] }
        drmAuthorizer.soleActivation = (userID: adobeUserID, deviceID: adobeDeviceID)

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(drmAuthorizer.deauthorizeArgs.map(\.deviceID), [adobeDeviceID])
    }

    // MARK: - Library details not loaded

    private let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)

    /// Puts the library in `state` until the test ends.
    private func setLibraryState(_ state: Account.LoadState) {
        let account = libraryAccountMock.tppAccount
        let original = account.loadState
        addTeardownBlock { @MainActor in account._setState(original) }
        account._setState(state)
    }

    /// The state an offline launch leaves the library in.
    private func failToLoadLibraryDetails() {
        setLibraryState(.detailsFailed(.authDocumentFetchFailed(underlyingDescription: "offline")))
    }

    /// A launch without a connection leaves the library's details unloaded, and
    /// the patron can still sign out; the activation must not be lost with the
    /// identifiers sign-out deletes.
    func testSignOut_LibraryDetailsNotLoadedOffline_RecordsTheActivation() async {
        seedSignedInWithActivation()
        failToLoadLibraryDetails()
        drmAuthorizer.deauthorizeResult = (false, offline)

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(ledger.records, expectedRecord,
                       "the activation is neither released nor recorded for a retry")
        XCTAssertNil(businessLogic.userAccount.userID, "sign-out removes the account's identifiers")
        XCTAssertFalse(businessLogic.userAccount.hasCredentials())
        XCTAssertEqual(uiDelegate.signOutErrorCallCount, 0)
    }

    /// Every state without a usable document takes the same path.
    func testSignOut_EachStateWithoutLibraryDetails_RecordsTheActivation() async {
        let states: [(String, Account.LoadState)] = [
            ("notLoaded", .notLoaded),
            ("basicInfoLoaded", .basicInfoLoaded),
            ("detailsLoading", .detailsLoading),
            ("detailsEvicted", .detailsEvicted(.libraryDeselected(uuid: library)))
        ]
        let account = libraryAccountMock.tppAccount
        let details = account.details
        drmAuthorizer.deauthorizeResult = (false, offline)

        for (name, state) in states {
            account.details = details
            seedSignedInWithActivation()
            // A deselected library keeps a document it already loaded; here it
            // never loaded one.
            account.details = nil
            setLibraryState(state)
            uiDelegate.didCallDidFinishDeauthorizing = false

            await businessLogic.performLogOut()
            await awaitSignOutFinished()

            XCTAssertEqual(ledger.records, expectedRecord, name)
            XCTAssertFalse(businessLogic.userAccount.hasCredentials(), name)
            ledger.apply(.released(userID: adobeUserID, deviceID: adobeDeviceID))
        }
        XCTAssertEqual(networkExecutor.executedRequestURLs, [], "no state had a profile URL to request")
    }

    func testSignOut_LoadedDetailsWithoutAProfileURL_RecordsTheActivation() async throws {
        seedSignedInWithActivation()
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: libraryAccountMock.nyplAuthDocURL))
        var document = try XCTUnwrap(json as? [String: Any])
        let links = try XCTUnwrap(document["links"] as? [[String: Any]])
        document["links"] = links.filter { $0["rel"] as? String != "http://librarysimplified.org/terms/rel/user-profile" }
        let details = AccountDetails(
            authenticationDocument: try .fromData(JSONSerialization.data(withJSONObject: document)),
            uuid: library)
        setLibraryState(.detailsLoaded(details))
        drmAuthorizer.deauthorizeResult = (false, offline)

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(networkExecutor.executedRequestURLs, [])
        XCTAssertEqual(ledger.records, expectedRecord)
    }

    /// The release needs only what the account stores, so it goes out when
    /// Adobe can be reached.
    func testSignOut_LibraryDetailsNotLoadedAndAdobeReachable_ReleasesWithTheStoredToken() async {
        seedSignedInWithActivation()
        failToLoadLibraryDetails()

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(drmAuthorizer.deauthorizeArgs,
                       [.init(username: "Token|user", password: "password",
                              userID: adobeUserID, deviceID: adobeDeviceID)])
        XCTAssertEqual(ledger.records, [])
        XCTAssertFalse(businessLogic.userAccount.hasCredentials())
    }

    func testSignOut_LibraryDetailsNotLoadedAndNeverActivated_SignsOutWithoutARecord() async {
        seedSignedInWithActivation(activated: false)
        businessLogic.adobeUnrecordedRelease.libraryIDsOnDevice = { [] }
        failToLoadLibraryDetails()

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 0)
        XCTAssertEqual(ledger.records, [])
        XCTAssertFalse(businessLogic.userAccount.hasCredentials())
    }

    func testSignOut_LibraryDetailsNotLoadedAndNoAnswer_RecordsAtTheTimeout() async {
        seedSignedInWithActivation()
        failToLoadLibraryDetails()
        drmAuthorizer.shouldDeferDeauthorize = true
        businessLogic.deauthorizationTimeoutScheduler = { _, work in work() }

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(ledger.records, expectedRecord)
        XCTAssertFalse(businessLogic.userAccount.hasCredentials())
    }

    /// Sign-out stays in progress until Adobe answers, so a second tap must not
    /// send a second release.
    func testSignOut_LibraryDetailsNotLoadedAndSecondTap_ReleasesOnce() async {
        seedSignedInWithActivation()
        failToLoadLibraryDetails()
        drmAuthorizer.shouldDeferDeauthorize = true
        businessLogic.deauthorizationTimeoutScheduler = { _, _ in }

        await businessLogic.performLogOut()
        await businessLogic.performLogOut()

        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 1)
        XCTAssertFalse(uiDelegate.didCallDidFinishDeauthorizing, "sign-out waits for Adobe's answer")

        drmAuthorizer.completeDeferredDeauthorize(success: true)
        await awaitSignOutFinished()

        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 1)
        XCTAssertFalse(businessLogic.userAccount.hasCredentials())
    }

    func testSignOut_LibraryDetailsNotLoadedAndNewSignInBeforeTheAnswer_KeepsTheNewCredentials() async {
        seedSignedInWithActivation()
        failToLoadLibraryDetails()
        drmAuthorizer.shouldDeferDeauthorize = true
        businessLogic.deauthorizationTimeoutScheduler = { _, _ in }
        await businessLogic.performLogOut()

        businessLogic.cancelPendingSignOut()
        drmAuthorizer.completeDeferredDeauthorize(success: true)
        await awaitSignOutFinished()

        XCTAssertTrue(businessLogic.userAccount.hasCredentials())
    }

    /// Settings signs out of any library, and only the selected one has its
    /// details loaded.
    func testSignOut_AnotherLibraryWithoutDetails_RecordsThatLibraryOnly() async {
        let own = TPPUserAccountMock(libraryUUID: "signing-out-library")
        own.setAuthToken("token", barcode: "111", pin: "1111", expirationDate: nil)
        own.setLicensor(["vendor": "NYPL", "clientToken": "Token|user|password"])
        own.setUserID(adobeUserID)
        own.setDeviceID(adobeDeviceID)
        let selected = TPPUserAccountMock(libraryUUID: library)
        selected.setAuthToken("selected-token", barcode: "222", pin: "2222", expirationDate: nil)
        selected.setUserID("selected-user")
        selected.setDeviceID("selected-device")
        libraryAccountMock.userAccountResolver = { $0 == "signing-out-library" ? own : selected }
        let logic = makeBusinessLogic(libraryID: "signing-out-library", authorizer: drmAuthorizer)
        drmAuthorizer.deauthorizeResult = (false, offline)

        await logic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(networkExecutor.executedRequestURLs, [], "the library has no profile URL")
        XCTAssertEqual(ledger.records, [AdobePendingRelease(libraryUUID: "signing-out-library", userID: adobeUserID,
                                                            deviceID: adobeDeviceID, failedRetries: 0)])
        XCTAssertFalse(own.hasCredentials())
        XCTAssertTrue(selected.hasCredentials())
        XCTAssertEqual(selected.userID, "selected-user")
    }

    // MARK: - No connector

    private func makeBusinessLogic(libraryID: String, authorizer: TPPDRMAuthorizing?) -> TPPSignInBusinessLogic {
        let logic = TPPSignInBusinessLogic(
            libraryAccountID: libraryID,
            libraryAccountsProvider: libraryAccountMock,
            urlSettingsProvider: TPPURLSettingsProviderMock(),
            bookRegistry: TPPBookRegistryMock(),
            bookDownloadsCenter: TPPMyBooksDownloadsCenterMock(),
            userAccountProvider: TPPUserAccountMock.self,
            networkExecutor: networkExecutor,
            uiDelegate: uiDelegate,
            drmAuthorizer: authorizer,
            appNetwork: SignInAppNetworkSpy())
        logic.adobePendingReleases = ledger
        return logic
    }

    /// Reports each `removeAll()` before it clears the account.
    private final class RemovalReportingAccount: TPPUserAccountMock, @unchecked Sendable {
        var willRemoveAll: (() -> Void)?
        override func removeAll() {
            willRemoveAll?()
            super.removeAll()
        }
    }

    /// The connector can be missing while an activation is stored, for example
    /// after its certificate expires. The record is written before the
    /// identifiers are deleted, and the release waits for a connector.
    func testSignOut_RecordedActivationAndNoConnector_RecordsItBeforeClearingTheAccount() async {
        let account = RemovalReportingAccount(libraryUUID: library)
        account.setAuthToken("token", barcode: "111", pin: "1111", expirationDate: nil)
        account.setLicensor(["vendor": "NYPL", "clientToken": "Token|user|password"])
        account.setUserID(adobeUserID)
        account.setDeviceID(adobeDeviceID)
        libraryAccountMock.userAccountResolver = { _ in account }
        var recordsAtRemoval: [[AdobePendingRelease]] = []
        account.willRemoveAll = { [ledger] in recordsAtRemoval.append(ledger!.records) }
        let logic = makeBusinessLogic(libraryID: library, authorizer: nil)

        await logic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertEqual(recordsAtRemoval, [expectedRecord])
        XCTAssertEqual(ledger.records, expectedRecord)
        XCTAssertNil(account.userID, "sign-out removes the account's identifiers")
        XCTAssertNil(account.deviceID)
        XCTAssertFalse(account.hasCredentials())
    }

    /// The connector is held weakly and can go away after the device was read.
    /// The read already showed that the activation is this account's.
    func testSignOut_ConnectorGoneAfterTheDeviceIsRead_RecordsTheActivation() async {
        seedSignedInWithActivation(activated: false)
        drmAuthorizer.soleActivation = (userID: adobeUserID, deviceID: adobeDeviceID)
        businessLogic.adobeUnrecordedRelease.libraryIDsOnDevice = { [weak self] in
            self?.drmAuthorizer = nil
            return []
        }

        await businessLogic.performLogOut()
        await awaitSignOutFinished()

        XCTAssertNil(businessLogic.drmAuthorizer, "the test must run without a connector")
        XCTAssertEqual(ledger.records, expectedRecord)
        XCTAssertFalse(businessLogic.userAccount.hasCredentials())
    }

    // MARK: - Next sign-in

    #if FEATURE_DRM_CONNECTOR
    private var profileData: Data { TPPFake.validUserProfileJson.data(using: .utf8)! }

    func testSignIn_PendingReleaseForThisLibrary_ReleasesItWithTheNewToken() async {
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: adobeUserID, deviceID: adobeDeviceID)

        businessLogic.saveDRMCredentials(profileData, loggingContext: [:])
        await businessLogic.adobePendingReleaseRetry?.value

        XCTAssertEqual(drmAuthorizer.deauthorizeArgs,
                       [.init(username: "NYPL|1893456000|patron-uuid-fixed", password: "c2lnbmF0dXJl",
                              userID: adobeUserID, deviceID: adobeDeviceID)])
        XCTAssertEqual(ledger.records, [])
        XCTAssertFalse(drmAuthorizer.authorizeWasCalled, "sign-in still does not activate")
    }

    func testSignIn_ReleaseFailsAgain_KeepsTheRecord() async {
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: adobeUserID, deviceID: adobeDeviceID)
        drmAuthorizer.deauthorizeResult = (false, nil)

        businessLogic.saveDRMCredentials(profileData, loggingContext: [:])
        await businessLogic.adobePendingReleaseRetry?.value

        XCTAssertEqual(ledger.records.map(\.failedRetries), [1])
    }

    func testSignIn_AccountHoldsANewerActivation_DoesNotReleaseIt() async {
        // A sign-in that refreshes a signed-in account (an expired session)
        // must not release that account's activation in place of the record.
        ledger.recordSignOutNotReleased(libraryUUID: library, userID: adobeUserID, deviceID: adobeDeviceID)
        let account = businessLogic.userAccount as! TPPUserAccountMock
        account.setUserID("current-user")
        account.setDeviceID("current-device")
        drmAuthorizer.soleActivation = (userID: "current-user", deviceID: "current-device")

        businessLogic.saveDRMCredentials(profileData, loggingContext: [:])
        await businessLogic.adobePendingReleaseRetry?.value

        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 0)
        XCTAssertEqual(ledger.records.map(\.failedRetries), [1])
    }

    func testSignIn_AfterOfflineSignOutOfUpdatedAccount_ReleasesTheActivation() async {
        seedSignedInWithActivation(activated: false)
        businessLogic.adobeUnrecordedRelease.libraryIDsOnDevice = { [] }
        drmAuthorizer.soleActivation = (userID: adobeUserID, deviceID: adobeDeviceID)
        drmAuthorizer.deauthorizeResult = (false, NSError(domain: NSURLErrorDomain,
                                                          code: NSURLErrorNotConnectedToInternet))
        await businessLogic.performLogOut()
        await awaitSignOutFinished()
        drmAuthorizer.deauthorizeResult = (true, nil)

        businessLogic.saveDRMCredentials(profileData, loggingContext: [:])
        await businessLogic.adobePendingReleaseRetry?.value

        XCTAssertEqual(drmAuthorizer.deauthorizeArgs.last?.userID, adobeUserID)
        XCTAssertEqual(drmAuthorizer.deauthorizeArgs.last?.deviceID, adobeDeviceID)
        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 2)
        XCTAssertEqual(ledger.records, [])
    }

    func testSignIn_NothingPending_StartsNoRetry() {
        businessLogic.saveDRMCredentials(profileData, loggingContext: [:])

        XCTAssertNil(businessLogic.adobePendingReleaseRetry)
        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 0)
    }

    func testSignIn_PendingReleaseForAnotherLibrary_IsNotReleased() {
        ledger.recordSignOutNotReleased(libraryUUID: "another-library", userID: adobeUserID, deviceID: adobeDeviceID)

        businessLogic.saveDRMCredentials(profileData, loggingContext: [:])

        XCTAssertNil(businessLogic.adobePendingReleaseRetry)
        XCTAssertEqual(ledger.records.count, 1)
    }
    #endif
}

/// Collects the lines `Log` hands to the persisted log file.
private actor SignOutLogLineSpy: PersistentLogging {
    struct Line {
        let level: OSLogType
        let message: String
    }

    private var collected: [Line] = []

    func log(level: OSLogType, tag: String, message: String) {
        collected.append(Line(level: level, message: message))
    }

    func retrieveAllLogs() -> String { collected.map(\.message).joined(separator: "\n") }
    func clearLogs() { collected.removeAll() }

    /// `Log` writes from its own task; yield until a matching line arrives or
    /// the other tasks have had their turn.
    func lines(startingWith prefix: String) async -> [Line] {
        for _ in 0..<200 where !collected.contains(where: { $0.message.hasPrefix(prefix) }) {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return collected.filter { $0.message.hasPrefix(prefix) }
    }
}
