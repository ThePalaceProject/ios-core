//
//  NYPLADEPT+TPPDRMAuthorizing.swift
//  The Palace Project
//
//  Conformance shim for the Adobe DRM authorizer. Lives in the main target
//  (NOT the package) because `NYPLADEPT` is a main-target ObjC++ class with
//  ADEPT framework dependencies that cannot ship inside an SPM module.
//  Gated by `FEATURE_DRM_CONNECTOR` so the noDRM target compiles an empty file.
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

#if FEATURE_DRM_CONNECTOR
extension NYPLADEPT: TPPDRMAuthorizing {
    func isSoleActivation(userID: String, deviceID: String) -> Bool {
        // Reports identifiers only when the device holds exactly one activation.
        var soleUserID: NSString?
        var soleDeviceID: NSString?
        getMigrationUserID(&soleUserID, deviceID: &soleDeviceID)
        return AdobePendingReleases.isSole(soleUserID: soleUserID as String?,
                                           soleDeviceID: soleDeviceID as String?,
                                           userID: userID,
                                           deviceID: deviceID)
    }

    func soleActivationIdentifiers() -> AdobeActivationIdentifiers? {
        // Reports identifiers only when the device holds exactly one activation.
        var soleUserID: NSString?
        var soleDeviceID: NSString?
        getMigrationUserID(&soleUserID, deviceID: &soleDeviceID)
        guard let userID = soleUserID as String?, let deviceID = soleDeviceID as String?,
              !userID.isEmpty, !deviceID.isEmpty else { return nil }
        return AdobeActivationIdentifiers(userID: userID, deviceID: deviceID)
    }
}
#endif
