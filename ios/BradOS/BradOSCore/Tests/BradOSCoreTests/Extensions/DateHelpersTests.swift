import Testing
import Foundation
@testable import BradOSCore

@Suite("Date+Helpers")
struct DateHelpersTests {

    @Test("daysSince returns 0 for today")
    func daysSinceToday() {
        let today = Date()
        #expect(today.daysSince() == 0)
    }

    @Test("daysSince returns 1 for yesterday")
    func daysSinceYesterday() throws {
        let yesterday = try #require(Calendar.current.date(byAdding: .day, value: -1, to: Date()))
        #expect(yesterday.daysSince() == 1)
    }

    @Test("daysSince returns correct value for past dates")
    func daysSincePast() throws {
        let fiveDaysAgo = try #require(Calendar.current.date(byAdding: .day, value: -5, to: Date()))
        #expect(fiveDaysAgo.daysSince() == 5)
    }

    @Test("daysSince returns negative for future dates")
    func daysSinceFuture() throws {
        let future = try #require(Calendar.current.date(byAdding: .day, value: 2, to: Date()))
        #expect(future.daysSince() < 0)
    }

    @Test("isToday returns true for today")
    func isTodayTrue() {
        #expect(Date().isToday() == true)
    }

    @Test("isToday returns false for yesterday")
    func isTodayFalse() throws {
        let yesterday = try #require(Calendar.current.date(byAdding: .day, value: -1, to: Date()))
        #expect(yesterday.isToday() == false)
    }

    @Test("isYesterday returns true for yesterday")
    func isYesterdayTrue() throws {
        let yesterday = try #require(Calendar.current.date(byAdding: .day, value: -1, to: Date()))
        #expect(yesterday.isYesterday() == true)
    }

    @Test("isYesterday returns false for today")
    func isYesterdayFalseToday() {
        #expect(Date().isYesterday() == false)
    }

    @Test("isYesterday returns false for two days ago")
    func isYesterdayFalseTwoDays() throws {
        let twoDaysAgo = try #require(Calendar.current.date(byAdding: .day, value: -2, to: Date()))
        #expect(twoDaysAgo.isYesterday() == false)
    }

    @Test("Shared dashboard and widget date calculations agree through midnight, Monday, and DST")
    func newYorkMealPlanDateCalculations() throws {
        let (calendar, locale) = try dateHelperNewYorkCalendar()
        let plan = dateHelperWeekdayMealPlan()
        for boundaryCase in dateBoundaryCases() {
            try expectDateBoundary(boundaryCase, plan: plan, calendar: calendar, locale: locale)
        }

        let weekdaySymbolsDate = try fixedDate("2026-03-08T16:00:00Z")
        let weekdayNames = MealPlanDateContext(
            instant: weekdaySymbolsDate,
            calendar: calendar,
            locale: locale
        ).weekdayNames(abbreviated: true)
        #expect(weekdayNames == ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"])
    }
}

private struct DateBoundaryCase {
    let instant: String
    let localDayStart: String
    let weekdayIndex: Int
    let weekdayName: String
    let mealId: String
    let weekStart: String
    let nextDayStart: String

    init(_ instant: String, _ localDayStart: String, _ index: Int, _ name: String, _ mealId: String, _ weekStart: String, _ nextDayStart: String) {
        self.instant = instant
        self.localDayStart = localDayStart
        self.weekdayIndex = index
        self.weekdayName = name
        self.mealId = mealId
        self.weekStart = weekStart
        self.nextDayStart = nextDayStart
    }
}

private func dateBoundaryCases() -> [DateBoundaryCase] {
    [
        DateBoundaryCase("2026-01-15T04:59:59Z", "2026-01-14T05:00:00Z", 2, "Wednesday", "meal-wednesday", "2026-01-12T05:00:00Z", "2026-01-15T05:00:00Z"),
        DateBoundaryCase("2026-01-15T05:00:00Z", "2026-01-15T05:00:00Z", 3, "Thursday", "meal-thursday", "2026-01-12T05:00:00Z", "2026-01-16T05:00:00Z"),
        DateBoundaryCase("2026-03-02T04:59:59Z", "2026-03-01T05:00:00Z", 6, "Sunday", "meal-sunday", "2026-02-23T05:00:00Z", "2026-03-02T05:00:00Z"),
        DateBoundaryCase("2026-03-02T05:00:00Z", "2026-03-02T05:00:00Z", 0, "Monday", "meal-monday", "2026-03-02T05:00:00Z", "2026-03-03T05:00:00Z"),
        DateBoundaryCase("2026-03-08T06:59:59Z", "2026-03-08T05:00:00Z", 6, "Sunday", "meal-sunday", "2026-03-02T05:00:00Z", "2026-03-09T04:00:00Z"),
        DateBoundaryCase("2026-03-08T07:00:00Z", "2026-03-08T05:00:00Z", 6, "Sunday", "meal-sunday", "2026-03-02T05:00:00Z", "2026-03-09T04:00:00Z")
    ]
}

private func expectDateBoundary(
    _ boundaryCase: DateBoundaryCase,
    plan: [MealPlanEntry],
    calendar: Calendar,
    locale: Locale
) throws {
    let instant = try fixedDate(boundaryCase.instant)
    let localDayStart = try fixedDate(boundaryCase.localDayStart)
    let weekStart = try fixedDate(boundaryCase.weekStart)
    let nextDayStart = try fixedDate(boundaryCase.nextDayStart)
    let context = MealPlanDateContext(instant: instant, calendar: calendar, locale: locale)

    #expect(calendar.startOfDay(for: instant) == localDayStart)
    #expect(context.dayIndex == boundaryCase.weekdayIndex)
    #expect(context.weekdayName == boundaryCase.weekdayName)
    #expect(context.mondayWeekStart == weekStart)
    #expect(context.nextStartOfDay == nextDayStart)
    #expect(context.visibleEntries(on: context.dayIndex, from: plan).compactMap(\.mealId) == [boundaryCase.mealId])
}

private func dateHelperNewYorkCalendar() throws -> (Calendar, Locale) {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
    calendar.locale = Locale(identifier: "en_US_POSIX")
    calendar.firstWeekday = 2
    return (calendar, Locale(identifier: "en_US_POSIX"))
}

private func fixedDate(_ value: String) throws -> Date {
    try #require(ISO8601DateFormatter().date(from: value))
}

private func dateHelperWeekdayMealPlan() -> [MealPlanEntry] {
    let weekdayNames = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
    return weekdayNames.enumerated().map { dayIndex, weekday in
        MealPlanEntry(
            dayIndex: dayIndex,
            mealType: .lunch,
            mealId: "meal-\(weekday)",
            mealName: "\(weekday.capitalized) lunch"
        )
    }
}
