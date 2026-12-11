import MessageUI
import UIKit
import PalaceBookModel
import PalaceUtilities

@MainActor
@objcMembers class ProblemReportEmail: NSObject {
    typealias DisplayStrings = Strings.ProblemReportEmail

    static let sharedInstance = ProblemReportEmail()

    fileprivate weak var lastPresentingViewController: UIViewController?

    private let canSendMail: () -> Bool
    private let copyToPasteboard: (String) -> Void

    @nonobjc init(
        canSendMail: @escaping () -> Bool = { MFMailComposeViewController.canSendMail() },
        copyToPasteboard: @escaping (String) -> Void = { UIPasteboard.general.string = $0 }
    ) {
        self.canSendMail = canSendMail
        self.copyToPasteboard = copyToPasteboard
        super.init()
    }

    override convenience init() {
        self.init(canSendMail: { MFMailComposeViewController.canSendMail() })
    }

    /// Composes a problem report email. The caller snapshots the
    /// account-derived context (see AccountsManager.problemReportContext) so
    /// ErrorHandling does not name AccountsManager/TPPUserAccount. `context`
    /// is not defaulted, so a missed call site does not compile.
    func beginComposing(
        to emailAddress: String,
        presentingViewController: UIViewController,
        book: TPPBook?,
        context: SupportReportContext) {
        beginComposing(
            to: emailAddress,
            presentingViewController: presentingViewController,
            body: generateBody(book: book, context: context))
    }

    func beginComposing(
        to emailAddress: String,
        presentingViewController: UIViewController,
        body: String) {
        guard canSendMail() else {
            presentingViewController.present(
                Self.alertController(for: noMailFallback(to: emailAddress, body: body)),
                animated: true)
            return
        }

        self.lastPresentingViewController = presentingViewController

        let mailComposeViewController = MFMailComposeViewController.init()
        mailComposeViewController.mailComposeDelegate = self
        mailComposeViewController.setSubject(Self.problemReportSubject)
        mailComposeViewController.setToRecipients([emailAddress])
        mailComposeViewController.setMessageBody(body, isHTML: false)
        presentingViewController.present(mailComposeViewController, animated: true)
    }

    /// What the patron sees when no Mail account is set up: the support
    /// address in full, and a way to copy the report and send it from any
    /// email app. Kept free of UIKit presentation so tests can read the text
    /// and run the actions.
    struct NoMailFallback {
        struct Action {
            let title: String
            let style: UIAlertAction.Style
            let run: () -> Void
        }

        let title: String
        let message: String
        let actions: [Action]
    }

    func noMailFallback(to emailAddress: String, body: String) -> NoMailFallback {
        let copyText = Self.copyableReport(to: emailAddress, body: body)
        let copy = copyToPasteboard
        return NoMailFallback(
            title: DisplayStrings.noAccountSetupTitle,
            message: String(format: DisplayStrings.noAccountSetupMessage, emailAddress),
            actions: [
                NoMailFallback.Action(
                    title: DisplayStrings.copyDetails,
                    style: .default,
                    run: { copy(copyText) }),
                NoMailFallback.Action(
                    title: Strings.Generic.ok,
                    style: .cancel,
                    run: {})
            ])
    }

    /// The text "Copy details" puts on the pasteboard: the address and subject
    /// the composer would have filled in, then the same body. Nothing beyond
    /// what the email itself carries.
    static func copyableReport(to emailAddress: String, body: String) -> String {
        let details = body.trimmingCharacters(in: .newlines)
        return "To: \(emailAddress)\nSubject: \(problemReportSubject)\n\n\(details)\n"
    }

    static let problemReportSubject = TPPLocalizationNotNeeded("Problem Report")

    static func alertController(for fallback: NoMailFallback) -> UIAlertController {
        let alertController = UIAlertController(
            title: fallback.title,
            message: fallback.message,
            preferredStyle: .alert)
        for action in fallback.actions {
            let run = action.run
            alertController.addAction(UIAlertAction(title: action.title, style: action.style) { _ in run() })
        }
        return alertController
    }

