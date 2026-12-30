import Foundation

enum HealthExplorerRecoveryReducer {
    static func reduce(_ snapshot: HealthExplorerSnapshot) -> HealthRecoveryData {
        let window = snapshot.window
        let days = RecoveryDays(timeZone: window.timeZone)
        let nights = sleepNights(snapshot, days: days)
        let currentNights = nights.filter { window.current.contains($0.date) }
        let sleep = sleepDetail(snapshot: snapshot, nights: nights)
        let trends = trendDetails(snapshot, days: days)
        let overnight = overnightDetails(snapshot, days: days)
        let sources = [sleep.source] + trends.coverages + [overnight.coverage]
        let coverage = HealthExplorerCoverageReducer.combined(
            window: window,
            sources: sources,
            notes: snapshot.notes + incompleteSleepNotes(currentNights) + overnight.notes
        )
        return HealthRecoveryData(
            window: window,
            baseline: snapshot.recoveryBaseline,
            sleep: sleep.detail,
            hrv: trends.hrv,
            restingHeartRate: trends.restingHeartRate,
            respiratoryRate: overnight.respiratory,
            wristTemperature: overnight.wrist,
            sleepNights: Array(currentNights.reversed()),
            averageSleepHours: averageSleepHours(currentNights),
            averageSleepNightCount: currentNights.filter(\.isComplete).count,
            lastNight: currentNights.last,
            coverage: coverage,
            notes: coverage.notes
        )
    }

    private struct TrendDetails {
        let hrv: HealthMetricDetail
        let restingHeartRate: HealthMetricDetail
        let coverages: [HealthSourceCoverage]
    }

    private static func trendDetails(
        _ snapshot: HealthExplorerSnapshot,
        days: RecoveryDays
    ) -> TrendDetails {
        let window = snapshot.window
        let hrvDates = snapshot.hrv.map(\.date)
        let rhrDates = snapshot.rhr.map(\.date)
        let hrvCoverage = legacyCoverage(
            source: .hrv,
            snapshot: snapshot,
            dates: hrvDates,
            sampleCount: currentCount(dates: hrvDates, window: window)
        )
        let rhrCoverage = legacyCoverage(
            source: .restingHeartRate,
            snapshot: snapshot,
            dates: rhrDates,
            sampleCount: currentCount(dates: rhrDates, window: window)
        )
        let hrvSamples = dailySamples(
            metricID: .hrv,
            entries: snapshot.hrv,
            dateString: \.date,
            value: \.avgMs,
            days: days
        )
        let rhrSamples = dailySamples(
            metricID: .restingHeartRate,
            entries: snapshot.rhr,
            dateString: \.date,
            value: \.avgBpm,
            days: days
        )
        let hrv = trendDetail(
            metricID: .hrv,
            samples: hrvSamples,
            snapshot: snapshot,
            sourceCoverage: hrvCoverage,
            baseline: hrvBaseline(snapshot.recoveryBaseline, samples: hrvSamples, window: window)
        )
        let rhr = trendDetail(
            metricID: .restingHeartRate,
            samples: rhrSamples,
            snapshot: snapshot,
            sourceCoverage: rhrCoverage,
            baseline: rhrBaseline(snapshot.recoveryBaseline, samples: rhrSamples, window: window)
        )
        return TrendDetails(
            hrv: hrv,
            restingHeartRate: rhr,
            coverages: [hrvCoverage, rhrCoverage]
        )
    }

    private struct OvernightDetails {
        let respiratory: HealthMetricDetail
        let wrist: HealthMetricDetail
        let coverage: HealthSourceCoverage
        let notes: [String]
    }

    private static func overnightDetails(
        _ snapshot: HealthExplorerSnapshot,
        days: RecoveryDays
    ) -> OvernightDetails {
        let overnightCoverage = overnightSourceCoverage(snapshot: snapshot, days: days)
        let respiratorySamples = overnightSamples(
            metricID: .respiratoryRate,
            records: snapshot.overnightVitals,
            days: days
        )
        let wristSamples = overnightSamples(
            metricID: .wristTemperature,
            records: snapshot.overnightVitals,
            days: days
        )
        let wristContext = HealthExplorerWristBaselineReducer.context(
            snapshot: snapshot,
            samples: wristSamples
        )
        let respiratory = overnightDetail(
            metricID: .respiratoryRate,
            samples: respiratorySamples,
            snapshot: snapshot,
            sourceCoverage: overnightCoverage
        )
        let wrist = overnightDetail(
            metricID: .wristTemperature,
            samples: wristSamples,
            snapshot: snapshot,
            sourceCoverage: overnightCoverage,
            baseline: wristContext.baseline,
            baselineComparison: wristContext.comparison,
            supplementary: wristContext.supplementary,
            notes: wristContext.notes
        )
        return OvernightDetails(
            respiratory: respiratory,
            wrist: wrist,
            coverage: overnightCoverage,
            notes: wristContext.notes
        )
    }

