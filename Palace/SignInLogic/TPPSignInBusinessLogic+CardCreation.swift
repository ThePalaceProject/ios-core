//
//  TPPSignInBusinessLogic+CardCreation.swift
//  Palace
//
//  Created by Vladimir Fedorov on 07.04.2022.
//  Copyright © 2022 The Palace Project. All rights reserved.
//

import Foundation
import CoreLocation
import SafariServices
import PalaceUtilities
import PalaceLogging

// `@preconcurrency`: `CLLocationManagerDelegate` is a nonisolated system
// protocol; `TPPSignInBusinessLogic` is `@MainActor`. CoreLocation delivers
// `locationManagerDidChangeAuthorization` on the thread the manager was created
// on (main here — the manager is configured in `continueRegularCardCreation` on
// main), so the isolated witness is runtime-correct. `@preconcurrency` accepts
// the `@MainActor` witness against the nonisolated requirement.
extension TPPSignInBusinessLogic: @preconcurrency CLLocationManagerDelegate {
    @objc
    func startRegularCardCreation(completion: @escaping (UINavigationController?, Error?) -> Void) {
        // Card creation is user-initiated (Sign Up button tap). Wrap in `Task`
        // because the enclosing `@objc` signature is sync. The wait for account
        // readiness is bounded by `accountReadinessTimeout`; if the account
        // does not load, the patron sees the "can't get your library" error
        // and can tap again, instead of a "sign-up not supported" message that
        // is not true.
        guard let account = libraryAccount else {
            let error = NSError(
                domain: TPPErrorLogger.clientDomain,
                code: TPPErrorCode.nilSignUpURL.rawValue,
                userInfo: [NSLocalizedDescriptionKey: Strings.Error.cardCreationError]
            )
            completion(nil, error)
            return
        }
        // SHARED-TYPE DEPENDENCY (flagged in handoff): closing the
        // `complete`-mode "passing closure as a 'sending' parameter" warning on
        // this `Task` requires either `Account` (owned by the Accounts module)
        // to become `Sendable`, or `TPPSignInBusinessLogic` to become
        // `@MainActor` (out of scope for an isolation-only pass). The `Task`
        // body necessarily captures non-Sendable `self`, `account`, and
        // `completion`; making it `@MainActor` does not help because a
        // `@MainActor` Task closure is itself `@Sendable` and still cannot
        // capture the non-Sendable `self` from this nonisolated `@objc` method.
        // Left as-is (behavior correct, main-thread hop preserved) pending the
        // shared-type decision.
        Task {
            let details: AccountDetails
            do {
                details = try await account.awaitReady(timeout: self.accountReadinessTimeout)
            } catch {
                Log.warn(#file, "Card creation: account not ready: \(error)")
                let notReady = NSError(
                    domain: TPPErrorLogger.clientDomain,
                    code: TPPErrorCode.authDocLoadFail.rawValue,
                    userInfo: [NSLocalizedDescriptionKey: Strings.MyDownloadCenter.libraryLoadError,
                               NSUnderlyingErrorKey: error]
                )
                TPPMainThreadRun.asyncIfNeeded { completion(nil, notReady) }
                return
            }
            TPPMainThreadRun.asyncIfNeeded {
                self.continueRegularCardCreation(with: details, completion: completion)
            }
        }
    }

    /// Sync continuation of `startRegularCardCreation` invoked from a Task
    /// once `awaitReady()` resolves (or fails). Splitting the sync body
    /// out keeps the existing location-manager flow intact and isolated
    /// from the await boundary.
    private func continueRegularCardCreation(
        with details: AccountDetails,
        completion: @escaping (UINavigationController?, Error?) -> Void
    ) {
        guard let signUpURL = details.signUpUrl else {
            let error = NSError(
                domain: TPPErrorLogger.clientDomain,
                code: TPPErrorCode.nilSignUpURL.rawValue,
                userInfo: [NSLocalizedDescriptionKey: Strings.Error.cardCreationError]
            )
            completion(nil, error)
            return
        }

        // Configure location manager.
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBest

        // Check the current authorization status.
        switch CLLocationManager.authorizationStatus() {
        case .authorizedWhenInUse, .authorizedAlways:
            createCard(with: signUpURL, completion: completion)
        case .notDetermined:
            // Store the completion to be used when the user grants permission.
            onLocationAuthorizationCompletion = completion
            locationManager.requestWhenInUseAuthorization()
        case .restricted, .denied:
            let error = NSError(
                domain: TPPErrorLogger.clientDomain,
                code: TPPErrorCode.locationAccessDenied.rawValue,
                userInfo: [NSLocalizedDescriptionKey: Strings.Error.userDeniedLocationAccess]
            )
            completion(nil, error)
        @unknown default:
            let error = NSError(
                domain: TPPErrorLogger.clientDomain,
                code: TPPErrorCode.unknownLocationError.rawValue,
                userInfo: [NSLocalizedDescriptionKey: Strings.Error.unknownRequestError]
            )
            completion(nil, error)
        }
    }

    // Helper method to create the card once a valid location is available.
    private func createCard(with signUpURL: URL, completion: @escaping (UINavigationController?, Error?) -> Void) {
        guard let url = addLocationInformation(baseURL: signUpURL.absoluteString, locationManager: locationManager) else {
            let error = NSError(
                domain: TPPErrorLogger.clientDomain,
                code: TPPErrorCode.failedToGetLocation.rawValue,
                userInfo: [NSLocalizedDescriptionKey: Strings.Error.locationFetchFailed]
            )
            completion(nil, error)
            return
        }

        let title = Strings.TPPSigninBusinessLogic.ecard
        let msg = Strings.TPPSigninBusinessLogic.ecardErrorMessage
        // `RemoteHTMLViewController` and `UINavigationController` inits are
        // `@MainActor`-isolated. `createCard` is only ever reached on the main
        // thread (via `continueRegularCardCreation`, itself invoked either from
        // the `TPPMainThreadRun.asyncIfNeeded` hop in `startRegularCardCreation`
        // or from the main-thread `CLLocationManagerDelegate` callback), so the
        // main-actor precondition provably holds here. `assumeIsolated` asserts
        // that fact for the `complete`-mode checker without changing behavior or
        // deferring the work (the completion must fire synchronously so the
        // caller's navigation flow is unchanged).
        MainActor.assumeIsolated {
            let webVC = RemoteHTMLViewController(URL: url, title: title, failureMessage: msg)
            completion(UINavigationController(rootViewController: webVC), nil)
        }
    }

    // Adds latitude and longitude parameters to the URL.
    private func addLocationInformation(baseURL: String, locationManager: CLLocationManager) -> URL? {
        guard let userLocation = locationManager.location else { return nil }

        let latitude = userLocation.coordinate.latitude
        let longitude = userLocation.coordinate.longitude
        let urlString = "\(baseURL)/?lat=\(latitude)&long=\(longitude)"
        return URL(string: urlString)
    }

    // This delegate method is called when the authorization status changes.
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = CLLocationManager.authorizationStatus()
        if status == .authorizedWhenInUse || status == .authorizedAlways {
            startRegularCardCreation(completion: onLocationAuthorizationCompletion)
        }
    }
}
