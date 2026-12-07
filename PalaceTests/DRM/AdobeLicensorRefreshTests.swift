//
//  The CM's client token expires after 60 minutes, and activation now
//  happens at first borrow, so the token stored at sign-in is often stale; Adobe
//  rejects it as "Incorrect barcode or PIN". Android re-fetches the patron profile
//  before activating. These pin which licensor activation uses.
//

import XCTest
@testable import Palace

final class AdobeLicensorRefreshTests: XCTestCase {

    // Expiries relative to now, in the CM's SHORTNAME|expires|patron|signature
    // shape: `resolve` compares the fetched and stored expiries.
    private static func licensor(_ name: String, expiresIn seconds: TimeInterval) -> [String: Any] {
        ["vendor": "ThePalaceProject",
         "clientToken": "\(name)|\(Int(Date().addingTimeInterval(seconds).timeIntervalSince1970))|patron|sig-\(name)"]
    }

    private let stored = AdobeLicensorRefreshTests.licensor("STORED", expiresIn: 1800)
    private let fresh = AdobeLicensorRefreshTests.licensor("FRESH", expiresIn: 3600)
    private var storedToken: String? { stored["clientToken"] as? String }
    private var freshToken: String? { fresh["clientToken"] as? String }

    // MARK: - The fix

    func test_resolve_prefersTheFreshlyMintedLicensor() async throws {
        let result = try await AdobeLicensorRefresh.resolve(stored: stored, fetch: { self.fresh })

        XCTAssertEqual(result.licensor?["clientToken"] as? String, freshToken,
                       "activation must use the token just minted, not the one stored at sign-in — that is the whole defect")
        XCTAssertTrue(result.wasRefreshed)
    }

    /// The caller persists only on a real refresh; writing back a value that
    /// came from the keychain would be a pointless keychain write.
    func test_resolve_whenFetchFails_doesNotClaimARefresh() async throws {
        let result = try await AdobeLicensorRefresh.resolve(stored: stored, fetch: { nil })

        XCTAssertFalse(result.wasRefreshed)
        XCTAssertEqual(result.licensor?["clientToken"] as? String, storedToken)
    }

    // MARK: - Fallback must not make things worse

    func test_resolve_whenFetchFails_fallsBackToStored() async throws {
        let result = try await AdobeLicensorRefresh.resolve(stored: stored, fetch: { nil })

        XCTAssertNotNil(result.licensor,
                        "an unreachable refresh must not fail a borrow that the stored token could still satisfy")
    }

    func test_resolve_whenFetchReturnsUnusableLicensor_keepsStored() async throws {
        let empty: [String: Any] = ["vendor": "", "clientToken": ""]
        let result = try await AdobeLicensorRefresh.resolve(stored: stored, fetch: { empty })

        XCTAssertEqual(result.licensor?["clientToken"] as? String, storedToken,
                       "a refreshed-but-empty document must not displace a usable stored licensor")
        XCTAssertFalse(result.wasRefreshed)
    }

    /// A cached profile can carry a token older than the stored one; the stored
    /// licensor is kept and the fetched one is not persisted.
    func testResolve_WhenFetchedIsExpiredAndStoredExpiresLater_UsesStoredWithoutRefresh() async throws {
        let expired = Self.licensor("CACHED", expiresIn: -600)

        let result = try await AdobeLicensorRefresh.resolve(stored: stored, fetch: { expired })

        XCTAssertFalse(result.wasRefreshed, "an older fetched token must not be persisted as a refresh")
        XCTAssertEqual(result.licensor?["clientToken"] as? String, storedToken)
    }

    /// A device clock more than an hour fast makes both tokens read as expired.
    /// The newer fetched token is the one the CM can still accept.
    func testResolve_WhenBothReadExpiredAndFetchedIsNewer_UsesFetchedAndReportsRefreshed() async throws {
        let olderStored = Self.licensor("STORED", expiresIn: -7200)
        let newerFetched = Self.licensor("FETCHED", expiresIn: -600)

        let result = try await AdobeLicensorRefresh.resolve(stored: olderStored, fetch: { newerFetched })

        XCTAssertTrue(result.wasRefreshed)
        XCTAssertEqual(result.licensor?["clientToken"] as? String, newerFetched["clientToken"] as? String)
    }

    /// With nothing stored, the fetched token is used even if the device clock
    /// says it has expired; skipping it would fail the borrow with no activation.
    func testResolve_WhenFetchedReadsExpiredAndNothingStored_UsesFetched() async throws {
        let fetched = Self.licensor("FETCHED", expiresIn: -600)

        let result = try await AdobeLicensorRefresh.resolve(stored: nil, fetch: { fetched })

        XCTAssertTrue(result.wasRefreshed)
        XCTAssertEqual(result.licensor?["clientToken"] as? String, fetched["clientToken"] as? String)
    }

