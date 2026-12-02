//
//  BackgroundDownloadHandler.swift
//  Palace
//
//  Extracted from MyBooksDownloadCenter to isolate URLSession background
//  download delegate methods and file operations into a focused type.
//

import Foundation
import PalaceNetwork
import PalaceLogging
import PalaceCatalog
import PalaceBookModel
import PalaceBookRegistry

// MARK: - BackgroundDownloadHandlerDelegate

/// Callback interface so the handler can delegate domain-specific actions
/// back to the download center facade.
protocol BackgroundDownloadHandlerDelegate: AnyObject {
    var stateManager: DownloadStateManager { get }
    var progressReporter: DownloadProgressReporter { get }
    var bookRegistry: TPPBookRegistryProvider { get }
    var userAccount: TPPUserAccount { get }
    /// Resolves a specific account by its captured id. PP-4978: follow-up work on
    /// a download must use the account the download STARTED under, which is not
    /// necessarily `userAccount` (the current one) after a library switch.
    /// `MyBooksDownloadCenter` already implements this — no new production code.
    func userAccount(forCapturedId capturedAccountId: String) -> TPPUserAccount
    var tokenInterceptor: TokenRefreshInterceptor { get }

    func handleDownloadCompletion(session: URLSession, task: URLSessionDownloadTask, location: URL) async
    func handleTaskCompletionError(task: URLSessionTask, error: Error?) async
    func schedulePendingStartsIfPossible()
    func failDownloadWithAlert(for book: TPPBook, withMessage message: String?)
    func alertForProblemDocument(_ problemDoc: TPPProblemDocument?, error: Error?, book: TPPBook)
    func logBookDownloadFailure(_ book: TPPBook, reason: String, downloadTask: URLSessionTask, metadata: [String: Any]?)
    func fileUrl(for identifier: String) -> URL?
    /// The book's file under a named library. Takes the book itself because the
    /// registry only holds the current library's shelf.
    func fileUrl(for book: TPPBook, account: String?) -> URL?
    /// Whether the library needs a signed-in patron, across all of its auth
    /// methods; nil while its details are not loaded.
    func libraryNeedsSignIn(_ accountID: String) -> Bool?
    func fulfillLCPLicense(fileUrl: URL, forBook book: TPPBook, downloadTask: URLSessionDownloadTask)
}

// MARK: - BackgroundDownloadHandler

/// Handles URLSession background download delegate callbacks and file operations:
/// - Progress updates and MIME type detection
/// - OPDS entry response parsing
/// - File move/replace/validation after download
/// - Sendable invariant (Swift 6 `complete`-mode): the handler has exactly one
///   stored member, `weak var delegate`, assigned once at init (or via the
///   owner during construction) and never reassigned outside that window
///   (weak-ref reads + ARC zeroing are atomic). The `async` methods
///   (`handleDownloadProgress`, the OPDS-response handlers) touch only the
///   actor-serialized state reached *through* the delegate's `stateManager` and
///   local values, so awaiting them from a `@MainActor` caller does not race.
///   Mirrors the `DownloadStartCoordinator` / `DownloadTaskLifecycleService`
///   invariant. `@unchecked` only because the delegate existential is not
///   itself `Sendable`.
final class BackgroundDownloadHandler: NSObject, @unchecked Sendable {

    // MARK: - Properties

    weak var delegate: BackgroundDownloadHandlerDelegate?

    // MARK: - Init

    init(delegate: BackgroundDownloadHandlerDelegate? = nil) {
        self.delegate = delegate
        super.init()
    }

    // MARK: - MIME Type Detection

    func detectRightsManagement(from mimeType: String) -> MyBooksDownloadInfo.MyBooksDownloadRightsManagement {
        switch mimeType {
        case ContentTypeAdobeAdept:
            return .adobe
        case ContentTypeReadiumLCP:
            return .lcp
        case ContentTypeEpubZip:
            return .none
        case ContentTypeBearerToken:
            return .simplifiedBearerTokenJSON
        case ContentTypeOPDSPublication:
            // Intermediate type — will be handled by handleOPDS2PublicationResponse.
            return .none
        #if FEATURE_OVERDRIVE
        case "application/json":
            return .overdriveManifestJSON
        #endif
        default:
            if TPPOPDSAcquisitionPath.supportedTypes().contains(mimeType) {
                NSLog("Presuming no DRM for unrecognized MIME type \"\(mimeType)\".")
                return .none
            }
            return .unknown
        }
    }

