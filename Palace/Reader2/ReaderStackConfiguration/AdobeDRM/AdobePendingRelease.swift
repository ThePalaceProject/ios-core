//
//  AdobePendingRelease.swift
//  Palace
//
//  Adobe activations that sign-out or Full Reset could not release. Both delete
//  the stored activation identifiers whatever Adobe answers, so without a record a
//  failed release can never be retried and the slot stays in use. The release
//  is retried with the next fresh licensor: at sign-in to the same library, and
//  before the next device activation. Ungated: no RMSDK types, so the reducer
//  and the ledger compile for Palace-noDRM and stay directly testable.
//

import Foundation
import PalaceLogging

/// One activation that still has to be released.
///
/// Holds identifiers only. Adobe also needs the library's client token to
/// release, and that token lives about an hour, so the retry uses the licensor
/// fetched at that time instead of a stored copy.
struct AdobePendingRelease: Codable, Equatable, Sendable {
    let libraryUUID: String
    let userID: String
    let deviceID: String
    /// Retries that did not release the activation. The record is dropped at
    /// `AdobePendingReleases.maxFailedRetries`.
    var failedRetries: Int

    func identifies(userID: String, deviceID: String) -> Bool {
        self.userID == userID && self.deviceID == deviceID
    }
}

enum AdobePendingReleaseEvent: Equatable, Sendable {
    /// Sign-out or Full Reset could not release the activation: no usable client
    /// token, an Adobe error (offline included), or no answer before the timeout.
    case signOutNotReleased(libraryUUID: String, userID: String, deviceID: String)
    /// Adobe released the activation, at a retry or in an answer to sign-out or
    /// Full Reset, however late.
    case released(userID: String, deviceID: String)
    /// A retry ran and did not release the activation.
    case retryFailed(userID: String, deviceID: String)
    /// The account is using this activation now, so its slot is not leaked and
    /// releasing it would break the patron's Adobe books.
    case activationIsCurrent(userID: String, deviceID: String)
}

enum AdobePendingReleases {

    /// A release that fails this many times is dropped. A record that can
    /// never succeed (for example, a different patron signed in to the same
    /// library) would otherwise delay every later activation by one Adobe call.
    static let maxFailedRetries = 3

    /// Whether the device's only activation, as the connector reports it, is
    /// the named one. Both identifiers must match: the same patron activated
    /// again keeps the user ID and can get a new device ID.
    static func isSole(soleUserID: String?, soleDeviceID: String?,
                       userID: String, deviceID: String) -> Bool {
        soleUserID == userID && soleDeviceID == deviceID
    }

    static func reduce(_ records: [AdobePendingRelease],
                       _ event: AdobePendingReleaseEvent) -> [AdobePendingRelease] {
        switch event {
        case let .signOutNotReleased(libraryUUID, userID, deviceID):
            // One record per activation; a repeat keeps its retry count.
            if records.contains(where: { $0.identifies(userID: userID, deviceID: deviceID) }) {
                return records
            }
            return records + [AdobePendingRelease(libraryUUID: libraryUUID,
                                                  userID: userID,
                                                  deviceID: deviceID,
                                                  failedRetries: 0)]

        case let .released(userID, deviceID),
             let .activationIsCurrent(userID, deviceID):
            return records.filter { !$0.identifies(userID: userID, deviceID: deviceID) }

        case let .retryFailed(userID, deviceID):
            return records.compactMap { record in
                guard record.identifies(userID: userID, deviceID: deviceID) else { return record }
                var updated = record
                updated.failedRetries += 1
                return updated.failedRetries >= maxFailedRetries ? nil : updated
            }
        }
    }
}

/// Sends releases, persists the ones Adobe did not complete and runs their
/// retries.
///
/// Stored in `UserDefaults`, not the keychain. The record holds no credential,
/// and the release works only while RMSDK still has the activation in the app's
/// Application Support folder. Both are deleted when the app is deleted, while
/// keychain items survive it; a keychain record would outlive the activation it
/// describes.
///
/// One instance per `UserDefaults` (`standard` in the app): the lock makes each
/// load-reduce-save atomic for callers on any thread. The connector sends its
/// answers to the main queue; a retry runs off it.
final class AdobePendingReleaseLedger: @unchecked Sendable {

