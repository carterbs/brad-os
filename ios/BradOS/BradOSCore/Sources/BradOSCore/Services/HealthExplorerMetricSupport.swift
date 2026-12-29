import Foundation

enum HealthExplorerMetricSupport {
    static func currentSamples(
        _ samples: [HealthMetricSample],
        window: HealthRangeWindow
    ) -> [HealthMetricSample] {
        samples.filter { window.current.contains($0.date) }
            .sorted { compareSamples($0, $1) }
    }

    static func previousSamples(
        _ samples: [HealthMetricSample],
        window: HealthRangeWindow
    ) -> [HealthMetricSample] {
        samples.filter { window.previous.contains($0.date) }
            .sorted { compareSamples($0, $1) }
    }

    static func latest(_ samples: [HealthMetricSample]) -> HealthMetricSample? {
        samples.max { compareSamples($0, $1) }
    }

    static func average(_ samples: [HealthMetricSample]) -> Double? {
        guard !samples.isEmpty else { return nil }
        return samples.map(\.value).reduce(0, +) / Double(samples.count)
    }

    static func build(
        metricID: HealthMetricID,
        samples: [HealthMetricSample],
        window: HealthRangeWindow,
        sourceState: HealthSourceState,
        sourceCoverage: HealthSourceCoverage,
        chartGranularity: HealthChartGranularity = .reading,
        compactChartPoints: [HealthChartPoint]? = nil,
        detailChartPoints: [HealthChartPoint]? = nil,
        aggregateValue: Double? = nil,
        aggregateLabel: String? = nil,
        baseline: HealthMetricBaseline? = nil,
        baselineComparison: HealthMetricComparison? = nil,
        supplementary: [HealthMetricSupplementaryReading] = [],
        sleepNights: [HealthSleepNight] = [],
        bodyComposition: HealthBodyCompositionBreakdown? = nil,
        allowPriorComparison: Bool = true,
        freshness: HealthFreshness? = nil,
        notes: [String] = []
    ) -> HealthMetricDetail {
        assemble(
            HealthMetricBuildInput(
                metricID: metricID,
                samples: samples,
                window: window,
                sourceState: sourceState,
                sourceCoverage: sourceCoverage,
                compactChartPoints: compactChartPoints,
                detailChartPoints: detailChartPoints,
                aggregateValue: aggregateValue,
                aggregateLabel: aggregateLabel,
                baseline: baseline,
                baselineComparison: baselineComparison,
                supplementary: supplementary,
                sleepNights: sleepNights,
                bodyComposition: bodyComposition,
                allowPriorComparison: allowPriorComparison,
                freshness: freshness,
                notes: notes
            )
        )
    }

    private struct HealthMetricBuildInput {
        let metricID: HealthMetricID
        let samples: [HealthMetricSample]
        let window: HealthRangeWindow
        let sourceState: HealthSourceState
        let sourceCoverage: HealthSourceCoverage
        let compactChartPoints: [HealthChartPoint]?
        let detailChartPoints: [HealthChartPoint]?
        let aggregateValue: Double?
        let aggregateLabel: String?
        let baseline: HealthMetricBaseline?
        let baselineComparison: HealthMetricComparison?
        let supplementary: [HealthMetricSupplementaryReading]
        let sleepNights: [HealthSleepNight]
        let bodyComposition: HealthBodyCompositionBreakdown?
        let allowPriorComparison: Bool
        let freshness: HealthFreshness?
        let notes: [String]
    }

    private struct ResolvedSummary {
        let summary: HealthMetricSummary
        let detailPoints: [HealthChartPoint]
    }

    private static func assemble(
        _ input: HealthMetricBuildInput
    ) -> HealthMetricDetail {
        let current = currentSamples(input.samples, window: input.window)
        let previous = previousSamples(input.samples, window: input.window)
        let aggregate = resolvedAggregate(
            metricID: input.metricID,
            current: current,
            providedValue: input.aggregateValue,
            providedLabel: input.aggregateLabel
        )
        let prior = input.allowPriorComparison
            ? makePriorComparison(
                metricID: input.metricID,
                current: current,
                previous: previous,
                currentAggregate: aggregate.value,
                window: input.window
            )
            : nil
        let comparison = input.baselineComparison ?? prior
        let coverage = metricCoverage(
            metricID: input.metricID,
            current: current,
            window: input.window,
            sourceState: input.sourceState,
            sourceCoverage: input.sourceCoverage
        )
        let resolved = resolvedSummary(
            input,
            current: current,
            aggregate: aggregate,
            comparison: comparison,
            coverage: coverage
        )
        let effectiveFreshness = input.freshness
            ?? makeFreshness(window: input.window, sourceState: input.sourceState)
        let provenance = makeProvenance(
            selected: latest(current) ?? latest(input.samples),
            sourceLabels: sourceLabels(input.samples),
            freshness: effectiveFreshness,
            coverageNote: coverage.note
        )
        return HealthMetricDetail(
            metricID: input.metricID,
            summary: resolved.summary,
            chartPoints: resolved.detailPoints,
            samples: Array(current.reversed()),
            baseline: input.baseline,
            comparison: comparison,
            supplementary: input.supplementary,
            coverage: coverage,
            provenance: provenance,
            sleepNights: input.sleepNights,
            bodyComposition: input.bodyComposition
        )
    }

