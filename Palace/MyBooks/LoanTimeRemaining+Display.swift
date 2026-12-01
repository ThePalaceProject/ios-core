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
            return Strings.BookDetailView.dueToday
        case .expired:
            return "0 expired"
        }
    }
}