    static let standard = AdobePendingReleaseLedger(defaults: .standard)

    static let defaultsKey = "TPPAdobePendingReleases"

    /// How long a retry waits for RMSDK before it counts as failed. The same
    /// bound sign-out gives the release.
    static let defaultRetryTimeout: TimeInterval = 30

    private let defaults: UserDefaults
    private let lock = NSLock()
    /// The retry in flight for each library, so concurrent callers (a borrow
    /// during sign-in) wait for one run instead of releasing twice.
    private var retries: [String: Task<Void, Never>] = [:]
    /// The activations that Adobe released since the last `release` of each was
    /// sent. In memory only: it serves releases that overlap in one process.
    private var releasedMeanwhile: Set<ActivationID> = []

    private struct ActivationID: Hashable {
        let userID: String
        let deviceID: String
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    var records: [AdobePendingRelease] {
        lock.withLock { load() }
    }

    func records(forLibrary libraryUUID: String) -> [AdobePendingRelease] {
        records.filter { $0.libraryUUID == libraryUUID }
    }

    func apply(_ event: AdobePendingReleaseEvent) {
        let (before, after) = lock.withLock { () -> ([AdobePendingRelease], [AdobePendingRelease]) in
            let before = load()
            let after = AdobePendingReleases.reduce(before, event)
            if after != before { save(after) }
            return (before, after)
        }
        if case let .retryFailed(userID, deviceID) = event,
           before.contains(where: { $0.identifies(userID: userID, deviceID: deviceID) }),
           !after.contains(where: { $0.identifies(userID: userID, deviceID: deviceID) }) {
            Log.error(#file, "Adobe activation release failed \(AdobePendingReleases.maxFailedRetries) times — no longer retrying; the slot stays in use")
            TPPErrorLogger.logError(withCode: .invalidLicensor,
                                    summary: "Pending Adobe activation release dropped after retries",
                                    metadata: ["failedRetries": AdobePendingReleases.maxFailedRetries])
        }
    }

    /// Records an activation that sign-out or Full Reset could not release. Does
    /// nothing without both identifiers: then the device was never activated for
    /// this account and there is nothing to release.
    func recordSignOutNotReleased(libraryUUID: String, userID: String?, deviceID: String?) {
        guard let userID, let deviceID else { return }
        Log.error(#file, "Adobe activation not released — recorded to release at the next sign-in or activation")
        apply(.signOutNotReleased(libraryUUID: libraryUUID, userID: userID, deviceID: deviceID))
    }

    /// Asks Adobe to release the activation, and records it when Adobe refuses
    /// or does not answer before the timeout. The first of the two decides, so a
    /// timeout after a release records nothing; a release that answers after the
    /// timeout still clears the record.
    ///
    /// Sign-out and Full Reset can each send a release of the same activation.
    /// The second is then not listed on the device, which is no failure. That
    /// answer alone proves nothing: RMSDK's list is also empty when it cannot
    /// read the keychain. So it counts as released only when Adobe released the
    /// activation after this release was sent. A release from before that does
    /// not count, because a new activation can get the same identifiers.
    ///
    /// - Parameters:
    ///   - schedule: arms the timeout. RMSDK gives no bound on when, or whether,
    ///     its callback arrives.
    ///   - onAnswer: Adobe's answer, for the caller's log. The connector sends
    ///     it on the main queue.
    ///   - onFinish: runs once, after the answer or the timeout.
    func release(_ attempt: AdobeDeauthorization.Attempt,
                 libraryUUID: String,
                 authorizer: TPPDRMAuthorizing,
                 timeout: TimeInterval,
                 schedule: (TimeInterval, @escaping @Sendable () -> Void) -> Void,
                 onAnswer: @escaping @Sendable (AdobeDeauthorization.Outcome) -> Void,
                 onFinish: @escaping @MainActor () -> Void = {}) {
        let latch = FirstReleaseLatch(onFinish)
        let userID = attempt.userID
        let deviceID = attempt.deviceID
        let activation = ActivationID(userID: userID, deviceID: deviceID)
        _ = lock.withLock { releasedMeanwhile.remove(activation) }
        authorizer.deauthorize(withUsername: attempt.username,
                               password: attempt.password,
                               userID: userID,
                               deviceID: deviceID) { success, error in
            let outcome = AdobeDeauthorization.outcome(success: success, error: error)
            if outcome == .freed { self.noteReleased(activation) }
            let isReleased = outcome == .freed
                || (AdobeDeauthorization.isNotListedOnDevice(error) && self.wasReleasedMeanwhile(activation))
            onAnswer(outcome)
            latch.fire(evenIfLate: true) {
                if isReleased {
                    self.apply(.released(userID: userID, deviceID: deviceID))
                } else {
                    self.recordSignOutNotReleased(libraryUUID: libraryUUID, userID: userID, deviceID: deviceID)
                }
            }
        }
        schedule(timeout) {
            latch.fire(evenIfLate: false) {
                Log.error(#file, "Adobe deauthorization did not answer in time — going on without it")
                self.recordSignOutNotReleased(libraryUUID: libraryUUID, userID: userID, deviceID: deviceID)
            }
        }
    }

    private func noteReleased(_ activation: ActivationID) {
        _ = lock.withLock { releasedMeanwhile.insert(activation) }
    }

    private func wasReleasedMeanwhile(_ activation: ActivationID) -> Bool {
        lock.withLock { releasedMeanwhile.contains(activation) }
    }

    /// Releases every pending activation recorded for `libraryUUID`, one at a
    /// time, with credentials from a licensor fetched for this run.
    ///
    /// Returns once each release has answered or timed out. A release that
    /// answers after its timeout still clears its record when it succeeded.
    ///
    /// - Parameters:
    ///   - currentUserID, currentDeviceID: the account's recorded activation.
    ///     A pending record with the same identifiers is in use, so it is
    ///     dropped without a call.
    func retryPendingReleases(libraryUUID: String,
                              username: String,
                              password: String,
                              currentUserID: String?,
                              currentDeviceID: String?,
                              authorizer: @escaping @Sendable () -> TPPDRMAuthorizing?,
                              timeout: TimeInterval = defaultRetryTimeout) async {
        let task: Task<Void, Never>? = lock.withLock {
            if let inFlight = retries[libraryUUID] { return inFlight }
            guard load().contains(where: { $0.libraryUUID == libraryUUID }) else { return nil }
            let task = Task {
                await self.runRetries(libraryUUID: libraryUUID,
                                      username: username,
                                      password: password,
                                      currentUserID: currentUserID,
                                      currentDeviceID: currentDeviceID,
                                      authorizer: authorizer,
                                      timeout: timeout)
            }
            retries[libraryUUID] = task
            return task
        }
        guard let task else { return }
        await task.value
        lock.withLock {
            if retries[libraryUUID] == task { retries[libraryUUID] = nil }
        }
    }

    private func runRetries(libraryUUID: String,
                            username: String,
                            password: String,
                            currentUserID: String?,
                            currentDeviceID: String?,
                            authorizer: @escaping @Sendable () -> TPPDRMAuthorizing?,
                            timeout: TimeInterval) async {
        for record in records(forLibrary: libraryUUID) {
            if record.userID == currentUserID, record.deviceID == currentDeviceID {
                Log.info(#file, "Pending Adobe release matches the current activation — dropping it without a call")
                apply(.activationIsCurrent(userID: record.userID, deviceID: record.deviceID))
                continue
            }
            guard let adept = authorizer() else { return }

            // A retry runs only while the recorded activation is the only one on
            // the device, so it cannot touch another activation (for example, the
            // account's own). When the recorded activation is not the only one, or
            // is gone, the attempt counts as failed, so such a record is dropped
            // after the limit.
            guard adept.isSoleActivation(userID: record.userID, deviceID: record.deviceID) else {
                Log.warn(#file, "Pending Adobe release skipped — the recorded activation is not the only one on this device")
                apply(.retryFailed(userID: record.userID, deviceID: record.deviceID))
                continue
            }

            Log.info(#file, "Retrying the release of a recorded Adobe activation")
            let outcome = await release(record, username: username, password: password,
                                        authorizer: adept, timeout: timeout)
            switch outcome {
            case .freed:
                Log.info(#file, "Pending Adobe activation released")
                apply(.released(userID: record.userID, deviceID: record.deviceID))
            case .notFreed(let reason):
                Log.error(#file, "Pending Adobe activation release failed: \(reason)")
                apply(.retryFailed(userID: record.userID, deviceID: record.deviceID))
            case nil:
                Log.error(#file, "Pending Adobe activation release did not answer in \(timeout)s")
                apply(.retryFailed(userID: record.userID, deviceID: record.deviceID))
            }
        }
    }

    /// - Returns: the outcome, or nil when the timeout came first.
    private func release(_ record: AdobePendingRelease,
                         username: String,
                         password: String,
                         authorizer: TPPDRMAuthorizing,
                         timeout: TimeInterval) async -> AdobeDeauthorization.Outcome? {
        let userID = record.userID
        let deviceID = record.deviceID
        return await withCheckedContinuation { (continuation: CheckedContinuation<AdobeDeauthorization.Outcome?, Never>) in
            let latch = PendingReleaseLatch(continuation)
            authorizer.deauthorize(withUsername: username,
                                   password: password,
                                   userID: userID,
                                   deviceID: deviceID) { [weak self] success, error in
                let outcome = AdobeDeauthorization.outcome(success: success, error: error)
                if outcome == .freed {
                    self?.noteReleased(ActivationID(userID: userID, deviceID: deviceID))
                }
                if !latch.finish(outcome), outcome == .freed {
                    // The timeout already counted a failure; the release still
                    // happened, so the record must go.
                    self?.apply(.released(userID: userID, deviceID: deviceID))
                }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                latch.finish(nil)
            }
        }
    }

    private func load() -> [AdobePendingRelease] {
        guard let data = defaults.data(forKey: Self.defaultsKey) else { return [] }
        return (try? JSONDecoder().decode([AdobePendingRelease].self, from: data)) ?? []
    }

    private func save(_ records: [AdobePendingRelease]) {
        if records.isEmpty {
            defaults.removeObject(forKey: Self.defaultsKey)
        } else if let data = try? JSONEncoder().encode(records) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }
}

/// Runs the end of a release once, for whichever comes first: the Adobe
/// callback or the timeout. Both run on the main queue today; the lock keeps
/// the end of a release correct if either moves. The action runs on the main actor.
private final class FirstReleaseLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private let action: @MainActor () -> Void

    init(_ action: @escaping @MainActor () -> Void) { self.action = action }

    /// Runs the action on the first call only.
    /// - Parameters:
    ///   - evenIfLate: whether `change` also runs when this call is not first.
    ///   - change: the change to the records. It runs under the lock, so the
    ///     answer and the timeout cannot interleave theirs.
    func fire(evenIfLate: Bool, _ change: () -> Void) {
        let first = lock.withLock { () -> Bool in
            let first = !fired
            fired = true
            if first || evenIfLate { change() }
            return first
        }
        guard first else { return }
        Task { @MainActor in self.action() }
    }
}

/// Resumes a continuation once, for whichever of RMSDK's answer and the
/// timeout comes first.
private final class PendingReleaseLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<AdobeDeauthorization.Outcome?, Never>?

    init(_ continuation: CheckedContinuation<AdobeDeauthorization.Outcome?, Never>) {
        self.continuation = continuation
    }

    /// - Returns: whether this call resumed the continuation.
    @discardableResult
    func finish(_ outcome: AdobeDeauthorization.Outcome?) -> Bool {
        let claimed = lock.withLock { () -> CheckedContinuation<AdobeDeauthorization.Outcome?, Never>? in
            defer { continuation = nil }
            return continuation
        }
        claimed?.resume(returning: outcome)
        return claimed != nil
    }
}
