import Foundation
import Testing
@testable import Brad_OS
import BradOSCore

@Suite("TodayFocusView")
struct TodayFocusViewTests {
    @Test("initial selection, Today marker, and meals use one New York date")
    func focusUsesCapturedNewYorkDate() throws {
        let (calendar, locale) = try focusNewYorkCalendar()
        let plan = focusWeekdayMealPlan()
        for boundaryCase in focusDateBoundaryCases() {
            let instant = try focusFixedDate(boundaryCase.instant)
            let localDayStart = try focusFixedDate(boundaryCase.localDayStart)
            let weekStart = try focusFixedDate(boundaryCase.weekStart)
            let view = TodayFocusView(
                plan: plan,
                changedSlots: [],
                now: instant,
                calendar: calendar,
                locale: locale
            )

            #expect(calendar.startOfDay(for: instant) == localDayStart)
            #expect(view.selectedDayIndex == boundaryCase.weekdayIndex)
            #expect(view.todayDayIndex == boundaryCase.weekdayIndex)
            #expect(view.isToday(boundaryCase.weekdayIndex))
            #expect(!view.isToday((boundaryCase.weekdayIndex + 1) % 7))
            #expect(view.entriesForDay(view.selectedDayIndex).compactMap(\.mealId) == [boundaryCase.mealId])
            #expect(view.dayNames == ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"])
            #expect(view.fullDayNames == ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"])
            #expect(view.fullDayNames[boundaryCase.weekdayIndex] == boundaryCase.weekdayName)
            #expect(MealPlanDateContext(instant: instant, calendar: calendar, locale: locale).mondayWeekStart == weekStart)
        }
    }

    @Test("manual day selection remains separate from the Today marker")
    func manualSelectionDoesNotMoveTodayMarker() throws {
        let (calendar, locale) = try focusNewYorkCalendar()
        let springForwardSunday = try focusFixedDate("2026-03-08T16:00:00Z")
        let view = TodayFocusView(
            plan: focusWeekdayMealPlan(),
            changedSlots: [],
            now: springForwardSunday,
            calendar: calendar,
            locale: locale
        )
        var selection = TodayFocusSelectionState(todayDayIndex: view.todayDayIndex)
        selection.select(dayIndex: 3)

        #expect(selection.selectedDayIndex == 3)
        #expect(view.fullDayNames[selection.selectedDayIndex] == "Thursday")
        #expect(view.fullDayNames[view.todayDayIndex] == "Sunday")
        #expect(view.isToday(6))
        #expect(!view.isToday(selection.selectedDayIndex))

        let refreshed = TodayFocusView(
            plan: focusWeekdayMealPlan(),
            changedSlots: [],
            now: try focusFixedDate("2026-03-09T04:00:00Z"),
            calendar: calendar,
            locale: locale
        )
        #expect(selection.selectedDayIndex == 3)
        #expect(refreshed.isToday(0))
        #expect(!refreshed.isToday(6))
        #expect(!refreshed.isToday(selection.selectedDayIndex))
    }
}

private struct FocusDateBoundaryCase {
    let instant: String
    let localDayStart: String
    let weekdayIndex: Int
    let weekdayName: String
    let mealId: String
    let weekStart: String

    init(_ instant: String, _ dayStart: String, _ index: Int, _ name: String, _ mealId: String, _ weekStart: String) {
        self.instant = instant
        self.localDayStart = dayStart
        self.weekdayIndex = index
        self.weekdayName = name
        self.mealId = mealId
        self.weekStart = weekStart
    }
}

private func focusDateBoundaryCases() -> [FocusDateBoundaryCase] {
    [
        FocusDateBoundaryCase("2026-01-15T04:59:59Z", "2026-01-14T05:00:00Z", 2, "Wednesday", "meal-wednesday", "2026-01-12T05:00:00Z"),
        FocusDateBoundaryCase("2026-01-15T05:00:00Z", "2026-01-15T05:00:00Z", 3, "Thursday", "meal-thursday", "2026-01-12T05:00:00Z"),
        FocusDateBoundaryCase("2026-03-02T04:59:59Z", "2026-03-01T05:00:00Z", 6, "Sunday", "meal-sunday", "2026-02-23T05:00:00Z"),
        FocusDateBoundaryCase("2026-03-02T05:00:00Z", "2026-03-02T05:00:00Z", 0, "Monday", "meal-monday", "2026-03-02T05:00:00Z"),
        FocusDateBoundaryCase("2026-03-08T06:59:59Z", "2026-03-08T05:00:00Z", 6, "Sunday", "meal-sunday", "2026-03-02T05:00:00Z"),
        FocusDateBoundaryCase("2026-03-08T07:00:00Z", "2026-03-08T05:00:00Z", 6, "Sunday", "meal-sunday", "2026-03-02T05:00:00Z")
    ]
}

private func focusNewYorkCalendar() throws -> (Calendar, Locale) {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
    calendar.locale = Locale(identifier: "en_US_POSIX")
    calendar.firstWeekday = 2
    return (calendar, Locale(identifier: "en_US_POSIX"))
}

private func focusFixedDate(_ value: String) throws -> Date {
    try #require(ISO8601DateFormatter().date(from: value))
}

private func focusWeekdayMealPlan() -> [MealPlanEntry] {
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
