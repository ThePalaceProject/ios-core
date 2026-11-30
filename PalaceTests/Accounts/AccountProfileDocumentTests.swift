//
//  AccountProfileDocumentTests.swift
//  PalaceTests
//
//  Tests for Account+profileDocument.swift: getProfileDocument.
//  Covers High-priority coverage gap: getProfileDocument.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
import PalaceCatalog
import PalaceLogging
@testable import Palace

@MainActor
final class AccountProfileDocumentTests: XCTestCase {

    private var mockImageCache: MockImageCache!

    override func setUp() {
        super.setUp()
        mockImageCache = MockImageCache()
    }

    override func tearDown() {
        mockImageCache = nil
        super.tearDown()
    }

    // MARK: - getProfileDocument Tests

    func testGetProfileDocument_WithNilDetails_CompletesWithNil() async {
        let publication = OPDS2Publication(
            links: [],
            metadata: OPDS2Publication.Metadata(
                updated: Date(),
                description: nil,
                id: "urn:uuid:test-profile",
                title: "Test Library"
            ),
            images: nil
        )
        let account = Account(publication: publication, imageCache: mockImageCache)
        XCTAssertNil(account.details)

        let profileDocument = await account.getProfileDocument()

        XCTAssertNil(profileDocument, "Should return nil when details is nil")
    }

    /// F-007 regression guard: anonymous Palace Bookshelf was hitting
    /// `/patrons/me/` on every cold launch and getting a 401 because
    /// `getProfileDocument` fired the request whenever the auth document
    /// declared a `userProfileUrl`, regardless of whether the current user
    /// had credentials; gated in a single chokepoint at the Account extension
    /// (Palace/Accounts/Library/Account+profileDocument.swift).
    func testGetProfileDocument_WhenUserAccountHasNoCredentials_CompletesWithNil_DoesNotFetch() async {
        let uuid = "urn:uuid:f007-no-creds-\(UUID().uuidString)"
        let publication = OPDS2Publication(
            links: [],
            metadata: OPDS2Publication.Metadata(
                updated: Date(),
                description: nil,
                id: uuid,
                title: "F-007 Test Library"
            ),
            images: nil
        )
        let account = Account(publication: publication, imageCache: mockImageCache)

        let json: [String: Any] = [
            "id": uuid,
            "title": "F-007 Test Library",
            "links": [
                ["rel": "http://librarysimplified.org/terms/rel/user-profile",
                 "href": "https://example.invalid/patrons/me/",
                 "type": "vnd.librarysimplified/user-profile+json"]
            ],
            "authentication": []
        ]
        let data = try! JSONSerialization.data(withJSONObject: json)
        let authDoc = try! OPDS2AuthenticationDocument.fromData(data)
        account.authenticationDocument = authDoc

        XCTAssertNotNil(account.details?.userProfileUrl,
                        "Test setup precondition: auth doc must declare a user-profile URL.")

        let profileDocument = await account.getProfileDocument()

        // No wall-clock bound: elapsed time held whether or not a request went
        // out, so it never distinguished the gate from a fast network. The
        // seam-driven cases below assert the absence of a request directly.
        XCTAssertNil(profileDocument,
                     "Gate must short-circuit when no credentials are stored.")
    }

    // MARK: - The gate decision (states x events, asserted directly)
    //
    // These assert the PREDICATE, not `getProfileDocument`, and that is
    // deliberate: the decision is worth pinning on its own, in every
    // combination, without dragging networking in. They are NOT the only guard
    // — `getProfileDocument` now takes `performRequest:` and `userAccount:`
    // seams and is driven in both directions below.
    // The F-007 test above cannot detect a deleted credentials gate on its own:
    // `https://example.invalid/` fails DNS fast enough to satisfy both a nil
    // result and a sub-second bound whether or not the request was sent.
    // The decision is therefore lifted into `canAuthenticateProfileRequest`
    // where it can genuinely be falsified, and these four cases are its
    // complete truth table.

    /// Usable credentials: the only cell that may reach the network.
    func testCanAuthenticate_WithValidUnexpiredCredentials_IsTrue() {
        XCTAssertTrue(
            Account.canAuthenticateProfileRequest(hasCredentials: true,
                                                  tokenHasExpired: false,
                                                  tokenRefreshWillRepair: false),
            "Usable credentials must reach /patrons/me/ — otherwise profile fetch, "
            + "and with it FCM device registration, is dead for every signed-in patron.")
    }

    /// Expired AND unrepairable: the only cell the expiry arm may block.
    func testCanAuthenticate_WithExpiredTokenThatCannotBeRefreshed_IsFalse() {
        XCTAssertFalse(
            Account.canAuthenticateProfileRequest(hasCredentials: true,
                                                  tokenHasExpired: true,
                                                  tokenRefreshWillRepair: false),
            "An expired token with no refresh available is a doomed request: it takes a "
            + "401 nothing can repair, and marks the credential stale on the way.")
    }

