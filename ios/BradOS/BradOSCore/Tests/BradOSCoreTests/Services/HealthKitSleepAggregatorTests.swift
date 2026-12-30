import Foundation
import Testing
@testable import BradOSCore

@Suite("HealthKit sleep night aggregation")
struct HealthKitSleepAggregatorTests {
    private let utc = TimeZone(secondsFromGMT: 0) ?? .gmt

    private func makeCalendar(_ timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    private func date(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        _ hour: Int,
        _ minute: Int = 0,
        in timeZone: TimeZone
    ) -> Date {
        let components = DateComponents(
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute
        )
        return makeCalendar(timeZone).date(from: components) ?? .distantPast
    }

    private func sample(
        from start: Date,
        to end: Date,
        kind: HealthKitSleepSampleKind
    ) -> HealthKitSleepSample {
        HealthKitSleepSample(start: start, end: end, kind: kind)
    }

    private func stageTotal(_ metrics: SleepMetrics) -> TimeInterval {
        metrics.core + metrics.deep + metrics.rem
    }

    @Test("split-midnight sleep aggregates into one wake date")
    func splitMidnight() throws {
        let calendar = makeCalendar(utc)
        let wakeDate = date(2026, 1, 2, 12, in: utc)
        let samples = [
            sample(
                from: date(2026, 1, 1, 23, in: utc),
                to: date(2026, 1, 2, 1, in: utc),
                kind: .asleepCore
            ),
            sample(
                from: date(2026, 1, 2, 1, in: utc),
                to: date(2026, 1, 2, 7, in: utc),
                kind: .asleepDeep
            ),
        ]

        let metrics = HealthKitSleepAggregator.aggregate(
            samples: samples,
            forWakeDate: wakeDate,
            calendar: calendar
        )

        #expect(abs(metrics.totalSleep - 8 * 3600) < 0.001)
        #expect(abs(metrics.core - 2 * 3600) < 0.001)
        #expect(abs(metrics.deep - 6 * 3600) < 0.001)
        #expect(abs(stageTotal(metrics) - metrics.totalSleep) < 0.001)
    }

    @Test("DST transitions keep aligned local windows and full sleep duration")
    func dstTransitions() throws {
        let newYork = TimeZone(identifier: "America/New_York") ?? utc
        let calendar = makeCalendar(newYork)

        let springWake = date(2026, 3, 8, 9, in: newYork)
        let springWindow = HealthKitSleepAggregator.nightWindow(
            for: springWake,
            calendar: calendar
        )
        #expect(calendar.component(.hour, from: springWindow.start) == 18)
        #expect(calendar.component(.day, from: springWindow.start) == 7)
        #expect(calendar.component(.hour, from: springWindow.end) == 12)
        #expect(calendar.component(.day, from: springWindow.end) == 8)
        let springQuery = try #require(
            HealthKitSleepAggregator.queryWindow(
                days: 1,
                endingOn: springWake,
                calendar: calendar
            )
        )
        #expect(springQuery.start == springWindow.start)
        #expect(springQuery.end == springWindow.end)

        let springSamples = [
            sample(
                from: date(2026, 3, 7, 23, in: newYork),
                to: date(2026, 3, 8, 7, in: newYork),
                kind: .asleepCore
            ),
        ]
        let springMetrics = HealthKitSleepAggregator.aggregate(
            samples: springSamples,
            forWakeDate: springWake,
            calendar: calendar
        )
        #expect(abs(springMetrics.totalSleep - 7 * 3600) < 0.001)

        let fallWake = date(2026, 11, 1, 9, in: newYork)
        let fallWindow = HealthKitSleepAggregator.nightWindow(
            for: fallWake,
            calendar: calendar
        )
        #expect(calendar.component(.hour, from: fallWindow.start) == 18)
        #expect(calendar.component(.day, from: fallWindow.start) == 31)
        #expect(calendar.component(.hour, from: fallWindow.end) == 12)
        #expect(calendar.component(.day, from: fallWindow.end) == 1)

        let fallSamples = [
            sample(
                from: date(2026, 10, 31, 23, in: newYork),
                to: date(2026, 11, 1, 7, in: newYork),
                kind: .asleepDeep
            ),
        ]
        let fallMetrics = HealthKitSleepAggregator.aggregate(
            samples: fallSamples,
            forWakeDate: fallWake,
            calendar: calendar
        )
        #expect(abs(fallMetrics.totalSleep - 9 * 3600) < 0.001)
    }

