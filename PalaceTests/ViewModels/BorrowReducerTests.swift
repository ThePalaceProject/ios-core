import XCTest
@testable import Palace
import PalaceBookModel

/// Behavior tests for `BorrowReducer` — the pure-function core of the
/// borrow / download / return state machine that backs `BookDetailViewModel`.
/// These tests exercise the reducer directly, without a Store, a real
/// `MyBooksDownloadCenter`, registry observers, or the Combine plumbing
/// inside `bindRegistryState`. That's the whole point of the Store
/// pattern: every transition rule lives in a function you can call from
/// a test with a literal state value.
@MainActor
final class BorrowReducerTests: XCTestCase {

    private var env: BorrowEnvironment { BorrowEnvironment() }

    private func makeState(
        bookState: TPPBookState = .unregistered,
        override: TPPBookState? = nil,
        progress: Double = 0.0,
        processing: Set<BookButtonType> = [],
        managingHold: Bool = false,
        halfSheet: Bool = false
    ) -> BorrowState {
        BorrowState(
            bookState: bookState,
            localBookStateOverride: override,
            downloadProgress: progress,
            processingButtons: processing,
            isManagingHold: managingHold,
            showHalfSheet: halfSheet
        )
    }

    // MARK: - Registry-driven state transitions
    //
    // These match the legacy `bindRegistryState` switch in
    // BookDetailViewModel: registry says "this book is now in state X",
    // the VM purges the spinners that no longer make sense and (in some
    // cases) closes the half-sheet. The override carve-out keeps a
    // user-visible "Returning…" UI from being clobbered before the
    // server confirms.

    func testRegistryStateChanged_toUnregistered_closesHalfSheetAndClearsReturnSpinners() {
        var state = makeState(
            bookState: .holding,
            processing: [.returning, .cancelHold, .return, .remove, .download],
            managingHold: true,
            halfSheet: true
        )
        _ = BorrowReducer.reduce(&state, .registryStateChanged(.unregistered))

        XCTAssertEqual(state.bookState, .unregistered)
        XCTAssertFalse(state.isManagingHold,
                       "Returning to unregistered must drop the manage-hold UI")
        XCTAssertFalse(state.showHalfSheet,
                       "Returning to unregistered must dismiss the borrow half-sheet")
        // Return-flow spinners must clear; .download is unrelated and stays.
        XCTAssertEqual(state.processingButtons, [.download],
                       "Only return/cancelHold/remove flags should clear; download is unrelated")
    }

    func testRegistryStateChanged_toDownloading_clearsDownloadSpinnersOnly() {
        var state = makeState(
            bookState: .unregistered,
            processing: [.download, .get, .retry, .returning, .reserve],
            halfSheet: true
        )
        _ = BorrowReducer.reduce(&state, .registryStateChanged(.downloading))

        XCTAssertEqual(state.bookState, .downloading)
        XCTAssertEqual(state.processingButtons, [.returning, .reserve],
                       ".downloading must purge {.download, .get, .retry} but leave unrelated flags")
        XCTAssertTrue(state.showHalfSheet,
                      "Half-sheet must stay open during a download — Cancel must remain reachable")
    }

    /// Systemic guard: any registry state that means "borrow is finished and
    /// the book is on the user's shelf" must clear the acquire-side spinners
    /// (.get / .download / .retry). The F-011 class of bug is "a new terminal
    /// state was added but the reducer's case didn't clear acquire flags" —
    /// the BookButtonMapper.map short-circuits to .downloadInProgress while
    /// `isProcessingDownload` is true, freezing the half-sheet on Cancel.
    ///
    /// Parameterized over every TPPBookState that represents a borrow-completed
    /// outcome. Adding a new such state without clearing flags here would fail
    /// this test instead of escaping to the user as a stuck-button regression.
    func testRegistryStateChanged_clearsAcquireFlags_forAllBorrowCompletedStates() {
        let borrowCompletedStates: [TPPBookState] = [
            .downloadNeeded,
            .downloading,
            .downloadFailed,
            .downloadSuccessful,
            .used,
        ]
        for completedState in borrowCompletedStates {
            var state = makeState(
                bookState: .unregistered,
                processing: [.get, .download, .retry, .returning, .reserve],
                halfSheet: true
            )

            _ = BorrowReducer.reduce(&state, .registryStateChanged(completedState))

            XCTAssertTrue(
                state.processingButtons.intersection([.get, .download, .retry]).isEmpty,
                "Registry transition to \(completedState) must clear acquire-side processing flags. Otherwise BookButtonMapper short-circuits to .downloadInProgress and the half-sheet stays on Cancel (the F-011 regression). Remaining acquire flags: \(state.processingButtons.intersection([.get, .download, .retry]))"
            )
            XCTAssertEqual(
                state.bookState,
                completedState,
                "Registry state assignment must always run before the per-case cleanup."
            )
        }
    }