    /// Expired but repairable — MUST be sent.
    ///
    /// This is the regression the first version of this change introduced. The
    /// reactive 401 path (`TPPNetworkResponder.handleExpiredTokenIfNeeded` →
    /// `refreshTokenAndResume` → `setAuthToken`, which writes `.loggedIn`) repairs
    /// exactly this credential and re-drives the task, so the fetch succeeds today.
    /// Blocking it deletes a working repair — and it can only fire here, since a
    /// non-nil expiry is written by the barcode/PIN→token exchange, the very shape
    /// the refresh can repair.
    func testCanAuthenticate_WithExpiredTokenThatRefreshWillRepair_IsTrue() {
        XCTAssertTrue(
            Account.canAuthenticateProfileRequest(hasCredentials: true,
                                                  tokenHasExpired: true,
                                                  tokenRefreshWillRepair: true),
            "An expired token the reactive 401 refresh can repair MUST still be sent — "
            + "blocking it removes a repair that works today and strands the fetch.")
    }

    /// The original F-007 case, now actually asserted.
    func testCanAuthenticate_WithNoCredentials_IsFalse() {
        XCTAssertFalse(
            Account.canAuthenticateProfileRequest(hasCredentials: false,
                                                  tokenHasExpired: false,
                                                  tokenRefreshWillRepair: false),
            "Anonymous libraries advertise a userProfileUrl but store no credentials; "
            + "firing anyway is the /patrons/me/ 401 storm of PP-4164 / F-007.")
    }

    /// Absence of credentials is decisive over BOTH other inputs.
    /// Pinned so the predicate cannot be rewritten to ignore `hasCredentials`.
    func testCanAuthenticate_WithNoCredentials_IsFalseRegardlessOfTokenState() {
        for expired in [true, false] {
            for repairable in [true, false] {
                XCTAssertFalse(
                    Account.canAuthenticateProfileRequest(hasCredentials: false,
                                                          tokenHasExpired: expired,
                                                          tokenRefreshWillRepair: repairable),
                    "No credentials must be decisive (expired: \(expired), repairable: \(repairable))")
            }
        }
    }

    /// The 8th cell: expired + repairable + NO credentials.
    /// Pinned so `hasCredentials` cannot be dropped from the predicate — with
    /// only 7 cells asserted, `!tokenHasExpired || tokenRefreshWillRepair` alone
    /// would pass everything else.
    func testCanAuthenticate_NoCredentialsExpiredAndRepairable_IsFalse() {
        XCTAssertFalse(
            Account.canAuthenticateProfileRequest(hasCredentials: false,
                                                  tokenHasExpired: true,
                                                  tokenRefreshWillRepair: true),
            "There is nothing to refresh without credentials — absence is decisive over repairability")
    }

    /// Credentials present, token not expired, refresh would repair. Reachable
    /// via the `isOAuthAndNeedsRefresh` arm; catches `||` regressing to `!=`.
    func testCanAuthenticate_credentialsUnexpiredAndRepairable_IsTrue() {
        XCTAssertTrue(
            Account.canAuthenticateProfileRequest(hasCredentials: true,
                                                  tokenHasExpired: false,
                                                  tokenRefreshWillRepair: true),
            "An unexpired credential must reach the network regardless of repairability — "
            + "this is the cell I twice claimed to have added and twice added a duplicate of")
    }

    // MARK: - The gate is REACHED (not just correct)

    // Source-text lints catch deletion of the gate, never an early return
    // inserted above it (e.g. `if userAccount.authTokenHasExpired { completion(nil); return }`).
    // Only observing whether the request was issued catches that.

    /// Builds an account whose auth document declares a user-profile URL.
    private func accountWithProfileURL(uuid: String) -> Account {
        let publication = OPDS2Publication(
            links: [],
            metadata: OPDS2Publication.Metadata(
                updated: Date(), description: nil, id: uuid, title: "Seam Test Library"),
            images: nil
        )
        let account = Account(publication: publication, imageCache: mockImageCache)
        let json: [String: Any] = [
            "id": uuid,
            "title": "Seam Test Library",
            "links": [
                ["rel": "http://librarysimplified.org/terms/rel/user-profile",
                 "href": "https://example.invalid/patrons/me/",
                 "type": "vnd.librarysimplified/user-profile+json"]
            ],
            "authentication": []
        ]
        let data = try! JSONSerialization.data(withJSONObject: json)
        account.authenticationDocument = try! OPDS2AuthenticationDocument.fromData(data)
        return account
    }

