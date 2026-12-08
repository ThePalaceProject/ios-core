//
//  AdobeDeauthorizeSelectionTests.swift
//  PalaceTests
//
//  Which activation the connector releases on deauthorize, and what it
//  reports. A device signed in to two Adobe libraries holds two activations;
//  sign-out of one must release that library's activation and leave the other
//  in place. Success means this call released an activation.
//

import XCTest
@testable import Palace

#if FEATURE_DRM_CONNECTOR
final class AdobeDeauthorizeSelectionTests: XCTestCase {

    private let userIDs = ["urn:uuid:library-a-user", "urn:uuid:library-b-user"]
    private let deviceIDs = ["urn:uuid:library-a-device", "urn:uuid:library-b-device"]

    private func index(userID: String, deviceID: String,
                       userIDs: [String]? = nil, deviceIDs: [String]? = nil) -> Int {
        NYPLADEPT.indexOfActivation(userID: userID,
                                    deviceID: deviceID,
                                    userIDs: userIDs ?? self.userIDs,
                                    deviceIDs: deviceIDs ?? self.deviceIDs)
    }

    func testDeauthorize_WhenMatchIsFirstOfTwo_SelectsTheFirst() {
        let selected = index(userID: userIDs[0], deviceID: deviceIDs[0])

        XCTAssertEqual(selected, 0, "signing out of library A must not release library B's activation")
    }

    func testDeauthorize_WhenMatchIsLastOfTwo_SelectsTheLast() {
        let selected = index(userID: userIDs[1], deviceID: deviceIDs[1])

        XCTAssertEqual(selected, 1)
    }

    func testDeauthorize_WhenNoActivationMatches_SelectsNone() {
        let selected = index(userID: "urn:uuid:other-user", deviceID: "urn:uuid:other-device")

        XCTAssertEqual(selected, NSNotFound, "with no match nothing may be released")
    }

    func testDeauthorize_WhenOnlyTheUserMatches_SelectsNone() {
        // The same patron activated again keeps the user ID and gets a new device ID.
        let selected = index(userID: userIDs[0], deviceID: deviceIDs[1])

        XCTAssertEqual(selected, NSNotFound)
    }

    func testDeauthorize_WhenOnlyTheDeviceMatches_SelectsNone() {
        let selected = index(userID: userIDs[1], deviceID: deviceIDs[0])

        XCTAssertEqual(selected, NSNotFound)
    }

    func testDeauthorize_WhenDeviceHasNoActivations_SelectsNone() {
        let selected = index(userID: userIDs[0], deviceID: deviceIDs[0], userIDs: [], deviceIDs: [])

        XCTAssertEqual(selected, NSNotFound)
    }

    func testDeauthorize_WhenTheSamePairIsListedTwice_SelectsTheFirst() {
        let selected = index(userID: "u", deviceID: "d",
                             userIDs: ["x", "u", "u"], deviceIDs: ["y", "d", "d"])

        XCTAssertEqual(selected, 1)
    }

    // MARK: - What deauthorize reports

    /// Runs the connector's deauthorize steps with the RMSDK calls replaced:
    /// the device holds `activations`, and a release removes the activation
    /// unless `releaseError` is set.
    private final class DeauthorizeRun {
        var activations: [(userID: String, deviceID: String)]
        var releaseError: NSError?
        private(set) var releasedIndexes: [Int] = []
        private(set) var completions: [(success: Bool, error: NSError?)] = []

        init(activations: [(userID: String, deviceID: String)], releaseError: NSError? = nil) {
            self.activations = activations
            self.releaseError = releaseError
        }

        func run(username: String?, password: String?, userID: String?, deviceID: String?) {
            NYPLADEPT.scheduleDeauthorization(
                username: username,
                password: password,
                userID: userID,
                deviceID: deviceID,
                activations: { userIDs, deviceIDs in
                    for activation in self.activations {
                        userIDs?.add(activation.userID)
                        deviceIDs?.add(activation.deviceID)
                    }
                },
                release: { index in
                    self.releasedIndexes.append(index)
                    if self.releaseError == nil { self.activations.remove(at: index) }
                },
                isActivated: {
                    guard let userID, let deviceID else { return false }
                    return self.activations.contains { $0.userID == userID && $0.deviceID == deviceID }
                },
                lastError: { self.releaseError },
                schedule: { work, done in
                    work?()
                    done?()
                },
                completion: { success, error in
                    self.completions.append((success, error as NSError?))
                })
        }
    }

    private var twoLibraries: [(userID: String, deviceID: String)] {
        [(userIDs[0], deviceIDs[0]), (userIDs[1], deviceIDs[1])]
    }

    private func assertNotActivated(_ run: DeauthorizeRun, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(run.completions.count, 1, "the completion runs exactly once", file: file, line: line)
        XCTAssertEqual(run.completions.first?.success, false,
                       "nothing was released, so success would hide a slot still in use", file: file, line: line)
        XCTAssertEqual(run.completions.first?.error?.domain, NYPLADEPTErrorDomain, file: file, line: line)
        XCTAssertEqual(run.completions.first?.error?.code, NYPLADEPTError.userNotActivated.rawValue, file: file, line: line)
        XCTAssertEqual(run.releasedIndexes, [], file: file, line: line)
    }

