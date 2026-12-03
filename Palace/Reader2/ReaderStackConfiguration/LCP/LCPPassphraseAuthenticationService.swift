import PalaceBookRegistry
#if LCP

import Foundation
import PalacePreferences
import PalaceLogging
// `@preconcurrency`: ReadiumLCP's license types are not Sendable-audited upstream.
@preconcurrency import ReadiumLCP
import PalaceCatalog

/**
 For Passphrase in License Document, see https://readium.org/lcp-specs/releases/lcp/latest#41-introduction
 */
// `@unchecked Sendable`: all stored state is immutable `let`s; `final` keeps
// that invariant.
final class LCPPassphraseAuthenticationService: LCPAuthenticating, @unchecked Sendable {

    private let bookRegistry: TPPBookRegistryProvider
    private let accountsManager: AccountsManager
    private let networkExecutor: TPPNetworkExecutor
    private let settings: TPPSettings
    private let readinessTimeout: TimeInterval
    private let presentAlert: @MainActor (UIAlertController, @escaping () -> Void) -> Void

    init(
        bookRegistry: TPPBookRegistryProvider = AppContainer.production().bookRegistry,
        accountsManager: AccountsManager = AppContainer.production().accountsManager,
        networkExecutor: TPPNetworkExecutor = AppContainer.production().networkExecutor,
        settings: TPPSettings = AppContainer.production().settings,
        readinessTimeout: TimeInterval = Account.defaultReadinessTimeout,
        presentAlert: @escaping @MainActor (UIAlertController, @escaping () -> Void) -> Void = { alert, completion in
            TPPAlertUtils.presentFromViewControllerOrNil(alertController: alert, viewController: nil, animated: true, completion: completion)
        }
    ) {
        self.bookRegistry = bookRegistry
        self.accountsManager = accountsManager
        self.networkExecutor = networkExecutor
        self.settings = settings
        self.readinessTimeout = readinessTimeout
        self.presentAlert = presentAlert
    }