    private static func resolvedSummary(
        _ input: HealthMetricBuildInput,
        current: [HealthMetricSample],
        aggregate: (value: Double?, label: String?),
        comparison: HealthMetricComparison?,
        coverage: HealthMetricCoverage
    ) -> ResolvedSummary {
        let latestCurrent = latest(current)
        let latestAvailable = latest(input.samples)
        let state = displayState(DisplayStateInput(
            metricID: input.metricID,
            current: current,
            latestAvailable: latestAvailable,
            sourceState: input.sourceState,
            coverage: coverage
        ))
        let detailPoints = input.detailChartPoints
            ?? HealthExplorerChartReducer.readingPoints(
                samples: input.samples,
                timeZone: input.window.timeZone
            )
        let compactPoints = input.compactChartPoints
            ?? HealthExplorerChartReducer.readingPoints(
                samples: current,
                timeZone: input.window.timeZone
            )
        let labels = sourceLabels(input.samples)
        let summary = HealthMetricSummary(
            metricID: input.metricID,
            state: state,
            latest: latestCurrent,
            latestAvailable: latestAvailable,
            isLatestOutsideSelectedRange: latestCurrent == nil && latestAvailable != nil,
            aggregateValue: aggregate.value,
            aggregateLabel: aggregate.label,
            comparison: comparison,
            baseline: input.baseline,
            supplementary: input.supplementary,
            sourceSummary: labels.isEmpty ? nil : labels.joined(separator: ", "),
            coverage: coverage,
            chartPoints: compactPoints,
            note: input.notes.first ?? coverage.note
        )
        return ResolvedSummary(summary: summary, detailPoints: detailPoints)
    }

    private static func resolvedAggregate(
        metricID: HealthMetricID,
        current: [HealthMetricSample],
        providedValue: Double?,
        providedLabel: String?
    ) -> (value: Double?, label: String?) {
        switch metricID.aggregation {
        case .latestReading:
            return (providedValue, providedLabel)
        case .averagePerRecordedNight:
            return (providedValue ?? average(current.filter(\.isCompleteNight)), providedLabel ?? "Average per recorded night")
        case .averagePerCoveredDay:
            return (providedValue ?? average(current), providedLabel ?? "Average per covered day")
        }
    }

    private static func makeProvenance(
        selected: HealthMetricSample?,
        sourceLabels: [String],
        freshness: HealthFreshness,
        coverageNote: String?
    ) -> HealthMetricProvenance {
        HealthMetricProvenance(
            sourceLabels: sourceLabels,
            method: selected?.method,
            derivation: derivationNote(selected: selected),
            freshness: freshness,
            coverageNote: coverageNote
        )
    }

    static func metricCoverage(
        metricID: HealthMetricID,
        current: [HealthMetricSample],
        window: HealthRangeWindow,
        sourceState: HealthSourceState,
        sourceCoverage: HealthSourceCoverage
    ) -> HealthMetricCoverage {
        if case .failed(let message) = sourceState {
            return HealthMetricCoverage(
                state: .unavailable,
                sampleCount: current.count,
                requestedDayCount: window.current.dayCount,
                note: message
            )
        }
        if sourceState == .notEnrolled || sourceState == .unavailable {
            return HealthMetricCoverage(
                state: .unavailable,
                sampleCount: 0,
                requestedDayCount: window.current.dayCount,
                note: sourceCoverage.note
            )
        }
        let currentDays = Set(current.map { HealthHistoryDates.dayString(from: $0.date, timeZone: window.timeZone) })
        let coveredDays = currentDays.count
        let state: HealthMetricCoverageState
        switch sourceCoverage.state {
        case .full:
            state = current.isEmpty ? .none : .full
        case .partial:
            state = current.isEmpty ? .none : .partial
        case .none:
            state = current.isEmpty ? .none : .partial
        }
        if metricID.aggregation == .averagePerCoveredDay && state != .none {
            return HealthMetricCoverage(
                state: state,
                sampleCount: current.count,
                coveredDayCount: coveredDays,
                requestedDayCount: window.current.dayCount,
                firstDate: current.first?.date,
                lastDate: current.last?.date,
                note: sourceCoverage.note
            )
        }
        return HealthMetricCoverage(
            state: state,
            sampleCount: current.count,
            coveredDayCount: coveredDays,
            requestedDayCount: window.current.dayCount,
            firstDate: current.first?.date,
            lastDate: current.last?.date,
            note: sourceCoverage.note
        )
    }

    static func compareSamples(
        _ lhs: HealthMetricSample,
        _ rhs: HealthMetricSample
    ) -> Bool {
        if lhs.date != rhs.date { return lhs.date < rhs.date }
        return lhs.id < rhs.id
    }

