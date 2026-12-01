//
//  LoanTimeRemainingTests.swift
//  PalaceTests
//
//  Loan time remaining counts calendar days in the device's time zone (PP-5631),
//  so a new 21-day loan shows "21 days" and the count drops at local midnight.
//

import XCTest
@testable import Palace
@testable import PalaceBookModel

final class LoanTimeRemainingTests: XCTestCase {

  private var calendar: Calendar!

  override func setUp() {
    super.setUp()
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/New_York")!
    self.calendar = calendar
  }

  override func tearDown() {
    calendar = nil
    super.tearDown()
  }

  /// A local wall-clock time in New York.
  private func local(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
    calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
  }

  private func remaining(due: Date, now: Date) -> LoanTimeRemaining {
    LoanTimeRemaining(dueDate: due, now: now, calendar: calendar)
  }

  // MARK: - Counting rule

  func testNewTwentyOneDayLoan_showsTwentyOneDays() {
    XCTAssertEqual(remaining(due: local(2026, 12, 22, 10), now: local(2026, 12, 1, 10)), .days(21))
  }

  func testNewFourteenDayLoan_showsFourteenDays() {
    XCTAssertEqual(remaining(due: local(2026, 12, 15, 10), now: local(2026, 12, 1, 10, 1)), .days(14))
  }

  /// The count drops at local midnight, not at the time of day of the borrow.
  func testCount_dropsAtLocalMidnight() {
    let due = local(2026, 12, 22, 10)
    XCTAssertEqual(remaining(due: due, now: local(2026, 12, 1, 23, 59)), .days(21))
    XCTAssertEqual(remaining(due: due, now: local(2026, 12, 2, 0, 1)), .days(20))
  }

  func testDayBeforeDueDate_showsOneDay() {
    XCTAssertEqual(remaining(due: local(2026, 12, 22, 10), now: local(2026, 12, 21, 23)), .days(1))
  }

  func testDueDate_beforeDueTime_showsDueToday() {
    XCTAssertEqual(remaining(due: local(2026, 12, 22, 22), now: local(2026, 12, 22, 0, 30)), .dueToday)
  }

  /// At the due time itself the loan is over, as it was before PP-5631.
  func testExactlyAtDueTime_isExpired() {
    XCTAssertEqual(remaining(due: local(2026, 12, 22, 10), now: local(2026, 12, 22, 10)), .expired)
  }

  /// A loan due at local midnight ends as that date starts, so the day before
  /// shows "1 day" and there is no "Due today".
  func testDueAtLocalMidnight_dayBeforeShowsOneDay_thenExpired() {
    let due = local(2026, 12, 22, 0)
    XCTAssertEqual(remaining(due: due, now: local(2026, 12, 21, 23, 59)), .days(1))
    XCTAssertEqual(remaining(due: due, now: due), .expired)
  }

  func testPastDueTime_staysExpired() {
    XCTAssertEqual(remaining(due: local(2026, 12, 22, 10), now: local(2026, 12, 22, 10, 1)), .expired)
    XCTAssertEqual(remaining(due: local(2026, 12, 22, 10), now: local(2026, 12, 25, 9)), .expired)
  }

  /// A due time sent in UTC counts by its local date: 03:00 UTC on Dec 22 is
  /// the evening of Dec 21 in New York.
  func testUTCDueTime_countsByLocalDate() {
    let due = ISO8601DateFormatter().date(from: "2026-12-22T03:00:00Z")!
    XCTAssertEqual(remaining(due: due, now: local(2026, 12, 1, 10)), .days(20))
  }

  /// The 23-hour day at the start of daylight saving time still counts as one day.
  func testLoanAcrossDaylightSavingStart_countsCalendarDays() {
    XCTAssertEqual(remaining(due: local(2026, 3, 22, 10), now: local(2026, 3, 1, 10)), .days(21))
  }

  // MARK: - Book

  func testBook_withLoanDueDate_countsCalendarDays() {
    let book = TPPBookMocker.mockBookWithLimitedAvailability(identifier: "loan-5631", until: local(2026, 12, 22, 10))
    XCTAssertEqual(book.loanTimeRemaining(now: local(2026, 12, 1, 10), calendar: calendar), .days(21))
  }

  func testBook_withoutDueDate_hasNoCountdown() {
    let book = TPPBookMocker.mockBook(distributorType: .EpubZip)
    XCTAssertNil(book.loanTimeRemaining(now: local(2026, 12, 1, 10), calendar: calendar))
  }

  // MARK: - Text on screen

  func testDisplayText() {
    XCTAssertEqual(LoanTimeRemaining.days(21).displayText, "21 days")
    XCTAssertEqual(LoanTimeRemaining.days(1).displayText, "1 day")
    XCTAssertEqual(LoanTimeRemaining.dueToday.displayText, Strings.BookDetailView.dueToday)
    XCTAssertEqual(LoanTimeRemaining.expired.displayText, "0 expired")
  }
}
