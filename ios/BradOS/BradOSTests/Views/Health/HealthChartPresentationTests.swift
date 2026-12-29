import Foundation
import Testing
import BradOSCore
@testable import Brad_OS

@Suite("Health chart presentation")
struct HealthChartPresentationTests {
    private let newYork = TimeZone(identifier: "America/New_York") ?? .gmt

    @Test("line segments break across missing days but keep known zeroes")
    func lineSegmentsBreakOnMissingDays() throws {
        let calendar = HealthHistoryDates.calendar(timeZone: newYork)
        let start = try #require(HealthHistoryDates.parseDay("2026-03-07", timeZone: newYork))
        let points = [
            point("a", date: start, value: 42),
            point("b", date: calendar.date(byAdding: .day, value: 1, to: start) ?? start, value: 0),
            gap("c", date: calendar.date(byAdding: .day, value: 2, to: start) ?? start),
            point("d", date: calendar.date(byAdding: .day, value: 3, to: start) ?? start, value: 51),
            point("e", date: calendar.date(byAdding: .day, value: 5, to: start) ?? start, value: 49),
        ]

        let segments = HealthChartPlotSeries.segments(
            from: points,
            bucket: .day,
            timeZone: newYork
        )

        #expect(segments.count == 3)
        #expect(segments[0].points.map(\.id) == ["a", "b"])
        #expect(segments[0].points[1].value == 0)
        #expect(segments[1].points.map(\.id) == ["d"])
        #expect(segments[2].points.map(\.id) == ["e"])
    }

    @Test("daily continuity follows calendar dates across daylight saving time")
    func dailyContinuityUsesCalendarDays() throws {
        let calendar = HealthHistoryDates.calendar(timeZone: newYork)
        let first = try #require(HealthHistoryDates.parseDay("2026-11-01", timeZone: newYork))
        let second = calendar.date(byAdding: .day, value: 1, to: first) ?? first
        #expect(second.timeIntervalSince(first) == 25 * 60 * 60)

        let segments = HealthChartPlotSeries.segments(
            from: [point("a", date: first, value: 36), point("b", date: second, value: 38)],
            bucket: .day,
            timeZone: newYork
        )

        #expect(segments.count == 1)
        #expect(segments[0].points.map(\.id) == ["a", "b"])
    }

    @Test("weekly and monthly segments require adjacent buckets")
    func weeklyAndMonthlySegments() throws {
        #expect(HealthChartPlotSeries.calendar(for: .week, timeZone: newYork).firstWeekday == 2)
        let weekOne = try #require(HealthHistoryDates.parseDay("2026-01-05", timeZone: newYork))
        let weekTwo = try #require(HealthHistoryDates.parseDay("2026-01-12", timeZone: newYork))
        let weekFour = try #require(HealthHistoryDates.parseDay("2026-01-26", timeZone: newYork))
        let weekly = HealthChartPlotSeries.segments(
            from: [
                point("w1", date: weekOne, value: 7),
                point("w2", date: weekTwo, value: 7.5),
                point("w4", date: weekFour, value: 8),
            ],
            bucket: .week,
            timeZone: newYork
        )
        #expect(weekly.map { $0.points.map(\.id) } == [["w1", "w2"], ["w4"]])

        let january = try #require(HealthHistoryDates.parseDay("2026-01-01", timeZone: newYork))
        let february = try #require(HealthHistoryDates.parseDay("2026-02-01", timeZone: newYork))
        let april = try #require(HealthHistoryDates.parseDay("2026-04-01", timeZone: newYork))
        let monthly = HealthChartPlotSeries.segments(
            from: [
                point("jan", date: january, value: 80),
                point("feb", date: february, value: 79),
                point("apr", date: april, value: 77),
            ],
            bucket: .month,
            timeZone: newYork
        )
        #expect(monthly.map { $0.points.map(\.id) } == [["jan", "feb"], ["apr"]])
    }

