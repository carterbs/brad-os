import Foundation
import Testing
import BradOSCore
@testable import Brad_OS

@Suite("Health metric presentation")
struct HealthMetricPresentationTests {
    private let newYork = TimeZone(identifier: "America/New_York") ?? .gmt
    private let locale = Locale(identifier: "en_US_POSIX")

    @Test("metric values keep their configured fractional precision")
    func metricValuePrecision() {
        #expect(HealthMetricFormat.numeric(182.24, precision: 1, locale: locale) == "182.2")
        #expect(HealthMetricFormat.numeric(8432.42, precision: 1, locale: locale) == "8,432.4")
        #expect(HealthMetricFormat.numeric(42.356, precision: 2, locale: locale) == "42.36")
        #expect(HealthMetricFormat.numeric(48.6, precision: 0, locale: locale) == "49")
        #expect(HealthMetricFormat.value(7.4, unit: "hrs", precision: 1, locale: locale) == "7.4 hrs")
    }

    @Test("primary value prefers a range aggregate and distinguishes stale latest readings")
    func primaryValuePrecedence() throws {
        let date = try #require(HealthHistoryDates.parseDay("2026-12-29", timeZone: newYork))
        let steps = makeSummary(
            metricID: .steps,
            state: .partial,
            aggregateValue: 8432.42,
            aggregateLabel: "Average per covered day"
        )
        let stepsDisplay = try #require(HealthMetricFormat.primaryValue(for: steps, locale: locale))
        #expect(stepsDisplay.text == "8,432.4")
        #expect(stepsDisplay.unit == "steps/day")
        #expect(stepsDisplay.contextLabel == "Average per covered day")
        #expect(!stepsDisplay.isStale)

        let sample = HealthMetricSample(id: "hrv", metricID: .hrv, date: date, value: 48.4)
        let stale = makeSummary(
            metricID: .hrv,
            state: .partial,
            latest: nil,
            latestAvailable: sample,
            isLatestOutsideSelectedRange: true
        )
        let staleDisplay = try #require(HealthMetricFormat.primaryValue(for: stale, locale: locale))
        #expect(staleDisplay.text == "48")
        #expect(staleDisplay.unit == "ms")
        #expect(staleDisplay.date == date)
        #expect(staleDisplay.isStale)
        #expect(staleDisplay.contextLabel == "Latest available outside this range")

        let empty = makeSummary(metricID: .hrv, state: .empty)
        #expect(HealthMetricFormat.primaryValue(for: empty) == nil)
    }

