import Foundation
import Testing
@testable import BradOSCore

@Suite("Health time ranges")
struct HealthExplorerRangeTests {
    @Test("one week includes today and six prior reporting dates across spring DST")
    func oneWeekSpringForward() {
        let window = healthWindow(.oneWeek, endingOn: "2026-03-08")

        #expect(window.current.startDay == "2026-03-02")
        #expect(window.current.endDay == "2026-03-08")
        #expect(window.current.dayCount == 7)
        #expect(window.current.endExclusive.timeIntervalSince(window.current.start) == 167 * 3600)
        #expect(window.previous.startDay == "2026-02-23")
        #expect(window.previous.endDay == "2026-03-01")
        #expect(window.previous.dayCount == 7)
    }

    @Test("one week uses 25-hour fall-back day arithmetic")
    func oneWeekFallBack() {
        let window = healthWindow(.oneWeek, endingOn: "2026-11-01")

        #expect(window.current.startDay == "2026-10-26")
        #expect(window.current.endDay == "2026-11-01")
        #expect(window.current.dayCount == 7)
        #expect(window.current.endExclusive.timeIntervalSince(window.current.start) == 169 * 3600)
    }

    @Test("one calendar month handles month ends and equal preceding lengths")
    func oneMonthMonthEnd() {
        let window = healthWindow(.oneMonth, endingOn: "2026-03-31")

        #expect(window.current.startDay == "2026-03-01")
        #expect(window.current.endDay == "2026-03-31")
        #expect(window.current.dayCount == 31)
        #expect(window.previous.startDay == "2026-01-29")
        #expect(window.previous.endDay == "2026-02-28")
        #expect(window.previous.dayCount == 31)
        #expect(window.previous.endExclusive == window.current.start)
    }

    @Test("leap day is included in one-month and one-year windows")
    func leapDayBoundaries() {
        let month = healthWindow(.oneMonth, endingOn: "2028-02-29")
        #expect(month.current.startDay == "2028-02-01")
        #expect(month.current.endDay == "2028-02-29")
        #expect(month.current.dayCount == 29)

        let year = healthWindow(.oneYear, endingOn: "2028-02-29")
        #expect(year.current.startDay == "2027-03-01")
        #expect(year.current.endDay == "2028-02-29")
        #expect(year.current.dayCount == 366)
        #expect(year.previous.startDay == "2026-02-28")
        #expect(year.previous.dayCount == 366)
    }

    @Test("three and six month windows use calendar arithmetic and equal prior periods")
    func multiMonthWindows() {
        let quarter = healthWindow(.threeMonths, endingOn: "2026-05-31")
        #expect(quarter.current.startDay == "2026-03-01")
        #expect(quarter.current.endDay == "2026-05-31")
        #expect(quarter.current.dayCount == 92)
        #expect(quarter.previous.dayCount == 92)

        let half = healthWindow(.sixMonths, endingOn: "2026-12-29")
        #expect(half.current.startDay == "2026-06-30")
        #expect(half.current.endDay == "2026-12-29")
        #expect(half.current.dayCount == 183)
        #expect(half.previous.dayCount == 183)
    }

    @Test("one calendar year ends on the reporting date and displays inclusive dates")
    func oneYearAndDisplay() {
        let window = healthWindow(.oneYear, endingOn: "2026-12-29")

        #expect(window.current.startDay == "2025-12-30")
        #expect(window.current.endDay == "2026-12-29")
        #expect(window.current.dayCount == 365)
        #expect(window.displayLabel(locale: Locale(identifier: "en_US_POSIX")) == "Dec 30, 2025 – Dec 29, 2026")

        let week = healthWindow(.oneWeek, endingOn: "2026-12-29")
        #expect(week.displayLabel(locale: Locale(identifier: "en_US_POSIX")) == "Dec 23 – Dec 29, 2026")
    }

    @Test("bounds are half-open internally and inclusive by day string")
    func halfOpenBounds() {
        let window = healthWindow(.oneWeek, endingOn: "2026-12-29")

        #expect(window.current.contains(window.current.start))
        #expect(window.current.contains(window.current.endExclusive.addingTimeInterval(-0.001)))
        #expect(!window.current.contains(window.current.endExclusive))
        #expect(window.current.contains(day: "2026-12-23"))
        #expect(window.current.contains(day: "2026-12-29"))
        #expect(!window.current.contains(day: "2026-12-30"))
    }
}