    /// F-011 regression: borrow completes successfully and the registry
    /// transitions unregistered/holding -> .downloadNeeded. The reducer must
    /// clear `.get` (and sibling borrow-init buttons) from processingButtons
    /// so the half-sheet's button mapper switches from the in-progress
    /// Cancel-only state to the Download + Return state. Before the fix,
    /// processingButtons retained `.get`, BookButtonMapper short-circuited
    /// to .downloadInProgress (because isProcessingDownload stayed true),
    /// and the user had to dismiss + re-open the half-sheet to break the
    /// stuck Cancel state.
    func testRegistryStateChanged_toDownloadNeeded_clearsBorrowProcessingFlags() {
        var state = makeState(
            bookState: .unregistered,
            processing: [.download, .get, .retry, .returning, .reserve],
            halfSheet: true
        )
        _ = BorrowReducer.reduce(&state, .registryStateChanged(.downloadNeeded))

        XCTAssertEqual(state.bookState, .downloadNeeded)
        XCTAssertEqual(state.processingButtons, [.returning, .reserve],
                       ".downloadNeeded must purge {.download, .get, .retry} so the half-sheet swaps Cancel for Download + Return")
        XCTAssertTrue(state.showHalfSheet,
                      "Half-sheet stays open after borrow so the user can tap Download immediately")
    }

    func testRegistryStateChanged_toDownloadFailed_keepsHalfSheetOpenForRetryAlert() {
        var state = makeState(
            bookState: .downloading,
            processing: [.download, .get, .retry],
            halfSheet: true
        )
        _ = BorrowReducer.reduce(&state, .registryStateChanged(.downloadFailed))

        XCTAssertEqual(state.bookState, .downloadFailed)
        XCTAssertTrue(state.processingButtons.intersection([.download, .get, .retry]).isEmpty)
        XCTAssertTrue(state.showHalfSheet,
                      "Auto-closing the half-sheet on failure races the SwiftUI alert presentation")
    }

    func testRegistryStateChanged_toDownloadSuccessful_keepsHalfSheetOpenSoUserCanReadOrListen() {
        var state = makeState(
            bookState: .downloading,
            processing: [.download, .get, .retry],
            halfSheet: true
        )
        _ = BorrowReducer.reduce(&state, .registryStateChanged(.downloadSuccessful))

        XCTAssertEqual(state.bookState, .downloadSuccessful)
        XCTAssertTrue(state.processingButtons.isEmpty)
        XCTAssertTrue(state.showHalfSheet,
                      "Half-sheet stays open on success so the user can tap Read/Listen without re-opening")
    }

    func testRegistryStateChanged_toHolding_clearsReserveAndDismissesHalfSheet() {
        var state = makeState(
            bookState: .unregistered,
            processing: [.reserve, .get, .download],
            halfSheet: true
        )
        _ = BorrowReducer.reduce(&state, .registryStateChanged(.holding))

        XCTAssertEqual(state.bookState, .holding)
        XCTAssertEqual(state.processingButtons, [.download],
                       "Holding clears the reserve/get spinners only; .download is unrelated and stays")
        XCTAssertFalse(state.showHalfSheet,
                       "Hold placed — user is no longer mid-borrow, half-sheet must close")
    }

    // MARK: - Returning override

    func testRegistryStateChanged_whenReturningOverrideArmed_suppressesNonTerminalState() {
        var state = makeState(
            bookState: .returning,
            override: .returning,
            processing: [.returning],
            halfSheet: true
        )
        _ = BorrowReducer.reduce(&state, .registryStateChanged(.downloadSuccessful))

        XCTAssertEqual(state.bookState, .returning,
                       "While returning override is armed, registry must not flip back to downloadSuccessful")
        XCTAssertTrue(state.processingButtons.contains(.returning),
                      "Spinner must remain so the user sees we're still returning")
    }

