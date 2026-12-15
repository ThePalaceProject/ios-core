//
//  AdobeDeauthorization.swift
//  Palace
//
//  The two decisions the sign-out deauthorization path makes, separated so
//  they can be asserted. Sign-out is the only path that returns an Adobe
//  activation slot, so a failed deauthorization consumes one until the
//  patron's Adobe identity is reset server-side; repeated sign-ins can reach
//  `E_ACT_TOO_MANY_ACTIVATIONS`. Every non-success is therefore reported as a
//  leaked slot, and an unsplittable client token is diagnosed explicitly.
//  Ungated because `TPPSignInBusinessLogic+ForceReset.swift` compiles into
//  Palace-noDRM.
//

import Foundation
import PalaceLogging

enum AdobeDeauthorization {

    /// Everything Adobe needs to release a (user, device) pair, plus whether
    /// this attempt can actually do that.
    ///
    /// Both identifiers are required. The connector releases only the
    /// activation whose user ID and device ID both match; with either one
    /// missing it releases nothing and reports failure, so callers choose the
    /// identifiers first with `releaseDecision`.
    struct Attempt: Equatable {
        let username: String
        let password: String
        let userID: String
        let deviceID: String

        /// Whether the credentials in this attempt can authenticate to Adobe at
        /// all, i.e. whether the server-side slot can come back. False means the
        /// call is made for its local effect only, and the caller logs that.
        let canReleaseServerSlot: Bool
    }

    /// - Returns: nil only when there is no Adobe state at all to act on. A
    ///   licensor whose client token cannot be split still yields an attempt,
    ///   with `canReleaseServerSlot == false`.
    ///
    ///   `deauthorize` asks Adobe to release the slot, and on success RMSDK
    ///   removes the activation from the device. When Adobe cannot be reached
    ///   the activation stays on the device. Reset Account still calls it with
    ///   a malformed token, so the attempt is not skipped here.
    static func attempt(licensor: [String: Any]?,
                        userID: String,
                        deviceID: String) -> Attempt? {
        guard let licensor else { return nil }

        let parts = (licensor["clientToken"] as? String).flatMap(AdobeClientToken.split)
        return Attempt(username: parts?.username ?? "",
                       password: parts?.password ?? "",
                       userID: userID,
                       deviceID: deviceID,
                       canReleaseServerSlot: parts != nil)
    }

    /// What the deauthorization did to the patron's activation count.
    ///
    /// There is deliberately no `benign` case: whatever the reason, a
    /// deauthorization that did not succeed leaves the slot consumed.
    enum Outcome: Equatable {
        case freed
        case notFreed(reason: String)
    }

    /// The `NSError.userInfo` key under which ADEPT stashes Adobe's own error
    /// code.
    ///
    /// Spelled out rather than referencing `NYPLADEPTErrorOriginalCodeKey`
    /// because this type compiles into `Palace-noDRM`, where the ADEPT headers
    /// are absent. `AdobeDeauthorizationTests` asserts (under
    /// `#if FEATURE_DRM_CONNECTOR`) that the two strings are equal.
    static let adobeOriginalCodeKey = "originalCode"

    /// `NYPLADEPTErrorDomain` and `NYPLADEPTErrorUserNotActivated`, spelled out
    /// and compared in the same way.
    static let adobeErrorDomain = "org.nypl.labs.ADEPTErrorDomain"
    static let adobeUserNotActivatedCode = 3

    /// Whether the connector found no such activation on the device, so there
    /// is nothing to release now or later. An error that carries Adobe's own
    /// code came from Adobe instead, and the activation may still be there.
    static func isNotOnDevice(_ error: Error?) -> Bool {
        guard let error = error as NSError? else { return false }
        return error.domain == adobeErrorDomain
            && error.code == adobeUserNotActivatedCode
            && error.userInfo[adobeOriginalCodeKey] == nil
    }

    static func outcome(success: Bool, error: Error?) -> Outcome {
        guard !success else { return .freed }

        guard let error else {
            return .notFreed(reason: "Adobe reported failure with no error")
        }

        let ns = error as NSError
        if let originalCode = ns.userInfo[adobeOriginalCodeKey] as? String {
            return .notFreed(reason: originalCode)
        }
        return .notFreed(reason: "\(ns.domain) \(ns.code): \(ns.localizedDescription)")
    }
}

/// What another library account on this device stores about Adobe, read when
/// sign-out has no activation record of its own.
struct AdobeAccountClaim: Equatable, Sendable {
    /// Signed in now. Sign-out keeps the licensor, so a licensor alone does
    /// not mean the account can own a live activation.
    let isSignedIn: Bool
    let holdsLicensor: Bool
    let userID: String?
    let deviceID: String?
}

extension AdobeDeauthorization {

    /// The activation that sign-out or Reset Account asks Adobe to release.
    struct ReleaseTarget: Equatable {
        let userID: String
        let deviceID: String
        /// False when the account had no stored identifiers and the target is
        /// the device's only activation.
        let isRecorded: Bool

