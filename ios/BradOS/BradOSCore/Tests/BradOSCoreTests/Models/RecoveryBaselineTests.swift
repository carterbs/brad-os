import Testing
import Foundation
@testable import BradOSCore

@Suite("RecoveryBaseline")
struct RecoveryBaselineTests {

    @Test("calculate uses true median and robust MAD dispersion")
    func robustMedianAndDispersion() {
        let baseline = RecoveryBaseline.calculate(
            hrvReadings: [30, 35, 40, 45, 50],
            rhrReadings: [55, 58, 60, 62, 65]
        )

        #expect(baseline.hrvMedian == 40)
        #expect(abs(baseline.hrvStdDev - 7.413) < 0.0001)
        #expect(baseline.rhrMedian == 60)
        #expect(baseline.hrvDayCount == 5)
        #expect(baseline.rhrDayCount == 5)
        #expect(baseline.calculationVersion == RecoveryBaseline.currentCalculationVersion)
        #expect(baseline.isCurrentCalculation)
        #expect(baseline.hasHRVBaseline)
        #expect(baseline.hasRHRBaseline)
    }

    @Test("calculate averages the two middle values for an even count")
    func evenCountMedian() {
        let baseline = RecoveryBaseline.calculate(
            hrvReadings: [30, 35, 40, 45],
            rhrReadings: [55, 58, 60, 62]
        )

        #expect(baseline.hrvMedian == 37.5)
        #expect(abs(baseline.hrvStdDev - 7.413) < 0.0001)
        #expect(baseline.rhrMedian == 59)
    }

    @Test("calculate handles empty and single-value inputs")
    func emptyAndSingleValue() {
        let empty = RecoveryBaseline.calculate(hrvReadings: [], rhrReadings: [])
        #expect(empty.hrvMedian == 0)
        #expect(empty.hrvStdDev == 0)
        #expect(empty.rhrMedian == 0)
        #expect(empty.hrvDayCount == 0)
        #expect(empty.rhrDayCount == 0)
        #expect(!empty.hasHRVBaseline)
        #expect(!empty.hasRHRBaseline)
        #expect(!empty.isSyncable)

        let single = RecoveryBaseline.calculate(hrvReadings: [42], rhrReadings: [58])
        #expect(single.hrvMedian == 42)
        #expect(single.hrvStdDev == 0)
        #expect(single.rhrMedian == 58)
        #expect(!single.hasHRVBaseline)
        #expect(single.hasRHRBaseline)
    }

    @Test("calculate ignores non-finite and non-positive readings")
    func invalidReadings() {
        let baseline = RecoveryBaseline.calculate(
            hrvReadings: [0, -5, .nan, .infinity, 40, 50, 60],
            rhrReadings: [0, -1, .nan, 60]
        )

        #expect(baseline.hrvMedian == 50)
        #expect(baseline.hrvDayCount == 3)
        #expect(baseline.rhrMedian == 60)
        #expect(baseline.rhrDayCount == 1)
    }

    @Test("date-aware baseline uses prior 60 local days excluding today and daily means")
    func priorSixtyLocalDays() throws {
        let calendar = utcCalendar()
        let reference = try date(2026, 12, 30, 12, calendar: calendar)
        let hrvReadings = [
            HRVReading(date: try date(2026, 10, 30, 23, calendar: calendar), valueMs: 200),
            HRVReading(date: try date(2026, 10, 31, 0, calendar: calendar), valueMs: 30),
            HRVReading(date: try date(2026, 12, 27, 8, calendar: calendar), valueMs: 40),
            HRVReading(date: try date(2026, 12, 27, 20, calendar: calendar), valueMs: 50),
            HRVReading(date: try date(2026, 12, 28, 8, calendar: calendar), valueMs: 50),
            HRVReading(date: try date(2026, 12, 29, 8, calendar: calendar), valueMs: 40),
            HRVReading(date: try date(2026, 12, 30, 0, calendar: calendar), valueMs: 100)
        ]
        let rhrReadings = [
            RHRReading(date: try date(2026, 10, 30, 23, calendar: calendar), valueBpm: 200),
            RHRReading(date: try date(2026, 10, 31, 0, calendar: calendar), valueBpm: 70),
            RHRReading(date: try date(2026, 12, 27, 8, calendar: calendar), valueBpm: 60),
            RHRReading(date: try date(2026, 12, 28, 8, calendar: calendar), valueBpm: 60),
            RHRReading(date: try date(2026, 12, 29, 8, calendar: calendar), valueBpm: 64),
            RHRReading(date: try date(2026, 12, 29, 9, calendar: calendar), valueBpm: 60),
            RHRReading(date: try date(2026, 12, 30, 0, calendar: calendar), valueBpm: 100)
        ]

        let window = RecoveryBaseline.baselineWindow(referenceDate: reference, calendar: calendar)
        #expect(window.start == (try date(2026, 10, 31, 0, calendar: calendar)))
        #expect(window.end == (try date(2026, 12, 30, 0, calendar: calendar)))

        let baseline = RecoveryBaseline.calculate(
            hrvReadings: hrvReadings,
            rhrReadings: rhrReadings,
            referenceDate: reference,
            calendar: calendar
        )

        // Daily HRV means: [30, 45, 50, 40] -> median 42.5, MAD 5, spread 7.413
        #expect(baseline.hrvMedian == 42.5)
        #expect(abs(baseline.hrvStdDev - 7.413) < 0.0001)
        #expect(baseline.hrvDayCount == 4)
        // Daily RHR means: [70, 60, 60, 62] -> median 61
        #expect(baseline.rhrMedian == 61)
        #expect(baseline.rhrDayCount == 4)
    }