    func testRegistryStateChanged_whenReturningOverrideArmed_acceptsUnregisteredAsTerminal() {
        var state = makeState(
            bookState: .returning,
            override: .returning,
            processing: [.returning],
            halfSheet: true
        )
        _ = BorrowReducer.reduce(&state, .registryStateChanged(.unregistered))

        XCTAssertEqual(state.bookState, .unregistered,
                       "Unregistered is the only state that may break out of the returning override")
        XCTAssertFalse(state.processingButtons.contains(.returning))
        XCTAssertFalse(state.showHalfSheet)
    }

    /// The VM copies the override back after writing `bookState`, so the
    /// reducer must clear it when the return lands or the next borrow is dropped.
    func testRegistryStateChanged_whenReturningOverrideArmed_unregisteredClearsTheOverride() {
        var state = makeState(bookState: .returning, override: .returning, processing: [.returning])

        _ = BorrowReducer.reduce(&state, .registryStateChanged(.unregistered))

        XCTAssertNil(state.localBookStateOverride)
    }

    /// A re-borrow after the registry finished the return reaches the sheet.
    func testRegistryStateChanged_reborrowAfterRegistryFinishedReturn_isApplied() {
        var state = makeState(bookState: .returning, override: .returning, processing: [.returning])
        _ = BorrowReducer.reduce(&state, .registryStateChanged(.unregistered))

        _ = BorrowReducer.reduce(&state, .registryStateChanged(.downloadNeeded))

        XCTAssertEqual(state.bookState, .downloadNeeded)
    }

    /// Every cell of the armed override × registry state row: only
    /// `.unregistered` is applied, and it is the only one that disarms.
    func testRegistryStateChanged_whenReturningOverrideArmed_everyRegistryState() {
        let all: [TPPBookState] = [.unregistered, .downloadNeeded, .downloading, .downloadFailed,
                                   .downloadSuccessful, .used, .holding, .returning,
                                   .unsupported, .SAMLStarted]
        for registryState in all {
            var state = makeState(bookState: .returning, override: .returning)
            _ = BorrowReducer.reduce(&state, .registryStateChanged(registryState))
            if registryState == .unregistered {
                XCTAssertEqual(state.bookState, .unregistered)
                XCTAssertNil(state.localBookStateOverride)
            } else {
                XCTAssertEqual(state.bookState, .returning, "\(registryState.stringValue()) must be suppressed")
                XCTAssertEqual(state.localBookStateOverride, .returning, "\(registryState.stringValue()) must not disarm")
            }
        }
    }

    // MARK: - Return finished

    func testReturnFinished_whileReturnStillShowing_endsOnUnregistered() {
        var state = makeState(bookState: .returning, override: .returning, processing: [.returning, .return])

        _ = BorrowReducer.reduce(&state, .returnFinished(registryState: .unregistered))

        XCTAssertEqual(state.bookState, .unregistered)
        XCTAssertNil(state.localBookStateOverride)
        XCTAssertEqual(state.processingButtons, [.return],
                       "only the returning spinner belongs to this completion")
    }

    /// The override can be armed while `bookState` already reads `.unregistered`.
    func testReturnFinished_withArmedOverrideOnUnregistered_disarmsIt() {
        var state = makeState(bookState: .unregistered, override: .returning)

        _ = BorrowReducer.reduce(&state, .returnFinished(registryState: .unregistered))

        XCTAssertEqual(state.bookState, .unregistered)
        XCTAssertNil(state.localBookStateOverride)
    }

    func testReturnFinished_withReturningStateButNoOverride_endsOnUnregistered() {
        var state = makeState(bookState: .returning, override: nil)

        _ = BorrowReducer.reduce(&state, .returnFinished(registryState: .unregistered))

        XCTAssertEqual(state.bookState, .unregistered)
    }

    /// With the override still armed, no registry state has ended the return,
    /// so the completion ends it even over a loan state written outside the registry.
    func testReturnFinished_withArmedOverrideOverALoanState_endsOnUnregistered() {
        var state = makeState(bookState: .downloadNeeded, override: .returning, processing: [.returning])

        _ = BorrowReducer.reduce(&state, .returnFinished(registryState: .unregistered))

        XCTAssertEqual(state.bookState, .unregistered)
        XCTAssertNil(state.localBookStateOverride)
        XCTAssertFalse(state.processingButtons.contains(.returning))
    }