    /// The gate must be REACHED, and when it blocks, no request may be issued.
    ///
    /// The older F-007 guard asserted a nil document and sub-second timing
    /// against `example.invalid`, both of which hold whether or not the request
    /// goes out. Observing the request directly closes that gap.
    func testGetProfileDocument_withoutCredentials_issuesNoRequest() async {
        let account = accountWithProfileURL(uuid: "urn:uuid:seam-no-creds-\(UUID().uuidString)")
        XCTAssertNotNil(account.details?.userProfileUrl,
                        "Precondition: the auth doc must declare a profile URL, or this proves nothing")

        let issued = RequestRecorder()
        var completions: [UserProfileDocument?] = []

        // No expectation and no deadline: the call is awaited, so there is
        // nothing to time out on and nothing to starve under parallel
        // simulator clones (STARVE-001). The blocked path returns `nil` before
        // it reaches `performRequest`, so the assertions below read a settled
        // result rather than a sampled one.
        completions.append(await account.getProfileDocument(performRequest: { request, _ in
            issued.record(request)
            return .failure(NSError(domain: "unused", code: 0), nil)
        }))

        // No `completions.count == 1`: this test appends once itself and an
        // awaited return cannot fire zero or twice, so that assertion could not
        // fail. The callback form it replaced observed the PRODUCTION
        // completion, where the count was a real question.
        XCTAssertNil(completions.first ?? nil, "A blocked request yields no profile document")
        XCTAssertTrue(issued.values.isEmpty,
                      "With no credentials the gate must block BEFORE the network. A request here is the "
                      + "/patrons/me/ 401 storm of PP-4164 / F-007 — and it is observable now, where the "
                      + "old timing-based guard could not see it.")
    }

    /// An expired-but-refreshable token must still issue the request: the
    /// reactive 401 path refreshes the token and re-drives the task, so blocking
    /// here (e.g. an inserted `if userAccount.authTokenHasExpired { ... return }`)
    /// would drop a repair that works. The no-credentials test above cannot
    /// catch that, because there `authTokenHasExpired` is false.
    func testGetProfileDocument_expiredButRefreshableToken_ISSUESTheRequest() async {
        let uuid = "urn:uuid:seam-expired-refreshable-\(UUID().uuidString)"
        let account = accountWithProfileURL(uuid: uuid)
        // Not a constructor non-nil check. `details?.userProfileUrl` is an
        // optional chain over a PARSED auth document and is genuinely nil when
        // the fixture's JSON stops declaring the profile link — which is the
        // regression this pins, since `getProfileDocument` then returns at its
        // first guard and the request assertion below would fail for a reason
        // that has nothing to do with the gate.
        //
        // The rule matches on `let x = f(...)` followed by XCTAssertNotNil, and
        // it is inconsistent here: the identical assertion in
        // testGetProfileDocument_withoutCredentials_issuesNoRequest escapes only
        // because its argument interpolates `\(UUID().uuidString)`, whose inner
        // `)` stops the rule's `[^)]*`. Suppressed rather than deleted; deleting
        // the precondition to satisfy a regex artifact is the wrong trade.
        //
        // The marker is INERT, and cannot be otherwise for this rule. Measured on a
        // three-case fixture rather than reasoned:
        //
        //   let -> assert, no comment                  FLUFF-003 FIRES
        //   `// lint-ignore: FLUFF-003` interposed     silent
        //   `// lint-ignore: ZZZZ-999`  interposed     silent   <- the tell
        //
        // The third case is the one that settles it: a marker naming a rule that
        // does not exist suppresses just as well, so the COMMENT is the suppressor,
        // not the marker. FLUFF-003 matches `let x = f(...)\s*\n\s*XCTAssertNotNil(`,
        // and `\s*\n\s*` is whitespace only — any interposed line breaks it, and a
        // marker IS an interposed line. Detection and suppression are therefore
        // mutually exclusive here: placing the marker destroys the pattern that
        // would trigger the rule it suppresses.
        //
        // It is kept, adjacent to the assertion, because that is where
        // `line_has_lint_ignore()` looks (the flagged line and the one above it) and
        // where it would take effect if the rule were ever tightened to see through
        // comments. It is documentation of intent today, not a working control —
        // and saying so is the point, since a control that reads as load-bearing
        // while doing nothing is the defect class this whole branch is about.
        // lint-ignore: FLUFF-003
        XCTAssertNotNil(account.details?.userProfileUrl,
                        "Precondition: the auth doc must declare a profile URL, or this proves nothing")

        let user = TPPUserAccountTestFactory.makeIsolated()
        user.setAuthDefinitionWithoutUpdate(
            authDefinition: tokenAuthDefinition(tokenURL: "https://example.invalid/token"))
        user.setAuthToken("expired-bearer-token",
                          barcode: "1234567890",
                          pin: "1234",
                          expirationDate: Date(timeIntervalSinceNow: -3600))

        // Precondition the whole test rests on: this is the expired-BUT-REPAIRABLE
        // cell. If any of these drifts, the test would pass for the wrong reason.
        XCTAssertTrue(user.hasCredentials(), "Precondition: credentials are present")
        XCTAssertTrue(user.authTokenHasExpired, "Precondition: the token has expired")
        XCTAssertTrue(user.isTokenRefreshRequired(),
                      "Precondition: a refresh CAN repair this — that is what makes blocking it a regression")

        let issued = RequestRecorder()
        _ = await account.getProfileDocument(performRequest: { request, _ in
            issued.record(request)
            return .failure(NSError(domain: "unused", code: 0), nil)
        }, userAccount: user)

        XCTAssertEqual(issued.values.count, 1,
                       "An expired token a refresh can repair MUST still be sent: the 401 path refreshes and "
                       + "re-drives the task, so blocking here deletes a working repair (the round-2 regression). "
                       + "Zero requests means an `if authTokenHasExpired` slipped in above the gate.")
        XCTAssertEqual(issued.values.first?.url?.absoluteString, "https://example.invalid/patrons/me/",
                       "and it must be THIS library's profile URL")
    }

