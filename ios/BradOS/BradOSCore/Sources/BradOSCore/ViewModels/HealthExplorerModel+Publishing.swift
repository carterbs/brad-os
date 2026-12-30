import Foundation

/// A complete immutable result crosses back to the main actor only after calculation.
enum HealthExplorerPresentation: Sendable {
    case overview(HealthOverviewData, HealthExplorerMetricReduction)
    case training(HealthTrainingData)
    case recovery(HealthRecoveryData)
    case body(HealthBodyData)
    case cardio(HealthCardioData)
    case detail(HealthExplorerMetricReduction, Set<HealthMetricID>)

    #if compiler(>=6.2)
    @concurrent
    #endif
    static func prepare(
        category: HealthCategory,
        pins: [HealthMetricID],
        metrics: Set<HealthMetricID>?,
        snapshot: HealthExplorerSnapshot
    ) async throws -> Self {
        try Task.checkCancellation()
        if let metrics {
            return .detail(HealthExplorerMetricsReducer.reduce(metrics: metrics, snapshot: snapshot), metrics)
        }
        switch category {
        case .overview:
            let reduction = HealthExplorerMetricsReducer.reduce(metrics: Set(pins), snapshot: snapshot)
            try Task.checkCancellation()
            let training = try HealthExplorerTrainingReducer.reduceCancellable(snapshot)
            try Task.checkCancellation()
            let overview = HealthExplorerOverviewReducer.reduce(
                snapshot: snapshot,
                pins: pins,
                metrics: reduction,
                training: training
            )
            return .overview(overview, reduction)
        case .training:
            return .training(try HealthExplorerTrainingReducer.reduceCancellable(snapshot))
        case .recovery:
            return .recovery(HealthExplorerRecoveryReducer.reduce(snapshot))
        case .body:
            return .body(HealthExplorerBodyReducer.reduce(snapshot))
        case .cardio:
            return .cardio(HealthExplorerCardioReducer.reduce(snapshot))
        }
    }
}

extension HealthExplorerModel {
    func publish(_ result: HealthExplorerPresentation, snapshot: HealthExplorerSnapshot) {
        switch result {
        case .overview(let overview, let reduction):
            mergeMetricDetails(reduction, snapshot: snapshot, metrics: pinStore.pins)
            overviewData = overview
        case .training(let training):
            trainingData = training
        case .recovery(let recovery):
            recoveryData = recovery
            mergeDetails([
                recovery.sleep, recovery.hrv, recovery.restingHeartRate,
                recovery.respiratoryRate, recovery.wristTemperature,
            ])
        case .body(let body):
            bodyData = body
            mergeDetails([body.weight, body.bodyFat, body.leanMass])
        case .cardio(let cardio):
            cardioData = cardio
            mergeDetails([
                cardio.steps, cardio.walkingMinutes, cardio.heartRateRecovery,
                cardio.cardioFitness, cardio.cyclingVO2Max,
            ])
        case .detail(let reduction, let metrics):
            mergeMetricDetails(reduction, snapshot: snapshot, metrics: Array(metrics))
            updatePinnedSummaries(snapshot: snapshot)
        }
    }

    private func updatePinnedSummaries(snapshot: HealthExplorerSnapshot) {
        guard selectedCategory == .overview, let overviewData else { return }
        let pinned = pinStore.pins.compactMap { metricDetails[$0] }
        self.overviewData = HealthOverviewData(
            window: snapshot.window,
            pinnedMetrics: pinned.map(\.summary),
            trainingSummary: overviewData.trainingSummary,
            latestActivity: overviewData.latestActivity,
            freshness: snapshot.freshness,
            coverage: overviewData.coverage,
            state: overviewData.state,
            notes: overviewData.notes
        )
    }

    private func mergeMetricDetails(
        _ reduction: HealthExplorerMetricReduction,
        snapshot: HealthExplorerSnapshot,
        metrics: [HealthMetricID]
    ) {
        mergeDetails(metrics.map { metric in
            reduction.details[metric] ?? HealthExplorerMetricsReducer.placeholderDetail(
                metricID: metric,
                snapshot: snapshot
            )
        })
    }

    private func mergeDetails(_ details: [HealthMetricDetail]) {
        var updated = metricDetails
        for detail in details { updated[detail.metricID] = detail }
        metricDetails = updated
    }
}