    /// A failed or queued return keeps the loan, so the sheet shows it again. A
    /// registry that still reads `.returning` must not leave the spinner up.
    func testReturnFinished_whileReturnStillShowing_endsOnTheRegistryState() {
        for registryState in TPPBookState.allCases {
            var state = makeState(bookState: .returning, override: .returning, processing: [.returning])

            _ = BorrowReducer.reduce(&state, .returnFinished(registryState: registryState))

            XCTAssertEqual(state.bookState, registryState == .returning ? .unregistered : registryState)
            XCTAssertNil(state.localBookStateOverride)
            XCTAssertFalse(state.processingButtons.contains(.returning))
        }
    }

    /// A completion held by the post-return sync arrives after a
    /// re-borrow and must leave the loan in place.
    func testReturnFinished_afterRegistryAlreadyShowsANewLoan_keepsTheLoan() {
        for loanState in [TPPBookState.downloadNeeded, .downloading, .downloadSuccessful, .holding] {
            var state = makeState(bookState: loanState, override: nil, processing: [.returning])

            _ = BorrowReducer.reduce(&state, .returnFinished(registryState: .unregistered))

            XCTAssertEqual(state.bookState, loanState)
            XCTAssertNil(state.localBookStateOverride)
            XCTAssertFalse(state.processingButtons.contains(.returning))
        }
    }

    // MARK: - Direct bookState assignment (legacy didSet semantics)

    func testBookStateAssigned_toReturning_armsTheOverride() {
        var state = makeState(bookState: .downloadSuccessful)
        _ = BorrowReducer.reduce(&state, .bookStateAssigned(.returning))

        XCTAssertEqual(state.bookState, .returning)
        XCTAssertEqual(state.localBookStateOverride, .returning,
                       "Setting bookState=.returning must arm the override so registry emissions don't unstick the UI")
    }

    func testBookStateAssigned_toUnregistered_clearsTheOverride() {
        var state = makeState(bookState: .returning, override: .returning)
        _ = BorrowReducer.reduce(&state, .bookStateAssigned(.unregistered))

        XCTAssertEqual(state.bookState, .unregistered)
        XCTAssertNil(state.localBookStateOverride,
                     "Setting bookState=.unregistered must clear the override (return completed)")
    }

    func testBookStateAssigned_toOtherState_doesNotChangeOverride() {
        var state = makeState(bookState: .unregistered, override: .returning)
        _ = BorrowReducer.reduce(&state, .bookStateAssigned(.downloading))

        XCTAssertEqual(state.bookState, .downloading)
        XCTAssertEqual(state.localBookStateOverride, .returning,
                       "Override must only be touched by .returning or .unregistered assignments")
    }

    // MARK: - Download progress

    func testDownloadProgressUpdated_clampsToMaxSeen_neverSlidesBackward() {
        var state = makeState(progress: 0.6)
        _ = BorrowReducer.reduce(&state, .downloadProgressUpdated(0.3))
        XCTAssertEqual(state.downloadProgress, 0.6, accuracy: 0.0001,
                       "Progress must never slide backward — 0.3 < 0.6 is ignored")

        _ = BorrowReducer.reduce(&state, .downloadProgressUpdated(0.9))
        XCTAssertEqual(state.downloadProgress, 0.9, accuracy: 0.0001)
    }

    // MARK: - Download error recovery

    func testDownloadErrorOccurred_resyncsBookStateAndPurgesAllAcquireSpinners() {
        var state = makeState(
            bookState: .downloading,           // VM was optimistically downloading
            progress: 0.42,
            processing: [.download, .get, .retry, .reserve, .returning],
            halfSheet: true
        )
        _ = BorrowReducer.reduce(&state, .downloadErrorOccurred(registryState: .unregistered))

        XCTAssertEqual(state.bookState, .unregistered,
                       "Error must re-sync to the registry's truth so the half-sheet exits its optimistic state")
        XCTAssertEqual(state.processingButtons, [.returning],
                       "All four download/borrow spinners must clear; .returning is from a different flow and stays")
        XCTAssertEqual(state.downloadProgress, 0.0, accuracy: 0.0001)
        // showHalfSheet stays as-is — the alert is what dismisses it, not the reducer.
        XCTAssertTrue(state.showHalfSheet)
    }

    // MARK: - User-initiated transitions

    func testDownloadStartConfirmed_setsDownloadingAndOpensHalfSheet() {
        var state = makeState(bookState: .unregistered, halfSheet: false)
        _ = BorrowReducer.reduce(&state, .downloadStartConfirmed)

        XCTAssertEqual(state.bookState, .downloading)
        XCTAssertTrue(state.showHalfSheet,
                      "downloadStartConfirmed must surface the Cancel button before the network task even runs")
    }

