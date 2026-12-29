import Foundation

extension HealthExplorerModel {
    func publish(
        category: HealthCategory,
        snapshot: HealthExplorerSnapshot
    ) {
        switch category {
        case .overview:
            let reduction = HealthExplorerMetricsReducer.reduce(
                metrics: Set(pinStore.pins),
                snapshot: snapshot
            )
            mergeMetricDetails(reduction, snapshot: snapshot, metrics: pinStore.pins)
            overviewData = HealthExplorerOverviewReducer.reduce(
                snapshot: snapshot,
                pins: pinStore.pins
            )
        case .training:
            trainingData = HealthExplorerTrainingReducer.reduce(snapshot)
        case .recovery:
            let recovery = HealthExplorerRecoveryReducer.reduce(snapshot)
            recoveryData = recovery
            let values = [
                recovery.sleep, recovery.hrv, recovery.restingHeartRate,
                recovery.respiratoryRate, recovery.wristTemperature,
            ]
            for detail in values { metricDetails[detail.metricID] = detail }
        case .body:
            let body = HealthExplorerBodyReducer.reduce(snapshot)
            bodyData = body
            metricDetails[.weight] = body.weight
            metricDetails[.bodyFat] = body.bodyFat
            metricDetails[.leanMass] = body.leanMass
        case .cardio:
            let cardio = HealthExplorerCardioReducer.reduce(snapshot)
            cardioData = cardio
            let values = [
                cardio.steps, cardio.walkingMinutes, cardio.heartRateRecovery,
                cardio.cardioFitness, cardio.cyclingVO2Max,
            ]
            for detail in values { metricDetails[detail.metricID] = detail }
        }
        loadedCategories.insert(category)
    }

    func publish(
        metrics: Set<HealthMetricID>,
        snapshot: HealthExplorerSnapshot
    ) {
        let reduction = HealthExplorerMetricsReducer.reduce(
            metrics: metrics,
            snapshot: snapshot
        )
        let ordered = metrics.sorted { $0.rawValue < $1.rawValue }
        mergeMetricDetails(reduction, snapshot: snapshot, metrics: ordered)
        if selectedCategory == .overview, let overviewData {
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
    }

    private func mergeMetricDetails(
        _ reduction: HealthExplorerMetricReduction,
        snapshot: HealthExplorerSnapshot,
        metrics: [HealthMetricID]
    ) {
        for metric in metrics {
            metricDetails[metric] = reduction.details[metric]
                ?? HealthExplorerMetricsReducer.placeholderDetail(
                    metricID: metric,
                    snapshot: snapshot
                )
        }
    }
}