    /// The other side of the same cell, so the pair brackets the gate.
    ///
    /// Expired AND unrepairable (no tokenURL, so no refresh can fix it) must be
    /// blocked. Without this, widening the gate to always-allow would pass.
    func testGetProfileDocument_expiredAndUnrepairableToken_issuesNoRequest() async {
        let uuid = "urn:uuid:seam-expired-unrepairable-\(UUID().uuidString)"
        let account = accountWithProfileURL(uuid: uuid)

        let user = TPPUserAccountTestFactory.makeIsolated()
        user.setAuthDefinitionWithoutUpdate(authDefinition: tokenAuthDefinition(tokenURL: nil))
        user.setAuthToken("expired-bearer-token",
                          barcode: "1234567890",
                          pin: "1234",
                          expirationDate: Date(timeIntervalSinceNow: -3600))

        XCTAssertTrue(user.hasCredentials(), "Precondition: credentials are present")
        XCTAssertTrue(user.authTokenHasExpired, "Precondition: the token has expired")
        XCTAssertFalse(user.isTokenRefreshRequired(),
                       "Precondition: NO refresh can repair this — no token URL to refresh against")

        let issued = RequestRecorder()
        _ = await account.getProfileDocument(performRequest: { request, _ in
            issued.record(request)
            return .failure(NSError(domain: "unused", code: 0), nil)
        }, userAccount: user)

        XCTAssertTrue(issued.values.isEmpty,
                      "An expired token nothing can repair must NOT be sent — its 401 returns the OPDS auth "
                      + "document the app reads back as \"signed out\", which is the defect this gate exists for.")
    }

    // MARK: - enableTokenRefresh reaches the executor (PP-3649)

    /// The gate above deliberately lets an EXPIRED-but-repairable token through
    /// on the reasoning that a refresh will fix it. Nothing was doing the
    /// fixing on the way IN: every caller hardcoded `enableTokenRefresh: false`,
    /// so the expired bearer went out as-is and the repair was left entirely to
    /// the reactive 401 path — which, for the Adobe borrow, means a 401 on
    /// `/patrons/me/`, a `markCredentialsStale`, and a licensor refresh that
    /// silently falls back to the stale stored token. That is the PP-3649 case
    /// the fix is FOR, so the fix would have missed it.
    ///
    /// The flag is threaded through the seam rather than read inside the
    /// production-only closure precisely so this is observable. A flag only the
    /// un-injectable branch consults is a flag no test can be wrong about.
    func testGetProfileDocument_defaultsToNoTokenRefresh() async {
        let account = accountWithProfileURL(uuid: "urn:uuid:seam-refresh-default-\(UUID().uuidString)")
        let user = TPPUserAccountTestFactory.makeIsolated()
        user.setBarcode("1234567890", PIN: "1234")

        let flags = RefreshFlagRecorder()
        _ = await account.getProfileDocument(performRequest: { _, refresh in
            flags.record(refresh)
            return .failure(NSError(domain: "unused", code: 0), nil)
        }, userAccount: user)

        XCTAssertEqual(flags.values, [false],
                       "background profile polls (NotificationService, LibrariesSectionViewModel) must not "
                       + "spend a token exchange; only the borrow path opts in")
    }

