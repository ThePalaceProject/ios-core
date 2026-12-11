//
//  LocalBookContentService.swift
//  Palace
//
//  On-disk lifecycle for downloaded content: local-content deletion
//  (epub/pdf/audiobook, including LCP variants) and re-fetching an LCP
//  audiobook's `.lcpa` when only the `.lcpl` license is on disk.
//  MyBooksDownloadCenter's `deleteLocalContent` / `redownloadLCPContentFile`
//  delegate here.
//

import Foundation
import PalaceNetwork
import PalaceAudiobookToolkit
import PalaceLogging
import PalaceBookModel
import PalaceBookRegistry

/// File-system lifecycle for downloaded book content.
/// Non-final so tests can subclass it (`SpyLocalContentService`).
class LocalBookContentService {

    /// Shape of the LCP content-fulfillment call used by
    /// `redownloadLCPContentFile`. Injected so the in-flight guard and the
    /// progress plumbing can be exercised without a live `LCPLibraryService`, a
    /// license on disk, or a network fetch — the spy decides *when* completion
    /// fires, which is the only way to test that the in-flight slot is held for
    /// the duration and released afterwards.
    typealias LCPContentFulfilling = (
        _ licenseURL: URL,
        _ progress: @escaping (Double) -> Void,
        _ completion: @escaping (URL?, Error?) -> Void
    ) -> Void

    private let bookRegistry: TPPBookRegistryProvider
    private let accountsManager: AccountsManager
    private let bookFileManager: BookFileManager
    private let fileManager: FileManager
    private let lcpContentFulfiller: LCPContentFulfilling
    private let audiobookDownloadRecords: AudiobookDownloadRecordClearing
    // No streaming-flag input by design. Skipping the `.lcpa`
    // re-download while streaming is on left "Downloaded" LCP audiobooks with
    // no audio on disk, so the content fetch is unconditional.

    /// Per-instance so tests can drive the idle-expiry and heartbeat behaviour
    /// in milliseconds instead of waiting out the production window.
    private let inflightIdleTimeout: TimeInterval
    /// Whether the download CENTER is already transferring this book.
    ///
    /// The in-flight claim below only covers transfers this service starts. The
    /// fulfillment handler runs its own `.lcpa` transfer for a fresh borrow and
    /// registers it in `downloadInfo`, not here — two uncoordinated producers of
    /// the same file. Without consulting the download center, the open-time gate
    /// could find license-present/content-absent, claim a free slot, and start a
    /// duplicate alongside the handler's transfer.
    var downloadCenterHasTransfer: ((String) -> Bool)?

    /// Monotonic clock source, injectable so idle-expiry and heartbeat can be
    /// tested without sleeping.
    private let monotonicClock: () -> UInt64

    /// Resolves the library the app is currently pointed at. Injectable so the
    /// library-switch arm of the write guard is testable without writing
    /// `currentAccountId` to the standard `UserDefaults`.
    private let currentAccountIdProvider: () -> String?

    /// Which book is loaded for playback, or nil. Read off-main when the queue
    /// drains, so it comes from the session manager's lock-guarded mirror
    /// rather than its `@MainActor` property. Injected so the ordering can be
    /// driven without a player.
    private let playingBookIdentifierProvider: () -> String?

    /// Progress/activity sink for the LCP content re-download. Assigned by
    /// `MyBooksDownloadCenter` after `init`, because the reporter is created
    /// later in that initializer. `weak` because the download center owns it.
    weak var contentDownloadReporter: DownloadProgressPublishing?

    /// Book identifiers whose `.lcpa` content download is currently running.
    ///
    /// The `fileExists` skip below cannot see an in-flight transfer, and two
    /// callers reach `redownloadLCPContentFile` independently: the registry-load
    /// self-heal (`BookRegistrySync`) and the open-time gate
    /// (`AudiobookSessionManager.gateOnLCPContentDownload`). Without this guard,
    /// tapping Listen during the self-heal download started a second full
    /// transfer of the same archive (seen on device: 2 × 778 MB).
    ///
    /// Claims are reclaimable because a cancelled or suspended background task
    /// can lose its completion; a permanent claim would then make the open gate
    /// dead-end at "Audiobook Unavailable".
    private struct ContentDownloadClaim {
        /// Identifies THIS transfer. Release and heartbeat both require it, so a
        /// late completion from an abandoned transfer cannot free, or keep
        /// alive, the slot belonging to a different one.
        let token: UUID
        /// Monotonic nanoseconds of the last sign of life. Monotonic rather than
        /// wall-clock so a clock adjustment or timezone change cannot make a
        /// live transfer look expired.
        var lastActivity: UInt64
    }

    private var inflightContentDownloads = [String: ContentDownloadClaim]()
    private let inflightLock = NSLock()