    /// `returnStartConfirmed` inserts only the `.returning` spinner — must
    /// not flip `bookState` (the registry hasn't confirmed yet) and must
    /// not insert any other spinner. Catches bumping bookState
    /// prematurely OR adding extra processing flags.
    func testReturnStartConfirmed_insertsReturningSpinnerOnlyAndPreservesBookState() {
        var state = makeState(
            bookState: .downloadSuccessful,
            processing: [.download]
        )
        _ = BorrowReducer.reduce(&state, .returnStartConfirmed)
        XCTAssertTrue(state.processingButtons.contains(.returning),
                      "Returning spinner must be inserted")
        XCTAssertEqual(state.processingButtons, [.download, .returning],
                       "No other spinner is added — only .returning, alongside any pre-existing flags")
        XCTAssertEqual(state.bookState, .downloadSuccessful,
                       "Book state must NOT change yet — registry confirmation drives the transition")
    }

    func testCancelTapped_resetsDownloadProgressAndIsIdempotent() {
        var state = makeState(progress: 0.7, halfSheet: true)
        _ = BorrowReducer.reduce(&state, .cancelTapped(registryState: .downloading, registryProcessing: false))
        XCTAssertEqual(state.downloadProgress, 0.0, accuracy: 0.0001)
        // Calling again from zero must remain at zero — guards against
        // the legacy `didSelectCancel` callsite being invoked twice.
        _ = BorrowReducer.reduce(&state, .cancelTapped(registryState: .downloading, registryProcessing: false))
        XCTAssertEqual(state.downloadProgress, 0.0, accuracy: 0.0001)
    }

    /// `startDownloadAfterAuth` writes `.downloading` optimistically
    /// and a borrow that fails before the registry is touched leaves it there,
    /// which pins the half-sheet to a Cancel button the cancellation handler
    /// then declines. Cancel must resolve the sheet against the registry.
    func testCancelTapped_whenRegistrySaysNothingIsInFlight_clearsOptimisticStateAndClosesSheet() {
        var state = makeState(
            bookState: .downloading,
            progress: 0.0,
            processing: [.get],
            halfSheet: true
        )

        _ = BorrowReducer.reduce(&state, .cancelTapped(registryState: .unregistered, registryProcessing: false))

        XCTAssertEqual(state.bookState, .unregistered,
                       "Cancel must take the registry's answer, not the optimistic .downloading")
        XCTAssertFalse(state.processingButtons.contains(.get),
                       "A .get spinner with nothing in flight keeps BookButtonMapper on Cancel only")
        XCTAssertFalse(state.showHalfSheet,
                       "With no loan and nothing downloading the sheet has nothing to show")
    }

    /// A borrow in flight reads `.unregistered` too, because the registry only
    /// learns of the loan when the request returns. Resolving from the state
    /// alone would close the sheet and drop `.get`, re-arming Get so a second
    /// tap could race the request still running.
    func testCancelTapped_whileTheBorrowIsStillInFlight_leavesTheSheetOnCancel() {
        var state = makeState(
            bookState: .downloading,
            // Deliberately non-zero: at 0.0 this test cannot tell a guard
            // placed above the `downloadProgress` reset from one placed below
            // it, which is the whole point of where the guard sits.
            progress: 0.42,
            processing: [.get],
            halfSheet: true
        )

        _ = BorrowReducer.reduce(&state, .cancelTapped(registryState: .unregistered, registryProcessing: true))

        XCTAssertEqual(state.downloadProgress, 0.42,
                       "The guard must return before the progress reset, leaving the sheet exactly as it was")
        XCTAssertTrue(state.showHalfSheet,
                      "The request is still running, so the sheet must not close out from under it")
        XCTAssertTrue(state.processingButtons.contains(.get),
                      "Dropping .get re-arms Get, which lets a second borrow race the one in flight")
        XCTAssertEqual(state.bookState, .downloading,
                       "The registry has not resolved yet; taking its .unregistered would show 'not borrowed' mid-borrow")
    }

