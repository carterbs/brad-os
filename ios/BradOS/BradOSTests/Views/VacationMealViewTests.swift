import Foundation
import Testing
@testable import Brad_OS
import BradOSCore

@Suite("Vacation meal views")
struct VacationMealViewTests {
    @Test("away day markers apply only to a verified current week")
    func awayMarkersRequireVerifiedWeek() throws {
        let calendar = try newYorkCalendar()
        let now = try fixedDate("2026-01-14T15:00:00Z")
        let current = TodayFocusView(
            plan: [],
            changedSlots: [],
            planWeekStartDate: "2026-01-12",
            isCurrentWeekVerified: true,
            awayDayIndices: [2, 3],
            now: now,
            calendar: calendar,
            locale: Locale(identifier: "en_US_POSIX")
        )
        let legacy = TodayFocusView(
            plan: [],
            changedSlots: [],
            planWeekStartDate: nil,
            isCurrentWeekVerified: false,
            awayDayIndices: [2, 3],
            now: now,
            calendar: calendar,
            locale: Locale(identifier: "en_US_POSIX")
        )

        #expect(current.isToday(2))
        #expect(current.isAway(2))
        #expect(!current.isAway(0))
        #expect(!legacy.isToday(2))
        #expect(!legacy.isAway(2))
        #expect(legacy.selectedDayIndex == 0)
    }

    @Test("a different saved week never receives this week's away mask")
    func differentWeekDoesNotReceiveMask() throws {
        let calendar = try newYorkCalendar()
        let now = try fixedDate("2026-01-14T15:00:00Z")
        let view = TodayFocusView(
            plan: [],
            changedSlots: [],
            planWeekStartDate: "2026-01-05",
            isCurrentWeekVerified: true,
            awayDayIndices: [2, 3],
            now: now,
            calendar: calendar,
            locale: Locale(identifier: "en_US_POSIX")
        )

        #expect(!view.isToday(2))
        #expect(!view.isAway(2))
    }
}

private func newYorkCalendar() throws -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
    calendar.locale = Locale(identifier: "en_US_POSIX")
    calendar.firstWeekday = 2
    return calendar
}

private func fixedDate(_ value: String) throws -> Date {
    try #require(ISO8601DateFormatter().date(from: value))
}
