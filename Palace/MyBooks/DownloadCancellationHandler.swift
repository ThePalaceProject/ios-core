//
//  DownloadCancellationHandler.swift
//  Palace
//
//  `cancelDownload(for:)`. Two paths:
//    1. No download task yet: only .downloading / .downloadFailed /
//       .SAMLStarted can cancel; reset to .downloadNeeded, drop the book from
//       the pending queue and free the slot.
//    2. Task present: Adobe DRM defers to cancelFulfillment (Adobe owns its
//       lifecycle). Otherwise set .downloadNeeded before cancelling the task so
//       the UI updates immediately, and clear both lookup maps on completion
//       so a retry is not blocked by stale entries.
//    The no-task and URL-session paths drop the saved download record through
//    `cleanupDownload`; the Adobe path leaves it to Adobe's own lifecycle.
//

import Foundation
import PalaceLogging
import PalaceBookModel
import PalaceBookRegistry
import PalaceUtilities

// MARK: - Delegate

protocol DownloadCancellationHandlerDelegate: AnyObject {
    func schedulePendingStartsIfPossible()
}

// MARK: - DownloadCancellationHandler

/// - Sendable invariant (Swift 6 `complete`-mode): the stored dependencies
///   (`stateManager`, `bookRegistry`, `adobeDRMService`) are all `let` bound at
///   init. `weak var delegate` and `weak var progressReporter` are assigned
///   once during owner (`MyBooksDownloadCenter`) construction and never
///   reassigned (weak-ref reads + ARC zeroing are atomic). The teardown handle
///   is written from the caller's thread and from URLSession's cancel
///   completion, so it is held behind `teardownLock`. The cancel paths hop teardown
///   into `Task { }` / the URLSession `cancel` completion, touching only the
///   actor-serialized `stateManager.downloadCoordinator` / `SafeDictionary`
///   members and the main-thread `delegate` callbacks. `@unchecked` only
///   because the stored service types are not themselves `Sendable`.
final class DownloadCancellationHandler: @unchecked Sendable {

    /// Bookkeeping states that signify a download or borrow is in flight
    /// without a URL session task — cancellation must clean these up.
    private static let cancellableNoTaskStates: [TPPBookState] = [
        .downloading, .downloadFailed, .SAMLStarted
    ]

    weak var delegate: DownloadCancellationHandlerDelegate?

    /// Handle to the most recently spawned cancel-teardown `Task`. The cancel
    /// paths do their coordinator/map teardown inside a fire-and-forget
    /// `Task { }` (spawned either from the no-task branch or from the
    /// URLSession `cancel` completion). Retaining the handle lets callers —
    /// and tests — `await lastCancelTeardownTask?.value` to join that teardown
    /// deterministically instead of polling for the resulting state. Behavior
    /// is unchanged: the same Task is created and runs exactly as before; only
    /// a reference to it is now kept.
    var lastCancelTeardownTask: Task<Void, Never>? {
        teardownLock.withLock { _lastCancelTeardownTask }
    }
    private let teardownLock = NSLock()
    private var _lastCancelTeardownTask: Task<Void, Never>?

    private func recordTeardown(_ task: Task<Void, Never>) {
        teardownLock.withLock { _lastCancelTeardownTask = task }
    }

    /// Wired after construction by `MyBooksDownloadCenter` (two inits, DRM and
    /// noDRM, so a property is less invasive than threading it through both).
    /// Cancel must drop any LCP content-transfer registration — see `cancelDownload`.
    weak var progressReporter: DownloadProgressReporter?

    private let stateManager: DownloadStateManager
    private let bookRegistry: TPPBookRegistryProvider
    #if FEATURE_DRM_CONNECTOR
    private let adobeDRMService: AdobeDRMService
    #endif

    #if FEATURE_DRM_CONNECTOR
    init(
        stateManager: DownloadStateManager,
        bookRegistry: TPPBookRegistryProvider,
        adobeDRMService: AdobeDRMService
    ) {
        self.stateManager = stateManager
        self.bookRegistry = bookRegistry
        self.adobeDRMService = adobeDRMService
    }
    #else
    init(
        stateManager: DownloadStateManager,
        bookRegistry: TPPBookRegistryProvider
    ) {
        self.stateManager = stateManager
        self.bookRegistry = bookRegistry
    }
    #endif

