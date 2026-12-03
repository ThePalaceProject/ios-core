//
//  MockBackgroundDownloadDelegate.swift
//  PalaceTests
//
//  Shared mock for BackgroundDownloadHandlerDelegate.
//  Extracted from BackgroundDownloadHandlerTests for reuse across test files.
//
//  Copyright (c) 2026 The Palace Project. All rights reserved.
//

import Foundation
import PalaceCatalog
@testable import Palace
import PalaceBookModel
import PalaceBookRegistry

final class MockBackgroundDownloadDelegate: BackgroundDownloadHandlerDelegate {
    let stateManager: DownloadStateManager
    let progressReporter: DownloadProgressReporter
    let bookRegistry: TPPBookRegistryProvider
    let userAccount: TPPUserAccount
    let tokenInterceptor: TokenRefreshInterceptor

    var handleDownloadCompletionCalls: [(session: URLSession, task: URLSessionDownloadTask, location: URL)] = []
    var handleTaskCompletionErrorCalls: [(task: URLSessionTask, error: Error?)] = []
    var schedulePendingStartsCalled = false
    var failDownloadCalls: [(book: TPPBook, message: String?)] = []
    var alertForProblemCalls: [(problemDoc: TPPProblemDocument?, error: Error?, book: TPPBook)] = []
    var logBookDownloadFailureCalls: [(book: TPPBook, reason: String)] = []
    var fulfillLCPCalls: [(fileUrl: URL, book: TPPBook)] = []
    var fileUrls: [String: URL] = [:]

    /// PP-4978: accounts this spy will return from `userAccount(forCapturedId:)`.
    /// Unset ids fall back to `userAccount`, mirroring the production resolver's
    /// no-record behaviour.
    var accountsForCapturedId: [String: TPPUserAccount] = [:]

    init(
        bookRegistry: TPPBookRegistryProvider = TPPBookRegistryMock(),
        userAccount: TPPUserAccount = TPPUserAccountMock(),
        /// Injectable so a suite can point the durable started-task store at a
        /// per-test file instead of the process-wide default.
        stateManager: DownloadStateManager = DownloadStateManager()
    ) {
        self.stateManager = stateManager
        self.bookRegistry = bookRegistry
        self.userAccount = userAccount
        self.tokenInterceptor = TokenRefreshInterceptor()
        self.progressReporter = DownloadProgressReporter(
            accessibilityAnnouncements: TPPAccessibilityAnnouncementCenter(
                postHandler: { _, _ in },
                isVoiceOverRunning: { false }
            )
        )
    }

    func userAccount(forCapturedId capturedAccountId: String) -> TPPUserAccount {
        accountsForCapturedId[capturedAccountId] ?? userAccount
    }

    func handleDownloadCompletion(session: URLSession, task: URLSessionDownloadTask, location: URL) async {
        handleDownloadCompletionCalls.append((session: session, task: task, location: location))
    }

    func handleTaskCompletionError(task: URLSessionTask, error: Error?) async {
        handleTaskCompletionErrorCalls.append((task: task, error: error))
    }

    func schedulePendingStartsIfPossible() {
        schedulePendingStartsCalled = true
    }

    func failDownloadWithAlert(for book: TPPBook, withMessage message: String?) {
        failDownloadCalls.append((book: book, message: message))
    }

    func alertForProblemDocument(_ problemDoc: TPPProblemDocument?, error: Error?, book: TPPBook) {
        alertForProblemCalls.append((problemDoc: problemDoc, error: error, book: book))
    }

    func logBookDownloadFailure(_ book: TPPBook, reason: String, downloadTask: URLSessionTask, metadata: [String: Any]?) {
        logBookDownloadFailureCalls.append((book: book, reason: reason))
    }

    func fileUrl(for identifier: String) -> URL? {
        return fileUrls[identifier]
    }

    /// Whether each library needs a signed-in patron; unset libraries answer
    /// nil, as a library whose details are not loaded does.
    var librariesNeedingSignIn: [String: Bool] = [:]

    func libraryNeedsSignIn(_ accountID: String) -> Bool? {
        librariesNeedingSignIn[accountID]
    }

    /// Files under a named library, keyed by `"<account>/<book id>"`.
    var fileUrlsByAccount: [String: URL] = [:]

    func fileUrl(for book: TPPBook, account: String?) -> URL? {
        fileUrlsByAccount["\(account ?? "")/\(book.identifier)"]
    }

    func fulfillLCPLicense(fileUrl: URL, forBook book: TPPBook, downloadTask: URLSessionDownloadTask) {
        fulfillLCPCalls.append((fileUrl: fileUrl, book: book))
    }
}