    @Test("an explicit disconnect breaks an otherwise contiguous line")
    func explicitDisconnectBreaksLine() throws {
        let first = try #require(HealthHistoryDates.parseDay("2026-02-01", timeZone: newYork))
        let second = HealthHistoryDates.calendar(timeZone: newYork)
            .date(byAdding: .day, value: 1, to: first) ?? first
        let disconnected = HealthChartPlotPoint(
            id: "b",
            date: second,
            value: 2,
            connectsToPrevious: false
        )

        let segments = HealthChartPlotSeries.segments(
            from: [point("a", date: first, value: 1), disconnected],
            bucket: .day,
            timeZone: newYork
        )

        #expect(segments.map { $0.points.map(\.id) } == [["a"], ["b"]])
    }

    @Test("reading-granularity points connect only when the data marks continuity")
    func readingGranularityHonorsExplicitContinuity() throws {
        let first = try #require(HealthHistoryDates.parseDay("2026-02-01", timeZone: newYork))
        let later = try #require(HealthHistoryDates.parseDay("2026-02-10", timeZone: newYork))
        let connected = HealthChartPlotPoint(id: "b", date: later, value: 8, connectsToPrevious: true)
        let segments = HealthChartPlotSeries.segments(
            from: [point("a", date: first, value: 7), connected],
            bucket: .reading,
            timeZone: newYork
        )
        #expect(segments.count == 1)
        #expect(segments[0].points.map(\.id) == ["a", "b"])
    }

    @Test("nearest selection ignores gaps and breaks ties toward the earlier reading")
    func nearestSelection() throws {
        let first = try #require(HealthHistoryDates.parseDay("2026-02-01", timeZone: newYork))
        let middle = try #require(HealthHistoryDates.parseDay("2026-02-02", timeZone: newYork))
        let last = try #require(HealthHistoryDates.parseDay("2026-02-03", timeZone: newYork))
        let points = [
            point("first", date: first, value: 1),
            gap("gap", date: middle),
            point("last", date: last, value: 3),
        ]

        let target = middle
        let selected = HealthChartPlotSeries.nearestObserved(to: target, among: points)

        #expect(selected?.id == "first")
        #expect(HealthChartPlotSeries.observedPoints(from: points).map(\.id) == ["first", "last"])
    }

