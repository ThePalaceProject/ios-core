//
//  DownloadErrorRecoveryTests.swift
//  PalaceTests
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import XCTest
@testable import Palace

@MainActor
final class DownloadErrorRecoveryPolicyTests: XCTestCase {

    // MARK: - Retry Policy Presets

    func testDefaultPolicy_hasReasonableDefaults() {
        let policy = DownloadErrorRecovery.RetryPolicy.default
        XCTAssertGreaterThan(policy.maxAttempts, 0)
        XCTAssertGreaterThan(policy.baseDelay, 0)
        XCTAssertGreaterThanOrEqual(policy.maxDelay, policy.baseDelay)
        XCTAssertGreaterThan(policy.overallTimeout, 0)
    }

    func testPolicyPresets_areOrderedByAggressiveness() {
        let aggressive = DownloadErrorRecovery.RetryPolicy.aggressive
        let defaultPolicy = DownloadErrorRecovery.RetryPolicy.default
        let conservative = DownloadErrorRecovery.RetryPolicy.conservative
        let borrow = DownloadErrorRecovery.RetryPolicy.borrowOperation

        XCTAssertGreaterThanOrEqual(aggressive.maxAttempts, defaultPolicy.maxAttempts,
                                    "aggressive preset should retry at least as often as default")
        XCTAssertLessThanOrEqual(conservative.maxAttempts, aggressive.maxAttempts,
                                 "conservative preset must not retry more than aggressive")
        XCTAssertGreaterThan(borrow.maxAttempts, 0,
                             "borrowOperation preset must retry at least once")
    }

    // MARK: - borrowOperation Retry Classification

    func testBorrowPolicy_retriesOnAllTransientErrors() {
        let policy = DownloadErrorRecovery.RetryPolicy.borrowOperation

        XCTAssertTrue(policy.shouldRetry(PalaceError.bookRegistry(.bookNotFound)),
                      "bookNotFound stays retryable; no-active-loan now maps to loanEnded (PP-5397)")
        XCTAssertTrue(policy.shouldRetry(PalaceError.network(.timeout)),
                      "retry on PalaceError timeout")
        XCTAssertTrue(policy.shouldRetry(NSError(domain: NSURLErrorDomain,
                                                  code: NSURLErrorTimedOut,
                                                  userInfo: nil)),
                      "retry on raw NSURLError timeout (untyped error path)")
    }

    /// With no connection a retry only delays the message the patron needs.
    func testBorrowPolicy_WhenOffline_DoesNotRetry() {
        let policy = DownloadErrorRecovery.RetryPolicy.borrowOperation

        XCTAssertFalse(policy.shouldRetry(URLError(.notConnectedToInternet)))
        XCTAssertFalse(policy.shouldRetry(PalaceError.network(.noConnection)))
    }

    func testBorrowPolicy_doesNotRetryOnFatalErrors() {
        let policy = DownloadErrorRecovery.RetryPolicy.borrowOperation

        XCTAssertFalse(policy.shouldRetry(PalaceError.network(.unauthorized)),
                       "do not retry on unauthorized — credentials are stale, retrying just burns attempts")
        XCTAssertFalse(policy.shouldRetry(PalaceError.download(.invalidLicense)),
                       "do not retry on invalid license — DRM-level failure, retry won't help")
        XCTAssertFalse(policy.shouldRetry(NSError(domain: "HTTPErrorDomain",
                                                   code: 500,
                                                   userInfo: nil)),
                       "do not retry on generic HTTP error — handled upstream with user-visible alert")
    }

    func testBorrowPolicy_recoversAfterNoActiveLoan() async throws {
        let recovery = DownloadErrorRecovery()
        let attempts = LockIsolated<Int>(0)

        let result = try await recovery.executeWithRetry(
            policy: DownloadErrorRecovery.RetryPolicy(
                maxAttempts: 3,
                baseDelay: 0.01,
                maxDelay: 0.05,
                overallTimeout: 10,
                shouldRetry: DownloadErrorRecovery.RetryPolicy.borrowOperation.shouldRetry
            )
        ) {
            attempts.value += 1
            if attempts.value < 2 {
                throw PalaceError.bookRegistry(.bookNotFound)
            }
            return "Borrowed"
        }

        XCTAssertEqual(result, "Borrowed")
        XCTAssertEqual(attempts.value, 2, "Should succeed on second attempt after no-active-loan")
    }

    // MARK: - Successful Operations

    func testExecuteWithRetry_successfulOperation_returnsResult() async throws {
        let recovery = DownloadErrorRecovery()

        let result = try await recovery.executeWithRetry(
            policy: .default
        ) {
            return "Success"
        }

        XCTAssertEqual(result, "Success")
    }

    func testExecuteWithRetry_immediateSuccess_noRetries() async throws {
        let recovery = DownloadErrorRecovery()
        let callCount = LockIsolated<Int>(0)

        _ = try await recovery.executeWithRetry(
            policy: .default
        ) {
            callCount.value += 1
            return 42
        }

        XCTAssertEqual(callCount.value, 1, "Should only be called once on immediate success")
    }

    // MARK: - Retry Behavior

    func testExecuteWithRetry_retriesOnTransientError() async throws {
        let recovery = DownloadErrorRecovery()
        let attempts = LockIsolated<Int>(0)

        let result = try await recovery.executeWithRetry(
            policy: DownloadErrorRecovery.RetryPolicy(
                maxAttempts: 3,
                baseDelay: 0.01,
                maxDelay: 0.05,
                overallTimeout: 10,
                shouldRetry: { _ in true }
            )
        ) {
            attempts.value += 1
            if attempts.value < 3 {
                throw NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost, userInfo: nil)
            }
            return "Recovered"
        }