    /// The same registry state with the flag down must still resolve, so the
    /// guard above cannot be satisfied by declining every cancel.
    func testCancelTapped_processingFlagAloneDecidesBetweenInFlightAndFailed() {
        var inFlight = makeState(bookState: .downloading, processing: [.get], halfSheet: true)
        var failed = makeState(bookState: .downloading, processing: [.get], halfSheet: true)

        _ = BorrowReducer.reduce(&inFlight, .cancelTapped(registryState: .unregistered, registryProcessing: true))
        _ = BorrowReducer.reduce(&failed, .cancelTapped(registryState: .unregistered, registryProcessing: false))

        XCTAssertNotEqual(inFlight.showHalfSheet, failed.showHalfSheet,
                          "The processing flag is the only difference; it must change the outcome")
        XCTAssertTrue(inFlight.showHalfSheet)
        XCTAssertFalse(failed.showHalfSheet)
    }

    /// Every state, not the two the fix happens to care about: `TPPBookState`
    /// is closed and `CaseIterable`, and a silent `default:` in this file is
    /// what stranded the half-sheet in F-011. Only `.unregistered` may close
    /// the sheet; a new case added later must fail here rather than pick an
    /// arm by falling off the end.
    func testCancelTapped_closesTheSheetForUnregisteredOnly_acrossEveryState() {
        // Both cells of the flag, not just the settled one: a re-borrow or a
        // ready-hold fulfilment leaves the book registered while the fetch
        // runs, so the guard is reachable with every state, not only
        // `.unregistered`. Pinning one column would admit a guard narrowed to
        // `!registryProcessing || registryState == .downloading`.
        for registryProcessing in [false, true] {
            for registryState in TPPBookState.allCases {
                var state = makeState(
                    bookState: .downloading,
                    progress: 0.42,
                    processing: [.get],
                    halfSheet: true
                )

                _ = BorrowReducer.reduce(&state, .cancelTapped(registryState: registryState,
                                                               registryProcessing: registryProcessing))

                let cell = "\(registryState.stringValue()) processing=\(registryProcessing)"
                guard !registryProcessing else {
                    XCTAssertEqual(state.bookState, .downloading, "\(cell): a request in flight must leave the state alone")
                    XCTAssertTrue(state.processingButtons.contains(.get), "\(cell): dropping .get re-arms Get mid-request")
                    XCTAssertTrue(state.showHalfSheet, "\(cell): the sheet must stay up while the request runs")
                    XCTAssertEqual(state.downloadProgress, 0.42, "\(cell): nothing is reset while in flight")
                    continue
                }
                XCTAssertEqual(state.bookState, registryState,
                               "\(cell): cancel must take the registry's answer")
                XCTAssertFalse(state.processingButtons.contains(.get),
                               "\(cell): an acquire spinner with the cancel resolved pins the sheet to Cancel")
                XCTAssertEqual(state.showHalfSheet, registryState != .unregistered,
                               "\(cell): only a book with no loan and nothing in flight has nothing left to show")
            }
        }
    }

    /// An armed `.returning` override must not stop Cancel resolving, and a
    /// cancel that lands on `.unregistered` disarms it.
    func testCancelTapped_withAStaleReturningOverride_stillResolves() {
        var state = makeState(
            bookState: .downloading,
            override: .returning,
            progress: 0.4,
            processing: [.get],
            halfSheet: true
        )

        _ = BorrowReducer.reduce(&state, .cancelTapped(registryState: .unregistered, registryProcessing: false))

        XCTAssertEqual(state.bookState, .unregistered,
                       "a stale override must not outrank the registry's answer")
        XCTAssertFalse(state.processingButtons.contains(.get),
                       "the acquire spinner is what pins the sheet to Cancel")
        XCTAssertFalse(state.showHalfSheet,
                       "nothing left to show, so the sheet must close rather than keep a dead button")
        XCTAssertEqual(state.downloadProgress, 0.0, accuracy: 0.0001)
        XCTAssertNil(state.localBookStateOverride,
                     "the VM copies this back, so a value left armed would drop the next borrow")
    }

    /// The return-side flags must not outlive a cancel that closes the sheet,
    /// or the next open reopens onto them.
    func testCancelTapped_closingTheSheet_clearsTheReturnSideFlags() {
        var state = makeState(
            bookState: .downloading,
            processing: [.get, .returning, .cancelHold, .return, .remove],
            managingHold: true,
            halfSheet: true
        )

        _ = BorrowReducer.reduce(&state, .cancelTapped(registryState: .unregistered, registryProcessing: false))

        XCTAssertFalse(state.isManagingHold,
                       "a closed sheet must not reopen into the manage-hold UI")
        XCTAssertTrue(state.processingButtons.isEmpty,
                      "no spinner may outlive the sheet that showed it")
    }