    @Test("overlapping sources do not double count sleep, in-bed, or stages")
    func overlappingSources() throws {
        let calendar = makeCalendar(utc)
        let wakeDate = date(2026, 1, 2, 12, in: utc)
        let samples = [
            sample(
                from: date(2026, 1, 1, 22, 45, in: utc),
                to: date(2026, 1, 2, 7, 15, in: utc),
                kind: .inBed
            ),
            sample(
                from: date(2026, 1, 1, 22, 45, in: utc),
                to: date(2026, 1, 2, 7, 15, in: utc),
                kind: .inBed
            ),
            sample(
                from: date(2026, 1, 1, 23, in: utc),
                to: date(2026, 1, 2, 1, in: utc),
                kind: .asleepCore
            ),
            sample(
                from: date(2026, 1, 2, 1, in: utc),
                to: date(2026, 1, 2, 2, in: utc),
                kind: .asleepDeep
            ),
            sample(
                from: date(2026, 1, 2, 2, in: utc),
                to: date(2026, 1, 2, 2, 15, in: utc),
                kind: .awake
            ),
            sample(
                from: date(2026, 1, 2, 2, 15, in: utc),
                to: date(2026, 1, 2, 3, in: utc),
                kind: .asleepDeep
            ),
            sample(
                from: date(2026, 1, 2, 3, in: utc),
                to: date(2026, 1, 2, 4, in: utc),
                kind: .asleepREM
            ),
            sample(
                from: date(2026, 1, 2, 4, in: utc),
                to: date(2026, 1, 2, 7, in: utc),
                kind: .asleepCore
            ),
            sample(
                from: date(2026, 1, 1, 23, in: utc),
                to: date(2026, 1, 2, 7, in: utc),
                kind: .asleepUnspecified
            ),
        ]

        let metrics = HealthKitSleepAggregator.aggregate(
            samples: samples,
            forWakeDate: wakeDate,
            calendar: calendar
        )

        #expect(abs(metrics.totalSleep - 7.75 * 3600) < 0.001)
        #expect(abs(metrics.inBed - 8.5 * 3600) < 0.001)
        #expect(abs(metrics.core - 5 * 3600) < 0.001)
        #expect(abs(metrics.deep - 1.75 * 3600) < 0.001)
        #expect(abs(metrics.rem - 1 * 3600) < 0.001)
        #expect(abs(metrics.awake - 0.25 * 3600) < 0.001)
        #expect(abs(stageTotal(metrics) - metrics.totalSleep) < 0.001)
    }

    @Test("unspecified sleep fills remaining stage time as core")
    func unspecifiedSleepFillsCore() throws {
        let calendar = makeCalendar(utc)
        let wakeDate = date(2026, 1, 2, 12, in: utc)
        let samples = [
            sample(
                from: date(2026, 1, 1, 23, in: utc),
                to: date(2026, 1, 2, 1, in: utc),
                kind: .asleepCore
            ),
            sample(
                from: date(2026, 1, 2, 1, in: utc),
                to: date(2026, 1, 2, 7, in: utc),
                kind: .asleepUnspecified
            ),
        ]

        let metrics = HealthKitSleepAggregator.aggregate(
            samples: samples,
            forWakeDate: wakeDate,
            calendar: calendar
        )

        #expect(abs(metrics.totalSleep - 8 * 3600) < 0.001)
        #expect(abs(metrics.core - 8 * 3600) < 0.001)
        #expect(abs(stageTotal(metrics) - metrics.totalSleep) < 0.001)
    }

