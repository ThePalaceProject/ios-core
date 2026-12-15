//  FullResetPendingAdobeReleaseTests.swift
//
//  Full Reset deletes the stored Adobe identifiers without waiting for Adobe,
//  so an activation it could not release is recorded for the next sign-in.

import XCTest
@testable import Palace

@MainActor
final class FullResetPendingAdobeReleaseTests: XCTestCase {

    /// Has no account row, so the reset skips the push-token request.
    private final class LibraryAccountWithoutRowMock: TPPLibraryAccountMock, @unchecked Sendable {
        override func account(_ uuid: String) -> Account? { nil }
    }

    /// Reports each `removeAll()` before it clears the account.
    private final class RemovalReportingAccount: TPPUserAccountMock, @unchecked Sendable {
        var willRemoveAll: (() -> Void)?
        override func removeAll() {
            willRemoveAll?()
            super.removeAll()
        }
    }

    private let library = "reset-library"
    private let adobeUserID = "adobe-user-fixed"
    private let adobeDeviceID = "adobe-device-fixed"
    private let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)

    private var businessLogic: TPPSignInBusinessLogic!
    private var libraryAccountMock: LibraryAccountWithoutRowMock!
    private var account: RemovalReportingAccount!
    private var drmAuthorizer: TPPDRMAuthorizingMock!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var ledger: AdobePendingReleaseLedger!
    private var savedResetDefaults: UserDefaults!
    /// The timeouts armed so far; a test fires them on demand.
    private var armedTimeouts: [(delay: TimeInterval, work: @Sendable () -> Void)] = []

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "FullResetPendingAdobeReleaseTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        savedResetDefaults = TPPSignInBusinessLogic.forceResetUserDefaults
        TPPSignInBusinessLogic.forceResetUserDefaults = defaults
        ledger = AdobePendingReleaseLedger(defaults: defaults)
        libraryAccountMock = LibraryAccountWithoutRowMock()
        account = RemovalReportingAccount(libraryUUID: library)
        libraryAccountMock.userAccountResolver = { [account] _ in account! }
        drmAuthorizer = TPPDRMAuthorizingMock()
        armedTimeouts = []
        businessLogic = makeBusinessLogic(authorizer: drmAuthorizer)
    }

    override func tearDown() async throws {
        TPPSignInBusinessLogic.forceResetUserDefaults = savedResetDefaults
        defaults.removePersistentDomain(forName: suiteName)
        drmAuthorizer?.reset()
        businessLogic = nil
        libraryAccountMock = nil
        account = nil
        drmAuthorizer = nil
        ledger = nil
        defaults = nil
        savedResetDefaults = nil
        armedTimeouts = []
        try await super.tearDown()
    }

    private func makeBusinessLogic(authorizer: TPPDRMAuthorizing?) -> TPPSignInBusinessLogic {
        let logic = TPPSignInBusinessLogic(
            libraryAccountID: library,
            libraryAccountsProvider: libraryAccountMock,
            urlSettingsProvider: TPPURLSettingsProviderMock(),
            bookRegistry: TPPBookRegistryMock(),
            bookDownloadsCenter: TPPMyBooksDownloadsCenterMock(),
            userAccountProvider: TPPUserAccountMock.self,
            networkExecutor: TPPRequestExecutorMock(),
            uiDelegate: nil,
            drmAuthorizer: authorizer,
            appNetwork: SignInAppNetworkSpy(),
            websiteDataClearing: WebsiteDataClearingSpy(completesImmediately: true))
        logic.adobePendingReleases = ledger
        logic.adobeUnrecordedRelease.libraryIDsOnDevice = { [] }
        logic.deauthorizationTimeoutScheduler = { [weak self] in self?.armedTimeouts.append(($0, $1)) }
        return logic
    }

    private var expectedRecord: [AdobePendingRelease] {
        [AdobePendingRelease(libraryUUID: library, userID: adobeUserID,
                             deviceID: adobeDeviceID, failedRetries: 0)]
    }

    private func seedSignedIn(licensor: [String: Any]? = ["vendor": "NYPL", "clientToken": "Token|user|password"],
                              userID: String?, deviceID: String?) {
        account.setAuthToken("token", barcode: "111", pin: "1111", expirationDate: nil)
        if let licensor { account.setLicensor(licensor) }
        if let userID { account.setUserID(userID) }
        if let deviceID { account.setDeviceID(deviceID) }
    }

    private func seedActivated(licensor: [String: Any]? = ["vendor": "NYPL", "clientToken": "Token|user|password"]) {
        seedSignedIn(licensor: licensor, userID: adobeUserID, deviceID: adobeDeviceID)
    }

    private func fullReset(_ logic: TPPSignInBusinessLogic? = nil) async {
        let logic = logic ?? businessLogic!
        await withCheckedContinuation { done in logic.performForceReset { done.resume() } }
        await logic.adobeUnrecordedRelease.resetRelease?.value
    }

    private func fireTimeouts() {
        armedTimeouts.forEach { $0.work() }
    }

    // MARK: - Adobe answers

    func testFullReset_AdobeRefuses_RecordsTheActivationAndClearsTheAccount() async {
        seedActivated()
        drmAuthorizer.deauthorizeResult = (false, offline)

        await fullReset()

        XCTAssertEqual(ledger.records, expectedRecord)
        XCTAssertNil(account.userID)
        XCTAssertNil(account.deviceID)
        XCTAssertFalse(account.hasCredentials())
    }

    /// Full Reset uses the stored licensor, whose client token lives an hour.
    func testFullReset_ExpiredToken_StillAsksAdobeAndRecordsTheActivation() async {
        seedActivated(licensor: ["vendor": "NYPL", "clientToken": "NYPL|1000000000|patron|signature"])
        drmAuthorizer.deauthorizeResult = (false, nil)

        await fullReset()

        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 1)
        XCTAssertEqual(ledger.records, expectedRecord)
    }

    func testFullReset_UnparseableToken_StillAsksAdobeAndRecordsTheActivation() async {
        seedActivated(licensor: ["vendor": "NYPL", "clientToken": "no-separator"])
        drmAuthorizer.deauthorizeResult = (false, nil)

        await fullReset()

        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 1)
        XCTAssertEqual(ledger.records, expectedRecord)
    }

    func testFullReset_AdobeReleases_RecordsNothing() async {
        seedActivated()

        await fullReset()

        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 1)
        XCTAssertEqual(ledger.records, [])
    }

    func testFullReset_AdobeHasNotAnswered_CompletesWithoutWaiting() async {
        seedActivated()
        drmAuthorizer.shouldDeferDeauthorize = true

        await fullReset()

        XCTAssertNotNil(drmAuthorizer.deferredDeauthCompletion, "Adobe must still owe its answer")
        XCTAssertFalse(account.hasCredentials())
    }

    // MARK: - Timeout

    func testFullReset_NoAnswerBeforeTheTimeout_RecordsTheActivation() async {
        seedActivated()
        drmAuthorizer.shouldDeferDeauthorize = true

        await fullReset()
        fireTimeouts()

        XCTAssertEqual(ledger.records, expectedRecord)
    }

    func testFullReset_ReleaseAnswersAfterTheTimeout_ClearsTheRecord() async {
        seedActivated()
        drmAuthorizer.shouldDeferDeauthorize = true
        await fullReset()
        fireTimeouts()
        let recordsAtTimeout = ledger.records

        drmAuthorizer.completeDeferredDeauthorize(success: true)

        XCTAssertEqual(recordsAtTimeout, expectedRecord)
        XCTAssertEqual(ledger.records, [])
    }

    func testFullReset_FailureAnswersAfterTheTimeout_KeepsOneRecord() async {
        seedActivated()
        drmAuthorizer.shouldDeferDeauthorize = true
        await fullReset()
        fireTimeouts()

        drmAuthorizer.completeDeferredDeauthorize(success: false)

        XCTAssertEqual(ledger.records, expectedRecord)
    }

    func testFullReset_FailureThenTheTimeout_KeepsOneRecord() async {
        seedActivated()
        drmAuthorizer.deauthorizeResult = (false, offline)

        await fullReset()
        fireTimeouts()

        XCTAssertEqual(ledger.records, expectedRecord)
    }

    /// The first answer wins: the timeout must not record an activation that
    /// Adobe already released.
    func testFullReset_ReleaseThenTheTimeout_RecordsNothing() async {
        seedActivated()

        await fullReset()
        XCTAssertEqual(armedTimeouts.count, 1, "the reset must arm a timeout")
        fireTimeouts()

        XCTAssertEqual(ledger.records, [])
    }

    func testFullReset_ArmsTheTimeoutThatSignOutUses() async {
        seedActivated()
        drmAuthorizer.soleActivation = (userID: adobeUserID, deviceID: adobeDeviceID)

        await fullReset()
        businessLogic.adobeDeauthorizationTimeout = 12
        await fullReset()

        XCTAssertEqual(armedTimeouts.map(\.delay), [30, 12])
    }

    // MARK: - Nothing can be sent

    func testFullReset_NoConnector_RecordsTheActivationBeforeClearingTheAccount() async {
        seedActivated()
        var recordsAtRemoval: [[AdobePendingRelease]] = []
        account.willRemoveAll = { [ledger] in recordsAtRemoval.append(ledger!.records) }

        await fullReset(makeBusinessLogic(authorizer: nil))

        XCTAssertEqual(recordsAtRemoval, [expectedRecord])
        XCTAssertEqual(ledger.records, expectedRecord)
        XCTAssertNil(account.userID)
    }

    func testFullReset_NoLicensor_RecordsTheActivationWithoutCallingAdobe() async {
        seedActivated(licensor: nil)
        var recordsAtRemoval: [[AdobePendingRelease]] = []
        account.willRemoveAll = { [ledger] in recordsAtRemoval.append(ledger!.records) }

        await fullReset()

        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 0)
        XCTAssertEqual(recordsAtRemoval, [expectedRecord])
    }

    // MARK: - No stored identifiers

    func testFullReset_NoStoredIdentifiersAndAdobeRefuses_RecordsTheDevicesOnlyActivation() async {
        seedSignedIn(userID: nil, deviceID: nil)
        drmAuthorizer.soleActivation = (userID: adobeUserID, deviceID: adobeDeviceID)
        drmAuthorizer.deauthorizeResult = (false, offline)

        await fullReset()

        XCTAssertEqual(ledger.records, expectedRecord)
    }

    func testFullReset_NoStoredIdentifiersAndNoConnector_RecordsNothing() async {
        seedSignedIn(userID: nil, deviceID: nil)

        await fullReset(makeBusinessLogic(authorizer: nil))

        XCTAssertEqual(ledger.records, [])
        XCTAssertFalse(account.hasCredentials())
    }

    func testFullReset_OnlyTheUserIDIsStored_RecordsNothingAndMakesNoCall() async {
        seedSignedIn(userID: adobeUserID, deviceID: nil)

        await fullReset()

        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 0)
        XCTAssertEqual(ledger.records, [])
    }

    func testFullReset_NoStoredIdentifiersAndTheConnectorIsBusy_RecordsNothingAndMakesNoCall() async {
        seedSignedIn(userID: nil, deviceID: nil)
        drmAuthorizer.soleActivation = (userID: adobeUserID, deviceID: adobeDeviceID)
        drmAuthorizer.workflowsInProgress = true

        await fullReset()

        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 0)
        XCTAssertEqual(ledger.records, [])
    }

    func testFullReset_AnotherLibraryOwnsTheOnlyActivation_RecordsNothingAndMakesNoCall() async {
        seedSignedIn(userID: nil, deviceID: nil)
        addOtherLibrary(userID: adobeUserID, deviceID: adobeDeviceID)
        drmAuthorizer.soleActivation = (userID: adobeUserID, deviceID: adobeDeviceID)

        await fullReset()

        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 0)
        XCTAssertEqual(ledger.records, [])
    }

    // MARK: - Other state on the device

    @discardableResult
    private func addOtherLibrary(userID: String, deviceID: String) -> TPPUserAccountMock {
        let other = TPPUserAccountMock(libraryUUID: "other-library")
        other.setAuthToken("other-token", barcode: "222", pin: "2222", expirationDate: nil)
        other.setLicensor(["vendor": "NYPL", "clientToken": "Other|user|password"])
        other.setUserID(userID)
        other.setDeviceID(deviceID)
        libraryAccountMock.userAccountResolver = { [account, library] in $0 == library ? account! : other }
        businessLogic.adobeUnrecordedRelease.libraryIDsOnDevice = { [library] in [library, "other-library"] }
        return other
    }

    func testFullReset_TwoAdobeLibraries_RecordsOnlyTheCurrentLibrarysActivation() async {
        seedActivated()
        let other = addOtherLibrary(userID: "other-user", deviceID: "other-device")
        drmAuthorizer.deauthorizeResult = (false, offline)

        await fullReset()

        XCTAssertEqual(drmAuthorizer.deauthorizeArgs.map(\.userID), [adobeUserID])
        XCTAssertEqual(ledger.records, expectedRecord)
        XCTAssertEqual(other.userID, "other-user")
    }

    func testFullReset_ActivationAlreadyPendingAndReleased_ClearsTheRecord() async {
        seedActivated()
        ledger.apply(.signOutNotReleased(libraryUUID: library, userID: adobeUserID, deviceID: adobeDeviceID))

        await fullReset()

        XCTAssertEqual(ledger.records, [])
    }

    func testFullReset_ActivationAlreadyPendingAndRefused_KeepsItsRetryCount() async {
        seedActivated()
        ledger.apply(.signOutNotReleased(libraryUUID: library, userID: adobeUserID, deviceID: adobeDeviceID))
        ledger.apply(.retryFailed(userID: adobeUserID, deviceID: adobeDeviceID))
        drmAuthorizer.deauthorizeResult = (false, offline)

        await fullReset()

        XCTAssertEqual(ledger.records.map(\.failedRetries), [1])
    }

    func testFullReset_NewSignInBeforeAdobeRefuses_RecordsTheActivationAndKeepsTheNewCredentials() async {
        seedActivated()
        drmAuthorizer.shouldDeferDeauthorize = true
        await fullReset()
        account.setAuthToken("new-token", barcode: "333", pin: "3333", expirationDate: nil)

        drmAuthorizer.completeDeferredDeauthorize(success: false, error: offline)

        XCTAssertEqual(ledger.records, expectedRecord)
        XCTAssertEqual(account.authToken, "new-token")
    }

    /// The Advanced screen keeps the business logic only until the reset
    /// completes, which can be before Adobe answers.
    func testFullReset_BusinessLogicReleasedBeforeAdobeRefuses_RecordsTheActivation() async {
        seedActivated()
        drmAuthorizer.shouldDeferDeauthorize = true
        await fullReset()
        weak var released = businessLogic
        businessLogic = nil
        XCTAssertNil(released, "the test must run without the business logic")

        drmAuthorizer.completeDeferredDeauthorize(success: false, error: offline)

        XCTAssertEqual(ledger.records, expectedRecord)
    }

    func testFullReset_TwiceAndAdobeRefusesBoth_KeepsOneRecord() async {
        seedActivated()
        drmAuthorizer.soleActivation = (userID: adobeUserID, deviceID: adobeDeviceID)
        drmAuthorizer.deauthorizeResult = (false, offline)

        await fullReset()
        await fullReset()

        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 2)
        XCTAssertEqual(ledger.records, expectedRecord)
    }

    func testFullReset_TwiceAndAdobeReleasesTheSecond_ClearsTheRecord() async {
        seedActivated()
        drmAuthorizer.soleActivation = (userID: adobeUserID, deviceID: adobeDeviceID)
        drmAuthorizer.deauthorizeResult = (false, offline)
        await fullReset()
        XCTAssertEqual(ledger.records, expectedRecord, "the first reset must record the activation")
        drmAuthorizer.deauthorizeResult = (true, nil)

        await fullReset()

        XCTAssertEqual(ledger.records, [])
    }

    func testScopedReset_ActivatedAccount_NeitherReleasesNorRecordsTheActivation() async {
        seedActivated()

        await withCheckedContinuation { done in businessLogic.performScopedReset { done.resume() } }

        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 0)
        XCTAssertEqual(ledger.records, [])
    }

    // MARK: - Sign-out still waiting for Adobe

    #if FEATURE_DRM_CONNECTOR
    /// Starts a sign-out and then a Full Reset, each with a release that has no
    /// answer yet.
    private func resetDuringSignOut() async -> (signOut: (Bool, Error?) -> Void, reset: (Bool, Error?) -> Void) {
        seedActivated()
        drmAuthorizer.shouldDeferDeauthorize = true
        await businessLogic.performLogOut()
        let signOut = drmAuthorizer.deferredDeauthCompletion
        await fullReset()
        let reset = drmAuthorizer.deferredDeauthCompletion
        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 2, "both flows must ask for a release")
        return (signOut!, reset!)
    }

    /// The connector runs the releases one at a time, so after the first one
    /// succeeds the second finds no activation on the device.
    func testFullReset_DuringASignOutThatAdobeReleases_RecordsNothing() async {
        let answers = await resetDuringSignOut()

        answers.signOut(true, nil)
        answers.reset(false, NSError(domain: NYPLADEPTErrorDomain,
                                     code: NYPLADEPTError.userNotActivated.rawValue))

        XCTAssertEqual(ledger.records, [])
    }

    /// The connector's list can be empty while Adobe still counts the slot.
    func testFullReset_ActivationIsNotListed_RecordsTheActivation() async {
        seedActivated()
        drmAuthorizer.deauthorizeResult = (false, NSError(domain: NYPLADEPTErrorDomain,
                                                          code: NYPLADEPTError.userNotActivated.rawValue))

        await fullReset()

        XCTAssertEqual(ledger.records, expectedRecord)
    }

    /// The same identifiers can name a new activation, so the first reset's
    /// release does not speak for it.
    func testFullReset_ActivatedAgainAfterARelease_NotListedRecordsTheActivation() async {
        seedActivated()
        await fullReset()
        XCTAssertEqual(ledger.records, [], "the first reset must release the activation")
        seedActivated()
        drmAuthorizer.deauthorizeResult = (false, NSError(domain: NYPLADEPTErrorDomain,
                                                          code: NYPLADEPTError.userNotActivated.rawValue))

        await fullReset()

        XCTAssertEqual(ledger.records, expectedRecord)
    }

    func testFullReset_DuringASignOutAndAdobeRefusesBoth_KeepsOneRecord() async {
        let answers = await resetDuringSignOut()

        answers.signOut(false, offline)
        answers.reset(false, offline)

        XCTAssertEqual(ledger.records, expectedRecord)
    }

    // MARK: - After an offline sign-out

    /// Signs out offline, then checks what a Full Reset finds: one record, no
    /// stored identifiers, and the activation still on the device.
    private func signOutOffline() async {
        seedActivated()
        drmAuthorizer.soleActivation = (userID: adobeUserID, deviceID: adobeDeviceID)
        drmAuthorizer.deauthorizeResult = (false, offline)
        await businessLogic.performLogOut()
        for _ in 0..<10_000 where account.userID != nil { await Task.yield() }
        XCTAssertNil(account.userID, "sign-out must clear the identifiers")
        XCTAssertNil(account.deviceID)
        XCTAssertEqual(ledger.records, expectedRecord, "sign-out must record the activation")
    }

    func testFullReset_AfterAnOfflineSignOutAndAdobeReleases_ClearsTheRecord() async {
        await signOutOffline()
        drmAuthorizer.deauthorizeResult = (true, nil)

        await fullReset()

        XCTAssertEqual(drmAuthorizer.deauthorizeArgs.map(\.deviceID), [adobeDeviceID, adobeDeviceID])
        XCTAssertEqual(ledger.records, [])
    }

    func testFullReset_AfterAnOfflineSignOutAndAdobeRefuses_KeepsTheOneRecord() async {
        await signOutOffline()

        await fullReset()

        XCTAssertEqual(drmAuthorizer.deauthorizeArgs.map(\.deviceID), [adobeDeviceID, adobeDeviceID])
        XCTAssertEqual(ledger.records, expectedRecord)
    }

    // MARK: - Next sign-in

    func testSignInAfterFullReset_AdobeRefusedTheRelease_ReleasesTheActivation() async {
        seedActivated()
        drmAuthorizer.deauthorizeResult = (false, offline)
        await fullReset()
        drmAuthorizer.deauthorizeResult = (true, nil)

        businessLogic.saveDRMCredentials(Data(TPPFake.validUserProfileJson.utf8), loggingContext: [:])
        await businessLogic.adobePendingReleaseRetry?.value

        XCTAssertEqual(drmAuthorizer.deauthorizeCallCount, 2)
        XCTAssertEqual(drmAuthorizer.deauthorizeArgs.last?.userID, adobeUserID)
        XCTAssertEqual(drmAuthorizer.deauthorizeArgs.last?.deviceID, adobeDeviceID)
        XCTAssertEqual(ledger.records, [])
    }
    #endif
}
