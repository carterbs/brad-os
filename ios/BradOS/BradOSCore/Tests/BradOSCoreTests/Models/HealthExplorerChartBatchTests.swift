import Foundation
import Testing
@testable import BradOSCore

@Suite("Health chart batches")
struct HealthExplorerChartBatchTests {
    @Test("Reading labels respect the reporting zone, daylight saving transitions and missing days")
    func readingLabels() {
        let dates = [
            "2026-03-08T04:30:00Z", "2026-03-08T05:30:00Z",
            "2026-03-09T04:30:00Z", "2026-03-11T04:30:00Z"
        ]
        let readings = dates.enumerated().map { index, date in
            HealthMetricSample(
                id: String(index), metricID: .weight, date: healthInstant(date),
                value: 165.23, sourceLabel: "Scale", isDerived: true
            )
        }
        let east = HealthExplorerChartReducer.readingPoints(samples: readings.reversed(), timeZone: healthNewYork)
        let utc = HealthExplorerChartReducer.readingPoints(samples: readings, timeZone: .gmt)
        #expect(east.map(\.id) == ["0", "1", "2", "3"])
        #expect(east.map(\.connectsToPrevious) == [false, true, true, false])
        #expect(east.first?.accessibilityLabel == "Mar 7, 2026: 165.2 lbs from Scale, derived")
        #expect(utc.first?.accessibilityLabel == "Mar 8, 2026: 165.2 lbs from Scale, derived")
    }

    @Test("An entire year of readings stays available behind a one-month recovery overview")
    func yearOfRecovery() {
        let window = healthWindow(.oneMonth, endingOn: "2026-12-31")
        let calendar = HealthHistoryDates.calendar(timeZone: healthNewYork)
        let days = (0..<365).compactMap { offset in
            calendar.date(byAdding: .day, value: -offset, to: window.reportingDate)
        }.map { healthDayString($0) }
        let snapshot = healthSnapshot(
            window: window,
            hrv: days.map { HRVHistoryEntry(id: $0, date: $0, avgMs: 40) },
            rhr: days.map { RHRHistoryEntry(id: $0, date: $0, avgBpm: 64) },
            sourceStates: [.hrv: .available, .restingHeartRate: .available]
        )
        let recovery = HealthExplorerRecoveryReducer.reduce(snapshot)
        #expect(recovery.hrv.chartPoints.count == 365)
        #expect(recovery.restingHeartRate.chartPoints.count == 365)
        #expect(recovery.hrv.summary.chartPoints.count == window.current.dayCount)
        #expect(recovery.hrv.summary.chartPoints.first?.connectsToPrevious == false)
        #expect(recovery.hrv.chartPoints.first?.accessibilityLabel == "Jan 1, 2026: 40 ms from Apple Health")
        #expect(recovery.restingHeartRate.chartPoints.last?.accessibilityLabel == "Dec 31, 2026: 64 bpm from Apple Health")
    }

    @Test("Recovery readings share valid local days only within one reporting zone")
    func recoveryDays() {
        let day = "2026-03-09"
        for timeZone in [healthNewYork, .gmt] {
            let snapshot = healthSnapshot(
                window: healthWindow(.oneWeek, endingOn: day, timeZone: timeZone),
                overnightVitals: [healthOvernight(wakeDate: day, respiratory: 14.8, wristCelsius: 36.0)],
                hrv: [
                    HRVHistoryEntry(id: "valid", date: day, avgMs: 40),
                    HRVHistoryEntry(id: "invalid", date: "invalid", avgMs: 44)
                ],
                sourceStates: [.overnightVitals: .available, .hrv: .available]
            )
            let recovery = HealthExplorerRecoveryReducer.reduce(snapshot)
            let midnight = healthDay(day, timeZone: timeZone)
            #expect(recovery.hrv.samples.map(\.date) == [midnight])
            #expect(recovery.respiratoryRate.samples.map(\.date) == [midnight])
            #expect(recovery.wristTemperature.samples.map(\.date) == [midnight])
        }
    }

    @Test("Monthly and weekly averages retain their own labels and sample nouns")
    func bucketLabels() {
        let samples = ["2026-03-02", "2026-03-03", "2026-04-06"].map { day in
            HealthMetricSample(id: day, metricID: .sleep, date: healthDay(day), value: 7.5)
        }
        let bounds = healthWindow(.threeMonths, endingOn: "2026-04-15").current
        func points(_ granularity: HealthChartGranularity) -> [HealthChartPoint] {
            HealthExplorerChartReducer.movementPoints(
                metricID: .sleep, samples: samples, bounds: bounds,
                timeZone: healthNewYork, granularity: granularity, sampleNoun: "night"
            )
        }
        #expect(points(.week).first?.accessibilityLabel == "Week of Mar 2, 2026: 7.5 hrs, averaged over 2 covered nights")
        #expect(points(.month).last?.accessibilityLabel == "April 2026: 7.5 hrs, averaged over 1 covered night")
        #expect(points(.day).last?.id == "sleep-day-2026-04-06")
    }

    @Test("Cancelled reductions stop before building chart points")
    func cancellation() async {
        let window = healthWindow(.oneMonth, endingOn: "2026-12-31")
        let samples = [HealthMetricSample(id: "1", metricID: .hrv, date: window.reportingDate, value: 42)]
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let readings = HealthExplorerChartReducer.readingPoints(samples: samples, timeZone: window.timeZone)
            let buckets = HealthExplorerChartReducer.movementPoints(
                metricID: .hrv, samples: samples, bounds: window.current, timeZone: window.timeZone, granularity: .day
            )
            return (readings, buckets)
        }
        let (readings, buckets) = await cancelled.value
        #expect(readings.isEmpty)
        #expect(buckets.isEmpty)
    }
}