    func testGetProfileDocument_borrowPathOptIn_reachesTheExecutor() async {
        let account = accountWithProfileURL(uuid: "urn:uuid:seam-refresh-optin-\(UUID().uuidString)")
        let user = TPPUserAccountTestFactory.makeIsolated()
        user.setBarcode("1234567890", PIN: "1234")

        let flags = RefreshFlagRecorder()
        _ = await account.getProfileDocument(performRequest: { _, refresh in
            flags.record(refresh)
            return .failure(NSError(domain: "unused", code: 0), nil)
        }, userAccount: user, enableTokenRefresh: true)

        XCTAssertEqual(flags.values, [true],
                       "the caller asked for a proactive refresh and the executor never heard about it — "
                       + "the Adobe licensor refresh would fetch with an expired bearer and 401")
    }

    // MARK: - isTokenRefreshRequired: the gate's repairability input

    // The helper's first line is `guard let authDefinition else { return false }`
    // and production always passes non-nil, so these tests use real definitions:
    // token-auth for the `isToken` branch, and an OAuth fixture for the non-token
    // arm below `if authDefinition.isToken`.

    /// Builds a token-auth definition the way the contract tests do.
    private func tokenAuthDefinition(tokenURL: String?) -> AccountDetails.Authentication {
        // `tokenURL` is read from a LINKS array (`rel == "authenticate"`), not a
        // top-level key — my first fixture used the wrong shape and the guard
        // below caught it rather than letting the test pass through the helper's
        // early return.
        let links = tokenURL.map { """
        , "links": [{ "rel": "authenticate", "href": "\($0)" }]
        """ } ?? ""
        let json = """
        {
          "type": "http://thepalaceproject.org/authtype/basic-token",
          "description": "Token auth"\(links)
        }
        """
        let docAuth = try! JSONDecoder().decode(
            OPDS2AuthenticationDocument.Authentication.self,
            from: Data(json.utf8)
        )
        return AccountDetails.Authentication(auth: docAuth)
    }

    /// Builds an OAuth-with-intermediary definition, which is NOT `isToken`.
    ///
    /// This is the only way to reach the arm below `if authDefinition.isToken`.
    /// Every other fixture in this file is token-auth or nil.
    private func oauthAuthDefinition(tokenURL: String?) -> AccountDetails.Authentication {
        let links = tokenURL.map { """
        , "links": [{ "rel": "authenticate", "href": "\($0)" }]
        """ } ?? ""
        let json = """
        {
          "type": "http://librarysimplified.org/authtype/OAuth-with-intermediary",
          "description": "OAuth intermediary"\(links)
        }
        """
        let docAuth = try! JSONDecoder().decode(
            OPDS2AuthenticationDocument.Authentication.self,
            from: Data(json.utf8)
        )
        return AccountDetails.Authentication(auth: docAuth)
    }

    /// The non-token branch, driven to `true` by the only route that can reach it.
    ///
    /// My first version of this test aimed at the `isOAuthAndNeedsRefresh` term
    /// and failed its own precondition guard, which turned out to be a finding
    /// rather than a bad fixture: that term is
    /// `isOauth && !hasAuthToken && tokenURL != nil`, and `tokenURL` is assigned
    /// a non-nil value in exactly ONE arm of `AccountDetails.Authentication`'s
    /// initialiser — `case .token` (`Account.swift:189`). Every other arm,
    /// `.oauthIntermediary` included, sets it to nil; the OAuth link is parsed
    /// into `oauthIntermediaryUrl` instead. So `isOauth` IMPLIES `tokenURL == nil`,
    /// the conjunct is always false, and the branch reduces in practice to
    /// `tokenExpired && hasCredentials`.
    ///
    /// Nothing can reach the arm through a term that cannot be true, so this
    /// drives the reachable route instead — a non-token definition with an EXPIRED token
    /// credential — so the branch is genuinely pinned.
    ///
    /// The dead conjunct is NOT touched here: `isTokenRefreshRequired` is
    /// pre-existing and this PR only calls it. Removing it is its own change.
    func testIsTokenRefreshRequired_nonTokenAuthWithExpiredTokenCredential_isTrue() {
        let auth = oauthAuthDefinition(tokenURL: "https://example.invalid/authenticate")
        guard auth.isOauth, !auth.isToken else {
            return XCTFail("Fixture is not OAuth-with-intermediary — the test would take the isToken "
                           + "branch or the early return and prove nothing")
        }
        XCTAssertNil(auth.tokenURL,
                     "Documents the finding above: OAuth never carries a tokenURL, so the "
                     + "`isOAuthAndNeedsRefresh` conjunct in production is unreachable")

        XCTAssertTrue(
            UserAccountAuthHelper.isTokenRefreshRequired(
                authDefinition: auth,
                credentials: .token(authToken: "expired", barcode: "1234567890", pin: "1234",
                                    expirationDate: Date(timeIntervalSinceNow: -3600)),
                username: "1234567890",
                pin: "1234"),
            "A non-token definition holding an EXPIRED token credential is repairable — this is the "
            + "only way the non-token branch returns true, and it was previously unreached")
    }