    /// How long a claim may go WITHOUT a sign of life before a later caller
    /// treats it as dead and reclaims the slot.
    ///
    /// An idle timeout, not a total duration: large archives routinely take
    /// longer than three minutes, and expiring a healthy transfer would start a
    /// duplicate. Progress callbacks heartbeat the claim. Longer than the
    /// fulfillment session's 60s request timeout, so a stalled connection fails
    /// there first.
    static let inflightContentDownloadIdleTimeout: TimeInterval = 180

    /// How many whole-archive transfers may run at once.
    ///
    /// One. Each archive is 0.7-1.2 GB, and the registry-load self-heal starts
    /// one per orphaned LCP audiobook with no bound of its own — the claim map
    /// below is keyed by identifier, so it dedupes a book against itself and
    /// cannot see the fan-out. On a patron's device a shelf of nine titles
    /// started nine transfers together on a 4.3 MB/s link: several failed in the
    /// same second with "network connection was lost" or "request timed out",
    /// none finished, and the chapter the patron was waiting on shared what was
    /// left. Run sequentially they complete, and the reader keeps the link.
    static let maxConcurrentContentDownloads = 1

    /// Whether another whole-archive transfer may start now.
    ///
    /// Pure so the bound is testable: a flipped comparison here would restore
    /// the fan-out with nothing to catch it.
    /// Which queued archive to start next: the book the patron is listening to
    /// if it is waiting, otherwise the one that has waited longest.
    ///
    /// The queue is otherwise FIFO, and FIFO is the wrong order here. Every
    /// book in it is waiting for an archive it will use offline later; one of
    /// them is also being streamed right now, and until its archive lands each
    /// chapter change refetches from the origin. Deciding at drain time rather
    /// than ordering at enqueue time is deliberate — a book is usually queued
    /// before the patron opens it, so the enqueue order cannot know this.
    ///
    /// Returns nil for an empty queue.
    static func indexOfNextPendingDownload(
        queuedIdentifiers: [String],
        playingIdentifier: String?
    ) -> Int? {
        guard !queuedIdentifiers.isEmpty else { return nil }
        if let playingIdentifier,
           let playing = queuedIdentifiers.firstIndex(of: playingIdentifier) {
            return playing
        }
        return 0
    }

    static func admitsAnotherContentDownload(
        liveCount: Int,
        cap: Int = maxConcurrentContentDownloads
    ) -> Bool {
        liveCount < cap
    }

    /// Whether a BACKGROUND `.lcpa` fetch may start right now, given
    /// connectivity and the patron's download preference.
    ///
    /// The archive is hundreds of megabytes, and `downloadOnlyOnWiFi` must be
    /// honoured here as it is on the download-first path
    /// (`DownloadStartReducer.reduceRegular` → `.failWifi`). Offline returns
    /// false so the open path does not queue work that cannot run.
    static func backgroundFetchAllowed(
        isConnectedToNetwork: Bool,
        isOnWiFi: Bool,
        downloadOnlyOnWiFi: Bool
    ) -> Bool {
        guard isConnectedToNetwork else { return false }
        if downloadOnlyOnWiFi && !isOnWiFi { return false }
        return true
    }

    /// Whether a COMPLETED `.lcpa` fetch may still be written to disk for this
    /// book — i.e. whether the patron still holds it.
    ///
    /// The fetch cannot be cancelled (`LCPContentFulfilling` discards its task
    /// handle), so a download finishing after a Return would re-create the
    /// deleted content; on device, two returned loans left 1.55 GB of `.lcpa`
    /// behind. Guarding the write covers every way a loan ends at one point.
    ///
    /// Not the only writer: `BackgroundDownloadHandler.replaceBook` (reached from
    /// `LCPFulfillmentHandler` with streaming off, and always for LCP PDF/EPUB)
    /// and its sibling `moveFile` both ask the same question through
    /// `completedDownloadMayBeStored`, which delegates here so the writers
    /// cannot drift on which states mean the loan is live.
    /// `AdobeDRMHandler.handleFulfillmentResult` asks directly, passing
    /// `accountUnchanged: true` because it tracks no starting account.
    /// `LCPFulfillmentHandler`'s streaming-on license-only arm asks directly on
    /// the same terms as the Adobe handler: it short-circuits before `storeBook`,
    /// so the outcome that guards the download-first path never reaches it.
    /// `LoanStillHeldWriterLintTests` holds this census so it cannot drift back
    /// into prose.
    ///
    /// A library switch always writes; see `accountUnchanged` below.
    ///
    /// Exhaustive with no `default:` (F-011) so a new `TPPBookState` must be
    /// classified deliberately.
    static func mayStoreFetchedContent(
        registryState: TPPBookState,
        accountUnchanged: Bool
    ) -> Bool {
        // A library switch is not a loan ending, but the registry is scoped to
        // the current account and reports `.unregistered` for a book the other
        // library still holds. When the account has moved we cannot judge the
        // loan, so write: each writer resolves its destination under the library
        // the transfer started in (`BackgroundDownloadHandler.contentDestination`;
        // the `.lcpa` fetch resolves its destination when it starts, under the
        // account it is given), and retention is recoverable where deletion is not.
        //
        // Known residual: a switch away and back mid-transfer can read
        // `accountUnchanged == true` while the registry still says
        // `.unregistered`, discarding the fetch. The decline arm removes only
        // the fulfiller's temp file, so the cost is a re-download on next open.
        guard accountUnchanged else { return true }

        switch registryState {
        // The loan is live and content belongs on the device.
        case .downloadNeeded, .downloading, .downloadSuccessful, .used,
             .downloadFailed, .SAMLStarted:
            return true
        // `.unregistered` is a returned or never-held book — this is the leak.
        // `.returning` is the same loan a moment earlier: the cleanup is already
        // in flight, so writing here re-creates exactly what it is deleting.
        case .unregistered, .returning:
            return false
        // A hold is not a loan, and an unsupported book has nothing to play.
        case .holding, .unsupported:
            return false
        }
    }