    @Test("conflicting stage sources never double count sleep stages")
    func conflictingStageSources() throws {
        let calendar = makeCalendar(utc)
        let wakeDate = date(2026, 1, 2, 12, in: utc)
        let samples = [
            sample(
                from: date(2026, 1, 1, 23, in: utc),
                to: date(2026, 1, 2, 1, in: utc),
                kind: .asleepCore
            ),
            sample(
                from: date(2026, 1, 2, 0, in: utc),
                to: date(2026, 1, 2, 2, in: utc),
                kind: .asleepDeep
            ),
        ]

        let metrics = HealthKitSleepAggregator.aggregate(
            samples: samples,
            forWakeDate: wakeDate,
            calendar: calendar
        )

        #expect(abs(metrics.totalSleep - 3 * 3600) < 0.001)
        #expect(abs(stageTotal(metrics) - metrics.totalSleep) < 0.001)
        #expect(metrics.core >= 0)
        #expect(metrics.deep >= 0)
        #expect(metrics.rem >= 0)
    }

    @Test("history aligns full nights and excludes leading fragments, naps, and tomorrow")
    func alignedHistoryWindows() throws {
        let calendar = makeCalendar(utc)
        let now = date(2026, 1, 4, 15, in: utc)
        let query = try #require(
            HealthKitSleepAggregator.queryWindow(
                days: 3,
                endingOn: now,
                calendar: calendar
            )
        )
        #expect(query.start == date(2026, 1, 1, 18, in: utc))
        #expect(query.end == date(2026, 1, 4, 12, in: utc))

        let samples = [
            sample(
                from: date(2025, 12, 31, 22, in: utc),
                to: date(2026, 1, 1, 7, in: utc),
                kind: .asleepCore
            ),
            sample(
                from: date(2026, 1, 1, 17, in: utc),
                to: date(2026, 1, 1, 19, in: utc),
                kind: .asleepCore
            ),
            sample(
                from: date(2026, 1, 1, 22, in: utc),
                to: date(2026, 1, 2, 7, in: utc),
                kind: .asleepCore
            ),
            sample(
                from: date(2026, 1, 2, 14, in: utc),
                to: date(2026, 1, 2, 14, 30, in: utc),
                kind: .asleepCore
            ),
            sample(
                from: date(2026, 1, 3, 14, in: utc),
                to: date(2026, 1, 3, 14, 30, in: utc),
                kind: .asleepCore
            ),
            sample(
                from: date(2026, 1, 2, 23, in: utc),
                to: date(2026, 1, 3, 7, in: utc),
                kind: .asleepDeep
            ),
            sample(
                from: date(2026, 1, 3, 23, in: utc),
                to: date(2026, 1, 4, 7, in: utc),
                kind: .asleepREM
            ),
            sample(
                from: date(2026, 1, 4, 19, in: utc),
                to: date(2026, 1, 4, 20, in: utc),
                kind: .asleepCore
            ),
        ]

        let nights = HealthKitSleepAggregator.nights(
            samples: samples,
            days: 3,
            endingOn: now,
            calendar: calendar
        )
        let wakeDates = nights.map { calendar.startOfDay(for: $0.wakeDate) }