    private static func sleepDetail(
        snapshot: HealthExplorerSnapshot,
        nights: [HealthSleepNight]
    ) -> (detail: HealthMetricDetail, source: HealthSourceCoverage) {
        let window = snapshot.window
        let samples = nights.filter(\.isComplete).map { night -> HealthMetricSample in
            HealthMetricSample(
                id: "sleep-\(night.dateString)",
                metricID: .sleep,
                date: night.date,
                value: night.totalHours,
                sourceLabel: night.sourceLabel ?? "Apple Health",
                method: night.hasStageBreakdown ? "HealthKit sleep stages" : "HealthKit sleep duration",
                note: night.hasStageBreakdown ? nil : "Sleep-stage breakdown is unavailable for this night."
            )
        }
        let dates = nights.map(\.dateString)
        let currentNights = nights.filter { window.current.contains($0.date) }
        let source = HealthExplorerCoverageReducer.legacySource(
            source: .sleep,
            window: window,
            dates: dates,
            sampleCount: currentNights.count,
            sourceState: snapshot.sourceState(.sleep)
        )
        let granularity = HealthExplorerChartReducer.granularity(for: window.range)
        let compact = HealthExplorerChartReducer.movementPoints(
            metricID: .sleep,
            samples: samples,
            bounds: window.current,
            timeZone: window.timeZone,
            granularity: granularity,
            sampleNoun: "night"
        )
        let detailPoints = granularity == .day ? compact : HealthExplorerChartReducer.movementPoints(
            metricID: .sleep,
            samples: samples,
            bounds: window.current,
            timeZone: window.timeZone,
            granularity: .day,
            sampleNoun: "night"
        )
        let detail = HealthExplorerMetricSupport.build(
            metricID: .sleep,
            samples: samples,
            window: window,
            sourceState: snapshot.sourceState(.sleep),
            sourceCoverage: source,
            chartGranularity: granularity,
            compactChartPoints: compact,
            detailChartPoints: detailPoints,
            aggregateLabel: "Average per recorded night",
            sleepNights: Array(currentNights.reversed()),
            freshness: snapshot.freshness,
            notes: incompleteSleepNotes(currentNights)
        )
        return (detail, source)
    }

    private static func sleepNights(
        _ snapshot: HealthExplorerSnapshot,
        days: RecoveryDays
    ) -> [HealthSleepNight] {
        snapshot.sleep.compactMap { entry in
            guard let date = days.date(for: entry.date) else {
                return nil
            }
            return HealthSleepNight(
                date: date,
                dateString: entry.date,
                totalSleepMinutes: entry.totalSleepMinutes,
                coreMinutes: entry.coreMinutes,
                deepMinutes: entry.deepMinutes,
                remMinutes: entry.remMinutes,
                awakeMinutes: entry.awakeMinutes,
                sleepEfficiency: entry.sleepEfficiency,
                sourceLabel: "Apple Health"
            )
        }.sorted { $0.date < $1.date }
    }

    private static func dailySamples<T>(
        metricID: HealthMetricID,
        entries: [T],
        dateString: KeyPath<T, String>,
        value: KeyPath<T, Double>,
        days: RecoveryDays
    ) -> [HealthMetricSample] {
        entries.compactMap { entry in
            let day = entry[keyPath: dateString]
            guard let date = days.date(for: day) else {
                return nil
            }
            return HealthMetricSample(
                id: "\(metricID.rawValue)-\(day)",
                metricID: metricID,
                date: date,
                value: entry[keyPath: value],
                sourceLabel: "Apple Health",
                method: "Daily HealthKit aggregate"
            )
        }
    }

