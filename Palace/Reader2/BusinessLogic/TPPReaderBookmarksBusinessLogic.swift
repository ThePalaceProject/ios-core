//
//  TPPReaderBookmarksBusinessLogic.swift
//  The Palace Project
//
//  Created by Ettore Pasquini on 5/1/20.
//  Copyright © 2020 NYPL Labs. All rights reserved.
//

import Foundation
import ReadiumShared
import ReadiumNavigator
import PalaceLogging
import PalaceBookModel
import PalaceBookRegistry

/// Encapsulates all of the SimplyE business logic related to bookmarking
/// for a given book.
///
/// - Note: `@unchecked Sendable` is safe here: the mutable state (`bookmarks`,
///   `hasAttemptedReauthDuringSync`) is confined to the main thread, where the
///   reader view controllers drive this class. Injected dependencies are
///   immutable `let`s, and background `Task`s mutate the registry only via
///   `MainActor.run`.
class TPPReaderBookmarksBusinessLogic: NSObject, @unchecked Sendable {

    var bookmarks: [TPPReadiumBookmark] = []
    let book: TPPBook
    private let publication: Publication
    private let drmDeviceID: String?
    private let bookRegistry: TPPBookRegistryProvider
    private let currentLibraryAccountProvider: TPPCurrentLibraryAccountProvider
    private let bookmarksFactory: TPPBookmarkFactory
    private let reauthenticator: Reauthenticator
    private let readinessTimeout: TimeInterval
    private let deletionLog: TPPBookmarkDeletionLog

    /// The latest server post or delete started by `addBookmark` or
    /// `deleteBookmark`. Tests join it instead of waiting on a deadline.
    private(set) var serverSyncTask: Task<Void, Never>?

    /// Tracks if we've already attempted re-auth during current sync to prevent infinite loops
    private var hasAttemptedReauthDuringSync = false

    init(book: TPPBook,
         r2Publication: Publication,
         drmDeviceID: String?,
         bookRegistryProvider: TPPBookRegistryProvider,
         currentLibraryAccountProvider: TPPCurrentLibraryAccountProvider,
         reauthenticator: Reauthenticator = TPPReauthenticator(),
         readinessTimeout: TimeInterval = Account.defaultReadinessTimeout,
         deletionLog: TPPBookmarkDeletionLog = .shared) {
        self.book = book
        self.publication = r2Publication
        self.drmDeviceID = drmDeviceID
        self.bookRegistry = bookRegistryProvider
        bookmarks = bookRegistryProvider.readiumBookmarks(forIdentifier: book.identifier)
        self.currentLibraryAccountProvider = currentLibraryAccountProvider
        self.bookmarksFactory = TPPBookmarkFactory(book: book,
                                                   publication: publication,
                                                   drmDeviceID: drmDeviceID)
        self.reauthenticator = reauthenticator
        self.readinessTimeout = readinessTimeout
        self.deletionLog = deletionLog

        super.init()
    }

    func bookmark(at index: Int) -> TPPReadiumBookmark? {
        guard index >= 0 && index < bookmarks.count else {
            return nil
        }

        return bookmarks[index]
    }

    /// Derives Readium 2 location information for bookmarking from current
    /// navigation state.
    ///
    /// - Parameter navigator: The `Navigator` object used to browse
    /// the `publication`.
    /// - Returns: Location information related to the current reading position.
    func currentLocation(in navigator: Navigator) -> TPPBookmarkR3Location? {
        guard
            let locator = navigator.currentLocation,
            let index = publication.resourceIndex(forLocator: locator) else {
            return nil
        }

        return TPPBookmarkR3Location(resourceIndex: index, locator: locator)
    }

    /// Verifies if a bookmark exists at the given location.
    /// - Parameter location: The Readium 2 location to be checked.
    /// - Returns: The bookmark at the given `location` if it exists,
    /// otherwise nil.
    func isBookmarkExisting(at location: TPPBookmarkR3Location?) -> TPPReadiumBookmark? {
        guard let currentLocator = location?.locator else {
            return nil
        }

        return bookmarks.first(where: { $0.locationMatches(currentLocator)})
    }