    @Test("bucket selection prefers the interval containing the tapped date")
    func bucketSelectionUsesInterval() throws {
        let novemberStart = try #require(HealthHistoryDates.parseDay("2026-11-01", timeZone: newYork))
        let decemberStart = try #require(HealthHistoryDates.parseDay("2026-12-01", timeZone: newYork))
        let januaryStart = try #require(HealthHistoryDates.parseDay("2027-01-01", timeZone: newYork))
        let target = try #require(HealthHistoryDates.parseDay("2026-11-29", timeZone: newYork))
        let november = HealthChartPlotPoint(
            id: "november",
            date: novemberStart,
            value: 7,
            endDate: decemberStart
        )
        let december = HealthChartPlotPoint(
            id: "december",
            date: decemberStart,
            value: 8,
            endDate: januaryStart
        )

        #expect(HealthChartPlotSeries.nearestObserved(
            to: target,
            among: [november, december]
        )?.id == "november")
    }

    @Test("accessibility stepping moves through observed readings chronologically")
    func accessibilityStepping() throws {
        let first = try #require(HealthHistoryDates.parseDay("2026-02-01", timeZone: newYork))
        let second = try #require(HealthHistoryDates.parseDay("2026-02-02", timeZone: newYork))
        let third = try #require(HealthHistoryDates.parseDay("2026-02-03", timeZone: newYork))
        let points = [point("c", date: third, value: 3), point("a", date: first, value: 1), point("b", date: second, value: 2)]

        #expect(HealthChartPlotSeries.adjacent(to: nil, offset: 1, among: points)?.id == "a")
        #expect(HealthChartPlotSeries.adjacent(to: "a", offset: 1, among: points)?.id == "b")
        #expect(HealthChartPlotSeries.adjacent(to: "b", offset: -1, among: points)?.id == "a")
        #expect(HealthChartPlotSeries.adjacent(to: "c", offset: 1, among: points)?.id == "c")
    }

    @Test("axis domains include zero for bars and stay readable for flat lines")
    func axisDomains() throws {
        let day = try #require(HealthHistoryDates.parseDay("2026-02-01", timeZone: newYork))
        let points = [
            point("a", date: day, value: 50),
            point("b", date: day.addingTimeInterval(86_400), value: 55),
        ]

        let bars = try #require(HealthChartPlotSeries.yDomain(for: points, includeZero: true))
        #expect(bars.lowerBound == 0)
        #expect(bars.upperBound > 55)

        let line = try #require(HealthChartPlotSeries.yDomain(for: points, includeZero: false))
        #expect(line.lowerBound > 0)
        #expect(line.lowerBound < 50)
        #expect(line.upperBound > 55)

        let flat = try #require(HealthChartPlotSeries.yDomain(
            for: [point("flat", date: day, value: 36)],
            includeZero: false,
            minimumSpan: 4
        ))
        #expect(flat.upperBound - flat.lowerBound >= 4)
        #expect(HealthChartPlotSeries.yDomain(for: [], includeZero: false) == nil)

        let zeroBars = try #require(HealthChartPlotSeries.yDomain(
            for: [point("zero", date: day, value: 0)],
            includeZero: true
        ))
        #expect(zeroBars.lowerBound == 0)
        #expect(zeroBars.upperBound > 0)
    }

    @Test("range overlap keeps partial edge buckets and excludes prior buckets")
    func rangeOverlapForBucketedPoints() throws {
        let reporting = try #require(HealthHistoryDates.parseDay("2026-12-29", timeZone: newYork))
        let window = HealthRangeCalendar.window(for: .oneMonth, endingOn: reporting, timeZone: newYork)
        let novemberStart = try #require(HealthHistoryDates.parseDay("2026-11-01", timeZone: newYork))
        let decemberStart = try #require(HealthHistoryDates.parseDay("2026-12-01", timeZone: newYork))
        let octoberStart = try #require(HealthHistoryDates.parseDay("2026-10-01", timeZone: newYork))

        let november = bucketPoint("november", date: novemberStart, endDate: decemberStart)
        let october = bucketPoint("october", date: octoberStart, endDate: novemberStart)

        #expect(HealthChartPlotSeries.chartPointOverlaps(november, bounds: window.current))
        #expect(!HealthChartPlotSeries.chartPointOverlaps(october, bounds: window.current))
    }

    @Test("chart domain expands to include intersecting bucket bounds")
    func chartDomainIncludesBucketBounds() throws {
        let reporting = try #require(HealthHistoryDates.parseDay("2026-12-29", timeZone: newYork))
        let window = HealthRangeCalendar.window(for: .oneMonth, endingOn: reporting, timeZone: newYork)
        let novemberStart = try #require(HealthHistoryDates.parseDay("2026-11-01", timeZone: newYork))
        let decemberStart = try #require(HealthHistoryDates.parseDay("2026-12-01", timeZone: newYork))
        let januaryStart = try #require(HealthHistoryDates.parseDay("2027-01-01", timeZone: newYork))

        let november = bucketPoint("november", date: novemberStart, endDate: decemberStart)
        let december = bucketPoint("december", date: decemberStart, endDate: januaryStart)
        let domain = HealthChartPlotSeries.chartXDomain(
            for: [november, december],
            window: window
        )

        #expect(domain.lowerBound == novemberStart)
        #expect(domain.upperBound == januaryStart)
        #expect(HealthChartPlotSeries.chartXDomain(for: [], window: window)
            == (window.current.start...window.current.endExclusive))
    }

    private func point(
        _ id: String,
        date: Date,
        value: Double,
        coverage: HealthCoverageState = .full
    ) -> HealthChartPlotPoint {
        HealthChartPlotPoint(id: id, date: date, value: value, coverage: coverage)
    }

    private func gap(_ id: String, date: Date) -> HealthChartPlotPoint {
        HealthChartPlotPoint(id: id, date: date, value: nil, coverage: .none)
    }

    private func bucketPoint(_ id: String, date: Date, endDate: Date) -> HealthChartPoint {
        HealthChartPoint(
            id: id,
            date: date,
            endDate: endDate,
            value: 7,
            unit: "hrs",
            granularity: .month,
            accessibilityLabel: id
        )
    }
}
