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
    /// identifiers first with `releaseTarget`.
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
    }

    /// Chooses the activation to release for an account.
    ///
    /// The account's stored user ID and device ID come first. An account
    /// signed in before the identifiers were stored on this device can hold an
    /// activation with no record (an update from 3.4.2 shows this). Then the
    /// device's only activation is released, but only when nothing else on the
    /// device can own it: the account has an Adobe licensor, no other library
    /// account stores that activation, and no other library account holds an
    /// Adobe licensor without a record. With two or more activations, or any
    /// doubt about the owner, nothing is released.
    static func releaseTarget(recordedUserID: String?,
                              recordedDeviceID: String?,
                              accountHoldsLicensor: Bool,
                              soleActivation: AdobeActivationIdentifiers?,
                              otherAccounts: [AdobeAccountClaim]) -> ReleaseTarget? {
        if let recordedUserID, let recordedDeviceID {
            return ReleaseTarget(userID: recordedUserID, deviceID: recordedDeviceID, isRecorded: true)
        }
        guard accountHoldsLicensor, let sole = soleActivation else { return nil }
        let ownedElsewhere = otherAccounts.contains { other in
            if other.userID == sole.userID && other.deviceID == sole.deviceID { return true }
            return other.holdsLicensor && (other.userID == nil || other.deviceID == nil)
        }
        guard !ownedElsewhere else { return nil }
        return ReleaseTarget(userID: sole.userID, deviceID: sole.deviceID, isRecorded: false)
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