    /// Equal expiries go to the fetched token.
    func testResolve_WhenExpiriesTie_UsesFetched() async throws {
        let expires = Int(Date().addingTimeInterval(-600).timeIntervalSince1970)
        let storedTie: [String: Any] = ["vendor": "V", "clientToken": "STORED|\(expires)|patron|a"]
        let fetchedTie: [String: Any] = ["vendor": "V", "clientToken": "FETCHED|\(expires)|patron|b"]

        let result = try await AdobeLicensorRefresh.resolve(stored: storedTie, fetch: { fetchedTie })

        XCTAssertTrue(result.wasRefreshed)
        XCTAssertEqual(result.licensor?["clientToken"] as? String, "FETCHED|\(expires)|patron|b")
    }

    /// A fetched token whose expiry cannot be read is used; the activation
    /// path reports a malformed token itself.
    func testResolve_WhenFetchedExpiryIsUnreadable_UsesFetched() async throws {
        let unreadable: [String: Any] = ["vendor": "V", "clientToken": "no-separator-at-all"]

        let result = try await AdobeLicensorRefresh.resolve(stored: stored, fetch: { unreadable })

        XCTAssertTrue(result.wasRefreshed)
        XCTAssertEqual(result.licensor?["clientToken"] as? String, "no-separator-at-all")
    }

    /// Adobe rejects an expired token, so a failed refresh with only an expired
    /// stored token stops here with an error the patron can act on.
    func testResolve_WhenStoredIsExpiredAndFetchFails_ThrowsLicensorRefreshFailed() async {
        let expiredStored = Self.licensor("STORED", expiresIn: -600)

        do {
            let result = try await AdobeLicensorRefresh.resolve(stored: expiredStored, fetch: { nil })
            XCTFail("an expired stored token must not be returned for activation, got \(String(describing: result.licensor))")
        } catch {
            guard case .drm(.licensorRefreshFailed)? = error as? PalaceError else {
                return XCTFail("expected PalaceError.drm(.licensorRefreshFailed), got \(error)")
            }
        }
    }

    /// A refreshed document with no usable licensor is a failed refresh too.
    func testResolve_WhenStoredIsExpiredAndFetchIsUnusable_ThrowsLicensorRefreshFailed() async {
        let expiredStored = Self.licensor("STORED", expiresIn: -600)
        let empty: [String: Any] = ["vendor": "", "clientToken": ""]

        do {
            _ = try await AdobeLicensorRefresh.resolve(stored: expiredStored, fetch: { empty })
            XCTFail("an expired stored token must not be returned for activation")
        } catch {
            guard case .drm(.licensorRefreshFailed)? = error as? PalaceError else {
                return XCTFail("expected PalaceError.drm(.licensorRefreshFailed), got \(error)")
            }
        }
    }

    /// A refresh that succeeded is not a failed refresh: when both tokens read
    /// expired on the device clock, the later-expiring stored one is kept and no
    /// error is thrown, as a fast device clock can make both read expired.
    func testResolve_WhenStoredIsExpiredAndFetchedExpiresEarlier_KeepsStoredWithoutThrowing() async throws {
        let expiredStored = Self.licensor("STORED", expiresIn: -600)
        let olderFetched = Self.licensor("FETCHED", expiresIn: -1200)

        let result = try await AdobeLicensorRefresh.resolve(stored: expiredStored, fetch: { olderFetched })

        XCTAssertFalse(result.wasRefreshed)
        XCTAssertEqual(result.licensor?["clientToken"] as? String, expiredStored["clientToken"] as? String)
    }

    /// A stored token whose expiry cannot be read is not known to be expired,
    /// so it stays the fallback; the activation path reports a malformed token.
    func testResolve_WhenStoredExpiryIsUnreadableAndFetchFails_ReturnsStored() async throws {
        let unreadableStored: [String: Any] = ["vendor": "V", "clientToken": "no-separator-at-all"]

        let result = try await AdobeLicensorRefresh.resolve(stored: unreadableStored, fetch: { nil })

        XCTAssertFalse(result.wasRefreshed)
        XCTAssertEqual(result.licensor?["clientToken"] as? String, "no-separator-at-all")
    }

    func test_resolve_noStoredAndNoFresh_returnsNil() async throws {
        let result = try await AdobeLicensorRefresh.resolve(stored: nil, fetch: { nil })

        XCTAssertNil(result.licensor)
        XCTAssertFalse(result.wasRefreshed)
    }