    /// The current library's loans URL, read after the account is ready, so an
    /// LCP open during cold launch does not fail only because the auth document
    /// is still loading. Nothing upstream bounds this wait (the reader opens the
    /// publication from a plain `Task`), so it is bounded here. On failure or
    /// timeout this returns nil, and the open ends with the reader's
    /// open-failure alert instead of loading forever.
    func loansURLForPassphrase() async -> URL? {
        guard let currentAccount = accountsManager.currentAccount else {
            return nil
        }
        do {
            return try await currentAccount.awaitReady(timeout: readinessTimeout).loansUrl
        } catch {
            Log.warn(#file, "LCP passphrase: account not ready (\(error)); the open fails and can be retried")
            return nil
        }
    }

    private func retrievePassphraseFromLoan(for license: LCPAuthenticatedLicense, reason: LCPAuthenticationReason, allowUserInteraction: Bool) async -> String? {
        let licenseId = license.document.id
        let registry = bookRegistry

        guard let loansUrl = await loansURLForPassphrase() else {
            return nil
        }

        let logError = makeLogger(code: .lcpPassphraseRetrievalFail, urlKey: "loansUrl", urlValue: loansUrl)
        guard let book = registry.myBooks.first(where: { registry.fulfillmentId(forIdentifier: $0.identifier) == licenseId }) else {
            logError("LCP passphrase retrieval error: no book with fulfillment id found", "licenseId", licenseId)
            return nil
        }

        do {
            let (data, _) = try await networkExecutor.GET(loansUrl, useTokenIfAvailable: true)

            guard let xml = TPPXML.xml(withData: data),
                  case let entries = xml.childrenWithName("entry"), !entries.isEmpty else {
                logError("LCP passphrase retrieval error: loans XML parsing failed", "responseBody", String(data: data, encoding: .utf8) ?? "N/A")
                return nil
            }

            for entry in entries {
                if let entryId = entry.firstChild(withName: "id")?.value, entryId == book.identifier {

                    // Iterate through all 'link' elements in the entry
                    let links = entry.childrenWithName("link")
                    if links.isEmpty {
                        continue
                    }

                    for link in links {

                        // Iterate through all children of the link to find 'hashed_passphrase'
                        if let children = link.children as? [TPPXML], !children.isEmpty {
                            for child in children {

                                if child.name == "hashed_passphrase", !child.value.isEmpty {
                                    return child.value
                                }
                            }
                        }
                    }
                }
            }

            logError("LCP passphrase retrieval error: passphrase not found for \(book.identifier)", "responseBody", String(data: data, encoding: .utf8) ?? "N/A")
        } catch {
            logError("LCP passphrase retrieval error", NSUnderlyingErrorKey, error)
        }

        return nil
    }

    /// Retrieves LCP passphrase from hint URL in the license (async version)
    private func retrievePassphraseFromHint(for license: LCPAuthenticatedLicense, reason: LCPAuthenticationReason, allowUserInteraction: Bool, sender: Any?) async -> String? {
        guard let hintLink = license.hintLink,
              let hintURL = URL(string: hintLink.href) else {
            return nil
        }

        let logError = makeLogger(code: .lcpPassphraseAuthorizationFail, urlKey: "hintUrl", urlValue: hintURL)
        do {
            let (data, _) = try await networkExecutor.GET(hintURL)
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let passphrase = json["passphrase"] as? String {
                return passphrase
            } else {
                logError("LCP Passphrase JSON Parse Error", "responseBody", String(data: data, encoding: .utf8) ?? "N/A")
            }
        } catch {
            logError("Unable to retrieve LCP passphrase", NSUnderlyingErrorKey, error)
        }
        return nil
    }

    /// Requests the passphrase from the user manually (async version)
    func retrievePassphrase(for license: ReadiumLCP.LCPAuthenticatedLicense, reason: ReadiumLCP.LCPAuthenticationReason, allowUserInteraction: Bool, sender: Any?) async -> String? {

        if settings.enterLCPPassphraseManually {
            return await askForPassphrase(hint: license.hint)
        } else {
            return await retrievePassphraseFromLoan(for: license, reason: reason, allowUserInteraction: allowUserInteraction)
        }
    }

    /// Asks the patron for the passphrase. Returns nil on Cancel, and also
    /// when the alert could not be shown (no presenter, or the presenter
    /// stayed busy): the presenting helper then calls its completion without
    /// showing the alert, and no button can ever end the wait.
    func askForPassphrase(hint: String?) async -> String? {
        let presentAlert = self.presentAlert
        return await withCheckedContinuation { continuation in
            let resume = PassphraseResume(continuation)
            // The continuation body runs on the cooperative pool, not main, so
            // hop explicitly to build and present the alert.
            DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        var passphraseField: UITextField?
                        let ac = UIAlertController(title: "Enter LCP Passphrase", message: hint, preferredStyle: .alert)

                        let doneAction = UIAlertAction(title: "Done", style: .default) { _ in
                            resume.resume(returning: passphraseField?.text)
                        }

                        let cancelAction = UIAlertAction(title: "Cancel", style: .cancel) { _ in
                            resume.resume(returning: nil)
                        }

                        ac.addAction(doneAction)
                        ac.addAction(cancelAction)

                        ac.addTextField { textField in
                            textField.placeholder = "Passphrase"
                            textField.autocapitalizationType = .none
                            textField.autocorrectionType = .no
                            textField.spellCheckingType = .no
                            textField.keyboardType = .default
                            textField.returnKeyType = .done
                            textField.isSecureTextEntry = true
                            passphraseField = textField
                        }

                        presentAlert(ac) {
                            // Runs after a successful presentation and also when
                            // the alert was not shown at all.
                            if ac.presentingViewController == nil {
                                Log.warn(#file, "LCP passphrase alert could not be shown; the open fails and can be retried")
                                resume.resume(returning: nil)
                            }
                        }
                    }
                }
            }
    }

    /// Creates a logger function
    private func makeLogger(code: TPPErrorCode, urlKey: String, urlValue: URL) -> (_ summary: String, _ errorKey: String, _ errorValue: Any) -> Void {
        func logError(summary: String, errorKey: String, errorValue: Any) {
            TPPErrorLogger.logError(
                withCode: code,
                summary: summary,
                metadata: [
                    urlKey: urlValue,
                    errorKey: errorValue
                ]
            )
        }
        return logError
    }
}

/// Resumes the passphrase continuation exactly once: from Done, Cancel, or the
/// "alert was not shown" path, whichever comes first.
private final class PassphraseResume: @unchecked Sendable {
    // `continuation` is taken under `lock`, so it resumes at most once.
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String?, Never>?

    init(_ continuation: CheckedContinuation<String?, Never>) {
        self.continuation = continuation
    }

    func resume(returning value: String?) {
        let pending = lock.withLock { () -> CheckedContinuation<String?, Never>? in
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(returning: value)
    }
}

#endif
