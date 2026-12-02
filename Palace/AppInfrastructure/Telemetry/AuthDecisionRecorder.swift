//
//  AuthDecisionRecorder.swift
//  Palace
//
//  Main-target conformance to PalaceAuth's `AuthDecisionRecording`
//  protocol. Wraps `Crashlytics.crashlytics().record(error:)` so PalaceAuth
//  stays Firebase-free; AppContainer wires this single instance into the
//  classifier + coordinator at construction time. `Sendable` so the
//  actor-isolated coordinator can hold it.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import Foundation
import FirebaseCrashlytics
import PalaceAuth

/// Production `AuthDecisionRecording` conformance. Ships each failure
/// decision to Firebase Crashlytics as a non-fatal `Error`; a refresh start
/// or a success goes to the outcome channel (`AuthDecisionEvent.isFailure`).
///
/// Mirrors the PR #933 playback-failure pattern: one Error per decision,
/// the dashboard groups by `errorDomain` + `errorCode`, individual fields
/// (idp, library, status, etc.) live in `userInfo`. Frequency budget is
/// enforced upstream in PalaceAuth — the contract caps at ~10 events per
/// auth flow, sampling at the classifier event if needed.
public final class AuthDecisionRecorder: AuthDecisionRecording {

    private let recordError: @Sendable (Error) -> Void
    private let outcomeRecorder: any OutcomeEventRecording

    public convenience init() {
        self.init(recordError: { Crashlytics.crashlytics().record(error: $0) },
                  outcomeRecorder: FirebaseOutcomeEventRecorder())
    }

    init(recordError: @escaping @Sendable (Error) -> Void,
         outcomeRecorder: any OutcomeEventRecording) {
        self.recordError = recordError
        self.outcomeRecorder = outcomeRecorder
    }

    public func record(_ payload: AuthDecisionPayload) {
        let event = AuthDecisionEvent(payload: payload)
        guard event.isFailure else {
            var parameters = payload.dashboardFields
            parameters["code"] = String(event.errorCode)
            outcomeRecorder.record(OutcomeEvent(name: "auth_decision", parameters: parameters))
            return
        }
        recordError(event)
    }
}