    /// Checks if the MIME type indicates an OPDS entry response
    func isOPDSEntryMimeType(_ mimeType: String) -> Bool {
        let lowercased = mimeType.lowercased()
        return lowercased == "application/xml" ||
            lowercased == "text/xml" ||
            lowercased.contains("atom+xml") ||
            lowercased.contains("opds-catalog")
    }

    /// Checks if the MIME type indicates an OPDS 2 publication JSON response.
    /// Borrow endpoints sometimes redirect to a publication JSON whose
    /// fulfillment link is the actual content URL — see
    /// `handleOPDS2PublicationResponse`.
    func isOPDS2PublicationMimeType(_ mimeType: String) -> Bool {
        let lowercased = mimeType.lowercased()
        return lowercased.contains("opds-publication+json") ||
            lowercased.contains("opds+json")
    }

    /// Handles an OPDS 2 publication JSON response by parsing it and
    /// following the actual acquisition link. The borrow endpoint returns a
    /// publication JSON with fulfillment links — we parse it, extract the
    /// direct content link, and start a new download for the actual content.
    /// Returns `true` when a follow-up download was successfully started;
    /// the caller should treat that as success and stop processing the
    /// current task.
    func handleOPDS2PublicationResponse(
        at location: URL,
        for book: TPPBook,
        originalTask: URLSessionDownloadTask,
        session: URLSession
    ) async -> Bool {
        guard let jsonData = try? Data(contentsOf: location) else {
            Log.error(#file, "Failed to read OPDS2 publication JSON for \(book.identifier)")
            return false
        }

        // Parse the OPDS2 publication. The publication payload comes in two
        // shapes — `OPDS2Publication` (the lean form) and `OPDS2Full
        // Publication`. Try the lean form first; on decode failure fall back
        // to the full form before bailing out.
        if let publication = try? JSONDecoder().decodeGuarded(OPDS2Publication.self, from: jsonData),
           let updatedBook = publication.toBook() {
            return await followAcquisitionLink(from: updatedBook, originalBook: book, originalTask: originalTask, session: session)
        }

        do {
            let fullPub = try JSONDecoder().decodeGuarded(OPDS2FullPublication.self, from: jsonData)
            if let updatedBook = fullPub.toBook() {
                return await followAcquisitionLink(from: updatedBook, originalBook: book, originalTask: originalTask, session: session)
            }
        } catch {
            Log.error(#file, "Failed to decode OPDS2 publication JSON for \(book.identifier): \(error)")
        }
        return false
    }

    // MARK: - Progress Handling

    func handleDownloadProgress(
        for book: TPPBook,
        task: URLSessionDownloadTask,
        bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) async {
        guard let delegate = delegate else { return }
        let stateManager = delegate.stateManager
        let progressReporter = delegate.progressReporter

        if bytesWritten == totalBytesWritten {
            guard let mimeType = task.response?.mimeType else {
                Log.error(#file, "No MIME type in response for book: \(book.identifier)")
                return
            }

            Log.info(#file, "Download MIME type detected for \(book.identifier): \(mimeType)")

            let detectedRights = detectRightsManagement(from: mimeType)

            if detectedRights != .unknown {
                if let info = await stateManager.downloadInfoAsync(forBookIdentifier: book.identifier)?.withRightsManagement(detectedRights) {
                    await stateManager.bookIdentifierToDownloadInfo.set(book.identifier, value: info)
                }
            } else if AppContainer.production().accountsManager.currentUserAccount.isTokenRefreshRequired() {
                // The DECISION still reads the current library's staleness. The
                // CREDENTIALS are correct — PP-4986 stamps this download's task in
                // `MyBooksDownloadCenter.persistStartedTaskRecord`, so the retry
                // rebuild authenticates as the library the download started under
                // regardless of what is selected now. This is a wrong-TRIGGER bug:
                // a refresh can fire for the wrong library's staleness, or fail to
                // fire for the right one's.
                //
                // (An earlier revision of this comment made that same claim BEFORE
                // the stamp existed, when it was false and this site still leaked.
                // It is true now because the download half landed, not because the
                // wording improved.)
                //
                // Fixing the trigger means redirecting to
                // `startedForAccount(for:delegate:)` at :296 — two lines — but the
                // arm is unreachable in a test while the refresh is read from
                // `AppContainer.production()` here, so it needs an injected seam
                // first. Deliberately deferred: the seam is a composition-root
                // change on a critical path, and the residual no longer leaks
                // credentials.
                NSLog("Authentication might be needed after all")
                AppContainer.production().networkExecutor.refreshTokenAndResume(task: task)
                return
            }
        }

        let rightsManagement = await stateManager.downloadInfoAsync(forBookIdentifier: book.identifier)?.rightsManagement ?? .none
        if rightsManagement != .adobe && rightsManagement != .simplifiedBearerTokenJSON && rightsManagement != .overdriveManifestJSON {
            if totalBytesExpectedToWrite > 0 {
                let progress = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
                if let info = await stateManager.downloadInfoAsync(forBookIdentifier: book.identifier)?.withDownloadProgress(progress) {
                    await stateManager.bookIdentifierToDownloadInfo.set(book.identifier, value: info)
                }

                progressReporter.sendProgress(bookIdentifier: book.identifier, progress: progress)
                progressReporter.announceDownloadProgress(for: book, progress: progress)
            }
        }
    }

    // MARK: - OPDS Entry Handling

    func handleOPDSEntryResponse(
        at location: URL,
        for book: TPPBook,
        originalTask: URLSessionDownloadTask,
        session: URLSession
    ) async -> Bool {
        guard let xmlData = try? Data(contentsOf: location) else {
            Log.error(#file, "Failed to read OPDS entry XML for \(book.identifier)")
            return false
        }

        guard let xml = TPPXML.xml(withData: xmlData), let entry = TPPOPDSEntry(xml: xml) else {
            Log.warn(#file, "Failed to parse XML as OPDS entry for \(book.identifier)")
            return false
        }

        guard let updatedBook = TPPBook(entry: entry) else {
            Log.warn(#file, "Failed to create book from OPDS entry for \(book.identifier)")
            return false
        }

        return await followAcquisitionLink(from: updatedBook, originalBook: book, originalTask: originalTask, session: session)
    }

    /// The account whose credentials a download's re-issued request should use —
    /// the account it was STARTED under, not whichever is current now.
    ///
    /// Resolved from the durable started-task record, keyed by book id.
    ///
    /// The record is written at download start, and a transfer-retry re-issue
    /// carries its account forward (`persistReissuedTransferRecord`) instead of
    /// restamping it, so a retry after a library switch keeps the starting
    /// library. `DownloadTaskPersistence.record` still upserts by book id, so a
    /// later start of the same book replaces it.
    ///
    /// Degrades to `delegate.userAccount` — today's
    /// behaviour — when there is no record or its account is empty, so this can
    /// only ever narrow the set of requests carrying the wrong library's
    /// credential via THOSE ARMS — never widen it. The start path writes
    /// `account: currentAccountID ?? ""`, so the empty case is real, not defensive.
    ///
    /// Same two-hop shape as the challenge-side resolver PP-4969 added; keyed by
    /// book rather than task because a re-issued task has no record of its own.
    ///
    /// Takes the delegate rather than reading `self.delegate`: every call site has
    /// already unwrapped it, so there is no nil arm to invent a fallback for — and
    /// the fallback an earlier draft used reached `AppContainer.production()` from
    /// a collaborator, which is the composition-root rule this project holds.
    func startedForAccount(for book: TPPBook, delegate: BackgroundDownloadHandlerDelegate) -> TPPUserAccount {
        guard let startedAccountID = delegate.stateManager
            .persistedRecords()
            .first(where: { $0.bookID == book.identifier })?
            .account,
            !startedAccountID.isEmpty
        else {
            return delegate.userAccount
        }
        return delegate.userAccount(forCapturedId: startedAccountID)
    }

    /// The account a book's download started under, from the durable records.
    ///
    /// Matched on `bookID`: the records cover every in-flight download, so a
    /// lookup that drifted onto another book's row would judge this one against
    /// a stranger's library and let a returned book's content be written.
    static func startedAccountID(
        forBookID bookID: String,
        in records: [PersistedDownloadRecord]
    ) -> String? {
        records.first(where: { $0.bookID == bookID })?.account
    }

    /// Whether a COMPLETED download may still be written for this book.
    ///
    /// This is one of the writers `LocalBookContentService.mayStoreFetchedContent`
    /// documents. A download that finishes after a Return wrote the
    /// file and then set `.downloadSuccessful`, which is not a legal move out of
    /// `.unregistered`: in DEBUG that trips the registry's illegal-transition
    /// assertion, and in release the state is applied anyway so a returned book
    /// reappears as downloaded.
    ///
    /// Classification is delegated rather than restated, so the two writers
    /// cannot drift on which states mean "the loan is live".
    ///
    /// An unrecorded start account degrades to the current one, matching
    /// `startedForAccount`, so an unrecorded download is judged on its registry
    /// state instead of being written unconditionally.
    static func completedDownloadMayBeStored(
        registryState: TPPBookState,
        startedAccountID: String?,
        currentAccountID: String?
    ) -> Bool {
        let started = (startedAccountID?.isEmpty == false) ? startedAccountID : currentAccountID
        return LocalBookContentService.mayStoreFetchedContent(
            registryState: registryState,
            accountUnchanged: started == currentAccountID
        )
    }

    /// Shared follow-up step for both OPDS-entry XML and OPDS2 JSON publication
    /// paths. Given a book whose `defaultAcquisition` resolves to a direct
    /// content URL (not another opds-catalog), this swaps the original task
    /// out of stateManager, registers the updated book with `.downloading`,
    /// kicks off a new authenticated downloadTask, and returns true on success.
    func followAcquisitionLink(
        from updatedBook: TPPBook,
        originalBook: TPPBook,
        originalTask: URLSessionDownloadTask,
        session: URLSession
    ) async -> Bool {
        guard let delegate = delegate else { return false }
        let stateManager = delegate.stateManager
        let bookRegistry = delegate.bookRegistry

        guard let acquisition = updatedBook.defaultAcquisition,
              !acquisition.type.lowercased().contains("opds-catalog") else {
            Log.warn(#file, "No direct acquisition link for \(originalBook.identifier)")
            return false
        }

        let acquisitionURL = acquisition.hrefURL
        Log.info(#file, "Following acquisition link: \(acquisitionURL)")

        await stateManager.taskIdentifierToBook.remove(originalTask.taskIdentifier)

        let registryLocation = bookRegistry.location(forIdentifier: originalBook.identifier)
        bookRegistry.addBook(
            updatedBook,
            location: registryLocation,
            state: .downloading,
            fulfillmentId: nil as String?,
            readiumBookmarks: nil as [TPPReadiumBookmark]?,
            genericBookmarks: nil as [TPPBookLocation]?
        )

        let newRights = detectRightsManagement(from: acquisition.type)

        var request = URLRequest(url: acquisitionURL, applyingCustomUserAgent: true)
        // PP-4978: the account this download STARTED under. Keyed on
        // `originalBook` because the record was written under it at download start;
        // the follow-up may carry an updated book.
        if let token = startedForAccount(for: originalBook, delegate: delegate).authToken {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let newTask = session.downloadTask(with: request)
        let downloadInfo = MyBooksDownloadInfo(
            downloadProgress: 0.0,
            downloadTask: newTask,
            rightsManagement: newRights
        )

        await stateManager.bookIdentifierToDownloadInfo.set(updatedBook.identifier, value: downloadInfo)
        await stateManager.taskIdentifierToBook.set(newTask.taskIdentifier, value: updatedBook)

        // PP-5023: durably record the task this path starts. Until it did, the
        // task was invisible to launch reconciliation's contested-URL guard,
        // which is computed from persisted records alone — so another book whose
        // record named this same URL saw exactly one live task on it and adopted
        // THIS download, receiving a file for a title the patron never asked for.
        //
        // `inheritingFrom: originalBook` because the record was written under the
        // original at download start, and this re-registers under a book parsed
        // from the server's OPDS entry whose identifier can differ. Ordered before
        // the removal below so the account is read while the source record exists.
        stateManager.persistReissuedTask(
            bookID: updatedBook.identifier,
            taskIdentifier: newTask.taskIdentifier,
            downloadURL: acquisitionURL,
            inheritingFrom: originalBook.identifier,
            stampingAccountOn: newTask)

        if originalBook.identifier != updatedBook.identifier {
            // The superseded record names a task that no longer exists, under a
            // book no longer downloading under that id. Leaving it is not inert:
            // it is a record that can adopt some other book's live task on its
            // URL, which is this ticket's own defect pointed the other way.
            stateManager.removePersistedRecord(for: originalBook.identifier)
        }

        newTask.resume()
        Log.info(#file, "Started follow-up download task \(newTask.taskIdentifier) for \(updatedBook.identifier)")
        return true
    }

    // MARK: - File Operations

    /// Where a completed download is written, and whether the current shelf is
    /// the one to mark it downloaded.
    struct ContentDestination: Equatable {
        let url: URL
        /// False when the download started under another library: the current
        /// registry does not hold that loan. The starting library's shelf marks
        /// the book downloaded when it next loads, from the content on disk.
        let marksCurrentShelf: Bool
    }

    /// The library a download started under: the task's own stamp first, since
    /// the per-book record can be rewritten by a later start of the same book,
    /// then the saved record.
    static func startedAccountID(
        of task: URLSessionDownloadTask,
        forBookID bookID: String,
        delegate: BackgroundDownloadHandlerDelegate
    ) -> String? {
        if let stamped = TaskProvenance.account(of: task), !stamped.isEmpty {
            return stamped
        }
        return startedAccountID(forBookID: bookID, in: delegate.stateManager.persistedRecords())
    }

    /// Whether a download that finished after a switch is still written under
    /// the library it started in. Only a sign-out since the start discards it:
    /// that library's content was deleted, and writing the download back would
    /// hand it to whoever signs in there next. A library that held no
    /// credentials at the start keeps it, whatever the load state of its details.
    /// A record written before the snapshot existed falls back to the
    /// library-level answer.
    static func startingLibraryKeepsDownload(
        startedWithCredentials: Bool?, hasCredentialsNow: Bool, libraryNeedsSignIn: Bool?
    ) -> Bool {
        switch startedWithCredentials {
        case .some(true):
            return hasCredentialsNow
        case .some(false):
            return true
        case .none:
            // A patron's stored or first auth method can be anonymous while the
            // library also offers a sign-in method, so ask the library.
            return hasCredentialsNow || libraryNeedsSignIn == false
        }
    }

    /// The start-time snapshot for `task`: its own stamp, else the book's record
    /// when that record names the same starting library.
    static func startedWithCredentials(
        of task: URLSessionDownloadTask,
        forBookID bookID: String,
        startedAccountID: String,
        delegate: BackgroundDownloadHandlerDelegate
    ) -> Bool? {
        if let stamped = TaskProvenance.startedWithCredentials(of: task) {
            return stamped
        }
        guard let record = delegate.stateManager.persistedRecords().first(where: { $0.bookID == bookID }),
              record.account == startedAccountID else { return nil }
        return record.startedWithCredentials
    }

    static func startingLibraryMayReceiveDownload(
        _ accountID: String?,
        task: URLSessionDownloadTask,
        bookID: String,
        delegate: BackgroundDownloadHandlerDelegate
    ) -> Bool {
        guard let accountID, !accountID.isEmpty else { return false }
        return startingLibraryKeepsDownload(
            startedWithCredentials: startedWithCredentials(
                of: task, forBookID: bookID, startedAccountID: accountID, delegate: delegate),
            hasCredentialsNow: delegate.userAccount(forCapturedId: accountID).hasCredentials(),
            libraryNeedsSignIn: delegate.libraryNeedsSignIn(accountID))
    }

    /// A download that started under another library is filed under that
    /// library, never the current one; otherwise the current library's file.
    static func contentDestination(
        for book: TPPBook,
        startedAccountID: String?,
        currentAccountID: String?,
        delegate: BackgroundDownloadHandlerDelegate
    ) -> ContentDestination? {
        if let startedAccountID, !startedAccountID.isEmpty, startedAccountID != currentAccountID {
            return delegate.fileUrl(for: book, account: startedAccountID)
                .map { ContentDestination(url: $0, marksCurrentShelf: false) }
        }
        return delegate.fileUrl(for: book.identifier)
            .map { ContentDestination(url: $0, marksCurrentShelf: true) }
    }

    func moveFile(at sourceLocation: URL, toDestinationForBook book: TPPBook, forDownloadTask downloadTask: URLSessionDownloadTask) -> Bool {
        guard let delegate = delegate else { return false }
        var removeError: Error?
        var moveError: Error?

        let startedAccountID = Self.startedAccountID(of: downloadTask, forBookID: book.identifier, delegate: delegate)
        let currentAccountID = delegate.userAccount.libraryUUID
        guard let destination = Self.contentDestination(
            for: book, startedAccountID: startedAccountID, currentAccountID: currentAccountID, delegate: delegate
        ) else { return false }
        let finalFileURL = destination.url
        guard destination.marksCurrentShelf
              || Self.startingLibraryMayReceiveDownload(
                  startedAccountID, task: downloadTask, bookID: book.identifier, delegate: delegate) else {
            Log.info(#file, "'\(book.title)' started under a library that is no longer signed in — discarding the download")
            try? FileManager.default.removeItem(at: sourceLocation)
            return true
        }

        // The same window `storeBook` guards, on the sibling writer: this one
        // sets `.downloadSuccessful` itself, so a download finishing after a
        // Return takes `.unregistered` to a state that is not reachable from
        // it. `BookReturnService` removes the book without cancelling the
        // transfer, so the window is real for every non-DRM EPUB and PDF.
        // Returns true because nothing failed — the Bool here only reports
        // failure, and no caller marks the book successful for this arm.
        let registryState = delegate.bookRegistry.state(for: book.identifier)
        guard Self.completedDownloadMayBeStored(
            registryState: registryState,
            startedAccountID: startedAccountID,
            currentAccountID: currentAccountID
        ) else {
            Log.info(#file, "'\(book.title)' is no longer held (state: \(registryState.stringValue())) — discarding the moved file instead of shelving it")
            try? FileManager.default.removeItem(at: sourceLocation)
            return true
        }

        do {
            try FileManager.default.removeItem(at: finalFileURL)
        } catch {
            removeError = error
        }

        var success = false

        do {
            try FileManager.default.moveItem(at: sourceLocation, to: finalFileURL)
            success = true
        } catch {
            moveError = error
        }

        if success {
            if validateDownloadedFile(at: finalFileURL, for: book) {
                if destination.marksCurrentShelf {
                    delegate.bookRegistry.setState(.downloadSuccessful, for: book.identifier)
                }
                delegate.progressReporter.announceDownloadCompleted(for: book)
            } else {
                // Under another library nothing marks this failed, and that
                // library's next load would read the file as downloaded.
                if !destination.marksCurrentShelf {
                    try? FileManager.default.removeItem(at: finalFileURL)
                }
                delegate.logBookDownloadFailure(book, reason: "File validation failed after move", downloadTask: downloadTask, metadata: [
                    "finalFileURL": finalFileURL.absoluteString
                ])
                success = false
            }
        } else if let moveError = moveError {
            delegate.logBookDownloadFailure(book, reason: "Couldn't move book to final disk location", downloadTask: downloadTask, metadata: [
                "moveError": moveError,
                "removeError": removeError?.localizedDescription ?? "N/A",
                "sourceLocation": sourceLocation.absoluteString,
                "finalFileURL": finalFileURL.absoluteString
            ])
        }

        return success
    }

    /// What became of a completed download's content.
    ///
    /// Three outcomes, because a Bool cannot carry them: the success arm
    /// writes the state for some content types and leaves it to the caller for
    /// others, so "no failure" and "it is on disk" are different claims and a
    /// caller that conflates them marks a returned book downloaded.
    enum ContentStoreOutcome: Equatable {
        /// The content is at the book's path.
        case stored
        /// The content is at the book's path under the library the download
        /// started in, which is not the current one. The current shelf does not
        /// hold that loan, so callers must not mark it.
        case storedUnderStartingLibrary
        /// The patron no longer holds the book, so nothing was written. Not a
        /// failure: there is nothing to tell them and nothing to retry.
        case discardedNotHeld
        /// The write was attempted and did not succeed.
        case failed
    }

    /// Kept for callers that only need to know whether the write FAILED —
    /// `RightsManagementDispatcher` through `BackgroundDownloadFileOps`, and
    /// the tests. A deliberate discard is not a failure.
    func replaceBook(_ book: TPPBook, withFileAtURL sourceLocation: URL, forDownloadTask downloadTask: URLSessionDownloadTask) -> Bool {
        storeBook(book, withFileAtURL: sourceLocation, forDownloadTask: downloadTask) != .failed
    }

    func storeBook(_ book: TPPBook, withFileAtURL sourceLocation: URL, forDownloadTask downloadTask: URLSessionDownloadTask) -> ContentStoreOutcome {
        guard let delegate = delegate else { return .failed }
        let startedAccountID = Self.startedAccountID(of: downloadTask, forBookID: book.identifier, delegate: delegate)
        let currentAccountID = delegate.userAccount.libraryUUID
        guard let destination = Self.contentDestination(
            for: book, startedAccountID: startedAccountID, currentAccountID: currentAccountID, delegate: delegate
        ) else { return .failed }
        let destURL = destination.url
        guard destination.marksCurrentShelf
              || Self.startingLibraryMayReceiveDownload(
                  startedAccountID, task: downloadTask, bookID: book.identifier, delegate: delegate) else {
            Log.info(#file, "'\(book.title)' started under a library that is no longer signed in — discarding the download")
            try? FileManager.default.removeItem(at: sourceLocation)
            return .discardedNotHeld
        }

        let fileManager = FileManager.default

        // Ahead of the move, not after it: a download can finish after the
        // patron returns the book, and writing it then re-creates content the
        // return just deleted and marks the book downloaded again.
        let registryState = delegate.bookRegistry.state(for: book.identifier)
        guard Self.completedDownloadMayBeStored(
            registryState: registryState,
            startedAccountID: startedAccountID,
            currentAccountID: currentAccountID
        ) else {
            Log.info(#file, "'\(book.title)' is no longer held (state: \(registryState.stringValue())) — discarding the downloaded file instead of writing it to disk")
            try? fileManager.removeItem(at: sourceLocation)
            return .discardedNotHeld
        }

        do {
            let parentDir = destURL.deletingLastPathComponent()
            if !fileManager.fileExists(atPath: parentDir.path) {
                try fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)
            }
            parentDir.excludeFromBackup()

            if fileManager.fileExists(atPath: destURL.path) {
                _ = try fileManager.replaceItemAt(destURL, withItemAt: sourceLocation, options: .usingNewMetadataOnly)
            } else {
                try fileManager.moveItem(at: sourceLocation, to: destURL)
            }

            guard validateDownloadedFile(at: destURL, for: book) else {
                Log.error(#file, "File validation failed after replace/move for '\(book.title)'")
                // See `moveFile`: an invalid file under another library would
                // read as downloaded on that library's next load.
                if !destination.marksCurrentShelf {
                    try? fileManager.removeItem(at: destURL)
                }
                return .failed
            }

            #if LCP
            let isLCPAudiobook = book.defaultBookContentType == .audiobook && LCPAudiobooks.canOpenBook(book)
            if !isLCPAudiobook {
                if destination.marksCurrentShelf {
                    delegate.bookRegistry.setState(.downloadSuccessful, for: book.identifier)
                }
                delegate.progressReporter.announceDownloadCompleted(for: book)
            }
            #else
            if destination.marksCurrentShelf {
                delegate.bookRegistry.setState(.downloadSuccessful, for: book.identifier)
            }
            delegate.progressReporter.announceDownloadCompleted(for: book)
            #endif
            return destination.marksCurrentShelf ? .stored : .storedUnderStartingLibrary
        } catch {
            delegate.logBookDownloadFailure(book,
                                   reason: "Couldn't replace/move downloaded book",
                                   downloadTask: downloadTask,
                                   metadata: [
                                    "error": error,
                                    "destinationFileURL": destURL as Any,
                                    "sourceFileURL": sourceLocation as Any,
                                    "destinationExists": fileManager.fileExists(atPath: destURL.path)
                                   ])
        }

        return .failed
    }

    func validateDownloadedFile(at fileURL: URL, for book: TPPBook) -> Bool {
        let fileManager = FileManager.default

        guard fileManager.fileExists(atPath: fileURL.path) else {
            Log.error(#file, "Downloaded file missing at \(fileURL.path) for '\(book.title)'")
            return false
        }

        do {
            let attributes = try fileManager.attributesOfItem(atPath: fileURL.path)
            guard let fileSize = attributes[.size] as? Int, fileSize > 0 else {
                Log.error(#file, "Downloaded file is empty at \(fileURL.path) for '\(book.title)'")
                return false
            }

            Log.debug(#file, "Downloaded file validated: \(fileURL.lastPathComponent) (\(fileSize) bytes)")
            return true
        } catch {
            Log.error(#file, "Failed to get file attributes at \(fileURL.path): \(error)")
            return false
        }
    }
}