    @Test("wrist temperature leads with the same-device deviation and falls back to absolute")
    func wristTemperaturePrimaryValue() throws {
        let date = try #require(HealthHistoryDates.parseDay("2026-12-29", timeZone: newYork))
        let sample = HealthMetricSample(
            id: "temp",
            metricID: .wristTemperature,
            date: date,
            value: 36.42,
            unit: "°C"
        )
        let baseline = HealthMetricBaseline(
            label: "28-night same-device median",
            value: 36.84,
            difference: -0.42
        )

        let withBaseline = HealthMetricSummary(
            metricID: .wristTemperature,
            state: .available,
            latest: sample,
            latestAvailable: sample,
            isLatestOutsideSelectedRange: false,
            baseline: baseline,
            coverage: HealthMetricCoverage(state: .full, sampleCount: 1),
            chartPoints: []
        )
        let deviation = try #require(HealthMetricFormat.primaryValue(for: withBaseline, locale: locale))
        #expect(deviation.text == "−0.42")
        #expect(deviation.unit == "°C")
        #expect(deviation.date == date)
        #expect(deviation.contextLabel == "vs 28-night same-device median")
        #expect(HealthMetricFormat.comparison(
            HealthMetricComparison(
                kind: .baseline,
                label: "vs 28-night same-device median",
                currentValue: 36.42,
                referenceValue: 36.84,
                absoluteDifference: -0.42
            ),
            unit: "°C",
            precision: 2,
            locale: locale
        ) == "↓ −0.42 °C vs 28-night same-device median")

        let withoutBaseline = makeSummary(
            metricID: .wristTemperature,
            state: .available,
            latest: sample,
            latestAvailable: sample
        )
        let absolute = try #require(HealthMetricFormat.primaryValue(for: withoutBaseline, locale: locale))
        #expect(absolute.text == "36.42")
        #expect(absolute.unit == "°C")
        #expect(absolute.contextLabel == "Absolute reading · deviation unavailable")
    }

    @Test("known zero stays a reading while unavailable states stay empty")
    func knownZeroAndUnavailableStates() throws {
        let zero = makeSummary(
            metricID: .steps,
            state: .knownZero,
            aggregateValue: 0,
            aggregateLabel: "Average per covered day"
        )
        let display = try #require(HealthMetricFormat.primaryValue(for: zero, locale: locale))
        #expect(display.text == "0.0")
        #expect(display.unit == "steps/day")

        let notEnrolled = makeSummary(metricID: .hrv, state: .notEnrolled)
        #expect(HealthMetricFormat.primaryValue(for: notEnrolled) == nil)
        #expect(HealthMetricFormat.stateMessage(for: .notEnrolled) == "Health history is not enabled")
        #expect(HealthMetricFormat.stateMessage(for: .failed("raw internal detail")) == "Could not load this metric")
    }

    @Test("tile accessibility copy includes value, comparison, stale, and partial coverage")
    @MainActor
    func tileAccessibilityDescription() throws {
        let date = try #require(HealthHistoryDates.parseDay("2026-12-29", timeZone: newYork))
        let sample = HealthMetricSample(id: "hrv", metricID: .hrv, date: date, value: 48.4)
        let comparison = HealthMetricComparison(
            kind: .baseline,
            label: "vs 60-day median",
            currentValue: 48.4,
            referenceValue: 46.4,
            absoluteDifference: 2.04
        )
        let summary = HealthMetricSummary(
            metricID: .hrv,
            state: .partial,
            latest: sample,
            latestAvailable: sample,
            isLatestOutsideSelectedRange: false,
            comparison: comparison,
            coverage: HealthMetricCoverage(
                state: .partial,
                sampleCount: 10,
                coveredDayCount: 10,
                requestedDayCount: 30
            ),
            chartPoints: []
        )
        let content = HealthMetricTileContent(
            summary: summary,
            window: nil,
            timeZone: newYork
        )
        #expect(content.accessibilityDescription == "HRV. 48 ms. Dec 29, 2026. ↑ +2 ms vs 60-day median. 10 of 30 days covered · Partial")

        let staleSummary = HealthMetricSummary(
            metricID: .hrv,
            state: .stale,
            latest: nil,
            latestAvailable: sample,
            isLatestOutsideSelectedRange: true,
            coverage: HealthMetricCoverage(state: .full, sampleCount: 1),
            chartPoints: []
        )
        let staleContent = HealthMetricTileContent(
            summary: staleSummary,
            window: nil,
            timeZone: newYork
        )
        #expect(staleContent.accessibilityDescription == "HRV. 48 ms. stale. Latest available outside this range. Dec 29, 2026")
    }

    @Test("comparisons report direction and baseline without judgment")
    func comparisonAndBaselineText() {
        let positive = HealthMetricComparison(
            kind: .priorPeriod,
            label: "prior 1M",
            currentValue: 49,
            referenceValue: 48,
            absoluteDifference: 1.24
        )
        #expect(HealthMetricFormat.comparison(
            positive,
            unit: "ms",
            precision: 0,
            locale: locale
        ) == "↑ +1 ms vs prior 1M")

        let negative = HealthMetricComparison(
            kind: .baseline,
            label: "vs 60-day baseline",
            currentValue: 59.6,
            referenceValue: 60,
            absoluteDifference: -0.44
        )
        #expect(HealthMetricFormat.comparison(
            negative,
            unit: "bpm",
            precision: 1,
            locale: locale
        ) == "↓ −0.4 bpm vs 60-day baseline")

        let negligible = HealthMetricComparison(
            kind: .priorPeriod,
            label: "prior 1M",
            currentValue: 48,
            referenceValue: 48,
            absoluteDifference: -0.04
        )
        #expect(HealthMetricFormat.comparison(
            negligible,
            unit: "ms",
            precision: 0,
            locale: locale
        ) == "→ No change vs prior 1M")

        let baseline = HealthMetricBaseline(
            label: "60-day median",
            value: 36.4,
            difference: 2.1
        )
        #expect(HealthMetricFormat.baseline(
            baseline,
            unit: "ms",
            precision: 0,
            locale: locale
        ) == "60-day median 36 ms · +2 ms")
    }

    @Test("coverage wording distinguishes missing, partial, and unavailable data")
    func coverageText() {
        let full = HealthMetricCoverage(state: .full, sampleCount: 30, coveredDayCount: 30, requestedDayCount: 30)
        let partial = HealthMetricCoverage(state: .partial, sampleCount: 12, coveredDayCount: 12, requestedDayCount: 30)
        let partialSparse = HealthMetricCoverage(state: .partial, sampleCount: 7)
        let none = HealthMetricCoverage(state: .none, sampleCount: 0)
        let unavailable = HealthMetricCoverage(state: .unavailable, sampleCount: 0)

        #expect(HealthMetricFormat.coverage(full) == "30 of 30 days covered")
        #expect(HealthMetricFormat.coverage(partial) == "12 of 30 days covered · Partial")
        #expect(HealthMetricFormat.coverage(partialSparse) == "7 readings · Partial")
        #expect(HealthMetricFormat.coverage(none) == "No readings in range")
        #expect(HealthMetricFormat.coverage(unavailable) == "Coverage unavailable")
        #expect(HealthMetricFormat.coverageShort(full) == "30/30 days")
        #expect(HealthMetricFormat.coverageShort(partial) == "12/30 days")
        #expect(HealthMetricFormat.coverageShort(partialSparse) == "7 readings")
        #expect(HealthMetricFormat.coverageShort(none) == "No readings")
    }

    @Test("date labels distinguish midnight dates from measured timestamps")
    func sampleMomentFormatting() throws {
        let day = try #require(HealthHistoryDates.parseDay("2026-12-29", timeZone: newYork))
        let timestamp = try #require(HealthHistoryDates.parseInstant("2026-12-29T13:15:00.000Z"))

        #expect(HealthMetricFormat.sampleMoment(day, timeZone: newYork, locale: locale) == "Dec 29, 2026")
        #expect(HealthMetricFormat.sampleMoment(timestamp, timeZone: newYork, locale: locale) == "Dec 29, 2026 at 8:15 AM")
    }

    @Test("freshness labels sync age and backfill without implying permission denial")
    func freshnessText() throws {
        let syncedAt = try #require(HealthHistoryDates.parseInstant("2026-12-29T13:15:00.000Z"))
        let fresh = HealthFreshness(
            state: .fresh,
            lastSyncedAt: syncedAt,
            lastSyncedAtString: nil,
            reportingTimeZoneIdentifier: newYork.identifier,
            sourceSummary: "Apple Health"
        )
        #expect(HealthMetricFormat.freshness(fresh, locale: locale) == "Updated Dec 29, 2026 at 8:15 AM")

        let stale = HealthFreshness(
            state: .stale,
            lastSyncedAt: syncedAt,
            lastSyncedAtString: nil,
            reportingTimeZoneIdentifier: newYork.identifier,
            sourceSummary: "Apple Health"
        )
        #expect(HealthMetricFormat.freshness(stale, locale: locale) == "Stale · last synced Dec 29, 2026 at 8:15 AM")

        let backfilling = HealthFreshness(
            state: .fresh,
            lastSyncedAt: syncedAt,
            lastSyncedAtString: nil,
            reportingTimeZoneIdentifier: newYork.identifier,
            sourceSummary: "Apple Health",
            isBackfilling: true,
            backfillProgress: "40%"
        )
        #expect(HealthMetricFormat.freshness(backfilling, locale: locale) == "Updated Dec 29, 2026 at 8:15 AM · Backfill 40%")

        let notEnrolled = HealthFreshness(
            state: .notEnrolled,
            lastSyncedAt: nil,
            lastSyncedAtString: nil,
            reportingTimeZoneIdentifier: newYork.identifier,
            sourceSummary: "Apple Health"
        )
        #expect(HealthMetricFormat.freshness(notEnrolled, locale: locale) == "History sync not enabled")

        let timestampUnavailable = HealthFreshness(
            state: .fresh,
            lastSyncedAt: nil,
            lastSyncedAtString: nil,
            reportingTimeZoneIdentifier: newYork.identifier,
            sourceSummary: "Bounded history read"
        )
        #expect(HealthMetricFormat.freshness(timestampUnavailable, locale: locale) == "Last sync time unavailable")
    }

    @Test("sleep durations call out hours and minutes explicitly")
    func sleepDurationFormatting() {
        #expect(HealthMetricFormat.sleepDuration(minutes: 444) == "7h 24m")
        #expect(HealthMetricFormat.sleepDuration(minutes: 60) == "1h")
        #expect(HealthMetricFormat.sleepDuration(minutes: 59) == "59m")
        #expect(HealthMetricFormat.sleepDuration(minutes: 0) == "0m")
    }

    @Test("Core chart points preserve gaps, derivation, and granularity")
    func chartPointMapping() throws {
        let date = try #require(HealthHistoryDates.parseDay("2026-12-29", timeZone: newYork))
        let endDate = date.addingTimeInterval(86_400)
        let corePoint = HealthChartPoint(
            id: "point-1",
            date: date,
            endDate: endDate,
            value: 48,
            unit: "ms",
            sampleCount: 2,
            granularity: .day,
            sourceLabel: "Apple Watch",
            isDerived: true,
            isPartial: true,
            connectsToPrevious: false,
            accessibilityLabel: "December 29, 48 milliseconds"
        )

        let mapped = HealthMetricFormat.plotPoints(from: [corePoint])
        #expect(mapped.count == 1)
        let point = try #require(mapped.first)
        #expect(point.id == "point-1")
        #expect(point.unit == "ms")
        #expect(point.endDate == endDate)
        #expect(point.sampleCount == 2)
        #expect(point.isDerived)
        #expect(point.coverage == .partial)
        #expect(!point.connectsToPrevious)
        #expect(point.note == "December 29, 48 milliseconds")
        #expect(HealthMetricFormat.chartBucket(for: [corePoint]) == .day)
        #expect(HealthMetricFormat.chartStyle(for: .sleep) == .bar)
        #expect(HealthMetricFormat.chartStyle(for: .weight) == .lineWithPoints)
        #expect(HealthMetricFormat.dateAxis(for: .oneMonth) == .day)
        #expect(HealthMetricFormat.dateAxis(for: .oneYear) == .month)
    }

    private func makeSummary(
        metricID: HealthMetricID,
        state: HealthMetricDisplayState,
        latest: HealthMetricSample? = nil,
        latestAvailable: HealthMetricSample? = nil,
        isLatestOutsideSelectedRange: Bool = false,
        aggregateValue: Double? = nil,
        aggregateLabel: String? = nil
    ) -> HealthMetricSummary {
        HealthMetricSummary(
            metricID: metricID,
            state: state,
            latest: latest,
            latestAvailable: latestAvailable,
            isLatestOutsideSelectedRange: isLatestOutsideSelectedRange,
            aggregateValue: aggregateValue,
            aggregateLabel: aggregateLabel,
            coverage: HealthMetricCoverage(state: .partial, sampleCount: 1),
            chartPoints: []
        )
    }
}
