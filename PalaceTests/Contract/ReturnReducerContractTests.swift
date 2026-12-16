//
//  ReturnReducerContractTests.swift
//  PalaceTests
//
//  Covers the pure `ReturnReducer` extracted from `BookReturnService`. Direct
//  `Equatable` assertions on `startRoute`, `classifyError`, and `cleanupEffects`
//  catch flipped guards, dropped ladder arms, and swapped teardown order. The
//  snapshot layer records `cleanupEffects` with the collaborator labels
//  `BookReturnServiceContractTests` uses, so the teardown matches the service's.
//

import XCTest
@testable import Palace
import PalaceDownloads

final class ReturnReducerContractTests: XCTestCase {

    // MARK: - startRoute

    func test_startRoute_noRevokeURL_cleansUpWithoutNetwork() {
        XCTAssertEqual(ReturnReducer.startRoute(hasRevokeURL: false), .cleanupWithoutNetwork)
    }

    func test_startRoute_hasRevokeURL_revokesOverNetwork() {
        XCTAssertEqual(ReturnReducer.startRoute(hasRevokeURL: true), .revokeOverNetwork)
    }

    // MARK: - classifyError

    private func facts(
        isOPDSParseFailure: Bool = false,
        isNoActiveLoan: Bool = false,
        isLoanTermLimitReached: Bool = false,
        isAuthError: Bool = false,
        isOffline: Bool = false,
        isCancelled: Bool = false,
        hasOfflineEnqueuer: Bool = false
    ) -> ReturnReducer.ErrorFacts {
        .init(isOPDSParseFailure: isOPDSParseFailure, isNoActiveLoan: isNoActiveLoan,
              isLoanTermLimitReached: isLoanTermLimitReached, isAuthError: isAuthError,
              isOffline: isOffline, isCancelled: isCancelled,
              hasOfflineEnqueuer: hasOfflineEnqueuer)
    }

    func test_classify_opdsParseFailure_treatsAsSuccess() {
        XCTAssertEqual(ReturnReducer.classifyError(facts(isOPDSParseFailure: true)), .treatAsSuccessCleanup)
    }

    func test_classify_noActiveLoan_treatsAsSuccess() {
        XCTAssertEqual(ReturnReducer.classifyError(facts(isNoActiveLoan: true)), .treatAsSuccessCleanup)
    }

    func test_classify_loanTermLimit_treatsAsSuccess() {
        XCTAssertEqual(ReturnReducer.classifyError(facts(isLoanTermLimitReached: true)), .treatAsSuccessCleanup)
    }

    func test_classify_authError_reauths() {
        XCTAssertEqual(ReturnReducer.classifyError(facts(isAuthError: true)), .reauthAndRetry)
    }

    func test_classify_offlineWithEnqueuer_enqueues() {
        XCTAssertEqual(ReturnReducer.classifyError(facts(isOffline: true, hasOfflineEnqueuer: true)), .enqueueOffline)
    }

    func test_classify_offlineWithoutEnqueuer_fallsToGenericAlert() {
        // Offline but no enqueuer wired → NOT enqueued; the patron sees the alert.
        XCTAssertEqual(ReturnReducer.classifyError(facts(isOffline: true, hasOfflineEnqueuer: false)), .genericFailureAlert)
    }

    func test_classify_unknown_genericAlert() {
        XCTAssertEqual(ReturnReducer.classifyError(facts()), .genericFailureAlert)
    }

    func test_classify_treatAsSuccess_winsOverAuthError() {
        // Ladder order: a loan-gone signal short-circuits before the auth arm.
        XCTAssertEqual(
            ReturnReducer.classifyError(facts(isNoActiveLoan: true, isAuthError: true)),
            .treatAsSuccessCleanup)
    }

    func test_classify_authError_winsOverOffline() {
        XCTAssertEqual(
            ReturnReducer.classifyError(facts(isAuthError: true, isOffline: true, hasOfflineEnqueuer: true)),
            .reauthAndRetry)
    }

    func test_classify_cancelled_endsQuietly() {
        XCTAssertEqual(ReturnReducer.classifyError(facts(isCancelled: true, hasOfflineEnqueuer: true)), .endQuietly)
        XCTAssertEqual(ReturnReducer.classifyError(facts(isCancelled: true)), .endQuietly)
    }