    private static func monotonicNow() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    init(
        bookRegistry: TPPBookRegistryProvider = AppContainer.production().bookRegistry,
        accountsManager: AccountsManager = AppContainer.production().accountsManager,
        bookFileManager: BookFileManager? = nil,
        fileManager: FileManager = .default,
        lcpContentFulfiller: LCPContentFulfilling? = nil,
        inflightIdleTimeout: TimeInterval = LocalBookContentService.inflightContentDownloadIdleTimeout,
        downloadCenterHasTransfer: ((String) -> Bool)? = nil,
        monotonicClock: (() -> UInt64)? = nil,
        currentAccountIdProvider: (() -> String?)? = nil,
        playingBookIdentifierProvider: (() -> String?)? = nil,
        audiobookDownloadRecords: AudiobookDownloadRecordClearing = AudiobookDownloadCoordinator.shared
    ) {
        self.audiobookDownloadRecords = audiobookDownloadRecords
        self.inflightIdleTimeout = inflightIdleTimeout
        self.monotonicClock = monotonicClock ?? LocalBookContentService.monotonicNow
        self.currentAccountIdProvider = currentAccountIdProvider ?? { [weak accountsManager] in
            accountsManager?.currentAccountId
        }
        self.playingBookIdentifierProvider = playingBookIdentifierProvider ?? {
            AudiobookSessionSnapshots.currentBookIdentifier
        }
        self.downloadCenterHasTransfer = downloadCenterHasTransfer
        self.bookRegistry = bookRegistry
        self.accountsManager = accountsManager
        self.bookFileManager = bookFileManager ?? BookFileManager(
            bookRegistry: bookRegistry,
            accountScope: AccountsManagerDownloadContextAdapter(accountsManager: accountsManager),
            fileManager: fileManager
        )
        self.fileManager = fileManager
        self.lcpContentFulfiller = lcpContentFulfiller ?? { licenseURL, progress, completion in
            #if LCP
            _ = LCPLibraryService().fulfill(licenseURL, progress: progress, completion: completion)
            #else
            completion(nil, nil)
            #endif
        }
    }

    // MARK: - In-flight bookkeeping

    /// Claims the slot for `identifier`, returning the claim token, or `nil`
    /// when a transfer that is still showing signs of life already holds it —
    /// in which case the caller must not start another.
    private func claimContentDownloadSlot(
        _ identifier: String,
        now: UInt64? = nil
    ) -> ContentDownloadAdmission {
        let now = now ?? monotonicClock()
        inflightLock.lock()
        defer { inflightLock.unlock() }
        let idleLimit = UInt64(inflightIdleTimeout * 1_000_000_000)
        if let existing = inflightContentDownloads[identifier],
           now &- existing.lastActivity < idleLimit {
            return .alreadyInFlight
        }

        // Count only transfers for OTHER books, and only ones still showing
        // signs of life: this book's own stale claim is about to be replaced by
        // the reclaim below, and an aged-out holder's completion is never
        // coming, so neither should keep the link reserved.
        let liveElsewhere = inflightContentDownloads.reduce(into: 0) { count, entry in
            guard entry.key != identifier else { return }
            if now &- entry.value.lastActivity < idleLimit { count += 1 }
        }
        guard Self.admitsAnotherContentDownload(liveCount: liveElsewhere) else {
            return .deferredForCapacity
        }
        // Unclaimed, or the holder has been silent past the idle window: reclaim.
        let token = UUID()
        inflightContentDownloads[identifier] = ContentDownloadClaim(token: token, lastActivity: now)
        return .admitted(token)
    }

