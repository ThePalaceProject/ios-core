//
//  LoanTimeRemaining+Display.swift
//  Palace
//

import Foundation
import PalaceBookModel

extension LoanTimeRemaining {
    /// The countdown text. VoiceOver reads the same text.
    var displayText: String {
        switch self {
        case .days(let days):
            return "\(days) \(days == 1 ? "day" : "days")"
        case .dueToday:
            return NSLocalizedString("Due today", comment: "Loan countdown on the day the loan is due")
        case .expired:
            return "0 expired"
        }
    }
}