    /// The same branch, driven to `false`, so the pair brackets it.
    ///
    /// An unexpired credential on the same non-token definition must report
    /// false. Hard-coding this branch to `true` fails here; hard-coding it to
    /// `false` fails the test above.
    func testIsTokenRefreshRequired_nonTokenAuthWithUnexpiredCredential_isFalse() {
        let auth = oauthAuthDefinition(tokenURL: "https://example.invalid/authenticate")
        guard auth.isOauth, !auth.isToken else {
            return XCTFail("Fixture is not OAuth-with-intermediary")
        }

        XCTAssertFalse(
            UserAccountAuthHelper.isTokenRefreshRequired(
                authDefinition: auth,
                credentials: .token(authToken: "live", barcode: "1234567890", pin: "1234",
                                    expirationDate: Date(timeIntervalSinceNow: 3600)),
                username: "1234567890",
                pin: "1234"),
            "Nothing needs repairing while the credential is still valid")
    }

    /// THE case the whole narrowing rests on: an expired token that CAN be
    /// refreshed must report repairable, so the gate lets the request through
    /// and the reactive 401 repair runs. Nothing previously reached this.
    func testIsTokenRefreshRequired_expiredTokenWithTokenURLAndBarcodePIN_isTrue() {
        let auth = tokenAuthDefinition(tokenURL: "https://example.invalid/token")
        guard auth.isToken, auth.tokenURL != nil else {
            return XCTFail("Fixture did not produce a token auth definition with a tokenURL — "
                           + "the test would otherwise pass through the early return and prove nothing")
        }

        XCTAssertTrue(
            UserAccountAuthHelper.isTokenRefreshRequired(
                authDefinition: auth,
                credentials: .token(authToken: "t", barcode: "b", pin: "p",
                                    expirationDate: Date(timeIntervalSinceNow: -60)),
                username: "b",
                pin: "p"),
            "An expired token with a tokenURL, barcode and PIN IS repairable — this is the input that "
            + "keeps the gate from deleting the working reactive refresh")
    }

    /// Same credential, no tokenURL: not repairable, so the gate legitimately blocks.
    func testIsTokenRefreshRequired_expiredTokenWithoutTokenURL_isFalse() {
        XCTAssertFalse(
            UserAccountAuthHelper.isTokenRefreshRequired(
                authDefinition: tokenAuthDefinition(tokenURL: nil),
                credentials: .token(authToken: "t", barcode: "b", pin: "p",
                                    expirationDate: Date(timeIntervalSinceNow: -60)),
                username: "b",
                pin: "p"),
            "With no tokenURL there is nothing to refresh against — the residual case where blocking is right")
    }

    /// An UNEXPIRED token needs no refresh — pins the expiry direction.
    func testIsTokenRefreshRequired_unexpiredToken_isFalse() {
        XCTAssertFalse(
            UserAccountAuthHelper.isTokenRefreshRequired(
                authDefinition: tokenAuthDefinition(tokenURL: "https://example.invalid/token"),
                credentials: .token(authToken: "t", barcode: "b", pin: "p",
                                    expirationDate: Date(timeIntervalSinceNow: 3600)),
                username: "b",
                pin: "p"),
            "A live token does not need refreshing")
    }

    /// Missing barcode/PIN cannot drive a refresh even with a tokenURL.
    func testIsTokenRefreshRequired_expiredTokenWithoutBarcodeOrPIN_isFalse() {
        XCTAssertFalse(
            UserAccountAuthHelper.isTokenRefreshRequired(
                authDefinition: tokenAuthDefinition(tokenURL: "https://example.invalid/token"),
                credentials: .token(authToken: "t", barcode: nil, pin: nil,
                                    expirationDate: Date(timeIntervalSinceNow: -60)),
                username: nil,
                pin: nil),
            "The refresh exchange needs a barcode and PIN; without them it cannot repair")
    }

    func testIsTokenRefreshRequired_noAuthDefinition_isFalse() {
        XCTAssertFalse(
            UserAccountAuthHelper.isTokenRefreshRequired(
                authDefinition: nil, credentials: nil, username: nil, pin: nil),
            "No auth definition means no known refresh mechanism")
    }

    // MARK: - isTokenExpired: the claims the gate relies on, pinned