    /// Every fact combination against the route order: loan gone, sign in again,
    /// cancelled, offline with a queue, failure alert.
    func test_classify_everyFactCombination_followsTheRouteOrder() {
        for bits in 0..<128 {
            func fact(_ index: Int) -> Bool { bits & (1 << index) != 0 }
            let routesInOrder: [(Bool, ReturnReducer.ErrorRoute)] = [
                (fact(0) || fact(1) || fact(2), .treatAsSuccessCleanup),
                (fact(3), .reauthAndRetry),
                (fact(4), .endQuietly),
                (fact(5) && fact(6), .enqueueOffline),
                (true, .genericFailureAlert)
            ]
            let given = facts(isOPDSParseFailure: fact(0), isNoActiveLoan: fact(1),
                              isLoanTermLimitReached: fact(2), isAuthError: fact(3),
                              isOffline: fact(5), isCancelled: fact(4), hasOfflineEnqueuer: fact(6))

            XCTAssertEqual(ReturnReducer.classifyError(given), routesInOrder.first { $0.0 }?.1, "\(given)")
        }
    }

    // MARK: - cleanupEffects

    func test_cleanup_downloaded_treatAsSuccess_order() {
        XCTAssertEqual(
            ReturnReducer.cleanupEffects(downloaded: true, useUpdateAndRemove: false),
            [.deleteLocalContent, .purgeAudiobookCaches, .setStateUnregistered, .removeBook, .announceReturnSucceeded])
    }

    func test_cleanup_notDownloaded_skipsLocalTeardown() {
        XCTAssertEqual(
            ReturnReducer.cleanupEffects(downloaded: false, useUpdateAndRemove: false),
            [.setStateUnregistered, .removeBook, .announceReturnSucceeded])
    }

    func test_cleanup_networkSuccess_usesUpdateAndRemoveThenSetState() {
        // The normal network-revoke success supplies a parsed book →
        // updateAndRemoveBook THEN setState.
        XCTAssertEqual(
            ReturnReducer.cleanupEffects(downloaded: true, useUpdateAndRemove: true),
            [.deleteLocalContent, .purgeAudiobookCaches, .updateAndRemoveBook, .setStateUnregistered, .announceReturnSucceeded])
    }

    // MARK: - Shape-equality snapshot (proof vs E1 service snapshot cleanup tail)

    func test_snapshot_cleanup_downloaded_treatAsSuccess() {
        let log = interpretCleanup(downloaded: true, useUpdateAndRemove: false)
        ContractSnapshot.assert(log, named: "cleanup_downloaded_treatAsSuccess")
    }

    func test_snapshot_cleanup_networkSuccess() {
        let log = interpretCleanup(downloaded: true, useUpdateAndRemove: true)
        ContractSnapshot.assert(log, named: "cleanup_networkSuccess_updateAndRemove")
    }

    // MARK: - Helpers

    private static let bookId = "RET-CORE"

    /// Interprets `cleanupEffects` into a CallLog with the identical labels +
    /// arg shape `BookReturnServiceContractTests` records, so the JSON is
    /// shape-equal to the cleanup tail of the service snapshot.
    private func interpretCleanup(downloaded: Bool, useUpdateAndRemove: Bool) -> CallLog {
        let log = CallLog()
        let id = Self.bookId
        for effect in ReturnReducer.cleanupEffects(downloaded: downloaded, useUpdateAndRemove: useUpdateAndRemove) {
            switch effect {
            case .deleteLocalContent:
                log.record("localContent.deleteLocalContent", args: ["account": "nil", "bookId": id])
            case .purgeAudiobookCaches:
                log.record("delegate.purgeAllAudiobookCaches", args: ["force": "true"])
            case .updateAndRemoveBook:
                log.record("registry.updateAndRemoveBook", args: ["bookId": id])
            case .setStateUnregistered:
                log.record("registry.setState", args: ["bookId": id, "state": "unregistered"])
            case .removeBook:
                log.record("registry.removeBook", args: ["bookId": id])
            case .announceReturnSucceeded:
                log.record("announce.returnSucceeded", args: ["bookId": id])
            }
        }
        return log
    }
}