    /// Why a whole-archive transfer was or was not started.
    ///
    /// Distinguished because the two refusals need opposite handling: another
    /// transfer of the SAME book is a duplicate to drop, while a refusal for
    /// capacity is this book's turn not having come yet, and dropping it would
    /// leave the archive missing until some later sync happened to retry it.
    private enum ContentDownloadAdmission {
        case admitted(UUID)
        case alreadyInFlight
        case deferredForCapacity
    }

    /// Books whose archive transfer is waiting for the link. Guarded by
    /// `inflightLock`, like the claim map it is paired with.
    private var pendingContentDownloads: [TPPBook] = []

    /// Queues a book whose turn has not come, preserving arrival order and
    /// never queueing the same book twice.
    ///
    /// The queue is the fast path only. A transfer's completion drains it, and
    /// that completion can be lost — a later `acquirePublication` for the same
    /// licence takes over the earlier caller's handlers, so this self-heal is
    /// never told how its transfer ended. What makes that recoverable is the
    /// cap itself: `claimContentDownloadSlot` counts only claims still showing
    /// signs of life, so a silent transfer stops reserving the link once it
    /// ages past `inflightIdleTimeout`, and the next registry load's self-heal
    /// is admitted. The queue shortens that wait; it is not what guarantees it.
    private func enqueuePendingContentDownload(_ book: TPPBook) {
        inflightLock.lock()
        defer { inflightLock.unlock() }
        guard !pendingContentDownloads.contains(where: { $0.identifier == book.identifier }) else { return }
        pendingContentDownloads.append(book)
    }

