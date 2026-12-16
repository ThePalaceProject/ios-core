//  AdobePendingReleaseContractTests.swift
//
//  Contract snapshots for the Adobe calls across a sign-out that cannot
//  release the activation, the next sign-in, and the next activation: the
//  release attempt, the recorded pending release, the retry at sign-in, and
//  that a release always comes before an activation.

import XCTest
@testable import Palace
import PalaceBookModel

@MainActor
final class AdobePendingReleaseContractTests: XCTestCase {

    /// Records each RMSDK call with its identifiers and whether credentials
    /// were present, then answers as the base mock does.
    private final class SpyAuthorizer: TPPDRMAuthorizingMock, @unchecked Sendable {
        let log: CallLog
        init(log: CallLog) { self.log = log }

        override func authorize(withVendorID vendorID: String!, username: String!, password: String!,
                                completion: (@Sendable (Bool, Error?, String?, String?) -> Void)!) {
            log.record("adept.authorize", args: ["vendor": vendorID ?? "nil"])
            super.authorize(withVendorID: vendorID, username: username, password: password, completion: completion)
        }

        override func deauthorize(withUsername username: String!, password: String!, userID: String!,
                                  deviceID: String!, completion: (@Sendable (Bool, Error?) -> Void)!) {
            log.record("adept.deauthorize", args: ["userID": userID ?? "nil",
                                                   "deviceID": deviceID ?? "nil",
                                                   "hasCredentials": !(username ?? "").isEmpty && !(password ?? "").isEmpty,
                                                   "answer": deauthorizeResult.success ? "released" : "failed"])
            super.deauthorize(withUsername: username, password: password, userID: userID,
                              deviceID: deviceID, completion: completion)
        }
    }

    private var log: CallLog!
    private var drm: SpyAuthorizer!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var ledger: AdobePendingReleaseLedger!
    private var libraryAccountMock: TPPLibraryAccountMock!
    private var uiDelegate: TPPSignInOutBusinessLogicUIDelegateMock!
    private var networkExecutor: TPPRequestExecutorMock!
    private var businessLogic: TPPSignInBusinessLogic!

    override func setUpWithError() throws {
        try super.setUpWithError()
        TPPUserAccountMock.resetShared()
        log = CallLog()
        drm = SpyAuthorizer(log: log)
        suiteName = "AdobePendingReleaseContractTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        ledger = AdobePendingReleaseLedger(defaults: defaults)
        libraryAccountMock = TPPLibraryAccountMock()
        uiDelegate = TPPSignInOutBusinessLogicUIDelegateMock()
        networkExecutor = TPPRequestExecutorMock()
        businessLogic = TPPSignInBusinessLogic(
            libraryAccountID: libraryAccountMock.tppAccountUUID,
            libraryAccountsProvider: libraryAccountMock,
            urlSettingsProvider: TPPURLSettingsProviderMock(),
            bookRegistry: TPPBookRegistryMock(),
            bookDownloadsCenter: TPPMyBooksDownloadsCenterMock(),
            userAccountProvider: TPPUserAccountMock.self,
            networkExecutor: networkExecutor,
            uiDelegate: uiDelegate,
            drmAuthorizer: drm,
            appNetwork: SignInAppNetworkSpy()
        )
        businessLogic.adobePendingReleases = ledger
    }

    override func tearDownWithError() throws {
        networkExecutor.reset()
        drm.reset()
        businessLogic.userAccount.removeAll()
        defaults.removePersistentDomain(forName: suiteName)
        businessLogic = nil
        networkExecutor = nil
        uiDelegate = nil
        libraryAccountMock = nil
        ledger = nil
        defaults = nil
        drm = nil
        log = nil
        try super.tearDownWithError()
    }

    private func recordLedger(_ step: String) {
        let records = ledger.records
        log.record("ledger", args: ["after": step,
                                    "pending": records.map { "\($0.userID)/\($0.deviceID) retries=\($0.failedRetries)" }
                                        .joined(separator: ",")])
    }

    /// - Parameter detailsLoaded: false signs out as after an offline launch,
    ///   with the library's details not loaded.
    private func signOut(detailsLoaded: Bool = true) async {
        businessLogic.selectedAuthentication = libraryAccountMock.barcodeAuthentication
        businessLogic.updateUserAccount(forDRMAuthorization: true, withBarcode: "1234567890", pin: "0000",
                                        authToken: nil, expirationDate: nil, patron: nil, cookies: nil)
        let account = businessLogic.userAccount as! TPPUserAccountMock
        account.setUserID("adobe-user")
        account.setDeviceID("adobe-device")
        account.setLicensor(["vendor": "NYPL", "clientToken": "Token|user|password"])

        let library = libraryAccountMock.tppAccount
        let loaded = library.loadState
        if !detailsLoaded {
            library._setState(.detailsFailed(.authDocumentFetchFailed(underlyingDescription: "offline")))
        }
        defer { library._setState(loaded) }

        await businessLogic.performLogOut()
        // The end of sign-out is a main-actor task; yielding lets it run
        // without a wall-clock deadline.
        for _ in 0..<10_000 where !uiDelegate.didCallDidFinishDeauthorizing {
            await Task.yield()
        }
        XCTAssertTrue(uiDelegate.didCallDidFinishDeauthorizing, "sign-out did not finish")
    }

