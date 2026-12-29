import Foundation

struct HealthExplorerMetricReduction {
    let details: [HealthMetricID: HealthMetricDetail]
    let coverages: [HealthSourceKind: HealthSourceCoverage]
    let notes: [String]
}

enum HealthExplorerMetricsReducer {
    static func reduce(
        metrics: Set<HealthMetricID>,
        snapshot: HealthExplorerSnapshot
    ) -> HealthExplorerMetricReduction {
        var details: [HealthMetricID: HealthMetricDetail] = [:]
        var coverages: [HealthSourceKind: HealthSourceCoverage] = [:]
        var notes: [String] = []
        if metrics.contains(where: { $0.category == .recovery }) {
            let recovery = HealthExplorerRecoveryReducer.reduce(snapshot)
            let values = [
                recovery.sleep, recovery.hrv, recovery.restingHeartRate,
                recovery.respiratoryRate, recovery.wristTemperature,
            ]
            for detail in values { details[detail.metricID] = detail }
            mergeCoverage(recovery.coverage, into: &coverages)
            notes.append(contentsOf: recovery.notes)
        }
        if metrics.contains(where: { $0.category == .body }) {
            let body = HealthExplorerBodyReducer.reduce(snapshot)
            details[.weight] = body.weight
            details[.bodyFat] = body.bodyFat
            details[.leanMass] = body.leanMass
            mergeCoverage(body.coverage, into: &coverages)
            notes.append(contentsOf: body.notes)
        }
        if metrics.contains(where: { $0.category == .cardio }) {
            let cardio = HealthExplorerCardioReducer.reduce(snapshot)
            let values = [
                cardio.steps, cardio.walkingMinutes, cardio.heartRateRecovery,
                cardio.cardioFitness, cardio.cyclingVO2Max,
            ]
            for detail in values { details[detail.metricID] = detail }
            mergeCoverage(cardio.coverage, into: &coverages)
            notes.append(contentsOf: cardio.notes)
        }
        return HealthExplorerMetricReduction(
            details: details,
            coverages: coverages,
            notes: Array(Set(notes)).sorted()
        )
    }

    static func placeholderDetail(
        metricID: HealthMetricID,
        snapshot: HealthExplorerSnapshot
    ) -> HealthMetricDetail {
        let source = sourceKind(for: metricID)
        let coverage = HealthSourceCoverage(
            source: source,
            state: .none,
            requestedStartDay: snapshot.window.current.startDay,
            requestedEndDay: snapshot.window.current.endDay,
            note: "Metric data was not loaded for the selected view."
        )
        return HealthExplorerMetricSupport.build(
            metricID: metricID,
            samples: [],
            window: snapshot.window,
            sourceState: .unavailable,
            sourceCoverage: coverage,
            chartGranularity: .reading,
            freshness: snapshot.freshness,
            notes: [coverage.note].compactMap { $0 }
        )
    }

    private static func mergeCoverage(
        _ coverage: HealthDataCoverage,
        into target: inout [HealthSourceKind: HealthSourceCoverage]
    ) {
        for source in coverage.sources {
            target[source.source] = source
        }
    }

    static func sourceKind(for metricID: HealthMetricID) -> HealthSourceKind {
        switch metricID {
        case .weight: return .weight
        case .sleep: return .sleep
        case .hrv: return .hrv
        case .restingHeartRate: return .restingHeartRate
        case .respiratoryRate, .wristTemperature: return .overnightVitals
        case .bodyFat, .leanMass, .heartRateRecovery, .cardioFitness: return .measurements
        case .steps, .walkingMinutes: return .dailyMovement
        case .cyclingVO2Max: return .cyclingVO2Max
        }
    }
}

enum HealthExplorerOverviewReducer {
    static func reduce(
        snapshot: HealthExplorerSnapshot,
        pins: [HealthMetricID]
    ) -> HealthOverviewData {
        let metrics = HealthExplorerMetricsReducer.reduce(
            metrics: Set(pins),
            snapshot: snapshot
        )
        let training = HealthExplorerTrainingReducer.reduce(snapshot)
        let pinnedDetails = pins.map { metricID in
            metrics.details[metricID]
                ?? HealthExplorerMetricsReducer.placeholderDetail(
                    metricID: metricID,
                    snapshot: snapshot
                )
        }
        let pinnedSources = Set(pins.map { HealthExplorerMetricsReducer.sourceKind(for: $0) })
        let filteredMetrics = metrics.coverages.filter { pinnedSources.contains($0.key) }
        let sources = mergedSourceCoverages(
            metrics: filteredMetrics,
            training: training.coverage
        )
        let pinnedNotes = pinnedDetails.flatMap { detail in
            [detail.summary.note, detail.coverage.note].compactMap { $0 }
        }
        let coverage = HealthExplorerCoverageReducer.combined(
            window: snapshot.window,
            sources: sources,
            notes: snapshot.notes + pinnedNotes + training.notes
        )
        let state = overviewState(
            snapshot: snapshot,
            pinnedDetails: pinnedDetails,
            training: training,
            coverage: coverage
        )
        return HealthOverviewData(
            window: snapshot.window,
            pinnedMetrics: pinnedDetails.map(\.summary),
            trainingSummary: training.summary,
            latestActivity: training.latestActivity,
            freshness: snapshot.freshness,
            coverage: coverage,
            state: state,
            notes: coverage.notes
        )
    }

    private static func mergedSourceCoverages(
        metrics: [HealthSourceKind: HealthSourceCoverage],
        training: HealthDataCoverage
    ) -> [HealthSourceCoverage] {
        var combined = metrics
        for source in training.sources {
            combined[source.source] = source
        }
        return combined.values.sorted { $0.source.rawValue < $1.source.rawValue }
    }

    private static func overviewState(
        snapshot: HealthExplorerSnapshot,
        pinnedDetails: [HealthMetricDetail],
        training: HealthTrainingData,
        coverage: HealthDataCoverage
    ) -> HealthSourceState {
        let states = Array(snapshot.sourceStates.values)
        let failures = states.filter(isFailure)
        if !states.isEmpty && failures.count == states.count {
            if case .failed(let message) = failures[0] { return .failed(message) }
            return .unavailable
        }
        if !failures.isEmpty { return .partial }
        let hasContent = pinnedDetails.contains { $0.summary.latestAvailable != nil }
            || training.summary != nil
            || training.latestActivity != nil
        if !hasContent && coverage.overallState == .none { return .empty }
        return .available
    }

    private static func isFailure(_ state: HealthSourceState) -> Bool {
        switch state {
        case .failed, .unavailable, .notEnrolled: return true
        default: return false
        }
    }
}