    // MARK: - Cancel

    func cancelDownload(for identifier: String) {
        let state = bookRegistry.state(for: identifier)

        guard let info = stateManager.bookIdentifierToDownloadInfo.syncGet(identifier) else {
            // No URL session task — only allow cancellation for states
            // that signify a download or borrow is genuinely in flight.
            if Self.cancellableNoTaskStates.contains(state) {
                Log.info(#file, "📊 Cancelling download without task for '\(identifier)' (state: \(state.stringValue()))")
                // An LCP fulfillment cancel never reaches the fulfillment completion
                // handler — LicensesService swallows NSURLErrorCancelled without
                // calling it — so the registration must be dropped here or it
                // outlives the transfer, pinning the book at `.downloading` behind
                // a progress bar that no longer moves. Deliberately NOT above the
                // guard: a rejected ("nonsensical") cancel must not mutate transfer
                // state for a cancel that does nothing.
                progressReporter?.clearLCPContentTransfer(for: identifier)
                bookRegistry.setState(.downloadNeeded, for: identifier)

                recordTeardown(Task { [weak self] in
                    guard let self else { return }
                    // A queued book has no task yet; leaving it queued would
                    // start it when a slot frees.
                    await self.stateManager.downloadCoordinator.removePending(identifier: identifier)
                    // Also drops the saved record, so launch reconciliation
                    // does not restart a cancelled download.
                    await self.stateManager.cleanupDownload(for: identifier)
                    let remainingCount = await self.stateManager.downloadCoordinator.activeCount
                    Log.info(#file, "📊 Download cancelled (no task) for '\(identifier)', remaining active: \(remainingCount)")
                    self.delegate?.schedulePendingStartsIfPossible()
                })
                return
            }

            // `Log.warn`, not `NSLog`: NSLog reaches only the system log, while
            // the app's own `Documents/Logs/palace_error.log` is what support
            // collects from patrons.
            // The decline itself stands — with no task and a state that is not
            // in flight there is nothing to cancel. Resolving a caller's
            // optimistic UI belongs to that caller; see
            // `BookDetailViewModel.didSelectCancel()`.
            Log.warn(#file, "Ignoring nonsensical cancellation request for '\(identifier)' (state: \(state.stringValue()))")
            return
        }

        #if FEATURE_DRM_CONNECTOR
        if info.rightsManagement == .adobe {
            // Adobe DRM owns its own lifecycle through NYPLADEPTDelegate;
            // routing the URL session cancel through it would race with the
            // Adobe state machine. Short-circuit here.
            adobeDRMService.cancelFulfillment(withTag: identifier)
            return
        }
        #endif

        let taskId = info.downloadTask.taskIdentifier

        // Update UI BEFORE cancelling so the user sees feedback immediately.
        // Includes releasing any LCP content-transfer registration: cancelling
        // during the window where `downloadInfo` IS populated still leaves
        // Readium's own transfer unreported, so the same stuck-flag applies here
        // as on the no-task branch above.
        progressReporter?.clearLCPContentTransfer(for: identifier)
        bookRegistry.setState(.downloadNeeded, for: identifier)

        info.downloadTask.cancel { [weak self] _ in
            guard let self else { return }

            self.recordTeardown(Task { [weak self] in
                guard let self else { return }
                // A retry can register its own task before this runs; its info,
                // slot and saved record are not this cancel's to remove.
                let current = await self.stateManager.bookIdentifierToDownloadInfo.get(identifier)
                if let current, current.downloadTask.taskIdentifier != taskId {
                    _ = await self.stateManager.taskIdentifierToBook.remove(taskId)
                } else {
                    // Clears both maps so a retry is not blocked by stale
                    // entries, and drops the saved record so launch
                    // reconciliation does not restart a cancelled download.
                    await self.stateManager.cleanupDownload(for: identifier, taskIdentifier: taskId)
                }
                let remainingCount = await self.stateManager.downloadCoordinator.activeCount
                Log.info(#file, "📊 Download cancelled for '\(identifier)', remaining active: \(remainingCount)")
                self.delegate?.schedulePendingStartsIfPossible()
            })
        }
    }
}