    /// First sign-in: nothing stored yet, refresh supplies everything.
    func test_resolve_noStoredButFreshAvailable_usesFresh() async throws {
        let result = try await AdobeLicensorRefresh.resolve(stored: nil, fetch: { self.fresh })

        XCTAssertEqual(result.licensor?["clientToken"] as? String, freshToken)
        XCTAssertTrue(result.wasRefreshed)
    }

    // MARK: - Usability predicate

    func test_isUsable_requiresBothVendorAndClientToken() {
        XCTAssertTrue(AdobeLicensorRefresh.isUsable(fresh))
        XCTAssertFalse(AdobeLicensorRefresh.isUsable(nil))
        XCTAssertFalse(AdobeLicensorRefresh.isUsable([:]))
        XCTAssertFalse(AdobeLicensorRefresh.isUsable(["vendor": "V"]))
        XCTAssertFalse(AdobeLicensorRefresh.isUsable(["clientToken": "T"]))
        XCTAssertFalse(AdobeLicensorRefresh.isUsable(["vendor": "", "clientToken": "T"]))
        XCTAssertFalse(AdobeLicensorRefresh.isUsable(["vendor": "V", "clientToken": ""]))
    }

    /// The fetch must actually be consulted — a `resolve` that returned
    /// `stored` without calling it would pass every assertion above.
    func test_resolve_alwaysConsultsTheFetch() async throws {
        let called = Counter()
        _ = try await AdobeLicensorRefresh.resolve(stored: stored, fetch: {
            called.bump()
            return nil
        })
        XCTAssertEqual(called.value, 1, "the refresh must be attempted on every activation, not skipped when something is stored")
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var _v = 0
        func bump() { lock.withLock { _v += 1 } }
        var value: Int { lock.withLock { _v } }
    }
    // MARK: - Expiry: the invariant that was previously unrepresentable

    /// The CM writes SHORTNAME|expires|patron|signature with a 60-minute TTL.
    /// Before this predicate existed, staleness was not a state the codebase
    /// could name — which is why no test could fail and the expired-licensor failure shipped.
    ///
    /// The reader itself now lives on `AdobeClientToken` (see
    /// `AdobeClientTokenSplitTests` for its own coverage); what this asserts is
    /// that `isExpired` — the predicate production actually calls — is wired to
    /// it, so a token's own expiry is what decides staleness.
    func test_isExpired_readsTheNumericDateFromTheToken() {
        let expiry = Date(timeIntervalSince1970: 1788998400)   // 2026-09-09T20:00:00Z
        let licensor: [String: Any] = ["vendor": "V",
                                       "clientToken": "A1QA|1788998400|patron123|c2lnbmF0dXJl"]

        XCTAssertFalse(AdobeLicensorRefresh.isExpired(licensor,
                                                      now: expiry.addingTimeInterval(-1)))
        XCTAssertTrue(AdobeLicensorRefresh.isExpired(licensor,
                                                     now: expiry.addingTimeInterval(1)))
    }

    func test_isExpired_pastToken_isExpired() {
        let past = Date().addingTimeInterval(-3600)
        let licensor: [String: Any] = ["vendor": "V", "clientToken": "A1QA|\(Int(past.timeIntervalSince1970))|p|sig"]

        XCTAssertTrue(AdobeLicensorRefresh.isExpired(licensor),
                      "a token minted more than its TTL ago must read as expired — this is PP-3649's exact condition")
    }

    func test_isExpired_futureToken_isNotExpired() {
        let future = Date().addingTimeInterval(1800)
        let licensor: [String: Any] = ["vendor": "V", "clientToken": "A1QA|\(Int(future.timeIntervalSince1970))|p|sig"]

        XCTAssertFalse(AdobeLicensorRefresh.isExpired(licensor))
    }

    /// An unparseable token is `AdobeClientToken.split`'s failure, not staleness.
    /// Reporting it as expired would mask the real defect behind a refresh.
    func test_isExpired_unparseableToken_isNotReportedAsStale() {
        XCTAssertFalse(AdobeLicensorRefresh.isExpired(["vendor": "V", "clientToken": "noSeparator"]))
        XCTAssertFalse(AdobeLicensorRefresh.isExpired(["vendor": "V", "clientToken": "A1QA|notANumber|p|sig"]))
        XCTAssertFalse(AdobeLicensorRefresh.isExpired(nil))
    }

    /// Boundary: exactly at the expiry instant the token is not yet past it.
    func test_isExpired_atTheExactExpiryInstant_isNotYetExpired() {
        let now = Date(timeIntervalSince1970: 1788998400)
        let licensor: [String: Any] = ["vendor": "V", "clientToken": "A1QA|1788998400|p|sig"]

        XCTAssertFalse(AdobeLicensorRefresh.isExpired(licensor, now: now))
        XCTAssertTrue(AdobeLicensorRefresh.isExpired(licensor, now: now.addingTimeInterval(1)))
    }
}
