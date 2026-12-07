import Foundation
import Combine
@preconcurrency import SQLite
import PalaceLogging
import PalaceNetwork

/**
 Recommended pattern by SQLite docs
 userVersion access allows us to migrate schemas going forward
 */
extension Connection {
    public var userVersion: Int {
        get { return Int((try? scalar("PRAGMA user_version") as? Int64) ?? 0) }
        set { try? run("PRAGMA user_version = \(newValue)") }
    }
}

enum HTTPMethodType: String {
    case GET, POST, HEAD, PUT, DELETE, OPTIONS, CONNECT
}

/**
 The NetworkQueue is insantiated once on app startup and listens
 for a valid network notification from a reachability class. It then
 will retry any queued requests and purge them if necessary.
 */
/// - Note: `@unchecked Sendable` is safe here: all SQLite work and every access
///   to the mutable `retryRequestCount` are funnelled through the private serial
///   `serialQueue`, so there is no concurrent mutation of that state. `cancellables`
///   is written once during `addObserverForOfflineQueue` at startup, and every
///   other stored property is an immutable `let` (the `SQLite` expressions,
///   `path`, `serialQueue`, `transport`, `reachability`). Capturing `self` in the
///   `serialQueue.async` / URLSession-completion `@Sendable` closures therefore
///   crosses no unsynchronized boundary.
final class NetworkQueue: NSObject, @unchecked Sendable {
    typealias Expression = SQLite.Expression

    private var cancellables = Set<AnyCancellable>()
    private let transport: NetworkTransport
    private let reachability: Reachability

    /// Constructor-injected rather than reaching for a static: the drop-report
    /// guarantee below has to be observable, and this type is already being
    /// handed its collaborators. Deliberately NOT another `nonisolated(unsafe)
    /// static var` override — those are what the decomposition campaign is
    /// removing.
    private let errorLogger: ErrorLogging

    /// Supplies the `Authorization` header value at DRAIN time.
    ///
    /// Queued rows deliberately do NOT store the one they were created with.
    /// Two reasons, and the second is why this exists at all:
    ///
    ///  1. Secrets at rest. `simplified.db` is an unencrypted SQLite file in
    ///     Application Support. Archiving `Authorization: Bearer …` into it
    ///     writes a live credential to disk in the clear. On CURRENT builds this
    ///     was dormant until the network responder began passing the transport
    ///     error through to the queue, because nothing was being queued — but it
    ///     DID run historically: up to Release 1.1.0 `postAnnotation` used
    ///     `URLSession.shared` directly, so the raw NSURLError reached the gate
    ///     and rows were written carrying `Basic base64(barcode:PIN)`. See
    ///     `purgeAnyPersistedCredentials`, which cleans those off devices.
    ///  2. Correctness. A write can sit in this queue for days. The token it
    ///     was created with may have expired, been refreshed, or belong to an
    ///     account the patron has since signed out of. Replaying a stored
    ///     header retries with a stale credential; re-deriving at drain uses
    ///     whatever is valid NOW, or nothing.
    ///
    /// Takes the ROW'S library, never the currently-selected one. `retryQueue`
    /// drains every row regardless of library, and each row's URL is its own
    /// library's annotation host — so resolving `currentUserAccount` here would
    /// send library B's bearer token to library A's server whenever a patron
    /// queued a write for A and then switched to B. That is a cross-tenant
    /// credential disclosure, and it also 401s a write that had a perfectly
    /// good token in the keychain. `TPPNetworkExecutor.request(for:accountId:)`
    /// exists for precisely this reason — see its "prevent TOCTOU races during
    /// account switches … causing cross-account credential leaks" note. Here
    /// the window is not a race; it is days.
    private let authorizationHeaderProvider: @Sendable (String) -> String?

    /// Refreshes a library's token when a drained row comes back 401. nil means
    /// no refresh: the row stays for a later drain.
    private let tokenRefresher: OfflineQueueTokenRefreshing?

    /// Supplies the credentials that answer an HTTP Basic challenge for a row,
    /// keyed on the row's library for the same reason as
    /// `authorizationHeaderProvider`.
    private let challengeCredentialsProvider: @Sendable (String) -> NYPLBasicAuthCredentialsProvider?

    /// The hosts of a row's library; a Basic challenge from any other host is
    /// not answered. Empty (the default) answers none.
    private let challengeHostsProvider: @Sendable (String) -> Set<String>

    /// Whether a library's credentials can be exchanged for a new token. A
    /// 401 for a library that cannot is kept without asking the executor.
    private let canRefreshToken: @Sendable (String) -> Bool

    /// How long a drain waits for a refresh before treating it as failed.
    /// The executor's watchdog releases a wedged refresh slot without calling
    /// a `task: nil` caller back, so without this bound a lost completion
    /// would hold `retryRequestCount` above zero and stop every later drain.
    private let refreshTimeout: TimeInterval
    /// Stamped on every replayed row; `live` passes the executor's.
    private let clientIdentity: ClientIdentity

    /// Above the executor's 75s refresh watchdog, so a slow refresh that is
    /// still making progress is not abandoned.
    static let defaultRefreshTimeout: TimeInterval = 90

    static let defaultDatabaseDirectory: String = NSSearchPathForDirectoriesInDomains(
        .applicationSupportDirectory, .userDomainMask, true).first ?? NSTemporaryDirectory()