    #if FEATURE_DRM_CONNECTOR
    /// The account the activation step runs against, signed in again to the
    /// same library.
    private final class SignedInAccount: AdobeActivationAccount, @unchecked Sendable {
        let libraryUUID: String?
        private let lock = NSLock()
        private var _licensor: [String: Any]?
        private var _ids: (String, String, Int)?
        init(libraryUUID: String, licensor: [String: Any]?) {
            self.libraryUUID = libraryUUID
            self._licensor = licensor
        }
        var userID: String? { lock.withLock { _ids?.0 } }
        var deviceID: String? { lock.withLock { _ids?.1 } }
        var adobeActivationConnectorGeneration: Int? { lock.withLock { _ids?.2 } }
        var licensor: [String: Any]? { lock.withLock { _licensor } }
        func setAdobeActivation(userID: String, deviceID: String, generation: Int) {
            lock.withLock { _ids = (userID, deviceID, generation) }
        }
        func setLicensor(_ licensor: [String: Any]) { lock.withLock { _licensor = licensor } }
    }

    private func activate() async throws {
        let service = AdobeDRMService(activationCoordinator: AdobeActivationCoordinator(), pendingReleases: ledger)
        let account = SignedInAccount(libraryUUID: libraryAccountMock.tppAccountUUID,
                                      licensor: businessLogic.userAccount.licensor)
        try await Self.runActivation(service: service, account: account, drm: drm)
    }

    /// Off the main actor, as the borrow path calls it.
    nonisolated private static func runActivation(service: AdobeDRMService,
                                                  account: SignedInAccount,
                                                  drm: SpyAuthorizer) async throws {
        try await service.ensureDeviceActivated(authorizer: { [drm] in drm }, userAccount: account,
                                                isDRMAvailable: true, refreshLicensor: { nil })
    }

    private var profileData: Data { TPPFake.validUserProfileJson.data(using: .utf8)! }

    /// Offline sign-out, then a sign-in whose release succeeds, then a borrow:
    /// the release goes out at sign-in and the borrow activates once.
    func testOfflineSignOut_ThenSignIn_ThenActivation_CallOrder() async throws {
        drm.deauthorizeResult = (false, NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))
        await signOut()
        recordLedger("sign-out")

        drm.deauthorizeResult = (true, nil)
        businessLogic.saveDRMCredentials(profileData, loggingContext: [:])
        await businessLogic.adobePendingReleaseRetry?.value
        recordLedger("sign-in")

        try await activate()
        recordLedger("activation")

        ContractSnapshot.assert(log, named: "offlineSignOut_signIn_activation")
    }

    /// A sign-out with the library's details not loaded makes the same calls as
    /// any other offline sign-out, so it is held to the same snapshot.
    func testOfflineSignOut_DetailsNotLoaded_MatchesAnOfflineSignOut() async throws {
        drm.deauthorizeResult = (false, NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))
        await signOut(detailsLoaded: false)
        recordLedger("sign-out")
        XCTAssertEqual(networkExecutor.executedRequestURLs, [], "the details were loaded")

        drm.deauthorizeResult = (true, nil)
        businessLogic.saveDRMCredentials(profileData, loggingContext: [:])
        await businessLogic.adobePendingReleaseRetry?.value
        recordLedger("sign-in")

        try await activate()
        recordLedger("activation")

        ContractSnapshot.assert(log, named: "offlineSignOut_signIn_activation")
    }

    /// The release fails again at sign-in, so it is retried before the
    /// activation, then the activation runs.
    func testOfflineSignOut_ThenFailedSignInRelease_RetriesBeforeActivation() async throws {
        drm.deauthorizeResult = (false, nil)
        await signOut()
        recordLedger("sign-out")

        businessLogic.saveDRMCredentials(profileData, loggingContext: [:])
        await businessLogic.adobePendingReleaseRetry?.value
        recordLedger("sign-in")

        drm.deauthorizeResult = (true, nil)
        try await activate()
        recordLedger("activation")

        ContractSnapshot.assert(log, named: "offlineSignOut_failedSignInRelease_activation")
    }
    #endif

    /// A sign-out that releases the activation records nothing.
    func testOnlineSignOut_RecordsNothing() async {
        await signOut()
        recordLedger("sign-out")

        ContractSnapshot.assert(log, named: "onlineSignOut")
    }
}
