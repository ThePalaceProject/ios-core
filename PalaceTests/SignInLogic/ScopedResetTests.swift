//
//  ScopedResetTests.swift
//  PalaceTests
//
//  Locks the contract for `performScopedReset` — the active-library-ONLY reset
//  promoted to Developer Settings (2026-06-08). The whole point of this path
//  (vs the nuclear `performForceReset`) is that it must NOT touch any other
//  library:
//    - per-library book/registry/credential reset (scoped to libraryAccountID)
//    - NO Adobe DRM device deauthorize (device-wide → would break other libs)
//    - web cookies deleted host-precisely, so a sibling library sharing a base
//      domain (the *.palaceproject.io / #1018 collision) is NOT signed out
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
@testable import Palace

@MainActor
final class ScopedResetTests: XCTestCase {

    private let ephemeralKey = TPPSignInBusinessLogic.nextOIDCSessionEphemeralKey
    private var savedDefaults: UserDefaults!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        savedDefaults = TPPSignInBusinessLogic.forceResetUserDefaults
        defaults = Self.testUserDefaults()
        TPPSignInBusinessLogic.forceResetUserDefaults = defaults
    }

    override func tearDown() {
        TPPSignInBusinessLogic.forceResetUserDefaults = savedDefaults
        defaults = nil
        savedDefaults = nil
        super.tearDown()
    }

    // MARK: - hostMatches: the per-library cookie-isolation correctness logic

    /// Exact host match.
    func testHostMatches_exactHost_matches() {
        XCTAssertTrue(
            TPPSignInBusinessLogic.hostMatches("minotaur.dev.palaceproject.io",
                                               ["minotaur.dev.palaceproject.io"]),
            "An exact host must match its own auth-surface host"
        )
    }

    /// Leading-dot cookie domain (`.host`) still matches the host.
    func testHostMatches_leadingDotCookieDomain_matches() {
        XCTAssertTrue(
            TPPSignInBusinessLogic.hostMatches(".minotaur.dev.palaceproject.io",
                                               ["minotaur.dev.palaceproject.io"]),
            "A leading-dot cookie domain must normalize and match the host"
        )
    }

    /// A parent-domain cookie that covers the host is cleared (the cookie
    /// applies to the host, so leaving it would leave the host logged in).
    func testHostMatches_parentDomainCookieCoveringHost_matches() {
        XCTAssertTrue(
            TPPSignInBusinessLogic.hostMatches("dev.palaceproject.io",
                                               ["minotaur.dev.palaceproject.io"]),
            "A parent-domain cookie that covers the target host must be cleared"
        )
    }

    /// THE crown-jewel assertion: a SIBLING library on the same base domain is
    /// NOT matched. minotaur (active) reset must not delete gorgon's cookie.
    /// This is the #1018 *.palaceproject.io collision — the exact reason the
    /// blanket WKWebsiteDataStore wipe over-cleared other libraries.
    func testHostMatches_siblingHostOnSharedBaseDomain_doesNotMatch() {
        XCTAssertFalse(
            TPPSignInBusinessLogic.hostMatches("gorgon.staging.palaceproject.io",
                                               ["minotaur.dev.palaceproject.io"]),
            "A sibling library's host on the SAME base domain must NOT match — resetting the active library must not sign the patron out of other libraries"
        )
    }

    /// Guards the dot-boundary in the parent-domain arm (`host.hasSuffix("." +
    /// normalized)`). Dropping the leading "." would let a raw suffix
    /// ("aceproject.io" of "palaceproject.io") match and over-clear — the
    /// `*.palaceproject.io` collision this primitive exists to prevent.
    func testHostMatches_rawSuffixWithoutDotBoundary_doesNotMatch() {
        XCTAssertFalse(
            TPPSignInBusinessLogic.hostMatches("aceproject.io", ["palaceproject.io"]),
            "A cookie domain that is a raw (non-dot-boundary) suffix of the target host must NOT match — dropping the dot-boundary re-introduces *.palaceproject.io over-clearing"
        )
    }

    /// An unrelated domain is never matched.
    func testHostMatches_unrelatedDomain_doesNotMatch() {
        XCTAssertFalse(
            TPPSignInBusinessLogic.hostMatches("login.example.com",
                                               ["minotaur.dev.palaceproject.io"]),
            "An unrelated cookie domain must not be cleared"
        )
    }

    /// Empty target set never matches anything (basic-auth library, no web surface).
    func testHostMatches_emptyHostSet_neverMatches() {
        XCTAssertFalse(
            TPPSignInBusinessLogic.hostMatches("anything.example.com", []),
            "With no auth-surface hosts there is nothing to clear"
        )
    }

    // MARK: - webHostsToClear

    /// Nil account (cold launch / not found) yields no hosts — the web step
    /// becomes a no-op rather than falling back to a blanket wipe.
    func testWebHostsToClear_nilAccount_isEmpty() {
        XCTAssertEqual(
            TPPSignInBusinessLogic.webHostsToClear(for: nil), [],
            "A nil account must produce an empty host set (no blanket wipe fallback)"
        )
    }

    // MARK: - performScopedReset behavioral contract

    /// The scoped reset clears THIS library's books/registry/credentials and
    /// sets the one-shot ephemeral flag — but does NOT deauthorize Adobe DRM
    /// (device-wide) and does NOT touch other libraries.
    func testPerformScopedReset_resetsActiveLibraryOnly_andSkipsDRMDeauthorize() {
        let provider = TPPLibraryAccountMock()
        let spyUserAccount = TPPUserAccountMock()
        // account("") → nil, so the FCM + WKWebsite system calls are skipped;
        // we assert the spy-observable per-library contract deterministically.
        provider.userAccountResolver = { (_: String) in spyUserAccount }

        let registry = TPPBookRegistryMock()
        let downloads = TPPMyBooksDownloadsCenterMock()
        let drm = TPPDRMAuthorizingMock()

        let sut = TPPSignInBusinessLogic(
            libraryAccountID: "",
            libraryAccountsProvider: provider,
            urlSettingsProvider: TPPURLSettingsProviderMock(),
            bookRegistry: registry,
            bookDownloadsCenter: downloads,
            userAccountProvider: TPPUserAccountProviderMock.self,
            networkExecutor: TPPRequestExecutorMock(),
            uiDelegate: nil,
            drmAuthorizer: drm,
            appNetwork: SignInAppNetworkSpy()
        )

        let done = expectation(description: "scoped reset completes")
        sut.performScopedReset { done.fulfill() }
        wait(for: [done], timeout: 5)

        XCTAssertEqual(downloads.resetCalledLibraryIDs, [""],
                       "Downloads must be reset for the active library exactly once")
        XCTAssertEqual(registry.resetCalledLibraryIDs, [""],
                       "Registry must be reset for the active library exactly once")
        XCTAssertEqual(spyUserAccount.removeAllCallCount, 1,
                       "This library's credentials must be cleared exactly once")
        XCTAssertFalse(drm.deauthorizeWasCalled,
                       "Scoped reset must NOT deauthorize Adobe DRM — that is device-wide and would break OTHER libraries. Only Full Reset deauthorizes.")
        XCTAssertTrue(defaults.bool(forKey: ephemeralKey),
                      "Scoped reset must arm the one-shot ephemeral-OIDC flag for the next sign-in")
    }

    /// Full reset clears the cache of the app-wide executor the business logic
    /// was built with, so stale authenticated feeds are not served afterwards.
    func testPerformForceReset_clearsTheInjectedAppNetworkCache() async {
        let provider = TPPLibraryAccountMock()
        let spyUserAccount = TPPUserAccountMock()
        // account("") → nil, so the FCM call is skipped.
        provider.userAccountResolver = { (_: String) in spyUserAccount }
        let appNetwork = SignInAppNetworkSpy()

        let sut = TPPSignInBusinessLogic(
            libraryAccountID: "",
            libraryAccountsProvider: provider,
            urlSettingsProvider: TPPURLSettingsProviderMock(),
            bookRegistry: TPPBookRegistryMock(),
            bookDownloadsCenter: TPPMyBooksDownloadsCenterMock(),
            userAccountProvider: TPPUserAccountProviderMock.self,
            networkExecutor: TPPRequestExecutorMock(),
            uiDelegate: nil,
            drmAuthorizer: nil,
            appNetwork: appNetwork,
            websiteDataClearing: WebsiteDataClearingSpy(completesImmediately: true)
        )

        await withCheckedContinuation { done in sut.performForceReset { done.resume() } }

        XCTAssertEqual(appNetwork.clearCacheCount, 1)
        XCTAssertEqual(spyUserAccount.removeAllCallCount, 1, "precondition: the reset reached the credential wipe")
    }

    /// Full reset reports completion only after the web-data wipe has finished,
    /// so the "Reset complete" alert never shows while web sessions survive.
    func testPerformForceReset_completesOnlyAfterWebsiteDataRemovalFinishes() async {
        let provider = TPPLibraryAccountMock()
        provider.userAccountResolver = { (_: String) in TPPUserAccountMock() }
        let clearer = WebsiteDataClearingSpy(completesImmediately: false)

        let sut = TPPSignInBusinessLogic(
            libraryAccountID: "",
            libraryAccountsProvider: provider,
            urlSettingsProvider: TPPURLSettingsProviderMock(),
            bookRegistry: TPPBookRegistryMock(),
            bookDownloadsCenter: TPPMyBooksDownloadsCenterMock(),
            userAccountProvider: TPPUserAccountProviderMock.self,
            networkExecutor: TPPRequestExecutorMock(),
            uiDelegate: nil,
            drmAuthorizer: nil,
            appNetwork: SignInAppNetworkSpy(),
            websiteDataClearing: clearer
        )

        var completed = false
        var onCompleted: (() -> Void)?
        sut.performForceReset {
            completed = true
            onCompleted?()
        }
        // Let any main-queue hop the reset scheduled run before checking.
        await Task.yield()
        await withCheckedContinuation { drained in DispatchQueue.main.async { drained.resume() } }

        XCTAssertEqual(clearer.removeAllCallCount, 1, "The reset must wipe the web data store exactly once")
        XCTAssertFalse(completed, "The reset must not complete while the web-data removal is still running")

        // Joined on the reset's own completion, which the release triggers.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            if completed { done.resume(); return }
            onCompleted = { done.resume() }
            clearer.finishPendingRemovals()
        }

        XCTAssertTrue(completed)
    }

    // MARK: - Full reset releases only a recorded activation

    private func forceReset(userID: String?, deviceID: String?,
                            sole: (userID: String, deviceID: String)? = nil) async -> TPPDRMAuthorizingMock {
        let provider = TPPLibraryAccountMock()
        let account = TPPUserAccountMock()
        account.setLicensor(["vendor": "V", "clientToken": "PALACE|123|patron-1|sig"])
        if let userID { account.setUserID(userID) }
        if let deviceID { account.setDeviceID(deviceID) }
        provider.userAccountResolver = { (uuid: String) in uuid.isEmpty ? account : TPPUserAccountMock(libraryUUID: uuid) }
        let drm = TPPDRMAuthorizingMock()
        drm.soleActivation = sole

        let sut = TPPSignInBusinessLogic(
            libraryAccountID: "",
            libraryAccountsProvider: provider,
            urlSettingsProvider: TPPURLSettingsProviderMock(),
            bookRegistry: TPPBookRegistryMock(),
            bookDownloadsCenter: TPPMyBooksDownloadsCenterMock(),
            userAccountProvider: TPPUserAccountProviderMock.self,
            networkExecutor: TPPRequestExecutorMock(),
            uiDelegate: nil,
            drmAuthorizer: drm,
            appNetwork: SignInAppNetworkSpy(),
            websiteDataClearing: WebsiteDataClearingSpy(completesImmediately: true)
        )

        sut.adobeUnrecordedRelease.libraryIDsOnDevice = { [] }

        await withCheckedContinuation { done in sut.performForceReset { done.resume() } }
        await sut.adobeUnrecordedRelease.resetRelease?.value
        return drm
    }

    /// An account updated from a version that left no stored identifiers
    /// still releases the device's only activation.
    func testPerformForceReset_NoRecordAndOnlyActivationOnDevice_ReleasesThatActivation() async {
        let drm = await forceReset(userID: nil, deviceID: nil,
                                   sole: (userID: "adobe-user", deviceID: "adobe-device"))

        XCTAssertEqual(drm.deauthorizeArgs.map(\.userID), ["adobe-user"])
        XCTAssertEqual(drm.deauthorizeArgs.map(\.deviceID), ["adobe-device"])
    }

    func testPerformForceReset_WithRecordedActivation_ReleasesThatActivation() async {
        let drm = await forceReset(userID: "adobe-user", deviceID: "adobe-device")

        XCTAssertEqual(drm.deauthorizeArgs.map(\.userID), ["adobe-user"])
        XCTAssertEqual(drm.deauthorizeArgs.map(\.deviceID), ["adobe-device"])
    }

    /// The connector releases nothing without both identifiers and reports
    /// failure, so the reset does not make the call.
    func testPerformForceReset_WithoutADeviceID_DoesNotAskAdobeToRelease() async {
        let drm = await forceReset(userID: "adobe-user", deviceID: nil)

        XCTAssertEqual(drm.deauthorizeCallCount, 0)
    }
}

/// Records web-data wipes. When `completesImmediately` is false it holds each
/// completion until `finishPendingRemovals()` runs.
@MainActor
private final class WebsiteDataClearingSpy: WebsiteDataClearing {
    private let completesImmediately: Bool
    private(set) var removeAllCallCount = 0
    private var pending: [@Sendable () -> Void] = []

    init(completesImmediately: Bool) {
        self.completesImmediately = completesImmediately
    }

    func removeAllWebsiteData(completion: @escaping @Sendable () -> Void) {
        removeAllCallCount += 1
        if completesImmediately {
            completion()
        } else {
            pending.append(completion)
        }
    }

    func finishPendingRemovals() {
        let completions = pending
        pending.removeAll()
        completions.forEach { $0() }
    }
}