        /// Logged when the target is the device's only activation. No identifier.
        var logLine: String? {
            isRecorded ? nil
                : "No Adobe activation is recorded for this account — releasing the device's only activation, which no other library can own"
        }
    }

    /// Why no activation is released. Each reason logs its own line.
    enum DeclineReason: Equatable, Sendable {
        case noLicensor
        case noConnector
        case connectorBusy
        case noSingleActivation
        case recordedByAnotherLibrary
        case pendingForAnotherLibrary
        case anotherAdobeLibraryWithoutRecord

        /// A fixed line with no identifiers: `Log.info` reaches Crashlytics.
        var logLine: String {
            switch self {
            case .noLicensor:
                return "No Adobe activation is recorded for this account — nothing to release (no Adobe licensor)"
            case .noConnector:
                return "No Adobe activation is recorded for this account — not released: no Adobe connector in this build"
            case .connectorBusy:
                return "No Adobe activation is recorded for this account — not released: the Adobe connector is busy"
            case .noSingleActivation:
                return "No Adobe activation is recorded for this account — not released: the device does not hold exactly one activation"
            case .recordedByAnotherLibrary:
                return "No Adobe activation is recorded for this account — not released: another library records the device's activation"
            case .pendingForAnotherLibrary:
                return "No Adobe activation is recorded for this account — not released: another library has a pending release of the device's activation"
            case .anotherAdobeLibraryWithoutRecord:
                return "No Adobe activation is recorded for this account — not released: another signed-in Adobe library has no record"
            }
        }
    }

    enum ReleaseDecision: Equatable {
        case release(ReleaseTarget)
        case declined(DeclineReason)
    }

    /// Chooses the activation to release for an account.
    ///
    /// The account's stored user ID and device ID come first. Without them
    /// the account can still hold an activation: one left on the device by an
    /// earlier session (sign-out deletes the identifiers whatever Adobe
    /// answers, and RMSDK keeps an activation it did not release), or one
    /// whose identifiers were not written. Then the device's only activation
    /// is released, but only when nothing else on the device can own it.
    ///
    /// Adobe makes the final check: a release sent with this account's
    /// credentials for another patron's activation fails on the user mismatch,
    /// and RMSDK keeps that activation. The declines keep such a call from
    /// being made for an activation another library can still use.
    static func releaseDecision(recordedUserID: String?,
                                recordedDeviceID: String?,
                                accountHoldsLicensor: Bool,
                                connectorBusy: Bool,
                                soleActivation: AdobeActivationIdentifiers?,
                                otherAccounts: [AdobeAccountClaim],
                                otherLibrariesPendingReleases: [AdobePendingRelease]) -> ReleaseDecision {
        if let recordedUserID, let recordedDeviceID {
            return .release(ReleaseTarget(userID: recordedUserID, deviceID: recordedDeviceID, isRecorded: true))
        }
        guard accountHoldsLicensor else { return .declined(.noLicensor) }
        guard !connectorBusy else { return .declined(.connectorBusy) }
        guard let sole = soleActivation else { return .declined(.noSingleActivation) }
        if otherAccounts.contains(where: { $0.userID == sole.userID && $0.deviceID == sole.deviceID }) {
            return .declined(.recordedByAnotherLibrary)
        }
        if otherLibrariesPendingReleases.contains(where: { $0.identifies(userID: sole.userID, deviceID: sole.deviceID) }) {
            return .declined(.pendingForAnotherLibrary)
        }
        if otherAccounts.contains(where: { $0.isSignedIn && $0.holdsLicensor && ($0.userID == nil || $0.deviceID == nil) }) {
            return .declined(.anotherAdobeLibraryWithoutRecord)
        }
        return .release(ReleaseTarget(userID: sole.userID, deviceID: sole.deviceID, isRecorded: false))
    }

    /// The libraries whose Adobe licensor is in the keychain, from the
    /// keychain's account names. Covers libraries removed from the library
    /// list while still signed in. `licensorKey` is the key without the
    /// library suffix, which is also the whole key of one library.
    static func libraryUUIDsHoldingLicensor(keychainAccountNames: [String],
                                            licensorKey key: String,
                                            unsuffixedLibraryUUID: String) -> [String] {
        let uuids = keychainAccountNames.compactMap { name -> String? in
            if name == key { return unsuffixedLibraryUUID }
            guard name.hasPrefix(key + "_") else { return nil }
            return String(name.dropFirst(key.count + 1))
        }
        return Array(Set(uuids)).sorted()
    }
}

/// An activation's identifiers as the connector reports them.
@objc final class AdobeActivationIdentifiers: NSObject, Sendable {
    let userID: String
    let deviceID: String

    init(userID: String, deviceID: String) {
        self.userID = userID
        self.deviceID = deviceID
    }
}