    /// The value rendered after `Library:` in a problem report. Never empty.
    ///
    /// A value built from the library's display name alone would leave the bare
    /// line `Library:` when the name is nil. The name resolves through the
    /// library registry and is nil until that registry has loaded the selected
    /// account — so a patron reporting a problem before it settles sends a report
    /// with no library on it, while the patron ID (a separate, per-library
    /// lookup) resolves normally.
    ///
    /// Real ticket 18864, app 3.2.3: `Library:` blank, `Patron ID:` populated.
    /// The triage summary read "Sign in prompt - no library?" — the blank implied
    /// a patron with no library configured, and the patron had written that they
    /// were a member of Park Ridge Public Library.
    ///
    /// Three outcomes, deliberately distinguishable by whoever reads the email:
    ///   - a real name    — the common case, passed through verbatim
    ///   - the identifier — the app knows WHICH library but cannot name it;
    ///                      support can resolve a UUID, not a blank
    ///   - "(none selected)" — the app genuinely has no library
    ///
    /// A blank could equally mean the line was lost in mail transit. None of
    /// these can.
    static func libraryFieldValue(name: String?, uuid: String?) -> String {
        if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            return name
        }
        if let uuid = uuid?.trimmingCharacters(in: .whitespacesAndNewlines),
           !uuid.isEmpty {
            return "(name unavailable — \(uuid))"
        }
        return "(none selected)"
    }

    func generateBody(book: TPPBook?, context: SupportReportContext) -> String {
        let nativeHeight = UIScreen.main.nativeBounds.height
        let systemVersion = UIDevice.current.systemVersion
        let idiom: String
        switch UIDevice.current.userInterfaceIdiom {
        case .carPlay:
            idiom = "carPlay"
        case .pad:
            idiom = "pad"
        case .phone:
            idiom = "phone"
        case .tv:
            idiom = "tv"
        case .mac:
            idiom = "mac"
        default:
            idiom = "unspecified"
        // #if swift(>=5.9)
        //    case .vision:
        //      return "vision"
        // #endif
        //    @unknown default:         // for Xcode < 15
        //      idiom = "unspecified"
        }

        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        var body = "\n\n---\nIdiom: \(idiom)\nPlatform: iOS\nOS: \(systemVersion)\nHeight: \(nativeHeight)\nPalace Version: \(appVersion)\nLibrary: \(Self.libraryFieldValue(name: context.libraryName, uuid: context.libraryUUID))"

        if let patronLine = context.patronReferenceLine {
            body += "\n\(patronLine)"
        }

        if let book = book {
            body += "\nTitle: \(book.title)\nID: \(book.identifier)"
        }

        return body
    }
}

extension ProblemReportEmail: @preconcurrency MFMailComposeViewControllerDelegate {
    func mailComposeController(
        _ controller: MFMailComposeViewController,
        didFinishWith result: MFMailComposeResult,
        error: Error?) {
        controller.dismiss(animated: true, completion: nil)

        switch result {
        case .failed:
            if let error = error {
                let alertController = UIAlertController(
                    title: Strings.Generic.error,
                    message: error.localizedDescription,
                    preferredStyle: .alert)
                alertController.addAction(
                    UIAlertAction(
                        title: Strings.Generic.ok,
                        style: .default,
                        handler: nil))
                self.lastPresentingViewController?.present(alertController, animated: true, completion: nil)
            }
        case .sent:
            let alertController = UIAlertController(
                title: DisplayStrings.reportSentTitle,
                message: DisplayStrings.reportSentBody,
                preferredStyle: .alert)
            alertController.addAction(
                UIAlertAction(
                    title: Strings.Generic.ok,
                    style: .default,
                    handler: nil))
            self.lastPresentingViewController?.present(alertController, animated: true, completion: nil)
        case .cancelled: fallthrough
        case .saved:
            break
        @unknown default:
            break
        }
    }
}