    @Test("date-aware baseline groups by the supplied local timezone")
    func localTimezoneBoundary() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        let reference = try date(2026, 12, 30, 10, calendar: calendar)

        let readings = [
            HRVReading(date: try date(2026, 12, 29, 23, minute: 30, calendar: calendar), valueMs: 40),
            HRVReading(date: try date(2026, 12, 30, 0, minute: 30, calendar: calendar), valueMs: 100),
            HRVReading(date: try date(2026, 12, 28, 23, minute: 30, calendar: calendar), valueMs: 50)
        ]

        let baseline = RecoveryBaseline.calculate(
            hrvReadings: readings,
            rhrReadings: [],
            referenceDate: reference,
            calendar: calendar
        )

        #expect(baseline.hrvDayCount == 2)
        #expect(baseline.hrvMedian == 45)
        #expect(abs(baseline.hrvStdDev - 7.413) < 0.0001)
    }

    @Test("sparse and partial baselines expose only usable signals")
    func sparseAndPartialBaselines() throws {
        let calendar = utcCalendar()
        let reference = try date(2026, 12, 30, 12, calendar: calendar)
        let hrv = [
            HRVReading(date: try date(2026, 12, 28, 8, calendar: calendar), valueMs: 40),
            HRVReading(date: try date(2026, 12, 29, 8, calendar: calendar), valueMs: 50),
            HRVReading(date: try date(2026, 12, 27, 8, calendar: calendar), valueMs: 60)
        ]

        let hrvOnly = RecoveryBaseline.calculate(
            hrvReadings: hrv,
            rhrReadings: [],
            referenceDate: reference,
            calendar: calendar
        )
        #expect(hrvOnly.hasHRVBaseline)
        #expect(!hrvOnly.hasRHRBaseline)
        #expect(!hrvOnly.isSyncable)

        let sparse = RecoveryBaseline.calculate(
            hrvReadings: Array(hrv.prefix(2)),
            rhrReadings: [],
            referenceDate: reference,
            calendar: calendar
        )
        #expect(sparse.hrvDayCount == 2)
        #expect(!sparse.hasHRVBaseline)
        #expect(sparse.hrvStdDev > 0)
    }

    @Test("legacy cached baselines decode but are not marked current")
    func legacyDecode() throws {
        let json = #"{"hrvMedian":40,"hrvStdDev":10,"rhrMedian":60}"#
        let decoded = try JSONDecoder().decode(RecoveryBaseline.self, from: Data(json.utf8))

        #expect(decoded.hrvMedian == 40)
        #expect(decoded.hrvStdDev == 10)
        #expect(decoded.rhrMedian == 60)
        #expect(decoded.hrvDayCount == nil)
        #expect(decoded.calculationVersion == nil)
        #expect(!decoded.isCurrentCalculation)
    }

    @Test("current baselines encode and decode with version metadata")
    func currentRoundTrip() throws {
        let original = RecoveryBaseline(
            hrvMedian: 38.5,
            hrvStdDev: 12.3,
            rhrMedian: 57,
            hrvDayCount: 45,
            rhrDayCount: 44,
            calculationVersion: RecoveryBaseline.currentCalculationVersion
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(RecoveryBaseline.self, from: data)

        #expect(decoded == original)
        #expect(decoded.isCurrentCalculation)
        #expect(decoded.sampleCount == 45)
    }

    @Test("default baseline keeps documented preview values")
    func baselineDefault() {
        let baseline = RecoveryBaseline.default
        #expect(baseline.hrvMedian == 36)
        #expect(baseline.hrvStdDev == 15)
        #expect(baseline.rhrMedian == 60)
    }
}

private func utcCalendar() -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
    return calendar
}

private func date(
    _ year: Int,
    _ month: Int,
    _ day: Int,
    _ hour: Int,
    minute: Int = 0,
    calendar: Calendar
) throws -> Date {
    let components = DateComponents(
        calendar: calendar,
        timeZone: calendar.timeZone,
        year: year,
        month: month,
        day: day,
        hour: hour,
        minute: minute
    )
    return try #require(calendar.date(from: components))
}
