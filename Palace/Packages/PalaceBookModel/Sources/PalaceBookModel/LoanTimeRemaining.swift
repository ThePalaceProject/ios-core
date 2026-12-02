//
//  LoanTimeRemaining.swift
//  PalaceBookModel
//
//  Time left on a loan, as shown in My Books and on the book detail sheet.
//

import Foundation

// PUBLIC_INTENT: the app target shows this countdown in My Books and the book detail sheet.
public enum LoanTimeRemaining: Equatable {
    case days(Int)
    case dueToday
    case expired

    // PUBLIC_INTENT: the app target builds the countdown from a due date.
    public init(dueDate: Date, now: Date = Date(), calendar: Calendar = .current) {
        guard dueDate > now else {
            self = .expired
            return
        }
        // Calendar days between the two local dates (PP-5631): whole 24-hour
        // periods would show a new 21-day loan as "20 days".
        let days = calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: dueDate)
        ).day ?? 0
        self = days > 0 ? .days(days) : .dueToday
    }
}

// PUBLIC_INTENT: the app target reads the loan countdown from a book.
public extension TPPBook {
    /// Nil when the loan has no due date.
    func loanTimeRemaining(now: Date = Date(), calendar: Calendar = .current) -> LoanTimeRemaining? {
        getExpirationDate().map { LoanTimeRemaining(dueDate: $0, now: now, calendar: calendar) }
    }
}