    private static func trendDetail(
        metricID: HealthMetricID,
        samples: [HealthMetricSample],
        snapshot: HealthExplorerSnapshot,
        sourceCoverage: HealthSourceCoverage,
        baseline: BaselineResult
    ) -> HealthMetricDetail {
        let granularity = HealthExplorerChartReducer.granularity(for: snapshot.window.range)
        let compact = compactTrendPoints(
            metricID: metricID,
            samples: samples,
            window: snapshot.window,
            granularity: granularity
        )
        return HealthExplorerMetricSupport.build(
            metricID: metricID,
            samples: samples,
            window: snapshot.window,
            sourceState: snapshot.sourceState(
                metricID == .hrv ? .hrv : .restingHeartRate
            ),
            sourceCoverage: sourceCoverage,
            chartGranularity: granularity,
            compactChartPoints: compact,
            baseline: baseline.baseline,
            baselineComparison: baseline.comparison,
            freshness: snapshot.freshness,
            notes: []
        )
    }

    private static func compactTrendPoints(
        metricID: HealthMetricID,
        samples: [HealthMetricSample],
        window: HealthRangeWindow,
        granularity: HealthChartGranularity
    ) -> [HealthChartPoint] {
        switch granularity {
        case .day, .reading:
            return HealthExplorerChartReducer.readingPoints(
                samples: HealthExplorerMetricSupport.currentSamples(samples, window: window),
                timeZone: window.timeZone
            )
        case .week, .month:
            return HealthExplorerChartReducer.movementPoints(
                metricID: metricID,
                samples: samples,
                bounds: window.current,
                timeZone: window.timeZone,
                granularity: granularity,
                sampleNoun: "reading"
            )
        }
    }

    private struct BaselineResult {
        let baseline: HealthMetricBaseline?
        let comparison: HealthMetricComparison?
    }

    private static func hrvBaseline(
        _ stored: HealthRecoveryBaseline?,
        samples: [HealthMetricSample],
        window: HealthRangeWindow
    ) -> BaselineResult {
        guard let stored, stored.hrvMedian > 0,
              let latest = latestSample(samples, window: window) else {
            return BaselineResult(baseline: nil, comparison: nil)
        }
        let difference = latest.value - stored.hrvMedian
        let percent = difference / stored.hrvMedian * 100
        let baseline = HealthMetricBaseline(
            label: "60-day median",
            value: stored.hrvMedian,
            difference: difference,
            percentDifference: percent,
            sourceNote: "Stored recovery baseline"
        )
        let comparison = HealthMetricComparison(
            kind: .baseline,
            label: "vs 60-day median",
            currentValue: latest.value,
            referenceValue: stored.hrvMedian,
            absoluteDifference: difference,
            percentDifference: percent
        )
        return BaselineResult(baseline: baseline, comparison: comparison)
    }

    private static func rhrBaseline(
        _ stored: HealthRecoveryBaseline?,
        samples: [HealthMetricSample],
        window: HealthRangeWindow
    ) -> BaselineResult {
        guard let stored, stored.rhrMedian > 0,
              let latest = latestSample(samples, window: window) else {
            return BaselineResult(baseline: nil, comparison: nil)
        }
        let difference = latest.value - stored.rhrMedian
        let baseline = HealthMetricBaseline(
            label: "60-day median",
            value: stored.rhrMedian,
            difference: difference,
            sourceNote: "Stored recovery baseline"
        )
        let comparison = HealthMetricComparison(
            kind: .baseline,
            label: "vs 60-day median",
            currentValue: latest.value,
            referenceValue: stored.rhrMedian,
            absoluteDifference: difference
        )
        return BaselineResult(baseline: baseline, comparison: comparison)
    }

    private static func latestSample(
        _ samples: [HealthMetricSample],
        window: HealthRangeWindow
    ) -> HealthMetricSample? {
        let current = HealthExplorerMetricSupport.currentSamples(samples, window: window)
        return HealthExplorerMetricSupport.latest(current) ?? HealthExplorerMetricSupport.latest(samples)
    }

    private static func overnightSamples(
        metricID: HealthMetricID,
        records: [OvernightVitalsRecord],
        days: RecoveryDays
    ) -> [HealthMetricSample] {
        records.compactMap { record in
            let value: Double?
            switch metricID {
            case .respiratoryRate:
                value = record.respiratoryRateMedianBreathsPerMin
            case .wristTemperature:
                value = record.wristTemperatureCelsius
            default:
                value = nil
            }
            guard let value,
                  let date = days.date(for: record.wakeDate) else {
                return nil
            }
            return HealthMetricSample(
                id: "\(metricID.rawValue)-\(record.wakeDate)",
                metricID: metricID,
                date: date,
                value: value,
                sourceLabel: record.sourceName ?? "Apple Watch",
                method: overnightMethod(metricID: metricID, record: record)
            )
        }
    }