    /// The other arm: a cancel during a real download must not tear the sheet
    /// down — the registry still reports an in-flight or downloadable state,
    /// and the transition arrives separately from the cancellation handler.
    func testCancelTapped_duringALiveDownload_keepsTheSheetOpen() {
        var state = makeState(
            bookState: .downloading,
            progress: 0.4,
            processing: [.download],
            halfSheet: true
        )

        _ = BorrowReducer.reduce(&state, .cancelTapped(registryState: .downloading, registryProcessing: false))

        XCTAssertEqual(state.bookState, .downloading,
                       "A live download is still downloading until the handler reports otherwise")
        XCTAssertTrue(state.showHalfSheet,
                      "Cancelling a running download must leave the sheet up for the result")
        XCTAssertEqual(state.downloadProgress, 0.0, accuracy: 0.0001,
                       "The bar resets so a resumed download does not inherit the old fill")
    }

    func testManageHoldTapped_setsHoldingStateAndManagingFlag() {
        var state = makeState(bookState: .holding, managingHold: false)
        _ = BorrowReducer.reduce(&state, .manageHoldTapped)
        XCTAssertTrue(state.isManagingHold)
        XCTAssertEqual(state.bookState, .holding,
                       "manageHoldTapped must keep us in .holding so the manage-hold UI renders")
    }

    /// `signInCancelled` mirrors the legacy `ensureAuthAndExecute`
    /// cancellation block: it must release the four acquire-related
    /// spinners (`.download`, `.get`, `.retry`, `.reserve`) but leave
    /// unrelated flags like `.returning` alone. Lock both branches plus
    /// the empty-state idempotence so always-clearing or over-clearing
    /// fails on a distinct row.
    func testSignInCancelled_releasesAcquireSpinnersAndPreservesUnrelatedFlags() {
        var state = makeState(processing: [.download, .get, .retry, .reserve, .returning])
        _ = BorrowReducer.reduce(&state, .signInCancelled)
        XCTAssertEqual(state.processingButtons, [.returning],
                       "Sign-in cancelled must release {download, get, retry, reserve} but leave .returning")

        // Idempotence: re-running on already-cleared state is a no-op.
        _ = BorrowReducer.reduce(&state, .signInCancelled)
        XCTAssertEqual(state.processingButtons, [.returning],
                       "Re-running signInCancelled on cleared state must NOT remove .returning")

        // Empty-state safety: must not crash and must remain empty.
        var emptyState = makeState()
        _ = BorrowReducer.reduce(&emptyState, .signInCancelled)
        XCTAssertEqual(emptyState.processingButtons, [],
                       "signInCancelled on empty processingButtons must remain empty — no phantom inserts")
    }

    // MARK: - Processing button bookkeeping

    func testProcessingButtonInserted_addsTheButton() {
        var state = makeState()
        _ = BorrowReducer.reduce(&state, .processingButtonInserted(.download))
        XCTAssertTrue(state.processingButtons.contains(.download))

        // Inserting an already-present button is idempotent (Set semantics).
        _ = BorrowReducer.reduce(&state, .processingButtonInserted(.download))
        XCTAssertEqual(state.processingButtons, [.download])
    }

    /// `processingButtonRemoved` removes only the named button — never
    /// touches the other flags AND must be safe when the named flag is
    /// already absent. Lock both shapes so clearing the whole set OR
    /// failing to remove the target fails on a distinct assertion.
    func testProcessingButtonRemoved_removesOnlyThatButton_andIsIdempotent() {
        var state = makeState(processing: [.download, .retry])

        _ = BorrowReducer.reduce(&state, .processingButtonRemoved(.retry))
        XCTAssertEqual(state.processingButtons, [.download],
                       ".retry must be the only flag cleared — others remain untouched")

        // Removing an already-absent flag must be a no-op.
        _ = BorrowReducer.reduce(&state, .processingButtonRemoved(.retry))
        XCTAssertEqual(state.processingButtons, [.download],
                       "Removing already-absent .retry must NOT clear unrelated flags")

        // Removing a different flag clears it independently.
        _ = BorrowReducer.reduce(&state, .processingButtonRemoved(.download))
        XCTAssertEqual(state.processingButtons, [],
                       "Removing the only remaining flag must yield an empty set")
    }
}