    /// Starts the next queued archive transfer, if any.
    ///
    /// Called from a transfer's completion. The queue is read under the lock and
    /// the restart happens outside it, because the restart re-enters
    /// `redownloadLCPContentFile`, which claims the lock again.
    private func startNextPendingContentDownload() {
        // Keep handing out the freed slot until a transfer takes it.
        // `redownloadLCPContentFile` returns without starting anything for
        // several reasons that are normal here — the archive already landed,
        // the licence is gone, the download center has it — and a single
        // attempt would leave the link idle with the queue still full until
        // the next registry load. Bounded by the queue length measured at
        // entry, so a book that re-queues itself cannot spin.
        inflightLock.lock()
        var attemptsLeft = pendingContentDownloads.count
        inflightLock.unlock()

        while attemptsLeft > 0 {
            attemptsLeft -= 1
            let playing = playingBookIdentifierProvider()
            inflightLock.lock()
            let index = Self.indexOfNextPendingDownload(
                queuedIdentifiers: pendingContentDownloads.map(\.identifier),
                playingIdentifier: playing
            )
            let next = index.map { pendingContentDownloads.remove(at: $0) }
            inflightLock.unlock()
            guard let next else { return }
            Log.info(#file, "📥 [LCP RE-DOWNLOAD] the link is free — starting the queued archive for '\(next.title)'")
            redownloadLCPContentFile(for: next)
            if hasLiveContentDownload() { return }
        }
    }

    /// Whether any transfer still shows signs of life, by the same rule the cap
    /// uses. Read by the drain to tell "a transfer took the slot" from "that
    /// book declined it", which is the difference between the queue being
    /// served and the link sitting idle.
    private func hasLiveContentDownload(now: UInt64? = nil) -> Bool {
        let now = now ?? monotonicClock()
        let idleLimit = UInt64(inflightIdleTimeout * 1_000_000_000)
        inflightLock.lock()
        defer { inflightLock.unlock() }
        return inflightContentDownloads.values.contains { now &- $0.lastActivity < idleLimit }
    }

    /// Records a sign of life for a claim. Called from the progress callback so
    /// a long but healthy transfer never ages out of its own slot.
    private func touchContentDownloadSlot(
        _ identifier: String,
        token: UUID,
        now: UInt64? = nil
    ) {
        let now = now ?? monotonicClock()
        inflightLock.lock()
        defer { inflightLock.unlock() }
        guard inflightContentDownloads[identifier]?.token == token else { return }
        inflightContentDownloads[identifier]?.lastActivity = now
    }

    /// Releases the in-flight slot for `identifier`. Must run on every
    /// completion path — success, fulfillment error, and file-move failure —
    /// or the book can never be re-downloaded for the rest of the process.
    /// Token-matched so a late completion from a reclaimed transfer cannot free
    /// the slot its successor is holding.
    private func releaseContentDownloadSlot(_ identifier: String, token: UUID) {
        inflightLock.lock()
        defer { inflightLock.unlock() }
        guard inflightContentDownloads[identifier]?.token == token else { return }
        inflightContentDownloads.removeValue(forKey: identifier)
    }

    /// Whether `token` is still the live claim for `identifier`. Reporter
    /// traffic is gated on this so an abandoned transfer's late progress sample
    /// or completion cannot drive — or prematurely close — the UI cue belonging
    /// to the transfer that reclaimed the slot.
    private func isCurrentClaim(_ identifier: String, token: UUID) -> Bool {
        inflightLock.lock()
        defer { inflightLock.unlock() }
        return inflightContentDownloads[identifier]?.token == token
    }

    /// Test seam: whether a content download is currently claimed for
    /// `identifier`. Reads through the same lock as the mutators.
    func isContentDownloadInFlight(for identifier: String) -> Bool {
        inflightLock.lock()
        defer { inflightLock.unlock() }
        return inflightContentDownloads[identifier] != nil
    }

    // MARK: - Delete local content

    /// Looks the book up in the registry and deletes its local content.
    /// Most callers use this overload; tests / cold-launch reconciliation
    /// can use the `forBook:` variant to avoid a second registry hit.
    func deleteLocalContent(for identifier: String, account: String? = nil) {
        guard let book = bookRegistry.book(forIdentifier: identifier) else {
            Log.warn(#file, "Could not find book to delete local content \(identifier)")
            return
        }
        deleteLocalContent(forBook: book, account: account)
    }

    /// Delete local content using a book reference directly, without reading the
    /// book registry. Use this from callers that already hold the book (or that
    /// are running inside a registry write barrier — looking up the identifier
    /// through `bookRegistry` there would re-enter the barrier and trip Swift's
    /// exclusivity check, e.g. BookRegistrySync.sync()'s reconciliation pass
    /// deleting expired/returned downloads.
    func deleteLocalContent(forBook book: TPPBook, account: String? = nil) {
        let currentAccount: String? = account ?? accountsManager.currentAccountId
        guard let bookURL = bookFileManager.fileUrl(for: book, account: currentAccount) else {
            Log.warn(#file, "Could not resolve fileUrl to delete local content \(book.identifier)")
            return
        }

        do {
            switch book.defaultBookContentType {
            case .epub, .pdf:
                if fileManager.fileExists(atPath: bookURL.path) {
                    try fileManager.removeItem(at: bookURL)
                } else {
                    Log.info(#file, "Content file already missing (nothing to delete): \(bookURL.lastPathComponent)")
                }
                #if LCP
                // Drop the decrypted PDF extract so a re-borrow doesn't reuse
                // stale cached content against a potentially different loan.
                if book.defaultBookContentType == .pdf, let acct = currentAccount {
                    LCPPDFDiskExtract.invalidate(bookIdentifier: book.identifier, account: acct)
                }
                #endif
            case .audiobook:
                try deleteLocalAudiobookContent(forAudiobook: book, at: bookURL, account: currentAccount)
            case .streamingHTML:
                // Streaming-HTML has no local on-device asset to
                // delete. The reader streams from the server every open;
                // returning the title is the only side effect of "remove".
                break
            case .unsupported:
                Log.warn(#file, "Unsupported content type for deletion.")
            }
        } catch {
            Log.error(#file, "Failed to remove local content for book with identifier \(book.identifier): \(error.localizedDescription)")
        }
    }

    /// Audiobook variant of local-content deletion. LCP audiobooks are a
    /// single binary file — no manifest pass is needed and the toolkit's
    /// generic `deleteLocalContent` is skipped. Non-LCP audiobooks decode
    /// the manifest first so the toolkit can clean per-track files
    /// alongside the manifest itself.
    private func deleteLocalAudiobookContent(forAudiobook book: TPPBook, at bookURL: URL, account: String?) throws {
        #if LCP
        let isLcpAudiobook = LCPAudiobooks.canOpenBook(book)
        #else
        let isLcpAudiobook = false
        #endif

        // LCP Audiobooks are a single binary file, without an easily loaded manifest.
        // So they skip this logic that deleted the local audio files, used by other
        // audiobook types.
        // TODO: Update LCP so we don't have to special case it here.
        // Clear decrypted chapters before anything below can throw.
        // LCP titles skip the manifest branch (no loadable manifest; chapter
        // filenames are hashes that cannot be rebuilt without the licence), so
        // without this their decrypted MP3s outlive the loan. Every loan ending
        // other than in-app Return (expiry, remote return, revocation) reaches
        // only this path. Runs for every audiobook, independent of `#if LCP`.
        //
        // Unforced: the sweep cannot tell one book's chapters from another's,
        // so it waits while any other audiobook is downloading or shelved.
        AudiobookCacheSweep(bookRegistry: bookRegistry, fileManager: fileManager)
            .purge(force: false, excluding: book.identifier)

        // Before the manifest decode below, which can throw.
        audiobookDownloadRecords.removeDownloadRecords(forBookID: book.identifier)

        #if LCP
        if isLcpAudiobook {
            // The streamed archive's retained byte ranges are a second copy of the
            // audio, so deleting the content has to clear them too or a returned
            // book leaves DRM audio on disk.
            //
            // Keyed to this book's licence. Only one range store is kept on disk,
            // so it belongs to whichever book was opened last — clearing the root
            // here discarded the windows of a DIFFERENT book that may be streaming
            // and unlinked a directory its live store holds. The unkeyed clear
            // stays as the fallback for a licence this build cannot read, where
            // the archive URL that names the directory is unavailable.
            if let licenseURL = lcpLicenseURL(forBookIdentifier: book.identifier, account: account) {
                LCPAudiobooks.removeArchiveStore(forLicenseAt: licenseURL)
            } else {
                LCPAudiobooks.removeAllArchiveStores()
            }
        }
        #endif

        if !isLcpAudiobook {
            let manifestData = try Data(contentsOf: bookURL)
            let manifest = try Manifest.customDecoder().decodeGuarded(Manifest.self, from: manifestData)
            AudiobookFactory.audiobookClass(for: manifest).deleteLocalContent(manifest: manifest, bookIdentifier: book.identifier)
        }

        if fileManager.fileExists(atPath: bookURL.path) {
            try fileManager.removeItem(at: bookURL)
        } else {
            Log.info(#file, "Audiobook content already missing (nothing to delete): \(bookURL.lastPathComponent)")
        }
        Log.info(#file, "Successfully deleted audiobook manifest & content \(book.identifier)")
    }

    // MARK: - Re-download LCP content

    /// Re-downloads the `.lcpa` content file for an LCP audiobook that only has
    /// its `.lcpl` license on disk. Runs in the background; the book's registry
    /// state is left alone (see the `lcpContentDownloadPublisher` note in
    /// `DownloadProgressPublisher` for why this path does not move the book to
    /// `.downloading`).
    ///
    /// Idempotent in two dimensions:
    ///  - content already on disk → skip (`fileExists`)
    ///  - a download already running for this book → skip (in-flight set)
    ///
    /// The second guard matters because the self-heal and the open-time gate
    /// both call this: without it, a Listen tap during the self-heal's window
    /// starts a second full transfer of the same archive.
    ///
    /// Progress and an active/idle edge are reported to
    /// `contentDownloadReporter` so the half-sheet can show a real percentage
    /// for the whole wait instead of nothing.
    /// The protocol-facing entry point. Keeps its existing contract: resolve the
    /// destination against whichever library is current at the moment the file
    /// lands. Every pre-existing caller — the registry reconciler, the audiobook
    /// open gate — reaches the fetch this way and is unchanged by the account-pinned overload.
    func redownloadLCPContentFile(for book: TPPBook) {
        redownloadLCPContentFile(for: book, account: nil)
    }

    /// The same fetch, resolving its library ONCE.
    ///
    /// The caller that knows which library a book belongs to says so, and the
    /// licence lookup and the destination both use that, instead of each
    /// re-resolving the current library for itself.
    ///
    /// Be precise about what this does and does not fix, because the first
    /// version of this comment overstated it. In production the two reads were
    /// the SAME read: `MyBooksDownloadCenter` passes
    /// `accountsManager.currentAccountId`, and `BookFileManager` resolves through
    /// `AccountsManagerDownloadContextAdapter.currentAccountID`, which returns
    /// that same property — with only straight-line synchronous code in between.
    /// So this is not a shipped wrong-directory bug, and no patron is known to
    /// have hit one. What it removes is the STRUCTURE that permitted one: three
    /// independent resolutions of a value that must agree, on a path that the background `.lcpa` fetch
    /// changed from rarely-run to run-after-every-download.
    ///
    /// The `account=nil` an earlier probe recorded was the test double's own
    /// `accountScope`, not a production divergence. Worth saying plainly: that
    /// measurement was real, and the conclusion drawn from it was too strong.
    ///
    /// `nil` means "resolve live", which is what the protocol entry point above
    /// passes, so this is additive: no existing behaviour moves.
    func redownloadLCPContentFile(for book: TPPBook, account: String?) {
        #if LCP
        guard LCPAudiobooks.canOpenBook(book) else { return }
        // This is deliberately NOT gated on the streaming flag.
        //
        // The streaming change short-circuited here when the flag was ON, on the reasoning
        // that a streaming LCP audiobook is "intentionally content-absent"
        // because its `.lcpl` license alone makes it playable. That holds only
        // while the device is online — and the same book is reported to the
        // patron as Downloaded, so going offline (the whole point of
        // downloading) left the open with no audio behind it and it dead-ended
        // in `PublicationOpenError`. Measured on device: every
        // borrowed LCP audiobook had its `.lcpl` and not one `.lcpa`.
        //
        // Streaming keeps its benefit — the patron starts playing immediately
        // instead of waiting on a multi-gigabyte archive — because this fetch is
        // a BACKGROUND transfer nobody blocks on. The guards below already make
        // it safe to call unconditionally: it skips when the `.lcpa` is present,
        // when the download center is transferring, and when a claim is held.
        guard let licenseURL = lcpLicenseURL(forBookIdentifier: book.identifier, account: account) else {
            Log.warn(#file, "📥 [LCP RE-DOWNLOAD] No license file found for '\(book.title)' — skipping")
            return
        }
        // The package is built around this licence, so one from an earlier loan
        // would produce a package that fails with that loan's status. The next
        // open checks it against the loan and replaces or confirms it
        // (`LCPAdapter.prepareLCPSource`), which lifts this skip.
        if LCPLoanLicense.needsCheck(licenseAt: licenseURL, loanStart: LCPLoanLicense.loanStart(of: book)) {
            Log.warn(#file, "📥 [LCP RE-DOWNLOAD] The license for '\(book.title)' may be from an earlier loan and is not yet checked — skipping")
            return
        }
        // The pinned account when the caller supplied one, the live account
        // otherwise — but ALWAYS through the identifier overload, never the
        // book-based one. That overload is what applies the R6 side-load rule
        // (`BookFileManager.swift`: a `sideload-` id pins to
        // `sideloadContentAccountID` regardless of the account passed), so a
        // side-loaded LCP audiobook's archive is not written as an orphan.
        let resolvedDestination = account.map { bookFileManager.fileUrl(for: book.identifier, account: $0) }
            ?? bookFileManager.fileUrl(for: book.identifier)
        guard let destURL = resolvedDestination else { return }

        // Skip if .lcpa already exists (another re-download may have completed)
        if fileManager.fileExists(atPath: destURL.path) {
            Log.info(#file, "📥 [LCP RE-DOWNLOAD] .lcpa already exists for '\(book.title)' — skipping")
            return
        }

        let identifier = book.identifier
        // Captured BEFORE the transfer starts so the completion can tell a
        // returned loan (registry says gone, same library) apart from a library
        // switch (registry is simply answering for someone else).
        let accountAtFetchStart = currentAccountIdProvider()

        // Skip if the download center is already transferring this book. Its
        // fulfillment-handler transfer is invisible to the claim map below, so
        // without this the two producers race and the patron pays for the
        // archive twice.
        if downloadCenterHasTransfer?(identifier) == true {
            Log.info(#file, "📥 [LCP RE-DOWNLOAD] the download center is already transferring '\(book.title)' — skipping duplicate")
            return
        }

        // Skip if a transfer for this book is already running. Claimed BEFORE
        // the fulfiller is invoked so a synchronous re-entrant call cannot slip
        // between the check and the start.
        let claimToken: UUID
        switch claimContentDownloadSlot(identifier) {
        case let .admitted(token):
            claimToken = token
        case .alreadyInFlight:
            Log.info(#file, "📥 [LCP RE-DOWNLOAD] a download is already in flight for '\(book.title)' — skipping duplicate")
            return
        case .deferredForCapacity:
            Log.info(#file, "📥 [LCP RE-DOWNLOAD] another archive has the link — queueing '\(book.title)'")
            enqueuePendingContentDownload(book)
            return
        }

        Log.info(#file, "📥 [LCP RE-DOWNLOAD] Starting background .lcpa download for '\(book.title)'")
        contentDownloadReporter?.sendLCPContentDownloadActive(bookIdentifier: identifier, active: true)

        let progressHandler: (Double) -> Void = { [weak self] fraction in
            // Heartbeat the claim: a multi-gigabyte transfer takes far longer
            // than the idle window, and without this it would age out of its own
            // slot mid-flight and the next Listen would start a duplicate.
            guard let self, self.isCurrentClaim(identifier, token: claimToken) else { return }
            self.touchContentDownloadSlot(identifier, token: claimToken)
            self.contentDownloadReporter?.sendProgress(bookIdentifier: identifier, progress: fraction)
        }

        lcpContentFulfiller(licenseURL, progressHandler) { [weak self, fileManager] localUrl, error in
            // Release the slot and close the UI cue on EVERY exit path below.
            defer {
                // Only the live claim may close the cue. A reclaimed transfer
                // reporting back late must not blank the bar of the transfer
                // that replaced it.
                let isLive = self?.isCurrentClaim(identifier, token: claimToken) ?? false
                self?.releaseContentDownloadSlot(identifier, token: claimToken)
                if isLive {
                    self?.contentDownloadReporter?.sendLCPContentDownloadActive(bookIdentifier: identifier, active: false)
                }
                // The link is free now, so whichever archive was queued behind
                // this one may start. After the release, or the cap would still
                // count this transfer and the queue would never drain.
                self?.startNextPendingContentDownload()
            }

            if let error {
                Log.error(#file, "📥 [LCP RE-DOWNLOAD] ❌ Failed for '\(book.title)': \(error.localizedDescription)")
                return
            }
            guard let localUrl else {
                Log.error(#file, "📥 [LCP RE-DOWNLOAD] ❌ No local URL returned for '\(book.title)'")
                return
            }

            // The patron may have returned the book while this multi-gigabyte
            // transfer was in flight. Nothing cancelled it — nothing CAN — so
            // this is the last point at which the content can be stopped from
            // reaching disk. A `self` that has gone away answers `.unregistered`
            // rather than defaulting to a write, because a service torn down
            // mid-transfer cannot vouch for the loan either, so it takes the
            // NON-DESTRUCTIVE arm below and the archive is written.
            let currentState = self?.bookRegistry.state(for: identifier) ?? .unregistered
            // Compared against the account captured BEFORE the transfer began.
            // A `self` that has gone away cannot report an account either, so it
            // answers "changed" and the write proceeds — the non-destructive arm.
            let accountNow = self?.currentAccountIdProvider()
            let accountUnchanged = (self != nil) && (accountNow == accountAtFetchStart)
            guard LocalBookContentService.mayStoreFetchedContent(
                registryState: currentState,
                accountUnchanged: accountUnchanged
            ) else {
                try? fileManager.removeItem(at: localUrl)
                // At `.error` for the same reason as the move failure below: a
                // fetched archive thrown away is indistinguishable, from the
                // exported log, from one that never started.
                Log.error(#file, "📥 [LCP RE-DOWNLOAD] '\(book.title)' is no longer held (state: \(currentState)) — discarding the fetched .lcpa instead of writing it to disk")
                return
            }

            do {
                let parentDir = destURL.deletingLastPathComponent()
                if !fileManager.fileExists(atPath: parentDir.path) {
                    try fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)
                }
                parentDir.excludeFromBackup()
                try fileManager.moveItem(at: localUrl, to: destURL)
                Log.info(#file, "📥 [LCP RE-DOWNLOAD] ✅ .lcpa stored for '\(book.title)' — local playback now available")
                // A player opened before this landed is still streaming; this
                // moves its later chapters to the package.
                NotificationCenter.default.post(name: .lcpAudiobookArchiveStored, object: destURL)

                // The streaming read path kept this archive's byte ranges in a
                // sparse file so Readium's window fills were not refetched.
                // Now that the whole archive is on disk those ranges are a
                // second copy of the same audio — up to the archive's full size
                // again — and nothing reads them, because the next open picks
                // the `.lcpa`. Drop them here rather than waiting for the book
                // to be deleted.
                //
                // Keyed to THIS licence. Only one range store is kept on disk,
                // and while a re-download runs that store belongs to whichever
                // book is being streamed, so clearing the root here reclaimed
                // the streamed book's windows and its next chapter refetched
                // them from the origin.
                LCPAudiobooks.removeArchiveStore(forLicenseAt: licenseURL)

                // Promote the record. Reconciliation moved this book to
                // `.downloadNeeded` when it found a license with no content, and
                // `load()` is the ONLY reconciler — it runs at launch, from CarPlay
                // bootstrap, and on no-auth holds changes, but NOT on foreground.
                // Without this, a self-heal that SUCCEEDS leaves a fully downloaded
                // audiobook showing "Download" until the next cold launch. The
                // upgrade population makes that loud: every 3.2.0-3.2.2 audiobook
                // marked successful at license time lands here on first 3.2.3 launch.
                //
                // Guarded on `.downloadNeeded` so this cannot overwrite a terminal
                // state a concurrent path already set (`.used`, `.returning`).
                if self?.bookRegistry.state(for: identifier) == .downloadNeeded {
                    self?.bookRegistry.setState(.downloadSuccessful, for: identifier)
                }
            } catch {
                // At `.error`, not `.warn`: only error and fault reach the log the
                // patron can export, and this is a gigabyte-class transfer that
                // completed and then failed to be placed — the one outcome that
                // leaves the book unplayable with the work already paid for.
                Log.error(#file, "📥 [LCP RE-DOWNLOAD] ❌ File move failed for '\(book.title)': \(error.localizedDescription)")
            }
        }
        #endif
    }

    /// Returns the .lcpl license URL for an LCP audiobook, if it exists
    /// on disk. Used by the LCP re-download path; also exposed on
    /// `BookDetailViewModel.lcpLicenseURL(forBookIdentifier:downloadCenter:)`
    /// via a separate static helper.
    /// - parameter account: the pinned library, or `nil` to resolve live. Takes
    ///   the SAME pin as the destination: pinning only the destination would have
    ///   the fetch read a licence from one library and write the archive to
    ///   another. That split was real and was caught by asserting every resolved
    ///   account in order rather than only the last one.
    private func lcpLicenseURL(forBookIdentifier identifier: String, account: String?) -> URL? {
        let resolved = account.map { bookFileManager.fileUrl(for: identifier, account: $0) }
            ?? bookFileManager.fileUrl(for: identifier)
        guard let bookURL = resolved else { return nil }
        let licenseURL = bookURL.deletingPathExtension().appendingPathExtension("lcpl")
        return fileManager.fileExists(atPath: licenseURL.path) ? licenseURL : nil
    }
}