    init(transport: NetworkTransport,
         reachability: Reachability,
         databaseDirectory: String = NetworkQueue.defaultDatabaseDirectory,
         errorLogger: ErrorLogging = DefaultErrorLogger(),
         // Defaults to NO credential rather than resolving one. The single
         // production site binds this explicitly at the composition root, so a
         // resolving default is dead code — and a dangerous one: it would reach
         // `AppContainer.production()` from the drain's serial queue for any
         // future caller who forgot to bind it. Sending no credential is the
         // safe failure (the server refuses); silently reaching for a global is
         // not.
         authorizationHeaderProvider: @escaping @Sendable (String) -> String? = { _ in nil },
         tokenRefresher: OfflineQueueTokenRefreshing? = nil,
         challengeCredentialsProvider: @escaping @Sendable (String) -> NYPLBasicAuthCredentialsProvider? = { _ in nil },
         challengeHostsProvider: @escaping @Sendable (String) -> Set<String> = { _ in [] },
         canRefreshToken: @escaping @Sendable (String) -> Bool = { _ in true },
         refreshTimeout: TimeInterval = NetworkQueue.defaultRefreshTimeout,
         clientIdentity: ClientIdentity = .app) {
        self.path = databaseDirectory
        self.clientIdentity = clientIdentity
        self.transport = transport
        self.reachability = reachability
        self.errorLogger = errorLogger
        self.authorizationHeaderProvider = authorizationHeaderProvider
        self.tokenRefresher = tokenRefresher
        self.challengeCredentialsProvider = challengeCredentialsProvider
        self.challengeHostsProvider = challengeHostsProvider
        self.canRefreshToken = canRefreshToken
        self.refreshTimeout = refreshTimeout
        super.init()
    }

    static let StatusCodes = [NSURLErrorTimedOut,
                              NSURLErrorCannotFindHost,
                              NSURLErrorCannotConnectToHost,
                              NSURLErrorNetworkConnectionLost,
                              NSURLErrorNotConnectedToInternet,
                              NSURLErrorInternationalRoamingOff,
                              NSURLErrorCallIsActive,
                              NSURLErrorDataNotAllowed,
                              NSURLErrorSecureConnectionFailed]
    let MaxRetriesInQueue = 5

    let serialQueue = DispatchQueue(label: (Bundle.main.bundleIdentifier ?? "org.thepalaceproject.palace")
                                        + "."
                                        + String(describing: NetworkQueue.self))

    private static let DBVersion = 1
    private static let TableName = "offline_queue"

    private var retryRequestCount = 0

    /// Token refreshes started during the current drain, by library. Touched
    /// only on `serialQueue`; cleared when a drain starts.
    private enum DrainRefresh {
        case inFlight(id: Int, waiting: [Row])
        case succeeded
        case failed
        /// Another refresh held the executor's slot. Rows are kept without
        /// spending a retry, since nothing was wrong with their credentials.
        case deferred
    }
    private var drainRefreshes: [String: DrainRefresh] = [:]
    /// Identifies each refresh so a completion or timeout that arrives after
    /// its drain has ended cannot act on a later drain's refresh.
    private var lastRefreshID = 0

    private enum RefreshOutcome {
        case succeeded, inProgressElsewhere, failed
    }
    /// Where `simplified.db` lives. Injectable ONLY so the drop paths can be
    /// tested: a failed enqueue reports to Crashlytics instead of
    /// vanishing, and that guarantee is worthless unless something proves it
    /// fires. Pointing this at an unwritable location is the only way to make
    /// `startDatabaseConnection()` return nil deterministically. Production
    /// callers use the default and are unaffected.
    private let path: String

    private let sqlTable = Table(NetworkQueue.TableName)

    private let sqlID = Expression<Int>("id")
    private let sqlLibraryID = Expression<String>("library_identifier")
    private let sqlUpdateID = Expression<String?>("update_identifier")
    private let sqlUrl = Expression<String>("request_url")
    private let sqlMethod = Expression<String>("request_method")
    private let sqlParameters = Expression<Data?>("request_parameters")
    private let sqlHeader = Expression<Data?>("request_header")
    private let sqlRetries = Expression<Int>("retry_count")
    private let sqlDateCreated = Expression<Data>("date_created")

    // MARK: - Public Functions

    @objc func addObserverForOfflineQueue() {
        reachability.connectivityPublisher
            .filter { $0 }
            .sink { [weak self] _ in self?.retryQueue() }
            .store(in: &cancellables)
    }

    /// Strips credentials from a header set before it is written to disk.
    ///
    /// Internal rather than private so the guarantee is directly assertable —
    /// "the credential never reaches `simplified.db`" is a security property,
    /// and proving it by reading the code is not proving it. Matched
    /// case-insensitively because HTTP header names are.
    /// `User-Agent` is dropped too: each send stamps the identity of the build
    /// sending it, and a saved one would name the build that queued the row.
    /// Stored with a row that must never recover authorization on replay (an
    /// analytics event). The queue reads it and never sends it.
    static let skipsAuthRecoveryHeader = "X-Palace-Queue-Skips-Auth-Recovery"