        XCTAssertEqual(result, "Recovered")
        XCTAssertEqual(attempts.value, 3)
    }

    func testExecuteWithRetry_failsAfterMaxAttempts() async {
        let recovery = DownloadErrorRecovery()
        let attempts = LockIsolated<Int>(0)

        do {
            _ = try await recovery.executeWithRetry(
                policy: DownloadErrorRecovery.RetryPolicy(
                    maxAttempts: 2,
                    baseDelay: 0.01,
                    maxDelay: 0.05,
                    overallTimeout: 10,
                    shouldRetry: { _ in true }
                )
            ) { () -> String in
                attempts.value += 1
                throw NSError(domain: "TestDomain", code: 1, userInfo: nil)
            }
            XCTFail("Should have thrown after max attempts")
        } catch {
            XCTAssertEqual(attempts.value, 2, "Should have attempted exactly maxAttempts times")
        }
    }

    // MARK: - Non-Retryable Errors

    func testExecuteWithRetry_nonRetryableError_failsImmediately() async {
        let recovery = DownloadErrorRecovery()
        let attempts = LockIsolated<Int>(0)

        do {
            _ = try await recovery.executeWithRetry(
                policy: DownloadErrorRecovery.RetryPolicy(
                    maxAttempts: 5,
                    baseDelay: 0.01,
                    maxDelay: 0.05,
                    overallTimeout: 10,
                    shouldRetry: { _ in false }  // Never retry
                )
            ) { () -> String in
                attempts.value += 1
                throw NSError(domain: "Fatal", code: 1, userInfo: nil)
            }
            XCTFail("Should have thrown")
        } catch {
            XCTAssertEqual(attempts.value, 1, "Non-retryable errors should fail after first attempt")
        }
    }

    // MARK: - Return Types

    func testExecuteWithRetry_worksWithDifferentTypes() async throws {
        let recovery = DownloadErrorRecovery()

        let intResult = try await recovery.executeWithRetry { return 42 }
        XCTAssertEqual(intResult, 42)

        let boolResult = try await recovery.executeWithRetry { return true }
        XCTAssertEqual(boolResult, true)

        let arrayResult = try await recovery.executeWithRetry { return [1, 2, 3] }
        XCTAssertEqual(arrayResult, [1, 2, 3])
    }

    /// The borrow retry is driven by whatever a `no-active-loan` failure maps to,
    /// so changing that mapping must not quietly stop the retry.
    func testBorrowPolicy_retriesWhateverNoActiveLoanMapsTo() async throws {
        let mapped = try await ProblemDocumentLoanExpiryTests.mapNoActiveLoanProblemDocument()

        XCTAssertTrue(DownloadErrorRecovery.RetryPolicy.borrowOperation.shouldRetry(mapped),
                      "the error a no-active-loan maps to must stay retryable; got \(mapped)")
    }

    /// What the feed service actually throws is an NSError carrying the problem
    /// document, and the policy's PalaceError arm cannot see through it. That is
    /// what lets the failure reach the patron with its own text: were it
    /// retried, three attempts would end in `maxRetriesExceeded` and the patron
    /// would read a connection message instead.
    func testBorrowPolicy_doesNotRetryTheWrappedFeedError() throws {
        let doc = try ProblemDocumentLoanExpiryTests.makeNoActiveLoanProblemDocument()
        let wrapped = OPDSFeedService.attachingProblemDocument(doc, to: .bookRegistry(.loanEnded))

        XCTAssertFalse(DownloadErrorRecovery.RetryPolicy.borrowOperation.shouldRetry(wrapped),
                       "a wrapped feed error must reach the patron, not be retried away")
    }

}

/// How many requests a borrow sends when its request fails, through the real
/// feed service and network executor. A borrow creates a loan on the server, so
/// a retry after a lost answer is not free.
@MainActor
final class BorrowRequestCountTests: XCTestCase {

    override func tearDown() {
        HTTPStubURLProtocol.reset()
        super.tearDown()
    }

    func testBorrow_WhenTheRequestFails_IsSentOnceAndReportsThatError() async {
        let library = TPPLibraryAccountMock()
        let account = TPPUserAccountMock()
        library.userAccountResolver = { _ in account }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HTTPStubURLProtocol.self]
        let executor = TPPNetworkExecutor(cachingStrategy: .ephemeral, sessionConfiguration: config,
                                          accountsManager: library, delegateQueue: nil)
        let feedService = OPDSFeedService(executorProvider: { executor })

        for code in [URLError.Code.timedOut, .cancelled, .notConnectedToInternet, .networkConnectionLost] {
            let url = URL(string: "https://cm.example.com/\(UUID().uuidString)/borrow")!
            let requests = LockIsolated(0)
            HTTPStubURLProtocol.register { request in
                guard request.url == url else { return nil }
                requests.withValue { $0 += 1 }
                return .init(statusCode: 0, headers: nil, body: nil, transportError: URLError(code))
            }

            do {
                _ = try await DownloadErrorRecovery().executeWithRetry(policy: .borrowOperation) {
                    try await feedService.fetchBook(from: url, resetCache: true, useToken: true)
                }
                XCTFail("\(code): expected the borrow to fail")
            } catch {
                XCTAssertEqual((error as NSError).domain, NSURLErrorDomain, "\(code)")
                XCTAssertEqual((error as NSError).code, code.rawValue, "\(code)")
            }
            XCTAssertEqual(requests.value, 1, "\(code)")
        }
    }
}