    func testDeauthorize_WhenPasswordIsMissing_CompletesOnceWithFailure() {
        let run = DeauthorizeRun(activations: twoLibraries)

        run.run(username: "user", password: nil, userID: userIDs[0], deviceID: deviceIDs[0])

        XCTAssertEqual(run.completions.count, 1, "a second call would resume a caller's continuation twice")
        XCTAssertEqual(run.completions.first?.success, false)
        XCTAssertEqual(run.completions.first?.error?.domain, NYPLADEPTErrorDomain)
        XCTAssertEqual(run.completions.first?.error?.code, NYPLADEPTError.authenticationFailed.rawValue)
        XCTAssertEqual(run.releasedIndexes, [])
    }

    func testDeauthorize_WhenUsernameIsMissing_CompletesOnceWithFailure() {
        let run = DeauthorizeRun(activations: twoLibraries)

        run.run(username: nil, password: "pass", userID: userIDs[0], deviceID: deviceIDs[0])

        XCTAssertEqual(run.completions.count, 1)
        XCTAssertEqual(run.completions.first?.success, false)
        XCTAssertEqual(run.completions.first?.error?.domain, NYPLADEPTErrorDomain)
        XCTAssertEqual(run.completions.first?.error?.code, NYPLADEPTError.authenticationFailed.rawValue)
        XCTAssertEqual(run.releasedIndexes, [])
    }

    func testDeauthorize_WhenUserIDIsNil_ReportsNotActivatedAndReleasesNothing() {
        let run = DeauthorizeRun(activations: twoLibraries)

        run.run(username: "user", password: "pass", userID: nil, deviceID: deviceIDs[0])

        assertNotActivated(run)
        XCTAssertEqual(run.activations.count, 2)
    }

    func testDeauthorize_WhenDeviceIDIsNil_ReportsNotActivatedAndReleasesNothing() {
        let run = DeauthorizeRun(activations: twoLibraries)

        run.run(username: "user", password: "pass", userID: userIDs[0], deviceID: nil)

        assertNotActivated(run)
    }

    func testDeauthorize_WhenNoActivationMatches_ReportsNotActivated() {
        let run = DeauthorizeRun(activations: twoLibraries)

        run.run(username: "user", password: "pass", userID: "urn:uuid:other-user", deviceID: "urn:uuid:other-device")

        assertNotActivated(run)
    }

    func testDeauthorize_WhenTheSecondActivationMatches_ReleasesItAndReportsSuccess() {
        let run = DeauthorizeRun(activations: twoLibraries)

        run.run(username: "user", password: "pass", userID: userIDs[1], deviceID: deviceIDs[1])

        XCTAssertEqual(run.releasedIndexes, [1])
        XCTAssertEqual(run.completions.count, 1)
        XCTAssertEqual(run.completions.first?.success, true)
        XCTAssertNil(run.completions.first?.error)
        XCTAssertEqual(run.activations.map(\.userID), [userIDs[0]], "library A's activation stays")
    }

    func testDeauthorize_WhenTheFirstActivationMatches_ReleasesOnlyIt() {
        let run = DeauthorizeRun(activations: twoLibraries)

        run.run(username: "user", password: "pass", userID: userIDs[0], deviceID: deviceIDs[0])

        XCTAssertEqual(run.releasedIndexes, [0])
        XCTAssertEqual(run.completions.first?.success, true)
        XCTAssertEqual(run.activations.map(\.userID), [userIDs[1]], "library B's activation stays")
    }

    func testDeauthorize_WhenLibrariesShareTheDeviceID_ReleasesTheMatchingUser() {
        let shared = "urn:uuid:shared-device"
        let run = DeauthorizeRun(activations: [(userIDs[0], shared), (userIDs[1], shared)])

        run.run(username: "user", password: "pass", userID: userIDs[1], deviceID: shared)

        XCTAssertEqual(run.releasedIndexes, [1])
        XCTAssertEqual(run.completions.first?.success, true)
    }

    func testDeauthorize_WhenAdobeRejectsTheRelease_ReportsFailureWithItsError() {
        let adobeError = NSError(domain: NYPLADEPTErrorDomain, code: NYPLADEPTError.authenticationFailed.rawValue)
        let run = DeauthorizeRun(activations: twoLibraries, releaseError: adobeError)

        run.run(username: "user", password: "pass", userID: userIDs[0], deviceID: deviceIDs[0])

        XCTAssertEqual(run.releasedIndexes, [0])
        XCTAssertEqual(run.completions.count, 1)
        XCTAssertEqual(run.completions.first?.success, false)
        XCTAssertEqual(run.completions.first?.error, adobeError)
    }
}
#endif