    /// Creates a new bookmark at the given location for the publication.
    ///
    /// The bookmark is added to the internal list of bookmarks, and the list
    /// is kept sorted by progression-within-book, in ascending order.
    ///
    /// - Parameter bookmarkLoc: The location to boomark.
    ///
    /// - Returns: A newly created bookmark object, unless the input location
    /// lacked progress information.
    func addBookmark(_ bookmarkLoc: TPPBookmarkR3Location) async -> TPPReadiumBookmark? {
        guard let bookmark =
                await bookmarksFactory.make(
                    fromR3Location: bookmarkLoc,
                    usingBookRegistry: bookRegistry,
                    for: self.book,
                    publication: publication
                ) else {
            return nil
        }

        bookmarks.append(bookmark)
        bookmarks.sort { $0.progressWithinBook < $1.progressWithinBook }

        postBookmark(bookmark)

        return bookmark
    }

    // Internal so tests can drive the post without building a Readium locator.
    func postBookmark(_ bookmark: TPPReadiumBookmark) {
        guard let currentAccount = currentLibraryAccountProvider.currentAccount else {
            self.bookRegistry.add(bookmark, forIdentifier: book.identifier)
            return
        }

        // See `ReadiumBookmarkBox`.
        let bookmarkBox = ReadiumBookmarkBox(bookmark)

        // Bookmark posting is best-effort: on `AccountLoadError` we log and keep
        // the bookmark local only. The Task lets us await account readiness so
        // the post is not skipped just because the auth document is loading.
        // The wait is bounded because the registry write below runs only after
        // it returns; an unbounded wait would never save the bookmark.
        serverSyncTask = Task { [weak self] in
            guard let self else { return }
            let details: AccountDetails
            do {
                details = try await currentAccount.awaitReady(timeout: self.readinessTimeout)
            } catch {
                Log.warn(#file, "postBookmark: awaitReady failed for \(currentAccount.uuid): \(error) — local-only persistence")
                await MainActor.run {
                    self.bookRegistry.add(bookmarkBox.bookmark, forIdentifier: self.book.identifier)
                }
                return
            }

            guard details.syncPermissionGranted else {
                await MainActor.run {
                    self.bookRegistry.add(bookmarkBox.bookmark, forIdentifier: self.book.identifier)
                }
                return
            }

            TPPAnnotations.postBookmark(bookmarkBox.bookmark, forBookID: self.book.identifier) { response in
                let serverId = response?.serverId
                Log.debug(#function, serverId != nil ? "Bookmark upload succeed" : "Bookmark failed to upload")
                // The boxed bookmark is the same instance held in the
                // main-confined `bookmarks` array, and this completion runs on a
                // network thread, so write `annotationId` on the main actor.
                Task { @MainActor in
                    bookmarkBox.bookmark.annotationId = serverId
                    self.bookRegistry.add(bookmarkBox.bookmark, forIdentifier: self.book.identifier)
                }
            }
        }
    }

    func deleteBookmark(_ bookmark: TPPReadiumBookmark) {
        var wasDeleted = false
        bookmarks.removeAll {
            let isMatching = $0.isEqual(bookmark)
            if isMatching {
                wasDeleted = true
            }
            return isMatching
        }

        if wasDeleted {
            didDeleteBookmark(bookmark)
        }
    }

    func deleteBookmark(at index: Int) -> TPPReadiumBookmark? {
        guard index >= 0 && index < bookmarks.count else {
            return nil
        }

        let bookmark = bookmarks.remove(at: index)
        didDeleteBookmark(bookmark)

        return bookmark
    }

    private func didDeleteBookmark(_ bookmark: TPPReadiumBookmark) {
        bookRegistry.delete(bookmark, forIdentifier: book.identifier)

        guard let currentAccount = currentLibraryAccountProvider.currentAccount,
              let annotationId = bookmark.annotationId else {
            Log.debug(#file, "Delete on Server skipped: Annotation ID did not exist for bookmark.")
            return
        }

        // Log the deletion before waiting for the account, so the next sync can
        // delete the server copy (from a previous loan or another device) even
        // if the account does not load now and the server delete is skipped.
        deletionLog.logDeletion(annotationId: annotationId, forBook: book.identifier)

        // Best-effort, like `postBookmark`: on `AccountLoadError` (including a
        // readiness timeout) we skip the server delete; the local delete and the
        // deletion log above have already run.
        serverSyncTask = Task { [weak self] in
            guard let self else { return }
            let details: AccountDetails
            do {
                details = try await currentAccount.awaitReady(timeout: self.readinessTimeout)
            } catch {
                Log.warn(#file, "didDeleteBookmark: awaitReady failed for \(currentAccount.uuid): \(error) — skipping server delete")
                return
            }

            if details.syncPermissionGranted && annotationId.count > 0 {
                TPPAnnotations.deleteBookmark(annotationId: annotationId) { [weak self] (success) in
                    if success {
                        Log.debug(#file, "Bookmark successfully deleted from server")
                        // Clear from deletion log since it succeeded
                        if let self {
                            self.deletionLog.clearDeletion(annotationId: annotationId, forBook: self.book.identifier)
                        }
                    } else {
                        Log.warn(#file, "Failed to delete bookmark from server. Will retry on next sync.")
                    }
                }
            }
        }
    }

    var noBookmarksText: String {
        Strings.TPPReaderBookmarksBusinessLogic.noBookmarks
    }

    func shouldSelectBookmark(at index: Int) -> Bool {
        return true
    }

    // MARK: - Bookmark Syncing

    func shouldAllowRefresh() -> Bool {
        return TPPAnnotations.syncIsPossibleAndPermitted()
    }

    func syncBookmarks(completion: @escaping (Bool, [TPPReadiumBookmark]) -> Void) {
        // Reset re-auth tracking at the start of a new sync
        hasAttemptedReauthDuringSync = false
        performSyncBookmarks(completion: completion)
    }

    private func performSyncBookmarks(completion: @escaping (Bool, [TPPReadiumBookmark]) -> Void) {
        // Sync off (signed out, no library support, or the patron's toggle) ends
        // here with the local list. Going on would reach `handleBookmarksSyncFail`,
        // which can start re-authentication for a patron who turned sync off.
        guard TPPAnnotations.syncIsPossibleAndPermitted() else {
            bookmarks = bookRegistry.readiumBookmarks(forIdentifier: book.identifier)
            completion(false, bookmarks)
            return
        }

        guard AppContainer.production().reachability.isConnectedToNetwork() else {
            self.handleBookmarksSyncFail(message: "Error: host was not reachable for bookmark sync attempt.",
                                         completion: completion,
                                         shouldAttemptReauth: false)
            return
        }

        Log.debug(#file, "Syncing bookmarks...")
        // First check for and upload any local bookmarks that have never been saved to the server.
        // Wait til that's finished, then download the server's bookmark list and filter out any that can be deleted.
        let localBookmarks = self.bookRegistry.readiumBookmarks(forIdentifier: self.book.identifier)
        TPPAnnotations.uploadLocalBookmarks(localBookmarks, forBook: self.book.identifier) { (bookmarksUploaded, bookmarksFailedToUpload) in
            // Each uploaded bookmark is the stored instance with its new server
            // ID. Pairing by `isEqual` would also pair it with a different
            // bookmark at the same location and replace that one.
            for uploadedBookmark in bookmarksUploaded {
                self.bookRegistry.replace(uploadedBookmark, with: uploadedBookmark, forIdentifier: self.book.identifier)
            }

            TPPAnnotations.getServerBookmarks(forBook: self.book, atURL: self.book.annotationsURL, motivation: .bookmark) { serverBookmarks in
                // This completion runs on the network session's queue, and
                // everything after it writes the main-confined `bookmarks`.
                let resume = MainThreadContinuation {
                    self.finishSync(serverBookmarks: serverBookmarks,
                                    localBookmarks: localBookmarks,
                                    bookmarksFailedToUpload: bookmarksFailedToUpload,
                                    completion: completion)
                }
                DispatchQueue.main.async { resume.run() }
            }
        }
    }

    private func finishSync(serverBookmarks: [Bookmark]?,
                            localBookmarks: [TPPReadiumBookmark],
                            bookmarksFailedToUpload: [TPPReadiumBookmark],
                            completion: @escaping (Bool, [TPPReadiumBookmark]) -> Void) {
        guard let serverBookmarks = serverBookmarks as? [TPPReadiumBookmark] else {
            self.handleBookmarksSyncFail(message: "Ending sync without running completion. Returning original list of bookmarks.",
                                         completion: completion,
                                         shouldAttemptReauth: true)
            return
        }

        Log.debug(#file, serverBookmarks.count == 0 ? "No server bookmarks" : "Server bookmarks count: \(serverBookmarks.count)")

        self.updateLocalBookmarks(serverBookmarks: serverBookmarks,
                                  localBookmarks: localBookmarks,
                                  bookmarksFailedToUpload: bookmarksFailedToUpload) { [weak self] in
            guard let self = self else {
                completion(false, localBookmarks)
                return
            }
            self.bookmarks = self.bookRegistry.readiumBookmarks(forIdentifier: self.book.identifier)
            completion(true, self.bookmarks)
        }
    }

    func updateLocalBookmarks(serverBookmarks: [TPPReadiumBookmark],
                              localBookmarks: [TPPReadiumBookmark],
                              bookmarksFailedToUpload: [TPPReadiumBookmark],
                              completion: @escaping () -> Void) {
        var localBookmarksToKeep = [TPPReadiumBookmark]()
        var serverBookmarksToAdd = [TPPReadiumBookmark]() + bookmarksFailedToUpload
        var serverBookmarksToDelete = [TPPReadiumBookmark]()

        // Get the set of annotation IDs that the user explicitly deleted
        let pendingDeletions = deletionLog.pendingDeletions(forBook: book.identifier)

        for serverBookmark in serverBookmarks {
            if let localBookmark = localBookmarks.first(where: { $0.annotationId == serverBookmark.annotationId }) {
                localBookmarksToKeep.append(localBookmark)
            } else if let annotationId = serverBookmark.annotationId, pendingDeletions.contains(annotationId) {
                // User explicitly deleted this bookmark - delete from server
                // instead of re-adding locally (regardless of device ID)
                Log.debug(#file, "Found explicitly deleted bookmark on server, queuing for deletion: \(annotationId)")
                serverBookmarksToDelete.append(serverBookmark)
            } else {
                // Bookmark exists on server but not locally, and wasn't explicitly deleted
                // Add it to local (could be from another device)
                serverBookmarksToAdd.append(serverBookmark)
            }
        }

        // Also delete server bookmarks that match device ID (original behavior).
        // This handles the case where deletion log wasn't used.
        // A same-device bookmark absent locally was deleted on this device —
        // re-adding it would resurrect user-intentional deletions.
        for serverBookmark in serverBookmarks {
            if let deviceID = serverBookmark.device, let drmDeviceID = drmDeviceID, deviceID == drmDeviceID {
                if !localBookmarks.contains(where: { $0.annotationId == serverBookmark.annotationId }) {
                    if !serverBookmarksToDelete.contains(where: { $0.annotationId == serverBookmark.annotationId }) {
                        serverBookmarksToDelete.append(serverBookmark)
                    }
                    // Remove from add list — must not re-add a locally-deleted same-device bookmark
                    serverBookmarksToAdd.removeAll(where: { $0.annotationId == serverBookmark.annotationId })
                }
            }
        }

        // Add missing bookmarks from server
        for bookmark in serverBookmarksToAdd {
            bookRegistry.add(bookmark, forIdentifier: self.book.identifier)
        }

        // Remove locally deleted bookmarks from the server
        if !serverBookmarksToDelete.isEmpty {
            Log.info(#file, "📚 Deleting \(serverBookmarksToDelete.count) orphaned server bookmarks")
            TPPAnnotations.deleteBookmarks(serverBookmarksToDelete)

            // Clear successful deletions from the log
            for bookmark in serverBookmarksToDelete {
                if let annotationId = bookmark.annotationId {
                    deletionLog.clearDeletion(annotationId: annotationId, forBook: book.identifier)
                }
            }
        }

        completion()
    }

    private func handleBookmarksSyncFail(message: String,
                                         completion: @escaping (Bool, [TPPReadiumBookmark]) -> Void,
                                         shouldAttemptReauth: Bool = false) {
        Log.info(#file, message)

        // Check if we should attempt re-authentication
        // The account the sync gate checked, so the two never disagree.
        let userAccount = TPPAnnotations.currentAccountsManager.currentUserAccount
        let isCredentialsStale = userAccount.authState == .credentialsStale

        if shouldAttemptReauth && isCredentialsStale && !hasAttemptedReauthDuringSync {
            Log.info(#file, "📚 Bookmark sync failed due to stale credentials. Attempting re-authentication...")
            hasAttemptedReauthDuringSync = true

            // Try using existing credentials first (works for basic auth, OAuth refresh tokens)
            // For SAML, this will still require user interaction through the IDP
            let canUseExistingCredentials = userAccount.hasBarcodeAndPIN() ||
                (userAccount.authDefinition?.isOauth == true)

            // See `BookmarkSyncCompletionBox`.
            let completionBox = BookmarkSyncCompletionBox(completion)
            reauthenticator.authenticateIfNeeded(userAccount, usingExistingCredentials: canUseExistingCredentials) { [weak self] in
                guard let self = self else {
                    completionBox.call(false, [])
                    return
                }

                // Check if re-auth was successful
                if userAccount.hasCredentials() && userAccount.authState == .loggedIn {
                    Log.info(#file, "📚 Re-authentication successful. Retrying bookmark sync...")
                    self.performSyncBookmarks(completion: completionBox.call)
                } else {
                    Log.info(#file, "📚 Re-authentication cancelled or failed. Returning local bookmarks.")
                    self.bookmarks = self.bookRegistry.readiumBookmarks(forIdentifier: self.book.identifier)
                    completionBox.call(false, self.bookmarks)
                }
            }
            return
        }

        self.bookmarks = self.bookRegistry.readiumBookmarks(forIdentifier: self.book.identifier)
        completion(false, self.bookmarks)
    }
}

// MARK: - Sendable carrier for `postBookmark`'s @Sendable-closure capture

/// Sendable carrier for the non-Sendable `TPPReadiumBookmark` captured by the
/// `@Sendable` `Task` in `postBookmark`.
///
/// Invariant: the boxed bookmark is only mutated on the main actor. Exactly one
/// of `postBookmark`'s three mutually exclusive terminal paths runs, and each
/// touches the bookmark on the main actor. This matters because the same
/// instance is aliased in the main-confined `bookmarks` array.
private final class ReadiumBookmarkBox: @unchecked Sendable {
    let bookmark: TPPReadiumBookmark
    init(_ bookmark: TPPReadiumBookmark) { self.bookmark = bookmark }
}

/// Sendable carrier for the non-Sendable `(Bool, [TPPReadiumBookmark]) -> Void`
/// bookmark-sync completion captured by the `@Sendable` reauth-completion closure
/// in `handleBookmarksSyncFail`. Boxing keeps `@Sendable` off the bookmark-sync
/// signatures.
///
/// Invariant: invoked at most once per reauth outcome, on the main actor.
private final class BookmarkSyncCompletionBox: @unchecked Sendable {
    let call: (Bool, [TPPReadiumBookmark]) -> Void
    init(_ call: @escaping (Bool, [TPPReadiumBookmark]) -> Void) { self.call = call }
}

/// Carries the rest of a bookmark sync from the network session's queue to
/// the main thread.
///
/// Invariant: created in the network completion and run once on the main
/// queue; the creating closure touches none of the captured state after
/// handing it over.
private final class MainThreadContinuation: @unchecked Sendable {
    private let work: () -> Void
    init(_ work: @escaping () -> Void) { self.work = work }
    func run() { work() }
}