    // The gate's docstring asserts that basic-auth libraries and OIDC are
    // unaffected because `isTokenExpired` is false for them. That was prose.
    // These drive the real helper so the claim cannot rot silently.

    func testIsTokenExpired_ForBarcodeAndPINCredential_IsFalse() {
        XCTAssertFalse(
            UserAccountAuthHelper.isTokenExpired(
                credentials: .barcodeAndPin(barcode: "1234", pin: "0000")),
            "Basic-auth libraries have no token to expire — the expiry arm must never fire for them.")
    }

    func testIsTokenExpired_ForTokenWithNoExpiryDate_IsFalse() {
        XCTAssertFalse(
            UserAccountAuthHelper.isTokenExpired(
                credentials: .token(authToken: "t", barcode: "1234", pin: "0000", expirationDate: nil)),
            "A token with no expiry does not expire. OIDC stores nil here, so the arm cannot fire on OIDC.")
    }

    func testIsTokenExpired_ForNoCredentials_IsFalse() {
        XCTAssertFalse(UserAccountAuthHelper.isTokenExpired(credentials: nil),
                       "Absent credentials are not an expired token — that is the hasCredentials arm's job.")
    }

    func testIsTokenExpired_ForPastExpiry_IsTrue_AndFutureIsFalse() {
        let past = Date(timeIntervalSinceNow: -60)
        let future = Date(timeIntervalSinceNow: 3600)
        XCTAssertTrue(
            UserAccountAuthHelper.isTokenExpired(
                credentials: .token(authToken: "t", barcode: "b", pin: "p", expirationDate: past)),
            "A token whose expiry has passed is expired")
        XCTAssertFalse(
            UserAccountAuthHelper.isTokenExpired(
                credentials: .token(authToken: "t", barcode: "b", pin: "p", expirationDate: future)),
            "A token expiring in the future is not expired — pins the comparison direction")
    }

    // MARK: - Error channel for a failed fetch

    private final class ProfileErrorReporterSpy: ErrorReporting, @unchecked Sendable {
        private let lock = NSLock()
        private var _summaries: [String] = []
        var summaries: [String] { lock.withLock { _summaries } }
        func report(_ error: any Error, summary: String, metadata: [String: Any]?) {
            lock.withLock { _summaries.append(summary) }
        }
        func report(code: Int, summary: String, metadata: [String: Any]?) {
            lock.withLock { _summaries.append(summary) }
        }
    }

    private func signedInUser() -> TPPUserAccount {
        let user = TPPUserAccountTestFactory.makeIsolated()
        user.setAuthDefinitionWithoutUpdate(
            authDefinition: tokenAuthDefinition(tokenURL: "https://example.invalid/token"))
        user.setAuthToken("bearer", barcode: "1234567890", pin: "1234",
                          expirationDate: Date(timeIntervalSinceNow: 3600))
        return user
    }