        #expect(wakeDates == [
            date(2026, 1, 4, 0, in: utc),
            date(2026, 1, 3, 0, in: utc),
            date(2026, 1, 2, 0, in: utc),
        ])
        let januarySecond = try #require(
            nights.first { calendar.isDate($0.wakeDate, inSameDayAs: date(2026, 1, 2, 12, in: utc)) }
        )
        let januaryThird = try #require(
            nights.first { calendar.isDate($0.wakeDate, inSameDayAs: date(2026, 1, 3, 12, in: utc)) }
        )
        let januaryFourth = try #require(
            nights.first { calendar.isDate($0.wakeDate, inSameDayAs: date(2026, 1, 4, 12, in: utc)) }
        )
        #expect(abs(januarySecond.metrics.totalSleep - 9 * 3600) < 0.001)
        #expect(abs(januaryThird.metrics.totalSleep - 8 * 3600) < 0.001)
        #expect(abs(januaryFourth.metrics.totalSleep - 8 * 3600) < 0.001)
    }

    @Test("genuine short nights are preserved while nights without sleep are omitted")
    func shortNightsAndActualSleep() throws {
        let calendar = makeCalendar(utc)
        let now = date(2026, 1, 4, 15, in: utc)
        let samples = [
            sample(
                from: date(2026, 1, 1, 23, in: utc),
                to: date(2026, 1, 2, 7, in: utc),
                kind: .inBed
            ),
            sample(
                from: date(2026, 1, 2, 2, in: utc),
                to: date(2026, 1, 2, 2, 30, in: utc),
                kind: .awake
            ),
            sample(
                from: date(2026, 1, 2, 23, in: utc),
                to: date(2026, 1, 2, 23, 20, in: utc),
                kind: .asleepCore
            ),
        ]

        let nights = HealthKitSleepAggregator.nights(
            samples: samples,
            days: 3,
            endingOn: now,
            calendar: calendar
        )

        #expect(nights.count == 1)
        let night = try #require(nights.first)
        #expect(calendar.component(.day, from: night.wakeDate) == 3)
        #expect(abs(night.metrics.totalSleep - 20 * 60) < 0.001)
        #expect(abs(night.metrics.core - 20 * 60) < 0.001)
        #expect(abs(stageTotal(night.metrics) - night.metrics.totalSleep) < 0.001)
    }

    @Test("awake time contributes to in-bed fallback without becoming sleep")
    func awakeInBedFallback() throws {
        let calendar = makeCalendar(utc)
        let wakeDate = date(2026, 1, 2, 12, in: utc)
        let samples = [
            sample(
                from: date(2026, 1, 1, 23, in: utc),
                to: date(2026, 1, 2, 6, in: utc),
                kind: .asleepCore
            ),
            sample(
                from: date(2026, 1, 2, 6, in: utc),
                to: date(2026, 1, 2, 6, 30, in: utc),
                kind: .awake
            ),
        ]

        let metrics = HealthKitSleepAggregator.aggregate(
            samples: samples,
            forWakeDate: wakeDate,
            calendar: calendar
        )

        #expect(abs(metrics.totalSleep - 7 * 3600) < 0.001)
        #expect(abs(metrics.awake - 0.5 * 3600) < 0.001)
        #expect(abs(metrics.inBed - 7.5 * 3600) < 0.001)
        #expect(abs(metrics.efficiency - (7.0 / 7.5 * 100.0)) < 0.001)
        #expect(abs(stageTotal(metrics) - metrics.totalSleep) < 0.001)
    }

    @Test("single-night and history aggregation share the same semantics")
    func singleNightMatchesHistory() throws {
        let calendar = makeCalendar(utc)
        let wakeDate = date(2026, 1, 2, 12, in: utc)
        let samples = [
            sample(
                from: date(2026, 1, 1, 23, in: utc),
                to: date(2026, 1, 2, 7, in: utc),
                kind: .asleepCore
            ),
        ]

        let metrics = HealthKitSleepAggregator.aggregate(
            samples: samples,
            forWakeDate: wakeDate,
            calendar: calendar
        )
        let nights = HealthKitSleepAggregator.nights(
            samples: samples,
            days: 1,
            endingOn: date(2026, 1, 2, 15, in: utc),
            calendar: calendar
        )
        let night = try #require(nights.first)

        #expect(night.metrics == metrics)
    }
}
