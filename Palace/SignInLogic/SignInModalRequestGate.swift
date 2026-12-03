//
//  SignInModalRequestGate.swift
//  Palace
//
//  One sign-in modal at a time. A request that arrives while a modal is up
//  joins it and completes when it closes; no request is dropped.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import Foundation

/// Admits one sign-in modal at a time and makes every other request complete
/// with it. Callers wait on the completion (the credential refresh, the
/// reauthenticator, a borrow retry) and re-check credentials in it, so a
/// request that is dropped instead would leave its caller waiting for good.
@MainActor
final class SignInModalRequestGate {
    private(set) var isPresenting = false
    private var joinedCompletions: [() -> Void] = []

    /// Returns `true` when the caller should present the modal. Otherwise a
    /// modal is already up and `completion` runs when that modal closes.
    func admit(_ completion: (() -> Void)?) -> Bool {
        guard !isPresenting else {
            if let completion { joinedCompletions.append(completion) }
            return false
        }
        isPresenting = true
        return true
    }

    /// Marks the modal closed, then runs `completion` and every joined one,
    /// in arrival order. The gate is open again before any of them runs, so
    /// a completion may request a new modal.
    func close(running completion: (() -> Void)?) {
        isPresenting = false
        let joined = joinedCompletions
        joinedCompletions = []
        completion?()
        joined.forEach { $0() }
    }
}
