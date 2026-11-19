//
//  BookContentResetService.swift
//  Palace
//
//  Bulk-reset flows behind MyBooksDownloadCenter's TPPBookDownloadsDeleting
//  conformance: per-account content removal, audiobook deletion, and
//  audiobook cache purging. MBDC's conformance delegates here.
//

import Foundation
import PalaceLogging
import PalaceBookModel
import PalaceBookRegistry

/// Coordinates per-account content obliteration. Cancels in-flight
/// downloads, clears state-manager bookkeeping, removes the on-disk
/// content directory.
///
/// - Sendable invariant (Swift 6 `complete`-mode): every stored dependency is a
///   `let` bound at init (`bookRegistry`, `accountsManager`, `stateManager`,
///   `bookFileManager`, `progressReporter`, `localContentService`, `fileManager`)
///   and there is no mutable instance state. `reset()` hops the download-state
///   teardown into a `Task` that only touches the actor-serialized
///   `stateManager.downloadCoordinator` / `SafeDictionary` members — the same
///   already-shared services this flow drove under Swift-5 mode. `@unchecked`
///   (rather than a synthesized conformance) only because the stored service
///   types are not themselves `Sendable`; the conformance asserts the
///   immutable-dependency contract above and does not change behavior.
final class BookContentResetService: @unchecked Sendable {

    private let bookRegistry: TPPBookRegistryProvider
    private let accountsManager: AccountsManager
    private let stateManager: DownloadStateManager
    private let bookFileManager: BookFileManager
    private let progressReporter: DownloadProgressReporter
    private let localContentService: LocalBookContentService
    private let fileManager: FileManager
    private let offlineActionRemover: @Sendable (String) -> Void

    init(
        bookRegistry: TPPBookRegistryProvider,
        accountsManager: AccountsManager,
        stateManager: DownloadStateManager,
        bookFileManager: BookFileManager,
        progressReporter: DownloadProgressReporter,
        localContentService: LocalBookContentService,
        fileManager: FileManager = .default,
        offlineActionRemover: @escaping @Sendable (String) -> Void = OfflineQueueService.productionRemoveActions
    ) {
        self.bookRegistry = bookRegistry
        self.accountsManager = accountsManager
        self.stateManager = stateManager
        self.bookFileManager = bookFileManager
        self.progressReporter = progressReporter
        self.localContentService = localContentService
        self.fileManager = fileManager
        self.offlineActionRemover = offlineActionRemover
    }

    // MARK: - reset(account:)

    /// Resets a specific account's content. If it's the *current* account,
    /// also cancels in-flight downloads and clears state-manager
    /// bookkeeping; otherwise cancels the downloads that account started and
    /// deletes its audiobooks and content directory.
    func reset(account: String) {
        // Queued offline actions were made with this account's loans and
        // credentials; after a sign-out they would run for whoever signs in next.
        offlineActionRemover(account)
        if accountsManager.currentAccountId == account {
            reset()
        } else {
            cancelDownloads(startedUnder: account)
            deleteAudiobooks(forAccount: account)
            do {
                if let url = bookFileManager.contentDirectoryURL(account) {
                    try fileManager.removeItem(at: url)
                }
            } catch {
                // Handle error, if needed
            }
        }
    }

    /// Cancels the transfers a non-current account started and drops their
    /// saved records. Its content is being deleted, and a transfer finishing
    /// later would write the book back for whoever signs into that account next.
    private func cancelDownloads(startedUnder account: String) {
        for record in stateManager.persistedRecords() where record.account == account {
            stateManager.removePersistedRecord(for: record.bookID)
            // The live task for this book id may be another library's: the
            // record is per book, and a start in the current library replaces
            // it only once that start is recorded. Cancel only this account's.
            guard let info = stateManager.bookIdentifierToDownloadInfo.syncGet(record.bookID),
                  TaskProvenance.account(of: info.downloadTask) == account else { continue }
            info.downloadTask.cancel(byProducingResumeData: { _ in })
            let taskIdentifier = info.downloadTask.taskIdentifier
            Task { [stateManager] in
                await stateManager.cleanupDownload(for: record.bookID, taskIdentifier: taskIdentifier)
            }
        }
    }

    /// Resets the *current* account: cancels every in-flight download,
    /// clears stateManager dictionaries + the download coordinator,
    /// deletes audiobooks, and removes the content directory.
    func reset() {
        guard let currentAccountId = accountsManager.currentAccountId else {
            return
        }

        deleteAudiobooks(forAccount: currentAccountId)

        Task { [weak self] in
            guard let self = self else { return }
            let allInfo = await self.stateManager.bookIdentifierToDownloadInfo.values()
            for info in allInfo {
                info.downloadTask.cancel(byProducingResumeData: { _ in })
            }

            await self.stateManager.bookIdentifierToDownloadInfo.removeAll()
            await self.stateManager.taskIdentifierToBook.removeAll()
            await self.stateManager.downloadCoordinator.reset()
        }

        do {
            if let url = bookFileManager.contentDirectoryURL(currentAccountId) {
                try fileManager.removeItem(at: url)
            }
        } catch {
            // Handle error, if needed
        }
    }

    // MARK: - deleteAudiobooks(forAccount:)

    /// Deletes local content for every audiobook in the named account's
    /// registry shard.
    func deleteAudiobooks(forAccount account: String) {
        bookRegistry.with(account: account) { registry in
            let books = registry.allBooks
            for book in books {
                if book.defaultBookContentType == .audiobook {
                    localContentService.deleteLocalContent(for: book.identifier, account: account)
                }
            }
        }
    }

    // MARK: - purgeAllAudiobookCaches(force:)

    /// Purges cached audio fragments (streaming chunks, decrypted
    /// segments) from the system Caches directory. Skipped when there
    /// are still active audiobooks in the registry, unless `force` is
    /// true (i.e. the caller is in a return / sign-out context).
    ///
    /// The sweep itself lives in `AudiobookCacheSweep` so the per-book delete
    /// path in `LocalBookContentService` can reach it without depending on
    /// this service (PP-5127).
    func purgeAllAudiobookCaches(force: Bool = false) {
        AudiobookCacheSweep(bookRegistry: bookRegistry, fileManager: fileManager)
            .purge(force: force)
    }
}