    static func headersSafeToPersist(_ headers: [String: String]) -> [String: String] {
        headers.filter {
            $0.key.caseInsensitiveCompare("Authorization") != .orderedSame
                && !isUserAgent($0.key)
        }
    }

    private static func isUserAgent(_ headerName: String) -> Bool {
        headerName.caseInsensitiveCompare("User-Agent") == .orderedSame
    }

    /// Drops any `Authorization` header left in the store by an older build.
    ///
    /// This is NOT hypothetical. Up to and including Release 1.1.0,
    /// `postAnnotation` issued its request through `URLSession.shared`
    /// directly, so the raw `NSURLError` reached `NetworkQueue.StatusCodes` and
    /// offline writes really were queued — with headers of the form
    /// `Authorization: Basic base64(barcode:PIN)`. That is a patron's library
    /// card number and PIN, base64 is not encryption, and `simplified.db` is an
    /// unencrypted file in Application Support. Rows created then can still be
    /// sitting on a device today.
    ///
    /// Expired rows do get deleted after `MaxRetriesInQueue` drains, so most
    /// are long gone — but "most" is not a basis on which to leave a cleartext
    /// PIN on disk, and re-deriving the credential at drain means nothing is
    /// lost by clearing it. Runs on every `migrate()` rather than as a
    /// versioned step so it also catches a store whose version was already
    /// current when this shipped.
    private func purgeAnyPersistedCredentials(_ db: Connection) {
        do {
            let rows = try db.prepare(sqlTable)
            for row in rows {
                // `unarchivedObject(ofClasses:from:)`, NEVER the legacy
                // `unarchiveObject(with:)`. The legacy call raises
                // `NSArchiverArchiveInconsistency` /
                // `NSInvalidUnarchiveOperationException` on a corrupt archive,
                // which is uncatchable from Swift — `try?` does not help.
                //
                // Measured, not assumed. Bit-flipping each byte of a valid
                // 277-byte header archive in turn:
                //
                //     legacy  unarchiveObject(with:)      63 of 277 ABORT the
                //                                         process (first at
                //                                         byte 81)
                //     modern  unarchivedObject(ofClasses:) 0 of 277 abort
                //
                // On-disk corruption is bit-level, which is exactly the shape
                // that kills the legacy call — garbage bytes and truncated
                // archives both return nil, so a casual probe finds nothing.
                // An earlier revision of this comment said the crash could not
                // be reproduced and called the swap mere hygiene; that was a
                // weak-probe artifact and it was wrong. This is a real crash
                // fix on the launch path (the purge runs via SEMigrations) and
                // on the drain path (`retry()`), and both reads are converted.
                guard let data = row[sqlHeader],
                      let headers = try? NSKeyedUnarchiver.unarchivedObject(
                        ofClasses: [NSDictionary.self, NSString.self], from: data
                      ) as? [String: String],
                      headers.keys.contains(where: {
                          $0.caseInsensitiveCompare("Authorization") == .orderedSame
                      }) else { continue }
                let cleaned = NSKeyedArchiver.archivedData(
                    withRootObject: NetworkQueue.headersSafeToPersist(headers))
                try db.run(sqlTable.filter(sqlID == row[sqlID]).update(sqlHeader <- cleaned))
                Log.info(#file, "Purged a persisted credential from a legacy offline-queue row")
            }
        } catch {
            Log.error(#file, "Failed to purge persisted credentials from the offline queue")
        }
    }

#if DEBUG
    /// What is ACTUALLY on disk, for tests.
    ///
    /// The guarantees this type makes are about persisted bytes ("the
    /// credential never reaches the database", "two bookmarks do not collapse
    /// into one row"), which a spy in front of the database cannot show.
    /// Reading through the real schema keeps tests from drifting when a
    /// column changes.
    struct PersistedRow {
        let libraryID: String
        let updateID: String?
        let url: String
        let headers: [String: String]?
        /// The POSTed body. Without it, "one row survived a collapse" is
        /// indistinguishable from "the second write was silently dropped" —
        /// which is the whole property under test.
        let parameters: Data?
        let retries: Int
    }

    /// The collaborators `live(...)` bound, so tests can check the wiring
    /// against two libraries.
    var tokenRefresherForTesting: OfflineQueueTokenRefreshing? { tokenRefresher }
    func challengeCredentialsForTesting(libraryID: String) -> NYPLBasicAuthCredentialsProvider? {
        challengeCredentialsProvider(libraryID)
    }
    func challengeHostsForTesting(libraryID: String) -> Set<String> { challengeHostsProvider(libraryID) }
    func canRefreshTokenForTesting(libraryID: String) -> Bool { canRefreshToken(libraryID) }

    /// Rows the current drain has sent but not yet settled, including rows
    /// waiting on a token refresh. Zero means a new `retryQueue()` will drain
    /// rather than bail out, so tests wait on this instead of a fixed delay.
    /// NOTE: takes `serialQueue.sync` — never call it from inside that queue.
    var outstandingDrainRequestsForTesting: Int {
        serialQueue.sync { retryRequestCount }
    }

    /// NOTE: takes `serialQueue.sync` — never call it from inside that queue.
    func persistedRowsForTesting() -> [PersistedRow] {
        serialQueue.sync {
            guard let db = startDatabaseConnection() else { return [] }
            guard let rows = try? db.prepare(sqlTable) else { return [] }
            return rows.map { row in
                let headers: [String: String]?
                if let data = row[sqlHeader] {
                    headers = try? NSKeyedUnarchiver.unarchivedObject(
                        ofClasses: [NSDictionary.self, NSString.self], from: data
                    ) as? [String: String]
                } else {
                    headers = nil
                }
                return PersistedRow(libraryID: row[sqlLibraryID],
                                    updateID: row[sqlUpdateID],
                                    url: row[sqlUrl],
                                    headers: headers,
                                    parameters: row[sqlParameters],
                                    retries: Int(row[sqlRetries]))
            }
        }
    }

    /// Writes a row the way an older build did — credential and all.
    ///
    /// `addRequest` now strips `Authorization`, so a legacy row cannot be
    /// created through the normal API, and the purge that exists to clean those
    /// rows off real devices would be untestable without this. That purge
    /// guards a cleartext library card number and PIN; shipping it unverified
    /// is not an option, and every other claim on this branch that rested on
    /// reading rather than asserting turned out to be wrong.
    /// `rawHeaderData` overrides `headers`, so a test can plant a blob that is
    /// not a valid archive at all — which is what a five-year-old row written
    /// by a long-dead build may actually be.
    func insertLegacyRowForTesting(libraryID: String,
                                   updateID: String,
                                   url: URL,
                                   headers: [String: String],
                                   rawHeaderData: Data? = nil) {
        serialQueue.sync {
            guard let db = startDatabaseConnection() else { return }
            let headerData = rawHeaderData
                ?? NSKeyedArchiver.archivedData(withRootObject: headers)
            let dateCreated = NSKeyedArchiver.archivedData(withRootObject: Date())
            _ = try? db.run(sqlTable.insert(
                sqlLibraryID <- libraryID,
                sqlUpdateID <- updateID,
                sqlUrl <- url.absoluteString,
                sqlMethod <- HTTPMethodType.POST.rawValue,
                sqlParameters <- Data("{}".utf8),
                sqlHeader <- headerData,
                sqlRetries <- 0,
                sqlDateCreated <- dateCreated))
        }
    }
#endif

    func addRequest(_ libraryID: String,
                    _ updateID: String?,
                    _ requestUrl: URL,
                    _ method: HTTPMethodType,
                    _ parameters: Data?,
                    _ headers: [String: String]?) {
        self.serialQueue.async {

            // Serialize Data
            let urlString = requestUrl.absoluteString
            let methodString = method.rawValue
            let dateCreated = NSKeyedArchiver.archivedData(withRootObject: Date())

            let headerData: Data?
            if let headers = headers {
                // NEVER persist the credential. `simplified.db` is an
                // unencrypted file in Application Support, and callers build
                // their headers from `TPPNetworkExecutor.request(for:)`, whose
                // `useTokenIfAvailable` defaults to TRUE — so `Authorization:
                // Bearer …` is present unless it is removed here. It is
                // re-derived at drain time from whatever credential is current.
                // Matched case-insensitively because HTTP header names are.
                headerData = NSKeyedArchiver.archivedData(
                    withRootObject: NetworkQueue.headersSafeToPersist(headers))
            } else {
                headerData = nil
            }

            guard let db = self.startDatabaseConnection() else {
                // Never drop a queued write in silence. The caller has
                // already been told "queued for retry" and has stopped
                // reporting on that basis, so this is the last place the loss
                // can still be seen.
                self.errorLogger.logError(withCode: .offlineQueueWriteFailed,
                                          summary: "Offline queue write dropped",
                                        metadata: [
                                            "reason": "no database connection",
                                            "libraryID": libraryID,
                                            "url": urlString,
                                            "method": methodString
                                        ])
                return
            }

            // Update (not insert) if uniqueID and libraryID match existing row in table
            let query = self.sqlTable.filter(self.sqlLibraryID == libraryID && self.sqlUpdateID == updateID)
                .filter(self.sqlUpdateID != nil)

            do {
                // Try to update row
                // Reset `retries`. This row is being SUPERSEDED — the
                // body is new even though the key is the same. Without the
                // reset the new write inherits the old one's retry count, and
                // because `retryQueue` deletes `retries > MaxRetriesInQueue`
                // BEFORE it drains, a fresh reading position landing on an
                // exhausted row is deleted having never been sent once. That is
                // silent loss, and the annotation path has already removed the error report
                // for this path — so nothing would have said so.
                let result = try db.run(query.update(self.sqlParameters <- parameters,
                                                     self.sqlHeader <- headerData,
                                                     self.sqlRetries <- 0))
                if result > 0 {
                    Log.debug(#file, "SQLite: Row Updated")
                } else {
                    // Insert new row
                    try db.run(self.sqlTable.insert(self.sqlLibraryID <- libraryID, self.sqlUpdateID <- updateID, self.sqlUrl <- urlString, self.sqlMethod <- methodString, self.sqlParameters <- parameters, self.sqlHeader <- headerData, self.sqlRetries <- 0, self.sqlDateCreated <- dateCreated))
                    Log.debug(#file, "SQLite: Row Added")
                }
            } catch {
                Log.error(#file, "SQLite Error: Could not insert or update row")
                // As above — a local Log.error is invisible in
                // production telemetry, and the caller believes this write is
                // safely pending.
                // `logNetworkError(_:code:…)`, not the bare `logError(_:summary:
                // metadata:)` overload — that one hardcodes `code: .ignore`,
                // which would file this under the raw bridged SQLite code with
                // `error_origin = unknown` instead of 916.
                self.errorLogger.logNetworkError(error,
                                          code: .offlineQueueWriteFailed,
                                          summary: "Offline queue write dropped",
                                          request: nil,
                                          response: nil,
                                        metadata: [
                                            "reason": "insert or update threw",
                                            "libraryID": libraryID,
                                            "url": urlString,
                                            "method": methodString
                                        ])
            }
        }
    }

    func migrate() {
        self.serialQueue.async {
            guard let db = self.startDatabaseConnection() else {
                Log.error(#file, "Failed to start database connection for a retry attempt.")
                return
            }


            let tableCount = Int((try? db.scalar("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = '\(NetworkQueue.TableName)'") as? Int64) ?? 0)
            if tableCount < 1 {
                self.createTable(db: db)
                db.userVersion = NetworkQueue.DBVersion
            } else {
                // Only once the table exists — on a fresh install there is
                // nothing to purge and the attempt would log a failure for a
                // non-error.
                self.purgeAnyPersistedCredentials(db)

                var dbVersion = db.userVersion
                // TODO: Consider optimizing migrations by checking if
                // there's a breaking change between current version and target version
                // If there is, we can probably immediately jump to current version,
                // invoking createTable()
                do {
                    while dbVersion < NetworkQueue.DBVersion { // Iterate
                        switch dbVersion {
                        case 0:
                            try db.run(self.sqlTable.drop(ifExists: true))
                            self.createTable(db: db)
                            dbVersion = NetworkQueue.DBVersion
                            db.userVersion = NetworkQueue.DBVersion
                        default:
                            break
                        }
                        dbVersion += 1
                    }
                } catch {
                    Log.error(#file, "SQLite Error: Could not migrate.")
                }
            }
        }
    }

    // MARK: - Private Functions

    private func createTable(db: Connection) {
        do {
            try db.run(self.sqlTable.create(ifNotExists: true) { t in
                t.column(self.sqlID, primaryKey: true)
                t.column(self.sqlLibraryID)
                t.column(self.sqlUpdateID)
                t.column(self.sqlUrl)
                t.column(self.sqlMethod)
                t.column(self.sqlParameters)
                t.column(self.sqlHeader)
                t.column(self.sqlRetries)
                t.column(self.sqlDateCreated)
            })
        } catch {
            Log.error(#file, "SQLite Error: Could not create table")
        }
    }

    /// Not `private`: the drain is normally kicked by a reachability publisher,
    /// and its behaviour (credential scoping, expiry, retry accounting) is
    /// exactly the part of this type with the least coverage and the most risk.
    /// Tests drive it directly rather than through `perform(Selector(…))`,
    /// which compiles to nothing checkable and breaks silently on a rename.
    @objc func retryQueue() {
        self.serialQueue.async {

            if self.retryRequestCount > 0 {
                Log.debug(#file, "Retry requests are still in progress. Cancelling this attempt.")
                return
            }

            guard let db = self.startDatabaseConnection() else {
                Log.error(#file, "Failed to start database connection for a retry attempt.")
                return
            }

            self.drainRefreshes.removeAll()

            let expiredRows = self.sqlTable.filter(self.sqlRetries > self.MaxRetriesInQueue)
            do {
                try db.run(expiredRows.delete())

                self.retryRequestCount = try db.scalar(self.sqlTable.count)
                Log.debug(#file, "Executing \"retry\" with \(self.retryRequestCount) row(s) in the table.")

                for row in try db.prepare(self.sqlTable) {
                    Log.debug(#file, "Retrying row: \(row[self.sqlID])")
                    self.retry(db, requestRow: row)
                }
            } catch {
                Log.error(#file, "SQLite Error: Failure to prepare table or run deletion")
            }
        }
    }

    /// Sends only the row queued for (library, update ID), so a retry for one
    /// book does not spend the other rows' retries. Skipped while a drain runs.
    func retryRequest(_ libraryID: String, _ updateID: String) {
        self.serialQueue.async {
            if self.retryRequestCount > 0 {
                Log.debug(#file, "Retry requests are still in progress. Cancelling this attempt.")
                return
            }
            guard let db = self.startDatabaseConnection() else {
                Log.error(#file, "Failed to start database connection for a retry attempt.")
                return
            }
            self.drainRefreshes.removeAll()
            let rows = self.sqlTable.filter(self.sqlLibraryID == libraryID
                                            && self.sqlUpdateID == updateID
                                            && self.sqlRetries <= self.MaxRetriesInQueue)
            do {
                let matched = Array(try db.prepare(rows))
                self.retryRequestCount = matched.count
                for row in matched {
                    self.retry(db, requestRow: row)
                }
            } catch {
                Log.error(#file, "SQLite Error: Failure to prepare the row retry")
            }
        }
    }

    /// Drops the row queued for (library, update ID). A newer write for the
    /// same key reached the server, so sending this one would undo it.
    func removeRequest(_ libraryID: String, _ updateID: String) {
        self.serialQueue.async {
            guard let db = self.startDatabaseConnection() else {
                Log.error(#file, "Failed to start database connection to remove a queued row.")
                return
            }
            do {
                try db.run(self.sqlTable.filter(self.sqlLibraryID == libraryID && self.sqlUpdateID == updateID).delete())
            } catch {
                Log.error(#file, "SQLite Error: could not remove the queued row")
            }
        }
    }

    private func retry(_ db: Connection, requestRow: Row) {
        do {
            let ID = Int(requestRow[sqlID])
            let newValue = Int(requestRow[sqlRetries]) + 1
            try db.run(sqlTable.filter(sqlID == ID).update(sqlRetries <- newValue))
        } catch {
            Log.error(#file, "SQLite Error incrementing retry count")
        }

        guard let urlRequest = makeRequest(for: requestRow) else {
            Log.error(#file, "SQLite: Invalid URL in queue row, skipping: \(requestRow[sqlUrl])")
            deleteRow(db, id: requestRow[sqlID])
            retryRequestCount -= 1
            return
        }
        let recoversAuth = !skipsAuthRecovery(requestRow)
        send(db, requestRow: requestRow, urlRequest, mayRefreshToken: recoversAuth, dropsOn401: !recoversAuth)
    }

    private func skipsAuthRecovery(_ requestRow: Row) -> Bool {
        guard let headerData = requestRow[sqlHeader],
              let headers = (try? NSKeyedUnarchiver.unarchivedObject(
                ofClasses: [NSDictionary.self, NSString.self], from: headerData
              )) as? [String: String] else { return false }
        return headers[Self.skipsAuthRecoveryHeader] != nil
    }

    /// Rebuilds the request for a row, attaching the credential current NOW
    /// for the row's library. Called again after a token refresh so the resend
    /// carries the new token.
    private func makeRequest(for requestRow: Row) -> URLRequest? {
        guard let url = URL(string: requestRow[sqlUrl]) else { return nil }
        // A queued request must reach the server; a cached response to an
        // earlier identical GET (an analytics event) would drop it.
        var urlRequest = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        urlRequest.httpMethod = requestRow[sqlMethod]
        urlRequest.httpBody = requestRow[sqlParameters]

        if let headerData = requestRow[sqlHeader],
           let headers = (try? NSKeyedUnarchiver.unarchivedObject(
              ofClasses: [NSDictionary.self, NSString.self], from: headerData
           )) as? [String: String] {
            // Rows written before the User-Agent was stripped still hold one.
            for (headerKey, headerValue) in headers
            where !Self.isUserAgent(headerKey) && headerKey != Self.skipsAuthRecoveryHeader {
                urlRequest.setValue(headerValue, forHTTPHeaderField: headerKey)
            }
        }
        // After the saved headers, so nothing from the row replaces it.
        urlRequest.applyCustomUserAgent(clientIdentity)

        // Attach the credential current for THIS ROW'S LIBRARY.
        // Rows carry no `Authorization` by design — see
        // `authorizationHeaderProvider`. A row can be days old, so the token it
        // was queued with may be expired or belong to a signed-out account;
        // this uses whatever is valid now for that library, or sends none and
        // lets the server refuse (correct for a signed-out patron). Keyed on
        // the row's library, never the selected one — see the provider's doc.
        if let authorization = authorizationHeaderProvider(requestRow[sqlLibraryID]) {
            urlRequest.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        return urlRequest
    }

    /// Completion-handler tasks never reach the session delegate's
    /// `didCompleteWithError`, so the responder's 401 refresh does not run for
    /// them; a 401 is handled here instead.
    private func send(_ db: Connection, requestRow: Row, _ urlRequest: URLRequest,
                      mayRefreshToken: Bool, dropsOn401: Bool = false) {
        let libraryID = requestRow[sqlLibraryID]
        let task = transport.urlSession.dataTask(with: urlRequest) { (_, response, _) in
            self.serialQueue.async {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                if (200...299).contains(code) {
                    Log.info(#file, "Queued Request Upload: Success (\(code))")
                    self.deleteRowIfUnchanged(db, sent: requestRow)
                } else if code == 401, dropsOn401 {
                    // Refreshing could mark the credentials stale, which an
                    // analytics event must never do; the event is dropped.
                    Log.info(#file, "Queued request without auth recovery got 401; dropping it")
                    self.deleteRowIfUnchanged(db, sent: requestRow)
                } else if code == 401, mayRefreshToken, self.tokenRefresher != nil,
                          self.canRefreshToken(libraryID) {
                    self.refreshThenResend(db, requestRow: requestRow)
                    return
                } else {
                    Log.warn(#file, "Queued Request retry failed with status \(code)")
                }
                self.retryRequestCount -= 1
            }
        }
        // Authentication challenges DO reach a completion-handler task's
        // delegate. Without a task delegate the session's responder answers
        // with the selected library's credentials, not this row's.
        task.delegate = RowChallengeResponder(credentials: challengeCredentialsProvider(libraryID),
                                              libraryServiceHosts: challengeHostsProvider(libraryID),
                                              libraryId: libraryID)
        task.resume()
    }

    /// One refresh per library per drain: rows that 401 while it is in flight
    /// wait for it, rows that 401 after it resend with the refreshed token.
    private func refreshThenResend(_ db: Connection, requestRow: Row) {
        let libraryID = requestRow[sqlLibraryID]
        switch drainRefreshes[libraryID] {
        case .inFlight(let id, let waiting):
            drainRefreshes[libraryID] = .inFlight(id: id, waiting: waiting + [requestRow])
        case .succeeded:
            resend(db, requestRow: requestRow)
        case .failed:
            retryRequestCount -= 1
        case .deferred:
            refundRetry(db, requestRow: requestRow)
            retryRequestCount -= 1
        case nil:
            lastRefreshID += 1
            let id = lastRefreshID
            drainRefreshes[libraryID] = .inFlight(id: id, waiting: [requestRow])
            Log.info(#file, "Queued request got 401; refreshing the token for its library")
            // No sign-in sheet: a background drain is not something the patron
            // asked for. A refused refresh still marks the credentials stale.
            tokenRefresher?.refreshTokenAndResume(task: nil,
                                                  accountId: libraryID,
                                                  presentsSignInOnFailure: false) { result in
                let outcome: RefreshOutcome
                switch result {
                case .success:
                    outcome = .succeeded
                case .failure(let error, _):
                    let inProgress = (error as NSError)
                        .userInfo[TPPNetworkExecutor.refreshInProgressKey] as? Bool == true
                    outcome = inProgress ? .inProgressElsewhere : .failed
                }
                self.serialQueue.async {
                    self.finishRefresh(db, libraryID: libraryID, id: id, outcome: outcome)
                }
            }
            serialQueue.asyncAfter(deadline: .now() + refreshTimeout) {
                self.finishRefresh(db, libraryID: libraryID, id: id, outcome: .failed, timedOut: true)
            }
        }
    }

    private func finishRefresh(_ db: Connection,
                               libraryID: String,
                               id: Int,
                               outcome: RefreshOutcome,
                               timedOut: Bool = false) {
        guard case .inFlight(let current, let waiting) = drainRefreshes[libraryID], current == id else { return }
        switch outcome {
        case .succeeded:
            drainRefreshes[libraryID] = .succeeded
            waiting.forEach { resend(db, requestRow: $0) }
        case .inProgressElsewhere:
            Log.info(#file, "Another token refresh was in progress; keeping \(waiting.count) queued request(s) without spending a retry")
            drainRefreshes[libraryID] = .deferred
            waiting.forEach { refundRetry(db, requestRow: $0) }
            retryRequestCount -= waiting.count
        case .failed:
            Log.warn(#file, timedOut
                     ? "Token refresh did not finish in \(refreshTimeout)s; keeping \(waiting.count) queued request(s) for a later drain"
                     : "Token refresh failed; keeping \(waiting.count) queued request(s) for a later drain")
            drainRefreshes[libraryID] = .failed
            retryRequestCount -= waiting.count
        }
    }

    /// Resends from the row as stored NOW. `addRequest` can supersede a row
    /// while its refresh is in flight; resending the snapshot would send the
    /// older body and then delete the newer one.
    private func resend(_ db: Connection, requestRow: Row) {
        guard let stored = storedRow(db, id: requestRow[sqlID]),
              isSameWrite(stored, requestRow),
              let urlRequest = makeRequest(for: stored) else {
            Log.info(#file, "Queued request changed or was removed during the token refresh; leaving it for the next drain")
            retryRequestCount -= 1
            return
        }
        send(db, requestRow: stored, urlRequest, mayRefreshToken: false)
    }

    /// Gives back the retry `retry` charged for this drain.
    private func refundRetry(_ db: Connection, requestRow: Row) {
        let row = sqlTable.filter(sqlID == requestRow[sqlID] && sqlRetries > 0)
        if (try? db.run(row.update(sqlRetries <- sqlRetries - 1))) == nil {
            Log.error(#file, "SQLite Error refunding retry count")
        }
    }

    private func storedRow(_ db: Connection, id: Int) -> Row? {
        try? db.pluck(sqlTable.filter(sqlID == id))
    }

    private func isSameWrite(_ lhs: Row, _ rhs: Row) -> Bool {
        lhs[sqlUrl] == rhs[sqlUrl]
            && lhs[sqlMethod] == rhs[sqlMethod]
            && lhs[sqlParameters] == rhs[sqlParameters]
            && lhs[sqlHeader] == rhs[sqlHeader]
    }

    /// Deletes a delivered row only if it still holds what was sent; a write
    /// that superseded it while the request was in flight stays queued.
    private func deleteRowIfUnchanged(_ db: Connection, sent: Row) {
        guard let stored = storedRow(db, id: sent[sqlID]) else { return }
        if isSameWrite(stored, sent) {
            deleteRow(db, id: sent[sqlID])
        } else {
            Log.info(#file, "Queued request was superseded while in flight; keeping the newer write")
        }
    }

    private func deleteRow(_ db: Connection, id: Int) {
        let rowToDelete = sqlTable.filter(sqlID == id)
        if (try? db.run(rowToDelete.delete())) != nil {
            Log.info(#file, "SQLite: deleted row from queue")
        } else {
            Log.error(#file, "SQLite Error: Could not delete row")
        }
    }

    private func startDatabaseConnection() -> Connection? {
        let db: Connection
        do {
            db = try Connection("\(path)/simplified.db")
        } catch {
            Log.error(#file, "SQLite: Could not start DB connection.")
            return nil
        }
        return db
    }
}

/// Answers an authentication challenge on one queued request with its own
/// library's credentials, and only from that library's hosts. Set as the task's delegate, which URLSession consults
/// before the session delegate; the session's responder would answer with the
/// selected library's credentials.
final class RowChallengeResponder: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let credentials: NYPLBasicAuthCredentialsProvider
    private let libraryServiceHosts: Set<String>
    private let libraryId: String?

    init(credentials: NYPLBasicAuthCredentialsProvider?, libraryServiceHosts: Set<String>, libraryId: String? = nil) {
        self.credentials = credentials ?? NoRowCredentials()
        self.libraryServiceHosts = libraryServiceHosts
        self.libraryId = libraryId
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        BasicChallengeScope.warnIfDeclined(challenge, libraryServiceHosts: libraryServiceHosts, libraryId: libraryId)
        return TPPBasicAuth(credentialsProvider: credentials, libraryServiceHosts: libraryServiceHosts)
            .response(to: challenge)
    }
}

/// A row whose library has no credentials declines a Basic challenge.
private final class NoRowCredentials: NSObject, NYPLBasicAuthCredentialsProvider {
    var username: String? { nil }
    var pin: String? { nil }
}

/// The executor's single-flight token refresh, as the offline queue uses it.
/// `TPPNetworkExecutor.refreshTokenAndResume(task:accountId:presentsSignInOnFailure:completion:)` is
/// the witness; with `task: nil` it refreshes the named account and reports
/// the outcome without re-running any task.
protocol OfflineQueueTokenRefreshing: AnyObject, Sendable {
    func refreshTokenAndResume(task: URLSessionTask?,
                               accountId: String?,
                               presentsSignInOnFailure: Bool,
                               completion: ((_ result: NYPLResult<Data>) -> Void)?)
}

extension TPPNetworkExecutor: OfflineQueueTokenRefreshing {}

extension NetworkQueue {
    /// The production queue. Every per-row lookup is keyed on the row's
    /// library, never the selected one: a row can be drained days after the
    /// patron switched libraries, and the selected library's token or card
    /// would then reach another library's server.
    static func live(executor: TPPNetworkExecutor,
                     reachability: Reachability,
                     accountsManager: TPPLibraryAccountsProvider,
                     databaseDirectory: String = NetworkQueue.defaultDatabaseDirectory) -> NetworkQueue {
        let accounts = AccountsBox(accountsManager)
        return NetworkQueue(
            transport: executor.transport,
            reachability: reachability,
            databaseDirectory: databaseDirectory,
            authorizationHeaderProvider: { libraryID in
                accounts.value.userAccount(for: libraryID)
                    .credentialSnapshot().authToken.map { "Bearer \($0)" }
            },
            tokenRefresher: executor,
            challengeCredentialsProvider: { libraryID in
                accounts.value.userAccount(for: libraryID)
            },
            challengeHostsProvider: { libraryID in
                accounts.value.account(libraryID).map(EgressHostClassifier.libraryServiceHosts(of:)) ?? []
            },
            // Same test as the responder's `canRefreshToken`: only token and
            // OAuth libraries with a stored card and PIN can get a new token.
            canRefreshToken: { libraryID in
                let snapshot = accounts.value.userAccount(for: libraryID).credentialSnapshot()
                guard let auth = snapshot.authDefinition else { return false }
                return (auth.isToken || auth.isOauth)
                    && auth.tokenURL != nil
                    && snapshot.barcode != nil
                    && snapshot.pin != nil
            },
            clientIdentity: executor.clientIdentity
        )
    }
}

/// Carries the accounts provider into the queue's `@Sendable` closures. The
/// provider resolves per-library accounts behind its own locks.
private final class AccountsBox: @unchecked Sendable {
    let value: TPPLibraryAccountsProvider
    init(_ value: TPPLibraryAccountsProvider) { self.value = value }
}

// Package-protocol seam for the circulation-analytics
// offline enqueue. Maps the package HTTPMethod onto the app HTTPMethodType
// (rawValues are identical — "GET" → .GET).
extension NetworkQueue: OfflineRequestEnqueuing {
    func enqueueOfflineRequest(
        libraryID: String,
        updateID: String?,
        url: URL,
        method: HTTPMethod,
        parameters: Data?,
        headers: [String: String]?
    ) {
        // App-side HTTPMethodType has no PATCH case; the package protocol's
        // HTTPMethod does. Assert-loud on any unmapped method so a future
        // caller doesn't get a SILENT downgrade to .GET (today only .GET flows).
        let mappedMethod = HTTPMethodType(rawValue: method.rawValue)
        assert(mappedMethod != nil,
               "OfflineRequestEnqueuing: HTTPMethod.\(method.rawValue) has no HTTPMethodType mapping — would silently degrade to .GET")
        // Rows from this seam (circulation analytics) never recover
        // authorization on replay; see `skipsAuthRecoveryHeader`.
        var marked = headers ?? [:]
        marked[NetworkQueue.skipsAuthRecoveryHeader] = "1"
        addRequest(libraryID, updateID, url, mappedMethod ?? .GET, parameters, marked)
    }
}