    private func fetchFailing(status: Int, unauthorizedIsOutcome: Bool? = nil) async -> (ProfileErrorReporterSpy, OutcomeEventRecorderSpy) {
        let account = accountWithProfileURL(uuid: "urn:uuid:profile-channel-\(UUID().uuidString)")
        let reporter = ProfileErrorReporterSpy()
        let outcomes = OutcomeEventRecorderSpy()
        account.errorReporter = reporter
        account.outcomeRecorder = outcomes
        let user = signedInUser()
        XCTAssertTrue(user.hasCredentials(), "Precondition: the request must be issued")
        let failing: @Sendable (URLRequest, Bool) async -> NYPLResult<Data> = { request, _ in
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)
            return .failure(NSError(domain: "Api call failure: problem document available", code: 902), response)
        }
        if let unauthorizedIsOutcome {
            _ = await account.fetchProfileDocument(performRequest: failing, userAccount: user,
                                                   unauthorizedIsOutcome: unauthorizedIsOutcome)
        } else {
            _ = await account.getProfileDocument(performRequest: failing, userAccount: user)
        }
        return (reporter, outcomes)
    }

    /// A 401 stays an error for callers with no other record of it, such as
    /// the Adobe licensor refresh on borrow (PP-3649).
    func testGetProfileDocument_When401_ByDefault_ReportsError() async {
        let (reporter, outcomes) = await fetchFailing(status: 401)

        XCTAssertEqual(reporter.summaries, ["Error retrieveing user profile document"])
        XCTAssertTrue(outcomes.events.isEmpty)
    }

    /// Token registration files its own error after repeated deferrals, so
    /// its 401 is an outcome.
    func testFetchProfileDocument_When401_AndTheCallerReportsItsOwnFailure_RecordsOutcomeNotError() async {
        let (reporter, outcomes) = await fetchFailing(status: 401, unauthorizedIsOutcome: true)

        XCTAssertTrue(reporter.summaries.isEmpty)
        XCTAssertEqual(outcomes.events(named: "profile_document_unauthorized").count, 1)
        XCTAssertEqual(outcomes.events.first?.parameters["status"], "401")
    }

    /// Opting in moves only the 401; a server fault is still an error.
    func testFetchProfileDocument_When502_AndTheCallerReportsItsOwnFailure_StillReportsError() async {
        let (reporter, outcomes) = await fetchFailing(status: 502, unauthorizedIsOutcome: true)

        XCTAssertEqual(reporter.summaries, ["Error retrieveing user profile document"])
        XCTAssertTrue(outcomes.events.isEmpty)
    }

    func testGetProfileDocument_When502_StillReportsError() async {
        let (reporter, outcomes) = await fetchFailing(status: 502)

        XCTAssertEqual(reporter.summaries, ["Error retrieveing user profile document"])
        XCTAssertTrue(outcomes.events.isEmpty)
    }

    func testGetProfileDocument_When403_StillReportsError() async {
        let (reporter, outcomes) = await fetchFailing(status: 403)

        XCTAssertEqual(reporter.summaries, ["Error retrieveing user profile document"])
        XCTAssertTrue(outcomes.events.isEmpty)
    }

    // MARK: - Fetch result for callers that must know whether it was reported

    func testFetchProfileDocument_WhenCredentialsCannotAuthenticate_IsSkippedAndUnreported() async {
        let account = accountWithProfileURL(uuid: "urn:uuid:profile-fetch-\(UUID().uuidString)")
        let reporter = ProfileErrorReporterSpy()
        account.errorReporter = reporter

        let result = await account.fetchProfileDocument(performRequest: { _, _ in
            XCTFail("a request must not be sent without usable credentials")
            return .failure(NSError(domain: "unused", code: 0), nil)
        }, userAccount: TPPUserAccountTestFactory.makeIsolated())

        XCTAssertEqual(result, .skippedCredentialsCannotAuthenticate)
        XCTAssertTrue(reporter.summaries.isEmpty)
    }

    func testFetchProfileDocument_WhenServerFails_IsFailedAndReported() async {
        let account = accountWithProfileURL(uuid: "urn:uuid:profile-fetch-\(UUID().uuidString)")
        let reporter = ProfileErrorReporterSpy()
        account.errorReporter = reporter

        let result = await account.fetchProfileDocument(performRequest: { request, _ in
            .failure(NSError(domain: "Api call failure", code: 902),
                     HTTPURLResponse(url: request.url!, statusCode: 502, httpVersion: nil, headerFields: nil))
        }, userAccount: signedInUser())

        XCTAssertEqual(result, .failedAndReported)
        XCTAssertEqual(reporter.summaries.count, 1)
    }

    func testFetchProfileDocument_WhenNoProfileURL_IsSkippedNoProfileURL() async {
        let publication = OPDS2Publication(
            links: [],
            metadata: OPDS2Publication.Metadata(updated: Date(), description: nil,
                                                id: "urn:uuid:no-profile-\(UUID().uuidString)", title: "No profile"),
            images: nil)
        let account = Account(publication: publication, imageCache: mockImageCache)

        let result = await account.fetchProfileDocument(userAccount: signedInUser())

        XCTAssertEqual(result, .skippedNoProfileURL)
    }

    func testGetProfileDocument_WhenNoHTTPResponse_StillReportsError() async {
        let account = accountWithProfileURL(uuid: "urn:uuid:profile-channel-\(UUID().uuidString)")
        let reporter = ProfileErrorReporterSpy()
        let outcomes = OutcomeEventRecorderSpy()
        account.errorReporter = reporter
        account.outcomeRecorder = outcomes

        _ = await account.getProfileDocument(performRequest: { _, _ in
            .failure(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut), nil)
        }, userAccount: signedInUser())

        XCTAssertEqual(reporter.summaries, ["Error retrieveing user profile document"])
        XCTAssertTrue(outcomes.events.isEmpty)
    }
}

/// Lock-backed recorders for the `performRequest` seam.
///
/// `getProfileDocument` is nonisolated, so its seam is `@Sendable` and is
/// invoked from whatever executor the caller is on. A plain captured `var`
/// array would be a data race, not a convenience.
private final class RequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URLRequest] = []
    func record(_ request: URLRequest) { lock.lock(); storage.append(request); lock.unlock() }
    var values: [URLRequest] { lock.lock(); defer { lock.unlock() }; return storage }
}

private final class RefreshFlagRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Bool] = []
    func record(_ flag: Bool) { lock.lock(); storage.append(flag); lock.unlock() }
    var values: [Bool] { lock.lock(); defer { lock.unlock() }; return storage }
}
