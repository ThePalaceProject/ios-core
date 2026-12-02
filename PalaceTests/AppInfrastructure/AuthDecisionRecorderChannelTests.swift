//
//  AuthDecisionRecorderChannelTests.swift
//  PalaceTests
//
//  Pins which auth decisions reach Crashlytics as non-fatal errors and which
//  are recorded as outcome events: a refresh start or a success is not a
//  failure, every other decision still is.
//

import XCTest
import PalaceAuth
@testable import Palace

final class AuthDecisionRecorderChannelTests: XCTestCase {

    private final class ErrorSink: @unchecked Sendable {
        private let lock = NSLock()
        private var _errors: [Error] = []
        var errors: [Error] { lock.withLock { _errors } }
        func append(_ error: Error) { lock.withLock { _errors.append(error) } }
    }

    private var errors: ErrorSink!
    private var outcomes: OutcomeEventRecorderSpy!
    private var recorder: AuthDecisionRecorder!

    override func setUp() {
        super.setUp()
        let sink = ErrorSink()
        errors = sink
        outcomes = OutcomeEventRecorderSpy()
        recorder = AuthDecisionRecorder(recordError: { sink.append($0) }, outcomeRecorder: outcomes)
    }

    override func tearDown() {
        recorder = nil
        outcomes = nil
        errors = nil
        super.tearDown()
    }

    private func payload(_ step: AuthDecisionStep, _ decision: String, status: Int? = nil) -> AuthDecisionPayload {
        AuthDecisionPayload(step: step, idpType: "saml", libraryUUID: "lib-1", statusCode: status,
                            problemDocType: nil, decision: decision, callSite: "Test/site")
    }

    private func assertOutcome(_ step: AuthDecisionStep, _ decision: String, status: Int? = nil, file: StaticString = #filePath, line: UInt = #line) {
        recorder.record(payload(step, decision, status: status))
        XCTAssertTrue(errors.errors.isEmpty, "\(step.rawValue) \(decision) must not be a non-fatal error", file: file, line: line)
        XCTAssertEqual(outcomes.events(named: "auth_decision").count, 1, file: file, line: line)
        XCTAssertEqual(outcomes.events.first?.parameters["step"], step.rawValue, file: file, line: line)
        XCTAssertEqual(outcomes.events.first?.parameters["decision"], decision, file: file, line: line)
    }

    private func assertError(_ step: AuthDecisionStep, _ decision: String, status: Int? = nil, file: StaticString = #filePath, line: UInt = #line) {
        recorder.record(payload(step, decision, status: status))
        XCTAssertEqual(errors.errors.count, 1, "\(step.rawValue) \(decision) must stay a non-fatal error", file: file, line: line)
        XCTAssertEqual((errors.errors.first as NSError?)?.domain, AuthDecisionEvent.errorDomain, file: file, line: line)
        XCTAssertTrue(outcomes.events.isEmpty, file: file, line: line)
    }

    // MARK: - Normal decisions leave the error channel

    func testRecord_RefreshStarted_IsOutcomeNotError() {
        assertOutcome(.coordinatorRefreshStarted, "started.modal")
    }

    func testRecord_RefreshCompletedSuccess_IsOutcomeNotError() {
        assertOutcome(.coordinatorRefreshCompleted, "success")
    }

    func testRecord_SilentRefreshSuccess_IsOutcomeNotError() {
        assertOutcome(.coordinatorSilentRefresh, "success")
    }

    func testRecord_TokenRefreshSuccess_IsOutcomeNotError() {
        assertOutcome(.tokenRefreshCompleted, "success")
    }

    func testRecord_ClassifierOkOn2xx_IsOutcomeNotError() {
        assertOutcome(.classifierClassified, "ok", status: 200)
    }

    // MARK: - Failure decisions stay in the error channel

    func testRecord_RefreshCompletedUserCancelled_IsError() {
        assertError(.coordinatorRefreshCompleted, "userCancelled")
    }

    func testRecord_RefreshCompletedAlreadyFailed_IsError() {
        assertError(.coordinatorRefreshCompleted, "refreshAlreadyFailed")
    }

    func testRecord_SilentRefreshFailure_IsError() {
        assertError(.coordinatorSilentRefresh, "failure")
    }

    func testRecord_TokenRefreshFailure_IsError() {
        assertError(.tokenRefreshCompleted, "failure")
    }

    /// In production the classifier runs on a 401, and `ok` there means a
    /// cross-domain 401: the request still failed, and this may be its only
    /// non-fatal.
    func testRecord_ClassifierOkOn401_IsError() {
        assertError(.classifierClassified, "ok", status: 401)
    }

    func testRecord_ClassifierOkOn500_IsError() {
        assertError(.classifierClassified, "ok", status: 500)
    }

    func testRecord_ClassifierOkWithoutStatus_IsError() {
        assertError(.classifierClassified, "ok")
    }

    func testRecord_ClassifierReauthRequired_IsError() {
        assertError(.classifierClassified, "reauthRequired.expiredToken")
    }

    func testRecord_ModalCancelled_IsError() {
        assertError(.coordinatorModalCancelled, "userCancelled")
    }

    func testRecord_SAMLCookieValidationFailed_IsError() {
        assertError(.samlCookieValidationFailed, "reauthRequired.samlSessionExpired")
    }

    /// A step that reports "success" is not enough on its own: the SAML
    /// cookie step is a failure whatever its decision string says.
    func testRecord_SAMLCookieStepWithSuccessDecision_IsError() {
        assertError(.samlCookieValidationFailed, "success")
    }

    /// The outcome event carries the step's error code so it can be read
    /// alongside the 1001-1007 rows.
    func testRecord_OutcomeEvent_CarriesStepCode() {
        recorder.record(payload(.coordinatorRefreshCompleted, "success"))
        XCTAssertEqual(outcomes.events.first?.parameters["code"], "1003")
        XCTAssertEqual(outcomes.events.first?.parameters["idp_type"], "saml")
    }
}