    private static func aggregateValue(
        metricID: HealthMetricID,
        samples: [HealthMetricSample]
    ) -> Double? {
        switch metricID.aggregation {
        case .latestReading:
            return latest(samples)?.value
        case .averagePerRecordedNight:
            return average(samples.filter(\.isCompleteNight))
        case .averagePerCoveredDay:
            return average(samples)
        }
    }

    private static func makePriorComparison(
        metricID: HealthMetricID,
        current: [HealthMetricSample],
        previous: [HealthMetricSample],
        currentAggregate: Double?,
        window: HealthRangeWindow
    ) -> HealthMetricComparison? {
        guard let currentValue = comparisonValue(
            metricID: metricID,
            samples: current,
            aggregate: currentAggregate
        ), let referenceValue = comparisonValue(
            metricID: metricID,
            samples: previous,
            aggregate: aggregateValue(metricID: metricID, samples: previous)
        ) else {
            return nil
        }
        guard hasComparableCoverage(
            metricID: metricID,
            current: current,
            previous: previous,
            dayCount: window.current.dayCount,
            timeZone: window.timeZone
        ) else {
            return nil
        }
        let difference = currentValue - referenceValue
        let percent = referenceValue == 0 ? nil : (difference / referenceValue) * 100
        return HealthMetricComparison(
            kind: .priorPeriod,
            label: priorPeriodLabel(window: window),
            currentValue: currentValue,
            referenceValue: referenceValue,
            absoluteDifference: difference,
            percentDifference: percent,
            referenceStartDate: window.previous.start,
            referenceEndDate: window.previous.inclusiveEnd
        )
    }

    private static func comparisonValue(
        metricID: HealthMetricID,
        samples: [HealthMetricSample],
        aggregate: Double?
    ) -> Double? {
        switch metricID.aggregation {
        case .latestReading:
            return latest(samples)?.value
        case .averagePerRecordedNight, .averagePerCoveredDay:
            return aggregate
        }
    }

    private static func hasComparableCoverage(
        metricID: HealthMetricID,
        current: [HealthMetricSample],
        previous: [HealthMetricSample],
        dayCount: Int,
        timeZone: TimeZone
    ) -> Bool {
        guard !current.isEmpty, !previous.isEmpty else { return false }
        switch metricID.aggregation {
        case .latestReading:
            return true
        case .averagePerRecordedNight, .averagePerCoveredDay:
            let minimum = max(1, Int(ceil(Double(dayCount) / 2.0)))
            let currentDays = Set(current.map { HealthHistoryDates.dayString(from: $0.date, timeZone: timeZone) }).count
            let previousDays = Set(previous.map { HealthHistoryDates.dayString(from: $0.date, timeZone: timeZone) }).count
            return currentDays >= minimum && previousDays >= minimum
        }
    }

    private static func priorPeriodLabel(window: HealthRangeWindow) -> String {
        "vs previous \(window.current.dayCount) days"
    }

    private struct DisplayStateInput {
        let metricID: HealthMetricID
        let current: [HealthMetricSample]
        let latestAvailable: HealthMetricSample?
        let sourceState: HealthSourceState
        let coverage: HealthMetricCoverage
    }

    private static func displayState(
        _ input: DisplayStateInput
    ) -> HealthMetricDisplayState {
        let metricID = input.metricID
        let current = input.current
        let latestAvailable = input.latestAvailable
        let sourceState = input.sourceState
        let coverage = input.coverage
        if sourceState == .notEnrolled { return .notEnrolled }
        if sourceState == .unavailable { return .unavailable }
        if case .failed(let message) = sourceState { return .failed(message) }
        if current.isEmpty {
            return latestAvailable == nil ? .empty : .stale
        }
        if coverage.state == .partial { return .partial }
        let zeroMetrics: Set<HealthMetricID> = [.steps, .walkingMinutes]
        if zeroMetrics.contains(metricID), current.allSatisfy({ $0.value == 0 }) {
            return .knownZero
        }
        return .available
    }

    private static func sourceLabels(_ samples: [HealthMetricSample]) -> [String] {
        var seen = Set<String>()
        var labels: [String] = []
        for sample in samples.reversed() {
            guard let label = sample.sourceLabel, !label.isEmpty, seen.insert(label).inserted else {
                continue
            }
            labels.append(label)
        }
        return labels
    }

    private static func derivationNote(selected: HealthMetricSample?) -> String? {
        guard let selected else { return nil }
        if selected.isDerived {
            return selected.method ?? "Derived from a paired same-source weigh-in"
        }
        return selected.method
    }

    private static func makeFreshness(
        window: HealthRangeWindow,
        sourceState: HealthSourceState
    ) -> HealthFreshness {
        let state: HealthFreshnessState
        if sourceState == .notEnrolled || sourceState == .unavailable {
            state = .unavailable
        } else if case .failed = sourceState {
            state = .unavailable
        } else {
            state = .fresh
        }
        return HealthFreshness(
            state: state,
            lastSyncedAt: nil,
            lastSyncedAtString: nil,
            reportingTimeZoneIdentifier: window.timeZoneIdentifier,
            sourceSummary: "Bounded history read"
        )
    }
}

private extension HealthMetricSample {
    var isCompleteNight: Bool {
        metricID != .sleep || value > 0
    }
}
