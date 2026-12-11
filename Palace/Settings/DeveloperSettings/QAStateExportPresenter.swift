//
//  QAStateExportPresenter.swift
//  Palace
//
//  Copyright © 2026 The Palace Project. All rights reserved.
//

import PalaceLogging
import PalacePreferences
import UIKit

/// Builds the QA state zip (docs/architecture/qa-state-export.md) off the main
/// actor and offers it in the share sheet. The outcome is announced, because
/// the Testing menu row itself does not change.
@MainActor
enum QAStateExportPresenter {
    static func export(from presenter: UIViewController) {
        // Read on the main actor, where the accounts manager lives.
        let accounts = liveAccounts()
        Task { [weak presenter] in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<URL, any Error> in
                Result {
                    guard var sources = QAStateExportSources.live() else { throw CocoaError(.fileNoSuchFile) }
                    sources.accounts = accounts
                    let archive = try QAStateExport.makeArchive(from: sources)
                    let folder = FileManager.default.temporaryDirectory
                        .appendingPathComponent("qa-state-export", isDirectory: true)
                    return try QAStateExport.writeArchive(archive, to: folder)
                }
            }.value
            guard let presenter else { return }
            switch result {
            case .success(let url):
                let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                if let popover = share.popoverPresentationController {
                    popover.sourceView = presenter.view
                    popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY,
                                                width: 0, height: 0)
                    popover.permittedArrowDirections = []
                }
                presenter.present(share, animated: true) {
                    UIAccessibility.post(notification: .announcement, argument: "QA state export ready to share")
                }
            case .failure(let error):
                Log.error(#file, "QA state export failed: \(error.localizedDescription)")
                UIAccessibility.post(notification: .announcement, argument: "QA state export failed")
                let alert = UIAlertController(title: "Export Failed", message: error.localizedDescription,
                                              preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                presenter.present(alert, animated: true)
            }
        }
    }

    /// The current and added libraries, with a credential-presence check per
    /// library. The added list is read from defaults directly: the
    /// `settingsAccountIdsList` getter writes a default list when none is stored.
    private static func liveAccounts() -> [QAStateExportAccount] {
        let accountsManager = AppContainer.production().accountsManager
        let added = UserDefaults.standard.array(forKey: TPPSettings.settingsLibraryAccountsKey) as? [String] ?? []
        return QAStateExport.accounts(currentID: accountsManager.currentAccountId,
                                      addedIDs: added,
                                      name: { accountsManager.account($0)?.name },
                                      hasCredentials: { TPPUserAccount.sharedAccount(libraryUUID: $0).hasCredentials() })
    }
}
