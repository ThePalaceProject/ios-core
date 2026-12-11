import Foundation
import PalaceBookModel

/// Pure state for the Holds feature, driven by `HoldsReducer`.
///
/// Not `Equatable` — TPPBook is a reference-type Obj-C class and equality
/// semantics are historically identity-based. Tests compare slices (counts,
/// identifiers, presence) instead of whole-state equality.
struct HoldsState {
    var reservedBooks: [TPPBook]
    var heldBooks: [TPPBook]
    var visibleBooks: [TPPBook]
    var isLoading: Bool
    var syncErrorMessage: String?
    var searchQuery: String
    /// Whether a sync has answered (ended or failed) since this state was
    /// created. The skeleton is only for the cold start: the registry syncs on
    /// every visit to the tab, and `HoldsView` swaps the whole list for the
    /// skeleton while `isLoading` is true, so a later sync must leave what is
    /// on screen alone.
    var hasSyncedOnce: Bool

    init(
        reservedBooks: [TPPBook] = [],
        heldBooks: [TPPBook] = [],
        visibleBooks: [TPPBook] = [],
        isLoading: Bool = false,
        syncErrorMessage: String? = nil,
        searchQuery: String = "",
        hasSyncedOnce: Bool = false
    ) {
        self.reservedBooks = reservedBooks
        self.heldBooks = heldBooks
        self.visibleBooks = visibleBooks
        self.isLoading = isLoading
        self.syncErrorMessage = syncErrorMessage
        self.searchQuery = searchQuery
        self.hasSyncedOnce = hasSyncedOnce
    }

    /// True only when there is nothing to show yet: no holds on screen and no
    /// sync has answered. `.registryChanged` does not count as an answer, since
    /// the view model dispatches it from `init` before the registry has loaded.
    var shouldShowSkeletonForSync: Bool {
        !hasSyncedOnce && reservedBooks.isEmpty && heldBooks.isEmpty
    }
}

enum HoldsAction {
    case syncBegan
    case syncEnded
    /// `cached` = visibleBooks was non-empty at the moment of failure.
    /// `anonymous` = the session has no credentials (can't fetch holds at all).
    /// Both flags drive the banner-suppression rules that HoldsViewModel's
    /// legacy `handleSyncFailure` enforced; the reducer keeps them explicit.
    case syncFailed(errorMessage: String?, cached: Bool, anonymous: Bool)
    case registryChanged(held: [TPPBook])
    /// The current library changed; its first sync is a new first load.
    case accountChanged
    case searchQueryChanged(String)
    case filterCompleted([TPPBook])
    case dismissSyncError
}

struct HoldsEnvironment: Sendable {
    // @Sendable: `Store` now constrains `Environment: Sendable`, so the effect
    // closure it stores must be Sendable too. The construction site captures
    // only value types + a @MainActor VM read, so this conforms cleanly.
    let filterBooks: @Sendable (String, [TPPBook]) async -> [TPPBook]
}

/// Namespace holder for the Holds reducer. Using an enum with a single
/// static property keeps the reducer a pure function (no instance state)
/// while giving it a clear home for documentation and helper predicates.
enum HoldsReducer {

    /// The pure reducer. Mutates state synchronously and returns an effect;
    /// callers (Store or tests) run the effect to get a follow-up action.
    static func reduce(
        _ state: inout HoldsState,
        _ action: HoldsAction
    ) -> Effect<HoldsAction, HoldsEnvironment> {
        switch action {

        case .syncBegan:
            state.isLoading = state.shouldShowSkeletonForSync
            state.syncErrorMessage = nil
            return .none

        case .syncEnded:
            state.isLoading = false
            state.hasSyncedOnce = true
            return .none

        case .syncFailed(let message, let cached, let anonymous):
            state.isLoading = false
            state.hasSyncedOnce = true
            // Banner-suppression rules — see HoldsAction doc for context.
            guard !cached, !anonymous else { return .none }
            state.syncErrorMessage = message ?? Strings.HoldsView.syncFailedMessage
            return .none

        case .registryChanged(let held):
            var reserved: [TPPBook] = []
            var active: [TPPBook] = []
            for book in held {
                if isReserved(book) { reserved.append(book) } else { active.append(book) }
            }
            state.reservedBooks = reserved
            state.heldBooks = active
            // Don't stomp the filtered view when the user has an active search.
            if state.searchQuery.isEmpty {
                state.visibleBooks = reserved + active
            }
            return .none

        case .accountChanged:
            state.hasSyncedOnce = false
            return .none

        case .searchQueryChanged(let query):
            state.searchQuery = query
            if query.isEmpty {
                state.visibleBooks = state.reservedBooks + state.heldBooks
                return .none
            }
            let snapshot = state.reservedBooks + state.heldBooks
            return .task { env in
                let filtered = await env.filterBooks(query, snapshot)
                return .filterCompleted(filtered)
            }

        case .filterCompleted(let books):
            // A filter still running when the search ends must not replace
            // the full list that the empty query already published.
            guard !state.searchQuery.isEmpty else { return .none }
            state.visibleBooks = books
            return .none

        case .dismissSyncError:
            state.syncErrorMessage = nil
            return .none
        }
    }

    /// Matches the legacy `HoldsBookViewModel.isReserved` predicate: a book
    /// counts as "reserved" for partitioning purposes if its availability is
    /// `.reserved` OR `.ready`. Ready books are still in the holds list,
    /// they're just the subset that's ready to borrow.
    private static func isReserved(_ book: TPPBook) -> Bool {
        var flag = false
        book.defaultAcquisition?.availability.match(
            unavailable: nil,
            limited: nil,
            unlimited: nil,
            reserved: { _ in flag = true },
            ready: { _ in flag = true }
        )
        return flag
    }
}
