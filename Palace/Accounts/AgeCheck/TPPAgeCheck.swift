import Foundation
import PalacePreferences

protocol TPPAgeCheckValidationDelegate: AnyObject, Sendable {
    var minYear: Int { get }
    var currentYear: Int { get }
    var birthYearList: [Int] { get }
    var ageCheckCompleted: Bool { get set }

    func isValid(birthYear: Int) -> Bool

    func didCompleteAgeCheck(_ birthYear: Int)
    func didFailAgeCheck()
}

/// How an age-check request ended. `unanswered` covers a sheet closed without an
/// answer and a check that could not run (no library, details missing or late);
/// callers that act on an under-age answer must not act on it.
@objc enum TPPAgeCheckOutcome: Int {
    case aboveAgeLimit
    case belowAgeLimit
    case unanswered
}

@objc protocol TPPAgeCheckVerifying {
    /// `completion` gets `true` only for `.aboveAgeLimit`.
    func verifyCurrentAccountAgeRequirement(userAccountProvider: TPPUserAccountProvider,
                                            currentLibraryAccountProvider: TPPCurrentLibraryAccountProvider,
                                            completion: ((Bool) -> Void)?)

    /// Every request completes exactly once, on the main queue, including when the
    /// sheet is dismissed.
    func checkCurrentAccountAge(userAccountProvider: TPPUserAccountProvider,
                                currentLibraryAccountProvider: TPPCurrentLibraryAccountProvider,
                                outcome: ((TPPAgeCheckOutcome) -> Void)?)
}

protocol TPPAgeCheckChoiceStorage: AnyObject {
    var userPresentedAgeCheck: Bool { get set }
}

@objcMembers final class TPPAgeCheck: NSObject, TPPAgeCheckValidationDelegate, TPPAgeCheckVerifying, @unchecked Sendable {
    // @unchecked Sendable invariant: all mutable presentation state
    // (`handlerList`, `isPresenting`) is read and written exclusively inside
    // `serialQueue.async` blocks, which provide mutual exclusion. The remaining
    // stored properties (`serialQueue`, `ageCheckChoiceStorage`, `minYear`,
    // `currentYear`, `birthYearList`, `presentAgeVerification`) are immutable
    // `let`s. `ageCheckCompleted` is a delegate-protocol flag touched on the
    // main thread during presentation.
    // This resolves the 'capture of self in @Sendable closure' diagnostic on the
    // serialQueue closures. No logic change.

    // Members
    private let serialQueue = DispatchQueue(label: "\(Bundle.main.bundleIdentifier ?? "org.thepalaceproject.palace").ageCheck")
    private var handlerList = [(TPPAgeCheckOutcome) -> Void]()
    private var isPresenting = false
    private let ageCheckChoiceStorage: TPPAgeCheckChoiceStorage
    private let presentAgeVerification: @MainActor (UIViewController) -> Void
    private let readinessTimeout: TimeInterval
    var ageCheckCompleted: Bool = false

    let minYear: Int
    let currentYear: Int
    let birthYearList: [Int]

    /// - Parameters:
    ///   - presentAgeVerification: shows the age-check screen. Tests pass a spy
    ///     so the screen never reaches the host app's window.
    ///   - readinessTimeout: bound on the account-readiness wait; on timeout
    ///     the check reports `.unanswered`, as for a failed load.
    init(ageCheckChoiceStorage: TPPAgeCheckChoiceStorage,
         presentAgeVerification: @escaping @MainActor (UIViewController) -> Void = { TPPPresentationUtils.safelyPresent($0) },
         readinessTimeout: TimeInterval = Account.defaultReadinessTimeout) {
        self.ageCheckChoiceStorage = ageCheckChoiceStorage
        self.presentAgeVerification = presentAgeVerification
        self.readinessTimeout = readinessTimeout
        minYear = 1900
        currentYear = Calendar.current.component(.year, from: Date())
        birthYearList = Array(minYear...currentYear)

        super.init()
    }

    /// Completes on the age check's serial queue, as before the outcome API.
    func verifyCurrentAccountAgeRequirement(userAccountProvider: TPPUserAccountProvider,
                                            currentLibraryAccountProvider: TPPCurrentLibraryAccountProvider,
                                            completion: ((Bool) -> Void)?) {
        verifyCurrentAccountAgeRequirement(
            userAccountProvider: userAccountProvider,
            currentLibraryAccountProvider: currentLibraryAccountProvider,
            outcomeOnSerialQueue: completion.map { completion in { completion($0 == .aboveAgeLimit) } }
        )
    }

