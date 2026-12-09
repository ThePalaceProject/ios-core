//
//  NotificationService.swift
//  Palace
//
//  Created by Vladimir Fedorov on 07.10.2022.
//  Copyright © 2022 The Palace Project. All rights reserved.
//

@preconcurrency import UserNotifications
import Combine
import FirebaseCore
import PalaceBookRegistry
// `@preconcurrency`: Firebase Messaging's handlers carry `@Sendable`/isolation
// expectations this class cannot meet without class-level `@MainActor`, which it
// avoids because it is called off-main (e.g. from book-registry sync).
@preconcurrency import FirebaseMessaging
import PalaceLogging
import PalaceBookModel

// MARK: - Notification Constants

/// Category identifier for local hold availability notifications
let HoldNotificationCategoryIdentifier = "NYPLHoldToReserveNotificationCategory"
/// Action identifier for checkout action on local notifications
let CheckOutActionIdentifier = "NYPLCheckOutNotificationAction"
/// Default action identifier for notification taps
let DefaultActionIdentifier = "UNNotificationDefaultActionIdentifier"

// MARK: - NotificationService

/// Consolidated notification service for the Palace app.
///
/// Handles:
/// - Push notifications from Firebase Cloud Messaging (FCM)
/// - Local notifications for hold availability (reserved → ready transitions)
/// - App icon badge updates for ready holds
/// - FCM token management with the library server
///
/// This service is the sole `UNUserNotificationCenterDelegate` for the app.
@objcMembers
class NotificationService: NSObject, UNUserNotificationCenterDelegate, MessagingDelegate, @unchecked Sendable {

    /// Token data structure
    ///
    /// Based on API documentation
    /// https://www.notion.so/lyrasis/Send-push-notifications-for-reservation-availability-and-loan-expiry-2866943ebe774cbd90b5df81db811648
    struct TokenData: Codable {
        let device_token: String
        let token_type: String

        init(token: String) {
            self.device_token = token
            self.token_type = "FCMiOS"
        }

        var data: Data? {
            try? JSONEncoder().encode(self)
        }
    }

    // MARK: - Registration claims

    /// Tracks which accounts have a registration attempt in flight.
    ///
    /// Extracted as its own type so the claim/release contract is testable without
    /// an `Account`, an `AccountsManager`, or a simulator. It was a single global
    /// `Bool` first, which meant a library switch during the readiness wait had the
    /// incoming account's trigger rejected by the outgoing account's attempt — the
    /// incoming library then went unregistered until relaunch, nondeterministically.
    /// Keying by uuid is what fixes that, so the keying itself is worth pinning.
    final class RegistrationClaims: @unchecked Sendable {
        private let lock = NSLock()
        private var inFlight: Set<String> = []

        /// Returns true if THIS caller now owns the slot for `uuid`.
        func claim(_ uuid: String) -> Bool {
            lock.withLock {
                if inFlight.contains(uuid) { return false }
                inFlight.insert(uuid)
                return true
            }
        }

        func release(_ uuid: String) {
            lock.withLock { _ = inFlight.remove(uuid) }
        }

        /// Whether an attempt is currently in flight for `uuid`.
        ///
        /// `fileprivate`, not `private`: the enclosing type's
        /// `isRegistrationClaimed(_:)` forwarder calls it, and an outer type
        /// cannot reach a nested type's private members.
        fileprivate func isClaimed(_ uuid: String) -> Bool {
            lock.withLock { inFlight.contains(uuid) }
        }
    }

    // `@unchecked Sendable`: `self` is captured into Firebase Messaging `@Sendable`
    // completions, `@MainActor` Tasks, and `.main` NotificationCenter observers.
    // Dependencies are `let`s (`accountsManager` is constrained `& Sendable`); the
    // three mutable `var`s are guarded by `authStateLock`. Class-level `@MainActor` is
    // not used because Firebase callbacks run off-main.

    private let notificationCenter = UNUserNotificationCenter.current()
    /// Typed to the protocol so tests can substitute it. Tests observe the
    /// readiness gate through claim lifetime (`RegistrationClaims.isClaimed`), not
    /// by counting reads of this property, which is also read from other paths;
    /// see `NotificationServiceReadinessGateTests`.
    private let accountsManager: any TPPLibraryAccountsProvider & Sendable
    private let networkExecutor: TPPNetworkExecutor
    private let bookRegistry: TPPBookRegistryProvider
    /// Error channel for registration failures. Injected so tests can observe
    /// what is filed as a Crashlytics non-fatal.
    private let errorLogger: any ErrorLogging
    /// Non-error channel for registration outcomes (success, designed deferral).
    private let outcomeRecorder: any OutcomeEventRecording
    /// Deferred registration attempts per account UUID in this process,
    /// cleared by a confirmed registration.
    private let deferralLock = NSLock()
    private var deferralCounts: [String: Int] = [:]
    /// Set by the first deferral in this launch whose profile request was
    /// never sent. Guarded by `deferralLock`.
    private var didReportUnsentProfileFetch = false
    /// Test seams for the profile fetch and the two device-token requests.
    /// Nil in production, which uses the account and this service's own
    /// requests.
    private let profileFetcherOverride: (@Sendable (Account) async -> ProfileDocumentFetch)?
    private let tokenExistsCheckOverride: ((String, URL, @escaping (Bool?) -> Void) -> Void)?
    private let tokenSaverOverride: ((String, URL, @escaping (Bool) -> Void) -> Void)?

    /// Guards `authStateSubscription`, `lastObservedAuthState`,
    /// `currentLibraryChangeSubscription` and `signInProgressSubscription`.
    private let authStateLock = NSLock()
    /// Re-registers the library token on each current-library change. Held for
    /// the lifetime of the service. Guarded by `authStateLock`.
    private var currentLibraryChangeSubscription: AnyCancellable?
    /// Keeps the sign-in progress listener alive. Guarded by `authStateLock`.
    private var signInProgressSubscription: AnyCancellable?
    /// Subscription to the auth-state-change publisher. Set in
    /// `subscribeToAuthStateChanges(_:retry:)`. Held to keep the
    /// subscription alive for the lifetime of the service. Guarded by `authStateLock`.
    private var authStateSubscription: AnyCancellable?
    /// Last observed auth state — used to decide whether the next
    /// emission is a recovery transition (i.e. landed on `.loggedIn`
    /// from a non-`.loggedIn` state). Nil before any emission. Guarded by `authStateLock`.
    private var lastObservedAuthState: TPPAccountAuthState?
    /// True when this instance was created with the test-only
    /// `init(authStatePublisher:onAuthStateRetryRequested:)` so the
    /// asynchronous production subscription hop is skipped.
    private let skipsProductionAuthSubscription: Bool

