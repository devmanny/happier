import XCTest
@testable import Happier

/// The time under each message: how long ago while it's recent, "Yesterday at …" for yesterday,
/// else the date with the time.
final class MessageTimeTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Mexico_City")!
        return calendar
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func label(_ date: Date, now: Date) -> String {
        ChatDate.messageLabel(date, now: now, calendar: calendar)
    }

    func testAMessageFromTheLastMinuteIsJustNow() {
        let now = date(2026, 12, 4, 15, 14)
        XCTAssertEqual(label(now.addingTimeInterval(-30), now: now), String(localized: "Just now"))
        // Its device's clock a little ahead of this one.
        XCTAssertEqual(label(now.addingTimeInterval(20), now: now), String(localized: "Just now"))
    }

    func testTodaySaysHowLongAgo() {
        let now = date(2026, 12, 4, 15, 14)
        let minutes = label(date(2026, 12, 4, 15, 2), now: now)
        let hours = label(date(2026, 12, 4, 9, 0), now: now)
        XCTAssertTrue(minutes.contains("12"), minutes)
        XCTAssertTrue(hours.contains("6"), hours)
        XCTAssertNotEqual(minutes, hours)
        XCTAssertFalse(hours.contains("9:00"), hours)
    }

    /// Ten minutes ago is still "10m ago" just after midnight, not "Yesterday at 23:55".
    func testTheLastHourSaysHowLongAgoAcrossMidnight() {
        let now = date(2026, 12, 4, 0, 5)
        let text = label(date(2026, 12, 3, 23, 55), now: now)
        XCTAssertTrue(text.contains("10"), text)
        XCTAssertFalse(text.contains("55"), text)
    }

    func testYesterdaySaysYesterdayWithTheTime() {
        let now = date(2026, 12, 4, 15, 14)
        let then = date(2026, 12, 3, 4, 4)
        let time = then.formatted(Date.FormatStyle(date: .omitted, time: .shortened, calendar: calendar, timeZone: calendar.timeZone))
        XCTAssertEqual(label(then, now: now), String(localized: "Yesterday at \(time)"))
    }

    func testOlderSaysTheDateWithTheTimeAndTheYearOnlyWhenItsAnother() {
        let now = date(2026, 12, 4, 15, 14)
        let thisYear = label(date(2026, 12, 1, 4, 4), now: now)
        let lastYear = label(date(2025, 11, 28, 4, 4), now: now)
        XCTAssertTrue(thisYear.contains("1") && thisYear.contains("04"), thisYear)
        XCTAssertFalse(thisYear.contains("2026"), thisYear)
        XCTAssertTrue(lastYear.contains("2025") && lastYear.contains("28"), lastYear)
    }
}