    /// Completes on the main queue, so a main-actor caller's closure is safe.
    func checkCurrentAccountAge(userAccountProvider: TPPUserAccountProvider,
                                currentLibraryAccountProvider: TPPCurrentLibraryAccountProvider,
                                outcome completion: ((TPPAgeCheckOutcome) -> Void)?) {
        let onMain = completion.map { completion in
            let box = AgeCheckMainHandler(handler: completion)
            return { (outcome: TPPAgeCheckOutcome) in DispatchQueue.main.async { box.handler(outcome) } }
        }
        verifyCurrentAccountAgeRequirement(userAccountProvider: userAccountProvider,
                                           currentLibraryAccountProvider: currentLibraryAccountProvider,
                                           outcomeOnSerialQueue: onMain)
    }

    private func verifyCurrentAccountAgeRequirement(userAccountProvider: TPPUserAccountProvider,
                                                    currentLibraryAccountProvider: TPPCurrentLibraryAccountProvider,
                                                    outcomeOnSerialQueue completion: ((TPPAgeCheckOutcome) -> Void)?) {
        // The age check is a gate fired before catalog rendering:
        //   1. `.detailsLoaded`: queue `continueAgeRequirementCheck` on
        //      `serialQueue` directly.
        //   2. `.detailsFailed` / `.detailsEvicted`: report `.unanswered` on `serialQueue`.
        //   3. Otherwise: await `awaitReady(timeout:)` in a Task; a timeout
        //      reports `.unanswered`, like a failed load.
        // The fast path must enqueue immediately so `didCompleteAgeCheck`'s
        // serial-queue work sees the queued handlers (TPPAgeCheckTests.testAge*).
        // The non-Sendable provider and completion travel in one box.
        let callbacks = AgeCheckCallbacks(userAccountProvider: userAccountProvider,
                                          completion: completion)

        guard let currentAccount = currentLibraryAccountProvider.currentAccount else {
            serialQueue.async { callbacks.completion?(.unanswered) }
            return
        }

        switch currentAccount.loadState {
        case .detailsLoaded(let accountDetails):
            serialQueue.async { [weak self] in
                self?.continueAgeRequirementCheck(
                    accountDetails: accountDetails,
                    userAccountProvider: callbacks.userAccountProvider,
                    completion: callbacks.completion
                )
            }
        case .detailsFailed, .detailsEvicted:
            // Treat both terminals identically here: age-check cannot
            // proceed without `AccountDetails`, so a failed load AND an
            // evicted account both short-circuit to `.unanswered`.
            // Disambiguation matters for the auth-doc driver
            // (`AccountsManager.driveCurrentAccountAuthDocIfNeeded`), but
            // for the consumer side a missing details payload is a
            // missing details payload regardless of why.
            serialQueue.async { callbacks.completion?(.unanswered) }
        case .notLoaded, .basicInfoLoaded, .detailsLoading:
            // Carry the non-Sendable `Account` across the `awaitReady()`
            // await boundary in a documented box (same posture as
            // `AgeCheckCallbacks`): the account is only read inside the
            // Task via `awaitReady()`, never mutated concurrently here.
            let accountBox = AgeCheckAccountBox(account: currentAccount)
            let readinessTimeout = self.readinessTimeout
            Task { [weak self] in
                let accountDetails: AccountDetails
                do {
                    accountDetails = try await accountBox.account.awaitReady(timeout: readinessTimeout)
                } catch {
                    self?.serialQueue.async { callbacks.completion?(.unanswered) }
                    return
                }
                self?.serialQueue.async {
                    self?.continueAgeRequirementCheck(
                        accountDetails: accountDetails,
                        userAccountProvider: callbacks.userAccountProvider,
                        completion: callbacks.completion
                    )
                }
            }
        }
    }

    /// Sync continuation of `verifyCurrentAccountAgeRequirement` running
    /// on the existing serial queue once `awaitReady()` has resolved.
    /// Splitting the body keeps the queue-isolated state mutations
    /// (`handlerList`, `isPresenting`) on the serial queue exactly as
    /// before — only the `details` read moved through the await boundary.
    private func continueAgeRequirementCheck(
        accountDetails: AccountDetails,
        userAccountProvider: TPPUserAccountProvider,
        completion: ((TPPAgeCheckOutcome) -> Void)?
    ) {
        if userAccountProvider.needsAuth == true || accountDetails.userAboveAgeLimit {
            completion?(.aboveAgeLimit)
            return
        }

        if !accountDetails.userAboveAgeLimit && ageCheckChoiceStorage.userPresentedAgeCheck {
            completion?(.belowAgeLimit)
            return
        }

        // Queue the callback
        if let completion = completion {
            handlerList.append(completion)
        }

        // We're already presenting the age verification, return
        if isPresenting {
            return
        }

        let accountDetailsCompletion: (TPPAgeCheckOutcome) -> Void = { outcome in
            accountDetails.userAboveAgeLimit = outcome == .aboveAgeLimit
        }
        handlerList.append(accountDetailsCompletion)

        // Perform age check presentation
        isPresenting = true
        presentAgeVerificationView()
    }