    private static func overnightMethod(
        metricID: HealthMetricID,
        record: OvernightVitalsRecord
    ) -> String {
        switch metricID {
        case .respiratoryRate:
            let count = record.respiratoryRateSampleCount.map { "\($0) samples" } ?? "aggregate"
            return "Nightside respiratory median · \(count)"
        case .wristTemperature:
            return "Absolute overnight wrist temperature"
        default:
            return "Overnight vital"
        }
    }

    private static func overnightDetail(
        metricID: HealthMetricID,
        samples: [HealthMetricSample],
        snapshot: HealthExplorerSnapshot,
        sourceCoverage: HealthSourceCoverage,
        baseline: HealthMetricBaseline? = nil,
        baselineComparison: HealthMetricComparison? = nil,
        supplementary: [HealthMetricSupplementaryReading] = [],
        notes: [String] = []
    ) -> HealthMetricDetail {
        let granularity = HealthExplorerChartReducer.granularity(for: snapshot.window.range)
        let compact: [HealthChartPoint]
        switch granularity {
        case .day, .reading:
            compact = HealthExplorerChartReducer.readingPoints(
                samples: HealthExplorerMetricSupport.currentSamples(samples, window: snapshot.window),
                timeZone: snapshot.window.timeZone
            )
        case .week, .month:
            compact = HealthExplorerChartReducer.movementPoints(
                metricID: metricID,
                samples: samples,
                bounds: snapshot.window.current,
                timeZone: snapshot.window.timeZone,
                granularity: granularity,
                sampleNoun: "night"
            )
        }
        return HealthExplorerMetricSupport.build(
            metricID: metricID,
            samples: samples,
            window: snapshot.window,
            sourceState: snapshot.sourceState(.overnightVitals),
            sourceCoverage: sourceCoverage,
            chartGranularity: granularity,
            compactChartPoints: compact,
            baseline: baseline,
            baselineComparison: baselineComparison,
            supplementary: supplementary,
            freshness: snapshot.freshness,
            notes: notes
        )
    }

    private static func overnightSourceCoverage(
        snapshot: HealthExplorerSnapshot,
        days: RecoveryDays
    ) -> HealthSourceCoverage {
        let window = snapshot.window
        let count = snapshot.overnightVitals.filter { record in
            guard let date = days.date(for: record.wakeDate) else {
                return false
            }
            return window.current.contains(date)
        }.count
        return HealthExplorerCoverageReducer.historySource(
            source: .overnightVitals,
            window: window,
            status: snapshot.status,
            accessState: snapshot.accessState,
            sampleCount: count,
            sourceState: snapshot.sourceState(.overnightVitals)
        )
    }

    private static func legacyCoverage(
        source: HealthSourceKind,
        snapshot: HealthExplorerSnapshot,
        dates: [String],
        sampleCount: Int
    ) -> HealthSourceCoverage {
        HealthExplorerCoverageReducer.legacySource(
            source: source,
            window: snapshot.window,
            dates: dates,
            sampleCount: sampleCount,
            sourceState: snapshot.sourceState(source)
        )
    }

    private static func currentCount(
        dates: [String],
        window: HealthRangeWindow
    ) -> Int {
        dates.filter { window.current.contains(day: $0) }.count
    }

    private static func averageSleepHours(_ nights: [HealthSleepNight]) -> Double? {
        let complete = nights.filter(\.isComplete)
        guard !complete.isEmpty else { return nil }
        return complete.map(\.totalHours).reduce(0, +) / Double(complete.count)
    }

    private static func incompleteSleepNotes(_ nights: [HealthSleepNight]) -> [String] {
        let count = nights.filter { !$0.isComplete }.count
        guard count > 0 else { return [] }
        return ["\(count) sleep \(count == 1 ? "night was" : "nights were") incomplete and excluded from the nightly average."]
    }
}

// A single snapshot often has the same day in sleep, HRV, resting heart rate and
// overnight vitals. This lookup lives only for one synchronous reduction.
private final class RecoveryDays {
    private let timeZone: TimeZone
    private var dates: [String: Date] = [:]

    init(timeZone: TimeZone) {
        self.timeZone = timeZone
    }

    func date(for day: String) -> Date? {
        guard !Task.isCancelled else { return nil }
        if let date = dates[day] { return date }
        let date = HealthHistoryDates.parseDay(day, timeZone: timeZone)
        dates[day] = date
        return date
    }
}
