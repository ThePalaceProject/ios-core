//
//  MyBooksDownloadCenter+ChallengeAccount.swift
//  Palace
//
//  PP-4969 — which account's credentials answer an authentication challenge on a
//  book download.
//
//  The challenge must be answered with the account the download was started
//  for, not the one current when the challenge arrives; otherwise a library
//  switch mid-download sends one library's card to another library's server
//  (same boundary as F-034 / PP-4020 in `AccountCredentialResolver`). The
//  lookup needs the actor-isolated task→book map, so it relies on the `async`
//  challenge callback (PP-4895).
//

import Foundation
import PalaceBookModel
import PalaceNetwork

extension MyBooksDownloadCenter {

    /// Whether `accountID`'s library needs a signed-in patron, over all of its
    /// auth methods (`AccountDetails.needsAuth`); nil until its details load.
    func libraryNeedsSignIn(_ accountID: String) -> Bool? {
        guard let account = accountsManager.account(accountID),
              case .detailsLoaded(let details) = account.loadState else { return nil }
        return details.needsAuth
    }

    /// Whether `accountID`'s library holds credentials as a download starts;
    /// nil for no library. Taken at start, not at completion: a library's
    /// details can be unloaded by then, and only a change from signed in to
    /// signed out may discard the download.
    func startedWithCredentials(forAccount accountID: String) -> Bool? {
        accountID.isEmpty ? nil : userAccount(forCapturedId: accountID).hasCredentials()
    }

    /// Records a transfer retry's new task under the library the download
    /// started in: the saved record's account carries over to the new record
    /// and is stamped on the new task, rather than whichever library is
    /// current when the retry fires.
    func persistReissuedTransferRecord(task: URLSessionDownloadTask, book: TPPBook, request: URLRequest?) {
        guard let url = task.originalRequest?.url ?? request?.url else { return }
        stateManager.persistReissuedTask(
            bookID: book.identifier,
            taskIdentifier: task.taskIdentifier,
            downloadURL: url,
            stampingAccountOn: task)
    }

    /// The account whose credentials should answer an authentication challenge on
    /// `task` — the account the download was STARTED for, not whichever is
    /// current now.
    ///
    /// Resolved in two hops: `stateManager.taskIdentifierToBook` gives the book,
    /// and that book's durable started-task record gives the `account` written
    /// at download start.
    ///
    /// Correctness rests on bookID keying, not call ordering: records upsert by
    /// bookID, so there is at most one per book and it names the account the
    /// download started under. Re-issued tasks (`RightsManagementDispatcher`,
    /// `BackgroundDownloadHandler.followAcquisitionLink`) carry that account
    /// forward via `persistReissuedTask` (PP-5023), including across a changed
    /// book id; launch reconciliation's adopt seeds from the record itself.
    /// `persistStartedTaskRecord` writes nothing when it can resolve no URL, so
    /// a live task can still be unrecorded.
    ///
    /// Falls back to `userAccount` when either hop misses, so this can only
    /// narrow the set of challenges answered with the wrong credential.
    func challengeAccount(
        for task: URLSessionTask,
        challenge: URLAuthenticationChallenge
    ) async -> TPPUserAccount {
        // Only HTTP basic consumes credentials, so skip the file read for server
        // trust and other methods (every TLS handshake reaches here). Coupled to
        // `TPPBasicAuth.handleChallenge`: if that switch starts consuming
        // credentials for another method, change this guard too.
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodHTTPBasic else {
            return userAccount
        }
        guard let startedAccountID = await startedRecord(for: task)?.account, !startedAccountID.isEmpty else {
            return userAccount
        }
        return userAccount(forCapturedId: startedAccountID)
    }

    /// The started-task record of the book `task` downloads, if both hops hit.
    private func startedRecord(for task: URLSessionTask) async -> PersistedDownloadRecord? {
        guard let book = await stateManager.taskIdentifierToBook.get(task.taskIdentifier) else {
            return nil
        }
        return stateManager.persistedRecords().first { $0.bookID == book.identifier }
    }

    /// The answer to `challenge` on download `task`: the started account's
    /// card, only from that account's own library hosts (PP-5639).
    func challengeResponse(
        to challenge: URLAuthenticationChallenge,
        on task: URLSessionTask
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let account = await challengeAccount(for: task, challenge: challenge)
        var hosts = challengeLibraryHosts(for: account, challenge: challenge)
        // At launch a library's details may not be loaded, leaving no known
        // hosts; the host the download started from (its own feed link) still
        // counts. Only when nothing is known, so a vendor host never does.
        if hosts.isEmpty, challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodHTTPBasic,
           let record = await startedRecord(for: task), record.account == account.libraryUUID,
           let startedHost = record.startedURL?.host?.lowercased() {
            hosts = [startedHost]
        }
        BasicChallengeScope.warnIfDeclined(challenge, libraryServiceHosts: hosts, libraryId: account.libraryUUID)
        return TPPBasicAuth(credentialsProvider: account, libraryServiceHosts: hosts).response(to: challenge)
    }

    /// Reads the library's hosts through the injected accounts manager.
    func libraryServiceHosts(ofLibrary libraryId: String) -> Set<String> {
        if let override = challengeLibraryHostsOverride { return override(libraryId) }
        return accountsManager.account(libraryId).map(EgressHostClassifier.libraryServiceHosts(of:)) ?? []
    }

    /// The hosts allowed to receive `account`'s card in answer to a Basic
    /// challenge: that account's own library. Empty for other methods, which
    /// never read the card, so a TLS handshake does no lookup.
    func challengeLibraryHosts(
        for account: TPPUserAccount,
        challenge: URLAuthenticationChallenge
    ) -> Set<String> {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodHTTPBasic,
              let libraryId = account.libraryUUID, !libraryId.isEmpty else {
            return []
        }
        return libraryServiceHosts(ofLibrary: libraryId)
    }
}