    fileprivate func presentAgeVerificationView() {
        DispatchQueue.main.async { [presentAgeVerification] in
            let vc = TPPAgeCheckViewController(ageCheckDelegate: self)
            let navigationVC = UINavigationController(rootViewController: vc)
            presentAgeVerification(navigationVC)
        }
    }

    func isValid(birthYear: Int) -> Bool {
        return birthYear >= minYear && birthYear <= currentYear
    }

    func didCompleteAgeCheck(_ birthYear: Int) {
        self.serialQueue.async { [weak self] in
            let aboveAgeLimit = Calendar.current.component(.year, from: Date()) - birthYear > 13
            self?.ageCheckChoiceStorage.userPresentedAgeCheck = true
            self?.isPresenting = false

            self?.completeWaitingRequests(aboveAgeLimit ? .aboveAgeLimit : .belowAgeLimit)
        }
    }

    /// Called when the sheet closes without an answer. Waiting requests still
    /// complete, so a caller holding a DispatchGroup (the registry load) is not
    /// left waiting; the check stays unanswered and shows again on the next request.
    func didFailAgeCheck() {
        self.serialQueue.async { [weak self] in
            self?.isPresenting = false
            self?.ageCheckChoiceStorage.userPresentedAgeCheck = false
            self?.completeWaitingRequests(.unanswered)
        }
    }

    /// Runs on `serialQueue`. Clears the list before calling the handlers, so a
    /// handler that starts a new request queues it for the next sheet.
    private func completeWaitingRequests(_ outcome: TPPAgeCheckOutcome) {
        let handlers = handlerList
        handlerList.removeAll()
        for handler in handlers {
            handler(outcome)
        }
    }

    // MARK: - Test seam (§10.3)
    //
    // The private `serialQueue` schedules `verifyCurrentAccountAgeRequirement`,
    // `didCompleteAgeCheck`, and `didFailAgeCheck` all FIFO. Tests historically
    // relied on the implicit FIFO guarantee to assert post-conditions after
    // enqueueing two operations back-to-back, which works in practice but is
    // load-bearing on an implementation detail.
    //
    // `flushPendingForTests()` synchronously drains any work currently sitting
    // on `serialQueue`. Because the queue is serial, awaiting a `.sync` block
    // is sufficient: by the time it returns, every block enqueued via `.async`
    // earlier in program order has already executed.
    //
    // This is wrapped in `#if DEBUG` so the seam never ships in release
    // binaries. Production callers should never need a flush.
    #if DEBUG
    @objc func flushPendingForTests() {
        serialQueue.sync { }
    }
    #endif
}

/// Carrier that transports the non-`Sendable` age-check callbacks across the
/// `@Sendable` `serialQueue.async` / `Task` boundaries in
/// `verifyCurrentAccountAgeRequirement`:
///   - `userAccountProvider` is a `TPPUserAccountProvider`, an `@objc protocol`
///     (NOT made Sendable — carried in the box instead), and
///   - `completion` is a non-Sendable closure.
///
/// `@unchecked Sendable` invariant: the box is only ever unwrapped on
/// `serialQueue` or the main actor — `userAccountProvider.needsAuth` is read and
/// `completion` is invoked exclusively inside the serial-queue / main-actor
/// blocks, never concurrently. Mirrors `SyncCallbacks` in `BookRegistrySync`.
private struct AgeCheckCallbacks: @unchecked Sendable {
    let userAccountProvider: TPPUserAccountProvider
    let completion: ((TPPAgeCheckOutcome) -> Void)?
}

/// Carries the caller's outcome closure to the main queue in
/// `checkCurrentAccountAge`. `@unchecked Sendable` invariant: the closure is only
/// invoked inside `DispatchQueue.main.async`, never on another thread.
private struct AgeCheckMainHandler: @unchecked Sendable {
    let handler: (TPPAgeCheckOutcome) -> Void
}

/// Carries the non-Sendable `Account` across the `awaitReady()` await
/// boundary in `verifyCurrentAccountAgeRequirement`'s loading path.
/// `@unchecked Sendable` invariant: the account is only read (via the
/// async `awaitReady()` readiness gate) inside the Task; no mutable
/// account state is touched concurrently from this call site.
private struct AgeCheckAccountBox: @unchecked Sendable {
    let account: Account
}

// TPPSettings lives in PalacePreferences; the conformance sits beside the protocol.
extension TPPSettings: TPPAgeCheckChoiceStorage {}