    static let shared = NotificationService()

    override init() {
        let container = AppContainer.production()
        self.accountsManager = container.accountsManager
        self.networkExecutor = container.networkExecutor
        self.bookRegistry = container.bookRegistry
        self.errorLogger = DefaultErrorLogger()
        self.outcomeRecorder = FirebaseOutcomeEventRecorder()
        self.profileFetcherOverride = nil
        self.tokenExistsCheckOverride = nil
        self.tokenSaverOverride = nil
        self.skipsProductionAuthSubscription = false
        super.init()

        installNotificationObservers(
            currentLibraryChanges: container.accountsManager.currentLibraryChangePublisher,
            signInProgress: container.accountsManager.signInProgressPublisher
        )

        // Re-attempt FCM token registration when stale credentials recover to
        // `.loggedIn`. Otherwise a patron who passed through `.credentialsStale`
        // would not re-register until cold launch, sign-out, or library switch,
        // and would get no hold-availability pushes. The MainActor hop is needed
        // because `UserAccountPublisher.shared` is `@MainActor`-isolated.
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard !self.skipsProductionAuthSubscription else { return }
            self.subscribeToAuthStateChanges(
                UserAccountPublisher.shared.authStateDidChangePublisher,
                retry: { [weak self] in self?.updateToken() }
            )
        }
    }

    /// Test-only initializer that injects the auth-state publisher and
    /// retry callback. Production code uses the no-arg `init()` which
    /// wires `UserAccountPublisher.shared.authStateDidChangePublisher`
    /// and `updateToken()`; tests inject a `PassthroughSubject` and a
    /// spy closure to verify the retry decision logic without standing
    /// up Firebase Messaging.
    ///
    /// `@nonobjc` because `AnyPublisher` is not Objective-C bridgeable
    /// (the enclosing class is `@objcMembers`).
    @nonobjc
    init(
        authStatePublisher: AnyPublisher<TPPAccountAuthState, Never>,
        onAuthStateRetryRequested: @escaping () -> Void,
        accountsManager: (any TPPLibraryAccountsProvider & Sendable)? = nil,
        currentLibraryChanges: AnyPublisher<CurrentLibraryChange, Never>? = nil,
        signInProgress: AnyPublisher<SignInProgress, Never>? = nil,
        errorLogger: (any ErrorLogging)? = nil,
        outcomeRecorder: (any OutcomeEventRecording)? = nil,
        profileFetcher: (@Sendable (Account) async -> ProfileDocumentFetch)? = nil,
        tokenExistsCheck: ((String, URL, @escaping (Bool?) -> Void) -> Void)? = nil,
        tokenSaver: ((String, URL, @escaping (Bool) -> Void) -> Void)? = nil,
        networkExecutor: TPPNetworkExecutor? = nil
    ) {
        // Resolved here rather than as a default argument: default arguments
        // are evaluated at the call site, which can re-enter AppContainer's
        // lock and abort launch.
        let container = AppContainer.production()
        self.accountsManager = accountsManager ?? container.accountsManager
        self.networkExecutor = networkExecutor ?? container.networkExecutor
        self.bookRegistry = container.bookRegistry
        self.errorLogger = errorLogger ?? DefaultErrorLogger()
        self.outcomeRecorder = outcomeRecorder ?? FirebaseOutcomeEventRecorder()
        self.profileFetcherOverride = profileFetcher
        self.tokenExistsCheckOverride = tokenExistsCheck
        self.tokenSaverOverride = tokenSaver
        self.skipsProductionAuthSubscription = true
        super.init()

        installNotificationObservers(
            currentLibraryChanges: currentLibraryChanges
                ?? container.accountsManager.currentLibraryChangePublisher,
            signInProgress: signInProgress
                ?? container.accountsManager.signInProgressPublisher
        )
        subscribeToAuthStateChanges(authStatePublisher, retry: onAuthStateRetryRequested)
    }

    /// Library-change and sign-in listeners, used by both initializers.
    /// The subscriptions are stored on the service, which lives for the
    /// whole process, so they are never cancelled.
    private func installNotificationObservers(
        currentLibraryChanges: AnyPublisher<CurrentLibraryChange, Never>,
        signInProgress: AnyPublisher<SignInProgress, Never>
    ) {
        // Update library token when the user changes library account. The
        // publisher delivers on main.
        let subscription = currentLibraryChanges.sink { [weak self] _ in
            self?.updateToken()
        }
        // Update library token when the user signs in to a library already added.
        let signInSubscription = signInProgress
            .filter { $0 == .finished }
            .sink { [weak self] _ in self?.updateToken() }
        authStateLock.withLock {
            currentLibraryChangeSubscription = subscription
            signInProgressSubscription = signInSubscription
        }
    }

    /// Wires the auth-state-change subscription. Each emission consults
    /// the pure `shouldRetryTokenRegistration` helper against the
    /// previously-observed state; on a recovery transition the `retry`
    /// closure is invoked.
    private func subscribeToAuthStateChanges(
        _ publisher: AnyPublisher<TPPAccountAuthState, Never>,
        retry: @escaping () -> Void
    ) {
        let subscription = publisher.sink { [weak self] newState in
            guard let self else { return }
            let previous = self.authStateLock.withLock { () -> TPPAccountAuthState? in
                let prior = self.lastObservedAuthState
                self.lastObservedAuthState = newState
                return prior
            }
            // Without a prior state we have no transition to evaluate —
            // just record the first emission as the new baseline.
            guard let previous else { return }
            let flag = self.accountsManager.currentAccount?.hasUpdatedToken ?? false
            guard Self.shouldRetryTokenRegistration(
                previous: previous,
                current: newState,
                hasUpdatedToken: flag
            ) else { return }
            Log.info(#file, "[FCM_REG] auth-state recovery detected: \(previous)→\(newState), hasUpdatedToken=\(flag) — re-attempting token registration")
            retry()
        }
        authStateLock.withLock { authStateSubscription = subscription }
    }

    /// Cancels the auth-state subscription. Used by tests to deflake
    /// teardown; production code holds the subscription for the full
    /// app lifetime.
    func cancelAuthStateSubscription() {
        authStateLock.withLock {
            authStateSubscription?.cancel()
            authStateSubscription = nil
            lastObservedAuthState = nil
        }
    }

    /// Pure decision helper for the auth-state-change retry path.
    /// Returns true iff the transition is a recovery edge — i.e. the
    /// new state is `.loggedIn`, the previous state was something else,
    /// and `hasUpdatedToken == false` (meaning the prior registration
    /// attempt did not confirm with the Circulation Manager). Mutation
    /// testing pins every branch via the `NotificationServiceTokenTests`
    /// `testShouldRetryTokenRegistration_*` cases.
    static func shouldRetryTokenRegistration(
        previous: TPPAccountAuthState,
        current: TPPAccountAuthState,
        hasUpdatedToken: Bool
    ) -> Bool {
        guard current == .loggedIn else { return false }
        guard previous != .loggedIn else { return false }
        return !hasUpdatedToken
    }

    /// Whether a nil profile document is worth reporting as a failure.
    ///
    /// A signed-out patron has nothing to register, so deferring is the correct
    /// outcome rather than a fault. The observed traffic includes that case — a
    /// Settings library switch to a library the patron is not signed in to —
    /// and reporting it buried the genuine failures. Kept as a pure predicate
    /// so the decision is table-testable, mirroring
    /// `shouldRetryTokenRegistration`.
    static func shouldReportProfileFetchFailure(authState: TPPAccountAuthState) -> Bool {
        authState != .loggedOut
    }

    /// What to do when the readiness wait throws.
    ///
    /// A pure decision, so the cases stay enumerable and table-testable; a branch
    /// buried in a Task is not. Neither blanket answer works: reporting nothing
    /// buries genuine failures, and reporting `.evicted` as a hard failure files
    /// one on every library switch.
    enum ReadinessFailureDisposition: Equatable {
        /// Expected and high-volume. Stay silent — a later auth-doc drive
        /// resolves it and the next trigger registers.
        case quiet
        /// The residual defect population. At t=0 "not ready yet" was noise;
        /// after a 45s bounded wait it means a genuinely wedged authentication
        /// document. Report under its own summary.
        ///
        /// Keeping it visible is what makes `d63871fd…` falsifiable. Silencing
        /// the timeout would drive that metric to near-zero whether registration
        /// succeeds or the account is simply never driven.
        case residual
        /// The authentication document will not arrive. Report it.
        case report
        /// The document fetch failed, which is reported where it happens.
        /// Counts toward the deferral limit.
        case deferred
    }

    static func disposition(forReadinessFailure error: AccountLoadError) -> ReadinessFailureDisposition {
        switch error {
        case .readinessTimedOut:
            // Waited the full bound and the document still had not arrived.
            // Low volume by construction, and the population a bounded wait does
            // NOT help — kept visible so success is measurable rather than assumed.
            return .residual
        case .evicted:
            // Library switch. AuthDocumentLoader re-drives this, and the
            // incoming account registers on its own trigger.
            return .quiet
        case .authDocumentFetchFailed:
            // Already filed as 700 where the fetch failed, and the next trigger
            // retries. Repeated deferrals are filed by `recordDeferral`.
            return .deferred
        case .malformedAuthDocument, .accountNotFound:
            // The document genuinely will not arrive for this account.
            return .report
        }
    }

    /// Deferrals for one account in this process after which registration
    /// is filed as a failure.
    static let deferralsBeforeFailure = 3

    /// Records a confirmed registration and ends the account's run of
    /// deferrals.
    func recordRegistrationSuccess(accountUUID: String, reason: String) {
        deferralLock.withLock { deferralCounts[accountUUID] = nil }
        outcomeRecorder.record(OutcomeEvent(name: "fcm_registration", parameters: [
            "outcome": "success", "reason": reason, "account_uuid": accountUUID
        ]))
    }

    /// A nil profile document while signed in follows a /patrons/me/ failure
    /// that the profile fetch reports itself, so it counts as a deferral.
    func recordProfileFetchDeferral(for account: Account, authState: TPPAccountAuthState) {
        recordDeferral(reason: "profile_fetch_nil", accountUUID: account.uuid, extra: [
            "auth_state": String(describing: authState),
            "has_updated_token": String(account.hasUpdatedToken)
        ])
    }

    /// A nil profile document whose request was never sent: the stored
    /// credentials cannot authenticate it and no refresh can repair them.
    /// Nothing else reports that, so the first one in a launch is filed as
    /// an error.
    private func recordUnsentProfileFetchDeferral(for account: Account, authState: TPPAccountAuthState) {
        recordDeferral(reason: "profile_fetch_not_attempted", accountUUID: account.uuid, extra: [
            "auth_state": String(describing: authState)
        ])
        let isFirst = deferralLock.withLock { () -> Bool in
            defer { didReportUnsentProfileFetch = true }
            return !didReportUnsentProfileFetch
        }
        guard isFirst else { return }
        errorLogger.logError(
            nil,
            summary: "[FCM_REG] token registration deferred: profile fetch not attempted, credentials cannot authenticate",
            metadata: ["accountUUID": account.uuid, "authState": String(describing: authState)]
        )
    }

    /// Records a designed deferral as an outcome event. The deferral that
    /// reaches `deferralsBeforeFailure` for one account is filed as an error,
    /// once, so registration that never succeeds in a session stays visible.
    private func recordDeferral(reason: String, accountUUID: String, extra: [String: String] = [:]) {
        let count = deferralLock.withLock { () -> Int in
            let next = (deferralCounts[accountUUID] ?? 0) + 1
            deferralCounts[accountUUID] = next
            return next
        }
        var parameters = extra
        parameters["outcome"] = "deferred"
        parameters["reason"] = reason
        parameters["account_uuid"] = accountUUID
        parameters["attempt"] = String(count)
        outcomeRecorder.record(OutcomeEvent(name: "fcm_registration", parameters: parameters))

        guard count == Self.deferralsBeforeFailure else { return }
        errorLogger.logError(
            nil,
            summary: "[FCM_REG] token registration failed: deferred repeatedly without success",
            metadata: [
                "accountUUID": accountUUID,
                "deferrals": count,
                "lastReason": reason
            ]
        )
    }

    static func sharedService() -> NotificationService {
        return shared
    }

    /// Runs configuration function, registers the app for remote notifications.
    func setupPushNotifications(completion: (@Sendable (_ granted: Bool) -> Void)? = nil) {
        notificationCenter.delegate = self
        notificationCenter.requestAuthorization(options: [.alert, .badge, .sound]) { granted, _ in
            if granted {
                DispatchQueue.main.async {
                    UIApplication.shared.registerForRemoteNotifications()
                }
            }
            completion?(granted)
        }
        Messaging.messaging().delegate = self
    }

    func getNotificationStatus(completion: @escaping @Sendable (_ areEnabled: Bool) -> Void) {
        notificationCenter.getNotificationSettings { notificationSettings in
            switch notificationSettings.authorizationStatus {
            case .authorized, .provisional: completion(true)
            default: completion(false)
            }
        }
    }

    /// Check if token exists on the server
    /// - Parameters:
    ///   - token: FCM token value
    ///   - completion: `(exists: Bool, error: Error?) -> Void`
    ///
    /// The existence of the token is based on the server response status code:
    /// - 200: exists
    /// - 404 doesn't exist
    /// `exists` is `nil` for any other response status code.
    private func checkTokenExists(_ token: String, endpointUrl: URL, completion: @escaping (Bool?, Error?) -> Void) {
        guard
            let requestUrl = URL(string: "\(endpointUrl.absoluteString)?device_token=\(token)")
        else {
            return
        }
        let request = URLRequest(url: requestUrl, applyingCustomUserAgent: true)
        _ = networkExecutor.addBearerAndExecute(request) { _, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode
            // Token exists if status code is 200, doesn't exist if 404.
            switch status {
            case 200: completion(true, error)
            case 404: completion(false, error)
            default: completion(nil, error)
            }
        }
    }

    /// Save token to the server
    /// - Parameters:
    ///   - token: FCM token value
    ///   - endpointUrl: device-registration endpoint
    ///   - completion: invoked with `true` only when the PUT returned a 2xx
    ///     status. Used by `updateToken` to gate `hasUpdatedToken`.
    func saveToken(_ token: String, endpointUrl: URL, completion: ((Bool) -> Void)? = nil) {
        guard let requestBody = TokenData(token: token).data else {
            completion?(false)
            return
        }
        var request = URLRequest(url: endpointUrl, applyingCustomUserAgent: true)
        request.httpMethod = "PUT"
        request.httpBody = requestBody
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        _ = networkExecutor.addBearerAndExecute(request) { _, response, error in
            if let error = error {
                self.errorLogger.logError(error,
                                          summary: "Couldn't upload token data",
                                          metadata: Self.tokenRequestErrorMetadata(endpointUrl: endpointUrl,
                                                                                   token: token,
                                                                                   response: response))
                completion?(false)
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            completion?((200..<300).contains(status))
        }
    }

    /// How long to wait for the current account's authentication document
    /// before giving up on this registration attempt.
    ///
    /// Bounded because an unbounded `awaitReady()` on a background path is the
    /// HelpSpot #18414 load-forever hang.
    ///
    /// 45s: the auth document can take over 10s on a cold network
    /// (`docs/architecture/account-state-machine.md`), and the wait must exceed
    /// `authDocInflightTimeout` (30s) to benefit from its wedge reclaim. Nothing
    /// re-fires registration after a timeout, so this budget is final.
    static let accountReadinessTimeout: TimeInterval = 45

    /// Coalesces the READINESS WAIT per account. Released when the Task body
    /// returns — i.e. when registration STARTS its network chain, not when the
    /// `/patrons/me/` fetch and PUT finish. So it prevents N concurrent waits
    /// collapsing into N registrations; it does not serialise two triggers that
    /// both arrive on an already-ready account.
    private let registrationClaims = RegistrationClaims()

    /// Read-only view of the claim table, for the readiness-gate test.
    ///
    /// The table itself is `private`: a stray `claim(_:)` would block push
    /// registration for that account permanently, since only the owning
    /// attempt's `defer` releases it.
    func isRegistrationClaimed(_ uuid: String) -> Bool {
        registrationClaims.isClaimed(uuid)
    }

    /// Sends FCM to the backend
    ///
    /// Update token when user account changes.
    ///
    /// `hasUpdatedToken` is set only once the server confirms the token
    /// (already exists or save succeeded). Setting it earlier would block every
    /// retry after a failed profile fetch, e.g. with stale SAML credentials, and
    /// the patron would get no hold notifications (HelpSpot 17680).
    func updateToken() {
        guard !(accountsManager.currentAccount?.hasUpdatedToken ?? false) else {
            return
        }

        // [FCM_REG] prefixes every outcome log so support logs show which step
        // blocked registration; the CM has no server-side signal for it.
        let authState = accountsManager.currentUserAccount.authState
        Log.info(#file, "[FCM_REG] updateToken start — authState=\(authState)")

        guard let account = accountsManager.currentAccount else {
            Log.warn(#file, "[FCM_REG] SKIP: no current account")
            return
        }

        // Wait for the auth document before `getProfileDocument`, which
        // returns nil without one. The FCM callback fires at launch before the
        // document lands, and a library switch notifies before the new account's
        // document is fetched; nothing else would retry registration.
        //
        // `awaitReady` fast-paths when the account is already terminal, so a
        // ready account pays nothing for this.
        // Claim this ACCOUNT's slot before waiting. Released on every exit path.
        let uuid = account.uuid
        guard registrationClaims.claim(uuid) else {
            Log.info(#file, "[FCM_REG] SKIP: a registration attempt is already in flight for this account")
            return
        }

        Task { [weak self] in
            guard let self else { return }
            defer { self.registrationClaims.release(uuid) }
            do {
                _ = try await account.awaitReady(timeout: Self.accountReadinessTimeout)
            } catch let error as AccountLoadError {
                // Three dispositions:
                //   .readinessTimedOut — .residual: the 45s bound elapsed. Reported
                //     under its own summary so a never-driven account stays visible.
                //   .evicted — .quiet: the patron switched library, and
                //     `AuthDocumentLoader` re-drives the account if it returns.
                // Everything else (authDocumentFetchFailed, malformedAuthDocument,
                // accountNotFound) means the document will not arrive, which is a
                // genuine registration failure and must stay visible.
                switch Self.disposition(forReadinessFailure: error) {
                case .quiet:
                    Log.info(#file, "[FCM_REG] deferred (expected): \(error) — a later auth-doc drive resolves this and the next trigger registers")
                    return
                case .residual:
                    Log.warn(#file, "[FCM_REG] deferred: account still not ready after \(Self.accountReadinessTimeout)s — auth document wedged")
                    self.errorLogger.logError(
                        nil,
                        summary: "[FCM_REG] token registration deferred: account not ready within timeout",
                        metadata: [
                            "accountUUID": account.uuid,
                            "timeout": Self.accountReadinessTimeout,
                            "loadState": "\(account.loadState)"
                        ]
                    )
                    return
                case .deferred:
                    Log.warn(#file, "[FCM_REG] deferred: account_load_failed — the authentication document fetch failed; the next trigger retries. error=\(error)")
                    self.recordDeferral(reason: "account_load_failed", accountUUID: account.uuid)
                    return
                case .report:
                    break
                }
                Log.warn(#file, "[FCM_REG] FAIL: account_load_failed — the authentication document will not arrive, so registration cannot proceed. error=\(error)")
                self.errorLogger.logError(
                    nil,
                    summary: "[FCM_REG] token registration deferred: account load failed",
                    metadata: [
                        "accountUUID": account.uuid,
                        "error": String(describing: error)
                    ]
                )
                return
            } catch {
                Log.warn(#file, "[FCM_REG] deferred: readiness wait ended without a terminal state. error=\(error)")
                return
            }
            // A1: re-resolve rather than trusting the captured instance.
            // `awaitReady` resolves on UUID-keyed STATE, but `getProfileDocument`
            // reads `details` off a specific Account OBJECT, and instance
            // identity is not stable (`docs/architecture/account-state-machine.md`)
            // — a `loadCatalogs` refresh mid-wait builds a fresh instance, writes
            // the terminal state from ITS details, and leaves the captured one
            // nil forever.
            guard let live = self.accountsManager.currentAccount, live.uuid == account.uuid else {
                Log.info(#file, "[FCM_REG] SKIP: current account changed during the readiness wait — the new account's own trigger will register it")
                return
            }
            // The `hasUpdatedToken` guard at the top of `updateToken()` is read
            // BEFORE the wait. Re-read it here — a concurrent path may have
            // confirmed registration while we waited, and re-running the full
            // checkTokenExists -> saveToken pipeline would be duplicate traffic
            // against the Circulation Manager.
            guard !live.hasUpdatedToken else {
                Log.info(#file, "[FCM_REG] SKIP: token was registered while waiting for readiness")
                return
            }
            guard live.details != nil else {
                Log.warn(#file, "[FCM_REG] FAIL: details_still_nil — the account reported ready but the live instance has no details")
                self.errorLogger.logError(
                    nil,
                    summary: "[FCM_REG] token registration deferred: details nil after readiness",
                    metadata: ["accountUUID": account.uuid]
                )
                return
            }
            await self.performTokenRegistration(for: live)
        }
    }

    /// Registration proper. Split out of `updateToken()` so the readiness gate
    /// above reads as one decision; the body below is unchanged behaviour.
    ///
    /// `async` because `getProfileDocument` is awaited now. The body
    /// is otherwise unchanged; `self` no longer needs the weak dance because
    /// the awaiting frame holds it.
    private func performTokenRegistration(for account: Account) async {
        let fetch: ProfileDocumentFetch
        if let profileFetcherOverride {
            fetch = await profileFetcherOverride(account)
        } else {
            // Repeated deferrals file their own error, so a 401 here is an outcome.
            fetch = await account.fetchProfileDocument(unauthorizedIsOutcome: true)
        }
        if case .skippedNoProfileURL = fetch {
            Log.warn(#file, "[FCM_REG] FAIL: no_profile_url — the library has no profile document, so it cannot register for push")
            outcomeRecorder.record(OutcomeEvent(name: "fcm_registration", parameters: [
                "outcome": "unsupported", "reason": "no_profile_url", "account_uuid": account.uuid
            ]))
            return
        }
        guard case .document(let profileDocument) = fetch else {
            // Resolve the auth state for the account this attempt is FOR.
            // Reading `currentUserAccount` here would report the wrong
            // library's state if a switch landed mid-fetch — the same
            // cross-account drift that made `markTokenRegistered` take an
            // explicit account.
            let currentAuthState = self.accountsManager.userAccount(for: account.uuid).authState

            // A signed-out patron has nothing to register. Deferring is the
            // CORRECT outcome, not a failure — the observed traffic includes
            // this case (a Settings library switch to a library the patron
            // is not signed in to). Reporting it as an error is noise that
            // hides the real failures.
            guard Self.shouldReportProfileFetchFailure(authState: currentAuthState) else {
                Log.info(#file, "[FCM_REG] SKIP: patron signed out — nothing to register")
                return
            }

            // This message previously blamed
            // "SAML-stale credentials, no credentials, network failure",
            // which is what this volume was triaged against for months and
            // is not what the device logs showed: the dominant cause was an
            // authentication document that had not loaded yet, so this
            // method returned on its first guard without issuing a request.
            // That is now gated by a readiness wait in `updateToken()`, so
            // reaching here means the profile fetch genuinely failed; the fetch
            // reports that failure itself, and this attempt is a deferral.
            Log.warn(#file, "[FCM_REG] FAIL: profile_doc_missing — /patrons/me/ returned nil after the account was ready. Suspect credentials or the network. authState=\(currentAuthState)")
            if case .skippedCredentialsCannotAuthenticate = fetch {
                recordUnsentProfileFetchDeferral(for: account, authState: currentAuthState)
            } else {
                self.recordProfileFetchDeferral(for: account, authState: currentAuthState)
            }
            return
        }
        guard let endpointHref = profileDocument.linksWith(.deviceRegistration).first?.href,
              let endpointUrl = URL(string: endpointHref)
        else {
            Log.warn(#file, "[FCM_REG] FAIL: device_registration_link_missing — profile doc returned but had no deviceRegistration link. Library may not support push.")
            outcomeRecorder.record(OutcomeEvent(name: "fcm_registration", parameters: [
                "outcome": "unsupported", "reason": "device_registration_link_missing", "account_uuid": account.uuid
            ]))
            return
        }
        Messaging.messaging().token { [weak self] token, error in
            if token == nil {
                Log.warn(#file, "[FCM_REG] FAIL: fcm_token_unavailable — Firebase Messaging returned no token. error=\(error?.localizedDescription ?? "nil")")
            }
            self?.continueRegistration(for: account, token: token, endpointUrl: endpointUrl)
        }
    }

    /// The registration steps after Firebase Messaging answers: check the
    /// token on the Circulation Manager, save it if missing, and record the
    /// outcome. Internal so each arm can be tested without Firebase.
    func continueRegistration(for account: Account, token: String?, endpointUrl: URL) {
        guard let token else {
            recordDeferral(reason: "fcm_token_unavailable", accountUUID: account.uuid)
            return
        }
        let checkExists = tokenExistsCheckOverride ?? { [weak self] token, url, completion in
            self?.checkTokenExists(token, endpointUrl: url) { exists, _ in completion(exists) }
        }
        let save = tokenSaverOverride ?? { [weak self] token, url, completion in
            self?.saveToken(token, endpointUrl: url, completion: completion)
        }
        checkExists(token, endpointUrl) { [weak self] exists in
            guard let self else { return }
            guard let exists = exists else {
                // Inconclusive (non-200/404 status). Leave flag false so
                // the next sign-in / account-change observer retries.
                Log.warn(#file, "[FCM_REG] FAIL: exists_check_inconclusive — token-exists check returned non-200/non-404 (likely 401 or 5xx). Will retry on next sign-in / account-change.")
                self.recordDeferral(reason: "exists_check_inconclusive", accountUUID: account.uuid)
                return
            }
            if exists {
                Log.info(#file, "[FCM_REG] SUCCESS: token_already_registered — CM has the FCM token, no save needed")
                self.markTokenRegistered(for: account)
                self.recordRegistrationSuccess(accountUUID: account.uuid, reason: "token_already_registered")
            } else {
                save(token, endpointUrl) { [weak self] succeeded in
                    guard let self else { return }
                    guard succeeded else {
                        Log.warn(#file, "[FCM_REG] FAIL: save_failed — PUT to deviceRegistration endpoint did not return 2xx. CM does not have the token. Will retry on next sign-in / account-change.")
                        self.recordDeferral(reason: "save_failed", accountUUID: account.uuid)
                        return
                    }
                    Log.info(#file, "[FCM_REG] SUCCESS: token_saved — CM accepted the new FCM token (PUT 2xx)")
                    self.markTokenRegistered(for: account)
                    self.recordRegistrationSuccess(accountUUID: account.uuid, reason: "token_saved")
                }
            }
        }
    }

    /// Latches `hasUpdatedToken = true` once the FCM token is confirmed on the
    /// server, on the account the attempt was made for rather than the current
    /// one. Registration is asynchronous, so a library switch can land
    /// mid-attempt; latching the new current account would leave it marked
    /// registered and never retried.
    private func markTokenRegistered(for account: Account) {
        account.hasUpdatedToken = true
    }

    /// Pure success-decision helper used by `updateToken` and locked by unit
    /// tests. Returns true ONLY when the FCM token is confirmed registered with
    /// the Circulation Manager — i.e., every prerequisite succeeded AND either
    /// the token already exists on the server (no save needed) or a save
    /// attempt completed successfully. Returning false here means "leave the
    /// `hasUpdatedToken` flag false so the next sign-in observer can retry."
    ///
    /// - Parameters:
    ///   - profileDocument: the `/patrons/me/` document, or nil on auth failure.
    ///   - hasDeviceRegistrationLink: true iff the profile doc advertised a
    ///     device-registration link.
    ///   - fcmToken: the FCM token from Firebase Messaging, or nil if unavailable.
    ///   - existsResult: result of the token-exists check (true = already
    ///     registered, false = needs save, nil = inconclusive status).
    ///   - saveSucceeded: nil if save wasn't attempted (because exists==true or
    ///     an earlier guard short-circuited), otherwise true/false from PUT.
    static func shouldMarkTokenRegistered(
        profileDocumentPresent: Bool,
        hasDeviceRegistrationLink: Bool,
        fcmTokenPresent: Bool,
        existsResult: Bool?,
        saveSucceeded: Bool?
    ) -> Bool {
        guard profileDocumentPresent,
              hasDeviceRegistrationLink,
              fcmTokenPresent,
              let exists = existsResult else {
            return false
        }
        if exists { return true }
        return saveSucceeded == true
    }

    /// Error-report metadata for a failed device-registration request. The
    /// FCM token identifies the device, so the report says only whether one
    /// was sent; the token itself stays on the device.
    static func tokenRequestErrorMetadata(endpointUrl: URL, token: String, response: URLResponse?) -> [String: Any] {
        [
            "requestURL": endpointUrl,
            "tokenPresent": !token.isEmpty,
            "statusCode": (response as? HTTPURLResponse)?.statusCode ?? 0
        ]
    }

    func deleteToken(_ token: String, endpointUrl: URL) {
        guard let requestBody = TokenData(token: token).data else {
            return
        }
        var request = URLRequest(url: endpointUrl, applyingCustomUserAgent: true)
        request.httpMethod = "DELETE"
        request.httpBody = requestBody
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        _ = networkExecutor.addBearerAndExecute(request) { _, response, error in
            if let error = error {
                self.errorLogger.logError(error,
                                          summary: "Couldn't delete token data",
                                          metadata: Self.tokenRequestErrorMetadata(endpointUrl: endpointUrl,
                                                                                   token: token,
                                                                                   response: response))
            }
        }
    }

    /// Five sign-out and library-removal call sites invoke this and return, so
    /// it keeps a synchronous signature and starts the work itself. The profile
    /// fetch is awaited inside, which is also what puts the
    /// continuation on the main actor rather than wherever the network layer
    /// delivered.
    func deleteToken(for account: Account) {
        Task {
            let profileDocument = await account.getProfileDocument()
            guard let endpointHref = profileDocument?.linksWith(.deviceRegistration).first?.href,
                  let endpointUrl = URL(string: endpointHref)
            else {
                return
            }
            Messaging.messaging().token { token, _ in
                if let token {
                    self.deleteToken(token, endpointUrl: endpointUrl)
                }
            }
        }
    }

    // MARK: - Messaging Delegate

    /// Notifies that the token is updated.
    /// Logs the token with a grep-able marker that
    /// `scripts/test-push-notifications.py` reads. Debug level, because
    /// `Log` forwards every other level to Crashlytics on release devices and
    /// the token identifies the device.
    public func messaging(_ messaging: Messaging, didReceiveRegistrationToken fcmToken: String?) {
        if let token = fcmToken {
            Log.debug(#file, "[FCM_TOKEN_REGISTERED] \(token)")
        }
        updateToken()
    }

    /// Returns the current FCM token, if available.
    func currentFCMToken() async -> String? {
        try? await Messaging.messaging().token()
    }

    // MARK: - Notification Center Delegate Methods

    /// Called when app receives a notification while in foreground.
    /// Shows the notification banner and triggers a throttled sync.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .badge, .sound])

        logNotificationReceived(notification.request.content, context: "foreground")

        // Sync with throttle to avoid redundant network calls
        // The registry already protects against concurrent syncs (.syncing state check)
        syncWithThrottle()
    }

    /// Called when user taps a notification to open the app.
    /// Triggers sync and navigates to Holds tab for hold-related notifications.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        logNotificationReceived(response.notification.request.content, context: "tapped")

        let userInfo = response.notification.request.content.userInfo
        let isHoldNotification = isHoldRelatedNotification(userInfo)

        // Sync to fetch fresh data from server
        // Throttled to avoid duplicate syncs
        // Note: Server may send notifications before OPDS feed reflects availability
        syncWithThrottle { [weak self] errorDocument, newBooks in
            if let errorDocument = errorDocument {
                Log.error(#file, "[Notification] Sync failed: \(errorDocument)")
            } else {
                Log.info(#file, "[Notification] Sync completed. New books: \(newBooks)")
                self?.logHeldBooksState()
            }
        }

        // Navigate to Holds tab for hold-related notifications. The readiness
        // wait is bounded, so the system completion handler below is always
        // called; the decision lives in `decideHoldNavigation(...)` so it is
        // testable.
        if isHoldNotification {
            // Box the non-`Sendable` UNUserNotificationCenter completion handler so
            // it can cross into the `@Sendable @MainActor` navigation Task; it is
            // invoked exactly once, on the main actor. Mirrors `ImageCompletionBox`.
            let completionBox = NotificationCompletionBox(completionHandler)
            Task { @MainActor in
                let outcome = await Self.decideHoldNavigation(
                    currentAccount: self.accountsManager.currentAccount
                )
                switch outcome {
                case .navigate:
                    AppContainer.production().navigateToTabRoot(.holds)
                    Log.info(#file, "[Notification] Navigated to Holds tab")
                case .skipUnsupportedReservations:
                    Log.warn(#file, "[Notification] Cannot navigate to Holds - account doesn't support reservations")
                case .skipNoCurrentAccount:
                    Log.warn(#file, "[Notification] Cannot navigate to Holds - no current account")
                case .skipDetailsFailed:
                    Log.warn(#file, "[Notification] Cannot navigate to Holds - awaitReady failed")
                }
                completionBox.call()
            }
        } else {
            completionHandler()
        }
    }

    // MARK: - Testable seam (Bucket A migration)
    //
    // `UNNotificationResponse` has no public constructor, so the "navigate to
    // Holds for this account state?" decision is extracted here for tests.

    /// Navigation decision for a hold-related notification tap.
    enum HoldNavigationOutcome: Equatable {
        /// Navigate to the Holds tab.
        case navigate
        /// Skip navigation — the current account does not support
        /// reservations (still loaded, just not enabled).
        case skipUnsupportedReservations
        /// Skip navigation — no current account.
        case skipNoCurrentAccount
        /// Skip navigation — the readiness wait failed or timed out.
        case skipDetailsFailed
    }

    /// Decide whether to navigate to Holds for a hold-related
    /// notification tap, awaiting the account's state machine instead of
    /// reading raw `details?`. This is the Bucket A migration's
    /// testable seam — `userNotificationCenter(...)` delegates the
    /// account-state check here, then performs side-effecting navigation
    /// on the `.navigate` outcome.
    ///
    /// - Parameters:
    ///   - currentAccount: the account to check; pass
    ///     `accountsManager.currentAccount` from production.
    ///   - readinessTimeout: bound on the readiness wait. The notification
    ///     center's completion handler is called only after this returns.
    /// - Returns: navigation outcome; caller performs the actual
    ///   `tabRouterHub.navigate(to: .holds)` side effect on `.navigate`.
    static func decideHoldNavigation(
        currentAccount: Account?,
        readinessTimeout: TimeInterval = Account.defaultReadinessTimeout
    ) async -> HoldNavigationOutcome {
        guard let currentAccount = currentAccount else {
            return .skipNoCurrentAccount
        }
        let details: AccountDetails
        do {
            details = try await currentAccount.awaitReady(timeout: readinessTimeout)
        } catch {
            return .skipDetailsFailed
        }
        return details.supportsReservations ? .navigate : .skipUnsupportedReservations
    }

    // MARK: - Sync Throttling

    /// Shared with the scene foreground sync (`ForegroundShelfSync`), so a push
    /// and a foreground within the same window do not both sync.
    private static let lastSyncTimestampKey = UserDefaultsShelfSyncTimestampStore.key
    private static let syncThrottleSeconds: TimeInterval = 30

    /// Syncs the book registry with throttling to prevent redundant network calls.
    /// Uses the same throttle as the scene foreground sync to coordinate syncs.
    private func syncWithThrottle(completion: ((_ errorDocument: [AnyHashable: Any]?, _ newBooks: Bool) -> Void)? = nil) {
        // Skip if user isn't authenticated
        guard AppContainer.production().accountsManager.currentUserAccount.hasCredentials() else {
            completion?(nil, false)
            return
        }

        // Check throttle
        let lastSync = UserDefaults.standard.double(forKey: Self.lastSyncTimestampKey)
        let now = Date().timeIntervalSince1970

        guard (now - lastSync) > Self.syncThrottleSeconds else {
            Log.debug(#file, "[Notification Sync] Skipped - synced recently")
            completion?(nil, false)
            return
        }

        // Update timestamp before sync to prevent concurrent triggers
        UserDefaults.standard.set(now, forKey: Self.lastSyncTimestampKey)

        Log.info(#file, "[Notification Sync] Starting sync")
        bookRegistry.sync(completion: completion)
    }

    // MARK: - Notification Classification

    /// Event types sent by the Circulation Manager backend.
    /// See: circulation/src/palace/manager/celery/tasks/notifications.py
    enum NotificationEventType: String {
        case holdAvailable = "HoldAvailable"
        case holdRemoved = "HoldRemoved"
        case loanExpiry = "LoanExpiry"
        case loanRemoved = "LoanRemoved"

        var isHoldRelated: Bool {
            switch self {
            case .holdAvailable, .holdRemoved: return true
            case .loanExpiry, .loanRemoved: return false
            }
        }
    }

    /// Parses the event type from a push notification's userInfo.
    ///
    /// The CM backend sends `event_type` (e.g. "HoldAvailable", "LoanExpiry").
    /// Note: `userInfo["type"]` is the book's identifier type (e.g. "ISBN"),
    /// NOT the notification type — do not use it for routing.
    private func eventType(from userInfo: [AnyHashable: Any]) -> NotificationEventType? {
        guard let rawType = userInfo["event_type"] as? String else { return nil }
        return NotificationEventType(rawValue: rawType)
    }

    /// Determines if a notification is related to holds/reservations.
    ///
    /// Checks the `event_type` field from the CM backend payload first,
    /// then falls back to keyword matching on the notification text for
    /// local test notifications or non-standard payloads.
    private func isHoldRelatedNotification(_ userInfo: [AnyHashable: Any]) -> Bool {
        // Primary: check the CM backend's event_type field
        if let event = eventType(from: userInfo) {
            return event.isHoldRelated
        }

        // Fallback: keyword match on notification text (covers local test
        // notifications and any non-standard push payloads)
        if let aps = userInfo["aps"] as? [String: Any],
           let alert = aps["alert"] as? [String: Any] {
            let title = (alert["title"] as? String)?.lowercased() ?? ""
            let body = (alert["body"] as? String)?.lowercased() ?? ""
            let keywords = ["available", "ready", "hold", "reservation"]
            return keywords.contains { title.contains($0) || body.contains($0) }
        }

        // For local notifications with our test userInfo format
        if let type = userInfo["event_type"] as? String {
            return type.lowercased().contains("hold")
        }

        // Default: assume hold-related to ensure navigation on unknown payloads
        return true
    }

    // MARK: - Debug Logging

    /// Push payload keys that may be logged. The payload also carries patron
    /// identifiers such as `authorization_identifier`, and the device log is
    /// attached to support emails, so only listed keys are written.
    static let loggableUserInfoKeys = ["event_type", "type", "identifier", "library", "days_to_expiry"]

    static func notificationLogMessage(
        title: String,
        body: String,
        userInfo: [AnyHashable: Any],
        context: String,
        timestamp: String
    ) -> String {
        let fields = loggableUserInfoKeys.compactMap { key in
            userInfo[key].map { "\(key): \($0)" }
        }
        return """
      [Notification] Received (\(context)) at \(timestamp)
        Title: \(title)
        Body: \(body)
        UserInfo: \(fields.joined(separator: ", "))
      """
    }

    /// Logs notification details for debugging
    private func logNotificationReceived(_ content: UNNotificationContent, context: String) {
        Log.info(#file, Self.notificationLogMessage(
            title: content.title,
            body: content.body,
            userInfo: content.userInfo,
            context: context,
            timestamp: ISO8601DateFormatter().string(from: Date())
        ))
    }

    /// Logs current held books state for debugging availability sync issues
    private func logHeldBooksState() {
        let heldBooks = bookRegistry.heldBooks
        Log.info(#file, "[Notification] Held books count: \(heldBooks.count)")

        for book in heldBooks {
            var status = "unknown"
            var position: UInt = 0

            book.defaultAcquisition?.availability.match(unavailable: 
                { _ in status = "unavailable" },
                limited: { _ in status = "limited" },
                unlimited: { _ in status = "unlimited" },
                reserved: { reserved in
                    status = "reserved"
                    position = reserved.holdPosition
                },
                ready: { _ in status = "READY" }
            )

            Log.info(#file, "[Notification] '\(book.title)' - \(status), position: \(position)")
        }
    }

    // MARK: - Local Hold Notifications

    /// Requests notification authorization from the user.
    /// Called when placing a hold so the user can receive availability notifications.
    class func requestAuthorization() {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.badge, .sound, .alert]) { granted, error in
            Log.info(#file, "Notification Authorization: granted=\(granted), error=\(error?.localizedDescription ?? "nil")")
        }
    }

    /// Compares cached book availability with new data to detect when a hold becomes ready.
    /// Creates a local notification if a book transitions from "reserved" to "ready".
    ///
    /// Called by the registry sync's merge (`BookRegistrySync.sync`). If local notifications appear
    /// before the book is actually borrowable, it indicates the server OPDS feed returned
    /// "ready" status before the book was available (server-side timing issue).
    ///
    /// - Parameters:
    ///   - cachedRecord: The previously cached book record
    ///   - newBook: The newly fetched book data
    class func compareAvailability(cachedRecord: TPPBookRegistryRecord, andNewBook newBook: TPPBook) {
        var wasOnHold = false
        var isNowReady = false
        var oldStatus = "unknown"
        var newStatus = "unknown"
        var holdPosition: UInt = 0

        let oldAvail = cachedRecord.book.defaultAcquisition?.availability
        oldAvail?.match(unavailable: 
            { _ in oldStatus = "unavailable" },
            limited: { _ in oldStatus = "limited" },
            unlimited: { _ in oldStatus = "unlimited" },
            reserved: { reserved in
                oldStatus = "reserved (pos: \(reserved.holdPosition))"
                holdPosition = reserved.holdPosition
                wasOnHold = true
            },
            ready: { _ in oldStatus = "ready" }
        )

        let newAvail = newBook.defaultAcquisition?.availability
        newAvail?.match(unavailable: 
            { _ in newStatus = "unavailable" },
            limited: { _ in newStatus = "limited" },
            unlimited: { _ in newStatus = "unlimited" },
            reserved: { reserved in newStatus = "reserved (pos: \(reserved.holdPosition))" },
            ready: { _ in
                newStatus = "ready"
                isNowReady = true
            }
        )

        // Log availability changes for debugging
        if oldStatus != newStatus {
            Log.info(#file, "[Hold Availability] '\(newBook.title)' changed: \(oldStatus) → \(newStatus)")
        }

        if wasOnHold && isNowReady {
            Log.info(#file, "[Hold Notification] Creating for '\(newBook.title)' - was position \(holdPosition), now ready")
            createNotificationForReadyCheckout(book: newBook)
        }
    }

    /// Updates the app icon badge to show the count of holds ready to borrow.
    /// Called after sync to reflect current ready-to-borrow count.
    ///
    /// - Parameter heldBooks: Array of books currently on hold
    class func updateAppIconBadge(heldBooks: [TPPBook]) {
        var readyCount = 0
        for book in heldBooks {
            book.defaultAcquisition?.availability.match(unavailable: 
                nil,
                limited: nil,
                unlimited: nil,
                reserved: nil,
                ready: { _ in readyCount += 1 }
            )
        }
        Task { @MainActor in
            if UIApplication.shared.applicationIconBadgeNumber != readyCount {
                UIApplication.shared.applicationIconBadgeNumber = readyCount
            }
        }
    }

    /// Determines if a background fetch is needed based on held books count.
    /// Skips expensive network operations if user has no holds.
    ///
    /// - Returns: `true` if the user has held books and should fetch updates
    class func backgroundFetchIsNeeded() -> Bool {
        let count = AppContainer.production().bookRegistry.heldBooks.count
        Log.info(#file, "[Background Fetch] Held books: \(count)")
        return count > 0
    }

    /// Creates a local notification when a hold becomes ready to checkout.
    ///
    /// - Parameter book: The book that is now ready to borrow
    private class func createNotificationForReadyCheckout(book: TPPBook) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized else { return }

            let content = UNMutableNotificationContent()
            content.title = Strings.UserNotifications.downloadReady
            content.body = NSLocalizedString("The title you reserved, \(book.title), is available.", comment: "")
            content.sound = UNNotificationSound.default
            content.categoryIdentifier = HoldNotificationCategoryIdentifier
            content.userInfo = ["bookID": book.identifier]

            let request = UNNotificationRequest(
                identifier: book.identifier,
                content: content,
                trigger: nil
            )

            center.add(request) { error in
                if let error = error {
                    TPPErrorLogger.logError(
                        error as NSError,
                        summary: "Error creating notification for ready checkout",
                        metadata: ["book": book.loggableDictionary()]
                    )
                }
            }
        }
    }
}

// MARK: - NotificationCompletionBox

/// Carries the non-`Sendable` `UNUserNotificationCenter` completion handler across
/// the `@Sendable @MainActor` hold-navigation Task in
/// `userNotificationCenter(_:didReceive:withCompletionHandler:)`. Invoked exactly
/// once, on the main actor, never concurrently — so `@unchecked Sendable` is sound.
/// Mirrors `ImageCompletionBox` / `CarPlayImageCompletionBox`.
private final class NotificationCompletionBox: @unchecked Sendable {
    private let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
    func call() { handler() }
}
