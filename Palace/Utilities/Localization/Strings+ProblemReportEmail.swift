//
//  Strings+ProblemReportEmail.swift
//
//  Extracted from Strings.swift, which sits under a frozen size cap.
//

import Foundation

extension Strings {
    struct ProblemReportEmail {
        static let supportEmail = "logs@thepalaceproject.org"
        static let noAccountSetupTitle = NSLocalizedString("No email account is set for this device.", comment: "Alert title")
        static let noAccountSetupMessage = NSLocalizedString(
            "To report an issue, send an email to %@. Tap Copy details to copy the address and the report details, then paste them into any email app.",
            comment: "Alert message when no Mail account is set up. %@ is the support email address. 'Copy details' is the name of the button in the same alert.")
        static let copyDetails = NSLocalizedString("Copy details", comment: "Button that copies the support address and report details when no Mail account is set up.")
        static let reportSentTitle = NSLocalizedString("Thank You", comment: "Alert title")
        static let reportSentBody = NSLocalizedString("Your report will be reviewed as soon as possible.", comment: "Alert message")
    }
}
