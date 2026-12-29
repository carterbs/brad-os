import Foundation
import Testing
@testable import Brad_OS

@Suite("Vacation date formatting")
struct VacationDateFormattingTests {
    @Test("inclusive ranges count calendar days across DST and leap day")
    func inclusiveRangesUseCalendarDays() throws {
        let spring = try #require(
            VacationDateRange(
                startDate: "2026-03-07",
                lastAwayDate: "2026-03-10",
                planningTimeZone: "America/New_York"
            )
        )
        let fall = try #require(
            VacationDateRange(
                startDate: "2026-11-01",
                lastAwayDate: "2026-11-03",
                planningTimeZone: "America/New_York"
            )
        )
        let leap = try #require(
            VacationDateRange(
                startDate: "2024-02-28",
                lastAwayDate: "2024-03-01",
                planningTimeZone: "America/New_York"
            )
        )

        #expect(spring.dayCount == 4)
        #expect(spring.returnDate == "2026-03-11")
        #expect(fall.dayCount == 3)
        #expect(fall.returnDate == "2026-11-04")
        #expect(leap.dayCount == 3)
        #expect(leap.returnDate == "2024-03-02")
    }

    @Test("same-day trips are one day and resume the next civil date")
    func sameDayTrip() throws {
        let range = try #require(
            VacationDateRange(
                startDate: "2027-01-16",
                lastAwayDate: "2027-01-16",
                planningTimeZone: "America/New_York"
            )
        )

        #expect(range.dayCount == 1)
        #expect(range.returnDate == "2027-01-17")
        #expect(range.formattedRange(locale: vacationLocale()) == "Jan 16, 2027")
    }

    @Test("range, return, and progress labels use the planning zone and locale")
    func labelsUsePlanningZoneAndLocale() throws {
        let range = try #require(
            VacationDateRange(
                startDate: "2027-01-16",
                lastAwayDate: "2027-01-24",
                planningTimeZone: "America/New_York"
            )
        )

        #expect(range.formattedRange(locale: vacationLocale()) == "Jan 16–24, 2027")
        #expect(range.formattedReturnDate(locale: vacationLocale()) == "Mon, Jan 25")
        #expect(range.dayProgress(planningDate: "2027-01-20") == "Day 5 of 9")
        #expect(range.dayProgress(planningDate: "2027-01-15") == nil)
        #expect(range.dayProgress(planningDate: "2027-01-25") == nil)
    }

    @Test("invalid civil dates and zones remain unavailable")
    func invalidDatesRemainUnavailable() {
        #expect(
            VacationDateRange(
                startDate: "2027-02-29",
                lastAwayDate: "2027-03-02",
                planningTimeZone: "America/New_York"
            ) == nil
        )
        #expect(
            VacationDateRange(
                startDate: "2027-01-16",
                lastAwayDate: "2027-01-24",
                planningTimeZone: "Not/AZone"
            ) == nil
        )
    }

    @Test("weekday names follow Monday-first meal slots")
    func weekdayNames() {
        let locale = vacationLocale()
        #expect(VacationDateText.weekdayNames(for: [0, 1, 6], locale: locale) == ["Mon", "Tue", "Sun"])
        #expect(VacationDateText.weekdayNames(for: [7], locale: locale).isEmpty)
        #expect(VacationDateText.format("2027-01-18", template: "MMM d", locale: locale) == "Jan 18")
    }
}

private func vacationLocale() -> Locale {
    Locale(identifier: "en_US_POSIX")
}
