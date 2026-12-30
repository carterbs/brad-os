import Foundation

struct HealthDataNeeds: Equatable, Sendable {
    var dailyMovement = false
    var workouts = false
    var measurements = false
    var overnightVitals = false
    var legacyActivities = false
    var hrv = false
    var rhr = false
    var sleep = false
    var weight = false
    var recoveryBaseline = false
    var trainingSummary = false
    var trainingCalendar = false
    var cyclingVO2Max = false

    static func forCategory(
        _ category: HealthCategory,
        pins: [HealthMetricID]
    ) -> HealthDataNeeds {
        switch category {
        case .overview:
            var needs = HealthDataNeeds()
            needs.trainingSummary = true
            needs.trainingCalendar = true
            needs.workouts = true
            needs.legacyActivities = true
            for pin in pins {
                needs.merge(HealthDataNeeds.forMetric(pin))
            }
            return needs
        case .training:
            return HealthDataNeeds(
                workouts: true,
                legacyActivities: true,
                trainingSummary: true,
                trainingCalendar: true
            )
        case .recovery:
            return HealthDataNeeds(
                overnightVitals: true,
                hrv: true,
                rhr: true,
                sleep: true,
                recoveryBaseline: true
            )
        case .body:
            return HealthDataNeeds(measurements: true, weight: true)
        case .cardio:
            return HealthDataNeeds(
                dailyMovement: true,
                workouts: true,
                measurements: true,
                cyclingVO2Max: true
            )
        }
    }

    static func forMetric(_ metric: HealthMetricID) -> HealthDataNeeds {
        var needs = HealthDataNeeds()
        switch metric {
        case .weight:
            needs.weight = true
        case .sleep:
            needs.sleep = true
        case .hrv:
            needs.hrv = true
            needs.recoveryBaseline = true
        case .restingHeartRate:
            needs.rhr = true
            needs.recoveryBaseline = true
        case .bodyFat, .leanMass:
            needs.measurements = true
        case .respiratoryRate, .wristTemperature:
            needs.overnightVitals = true
        case .steps, .walkingMinutes:
            needs.dailyMovement = true
        case .heartRateRecovery, .cardioFitness:
            needs.measurements = true
            needs.workouts = true
        case .cyclingVO2Max:
            needs.cyclingVO2Max = true
        }
        return needs
    }

    static func forMetrics(_ metrics: Set<HealthMetricID>) -> HealthDataNeeds {
        metrics.reduce(into: HealthDataNeeds()) { result, metric in
            result.merge(HealthDataNeeds.forMetric(metric))
        }
    }

    mutating func merge(_ other: HealthDataNeeds) {
        dailyMovement = dailyMovement || other.dailyMovement
        workouts = workouts || other.workouts
        measurements = measurements || other.measurements
        overnightVitals = overnightVitals || other.overnightVitals
        legacyActivities = legacyActivities || other.legacyActivities
        hrv = hrv || other.hrv
        rhr = rhr || other.rhr
        sleep = sleep || other.sleep
        weight = weight || other.weight
        recoveryBaseline = recoveryBaseline || other.recoveryBaseline
        trainingSummary = trainingSummary || other.trainingSummary
        trainingCalendar = trainingCalendar || other.trainingCalendar
        cyclingVO2Max = cyclingVO2Max || other.cyclingVO2Max
    }
}

struct HealthExplorerSourceFailure: Equatable, Sendable {
    let message: String
    let isUnavailable: Bool
}

enum HealthExplorerSourceOutcome<Value: Sendable>: Sendable {
    case success(Value)
    case failure(HealthExplorerSourceFailure)

    var value: Value? {
        if case .success(let value) = self { return value }
        return nil
    }

    var failure: HealthExplorerSourceFailure? {
        if case .failure(let failure) = self { return failure }
        return nil
    }
}

struct HealthExplorerLoadContext: Sendable {
    let status: HealthHistorySyncStatus?
    let statusError: String?
    let accessState: HealthHistoryAccessState
    let window: HealthRangeWindow
    let freshness: HealthFreshness
}

struct FetchedHistorySources: Sendable {
    let dailyMovement: HealthExplorerSourceOutcome<[DailyMovementRecord]>
    let workouts: HealthExplorerSourceOutcome<[ImportedWorkoutRecord]>
    let measurements: HealthExplorerSourceOutcome<[DiscreteMeasurementRecord]>
    let overnightVitals: HealthExplorerSourceOutcome<[OvernightVitalsRecord]>
    let legacyActivities: HealthExplorerSourceOutcome<LegacyActivitiesResponse>
}

struct FetchedLegacySources: Sendable {
    let hrv: HealthExplorerSourceOutcome<[HRVHistoryEntry]>
    let rhr: HealthExplorerSourceOutcome<[RHRHistoryEntry]>
    let sleep: HealthExplorerSourceOutcome<[SleepHistoryEntry]>
    let weight: HealthExplorerSourceOutcome<[HealthWeightRecord]>
    let baseline: HealthExplorerSourceOutcome<HealthRecoveryBaseline?>
}

struct FetchedTrainingSources: Sendable {
    let summary: HealthExplorerSourceOutcome<HealthTrainingSummary>
    let calendar: HealthExplorerSourceOutcome<HealthTrainingCalendar>
    let cyclingVO2Max: HealthExplorerSourceOutcome<[HealthCyclingVO2MaxRecord]>
}

struct FetchedHealthSources: Sendable {
    let history: FetchedHistorySources
    let legacy: FetchedLegacySources
    let training: FetchedTrainingSources
}

private struct HistorySourceKeys {
    let daily: HealthExplorerCacheKey
    let workouts: HealthExplorerCacheKey
    let measurements: HealthExplorerCacheKey
    let overnight: HealthExplorerCacheKey
    let legacy: HealthExplorerCacheKey

    init(
        historyBounds: HealthDateBounds,
        overnightBounds: HealthDateBounds,
        context: HealthExplorerLoadContext,
        scope: HealthExplorerScope,
        generation: Int
    ) {
        daily = Self.key(.dailyMovement, historyBounds, context, scope, generation)
        workouts = Self.key(.workouts, historyBounds, context, scope, generation)
        measurements = Self.key(.measurements, historyBounds, context, scope, generation)
        overnight = Self.key(.overnightVitals, overnightBounds, context, scope, generation)
        legacy = Self.key(.legacyActivities, historyBounds, context, scope, generation)
    }

    private static func key(
        _ slot: HealthExplorerCacheSlot,
        _ bounds: HealthDateBounds,
        _ context: HealthExplorerLoadContext,
        _ scope: HealthExplorerScope,
        _ generation: Int
    ) -> HealthExplorerCacheKey {
        HealthExplorerCacheKey(
            scope: scope,
            range: context.window.range,
            startDay: bounds.startDay,
            endDay: bounds.endDay,
            timeZoneIdentifier: context.window.timeZoneIdentifier,
            generation: generation,
            slot: slot
        )
    }
}

extension HealthExplorerModel {
    func fetchContext(requestID: Int) async throws -> HealthExplorerLoadContext {
        let now = nowProvider()
        let initialWindow = HealthRangeCalendar.window(
            for: selectedRange,
            endingOn: now,
            timeZone: reportingTimeZone
        )
        let statusResult = try await loadStatus(initialWindow: initialWindow)
        guard requestID == loadRequestID else { throw CancellationError() }
        var effectiveZone = fallbackTimeZone ?? .current
        if case .failed = statusResult.accessState { effectiveZone = reportingTimeZone }
        if let identifier = statusResult.status?.reportingTimeZone,
           let zone = TimeZone(identifier: identifier) {
            effectiveZone = zone
        }
        let window = HealthRangeCalendar.window(
            for: selectedRange,
            endingOn: now,
            timeZone: effectiveZone
        )
        let freshness = HealthExplorerFreshnessReducer.make(
            status: statusResult.status,
            accessState: statusResult.accessState,
            now: now,
            timeZone: effectiveZone
        )
        return HealthExplorerLoadContext(
            status: statusResult.status,
            statusError: statusResult.statusError,
            accessState: statusResult.accessState,
            window: window,
            freshness: freshness
        )
    }

    private func loadStatus(
        initialWindow: HealthRangeWindow
    ) async throws -> (
        status: HealthHistorySyncStatus?,
        accessState: HealthHistoryAccessState,
        statusError: String?
    ) {
        guard loader.historyAPI != nil else {
            return (nil, .notConfigured, "Apple Health history is not configured on this server.")
        }
        let key = HealthExplorerCacheKey(
            scope: scope,
            range: selectedRange,
            startDay: initialWindow.current.startDay,
            endDay: initialWindow.current.endDay,
            timeZoneIdentifier: reportingTimeZone.identifier,
            generation: dataGeneration,
            slot: .status
        )
        do {
            let status = try await loader.fetchStatus(key: key)
            try Task.checkCancellation()
            return (status, Self.accessState(for: status), nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as APIError {
            return (nil, Self.accessState(for: error), Self.message(for: error))
        } catch {
            return (nil, .failed(error.localizedDescription), error.localizedDescription)
        }
    }

    func fetchSnapshot(
        needs: HealthDataNeeds,
        context: HealthExplorerLoadContext
    ) async throws -> HealthExplorerSnapshot {
        let fetched = try await fetchSources(needs: needs, context: context)
        return makeSnapshot(needs: needs, context: context, fetched: fetched)
    }

    private func fetchSources(
        needs: HealthDataNeeds,
        context: HealthExplorerLoadContext
    ) async throws -> FetchedHealthSources {
        let comparison = context.window.comparison
        let calendar = HealthHistoryDates.calendar(timeZone: context.window.timeZone)
        let lookbackStart = calendar.date(
            byAdding: .day,
            value: -365,
            to: context.window.current.endExclusive
        ) ?? comparison.start
        let historyBounds = HealthRangeCalendar.bounds(
            start: min(comparison.start, lookbackStart),
            endExclusive: context.window.current.endExclusive,
            timeZone: context.window.timeZone
        )
        let baselineStart = calendar.date(
            byAdding: .day,
            value: -35,
            to: comparison.start
        ) ?? comparison.start
        let overnightLookback = calendar.date(
            byAdding: .day,
            value: -400,
            to: context.window.current.endExclusive
        ) ?? comparison.start
        let overnightBounds = HealthRangeCalendar.bounds(
            start: min(baselineStart, overnightLookback),
            endExclusive: context.window.current.endExclusive,
            timeZone: context.window.timeZone
        )
        let legacyDays = max(365, min(740, comparison.dayCount + 7))
        async let history = fetchHistorySources(
            needs: needs,
            context: context,
            historyBounds: historyBounds,
            overnightBounds: overnightBounds
        )
        async let legacy = fetchLegacySources(
            needs: needs,
            context: context,
            days: legacyDays
        )
        async let training = fetchTrainingSources(needs: needs, context: context)
        return try await FetchedHealthSources(
            history: history,
            legacy: legacy,
            training: training
        )
    }

    private func fetchHistorySources(
        needs: HealthDataNeeds,
        context: HealthExplorerLoadContext,
        historyBounds: HealthDateBounds,
        overnightBounds: HealthDateBounds
    ) async throws -> FetchedHistorySources {
        let loader = self.loader
        let canRead = Self.canReadHistory(context.accessState)
        let timeZone = context.window.timeZone
        let keys = HistorySourceKeys(
            historyBounds: historyBounds,
            overnightBounds: overnightBounds,
            context: context,
            scope: self.scope,
            generation: self.dataGeneration
        )
        async let daily = Self.captureSource(
            enabled: needs.dailyMovement && canRead,
            fallback: []
        ) {
            try await loader.fetchDailyMovement(bounds: historyBounds, key: keys.daily)
        }
        async let workouts = Self.captureSource(
            enabled: needs.workouts && canRead,
            fallback: []
        ) {
            try await loader.fetchWorkouts(
                bounds: historyBounds,
                timeZone: timeZone,
                key: keys.workouts
            )
        }
        async let measurements = Self.captureSource(
            enabled: needs.measurements && canRead,
            fallback: []
        ) {
            try await loader.fetchMeasurements(bounds: historyBounds, key: keys.measurements)
        }
        async let overnight = Self.captureSource(
            enabled: needs.overnightVitals && canRead,
            fallback: []
        ) {
            try await loader.fetchOvernightVitals(
                bounds: overnightBounds,
                timeZone: timeZone,
                key: keys.overnight
            )
        }
        async let legacyActivities = Self.captureSource(
            enabled: needs.legacyActivities && canRead,
            fallback: LegacyActivitiesResponse(legacyOwnerConfigured: false, activities: [])
        ) {
            try await loader.fetchLegacyActivities(
                bounds: historyBounds,
                timeZone: timeZone,
                key: keys.legacy
            )
        }
        return try await FetchedHistorySources(
            dailyMovement: daily,
            workouts: workouts,
            measurements: measurements,
            overnightVitals: overnight,
            legacyActivities: legacyActivities
        )
    }

    private func fetchLegacySources(
        needs: HealthDataNeeds,
        context: HealthExplorerLoadContext,
        days: Int
    ) async throws -> FetchedLegacySources {
        let loader = self.loader
        let generation = self.dataGeneration
        let range = context.window.range
        let bounds = context.window.current
        let zone = context.window.timeZoneIdentifier
        let hrvKey = cacheKey(.hrv, bounds: bounds, range: range, zone: zone, generation: generation)
        let rhrKey = cacheKey(.rhr, bounds: bounds, range: range, zone: zone, generation: generation)
        let sleepKey = cacheKey(.sleep, bounds: bounds, range: range, zone: zone, generation: generation)
        let weightKey = cacheKey(.weight, bounds: bounds, range: range, zone: zone, generation: generation)
        let baselineKey = cacheKey(.recoveryBaseline, bounds: bounds, range: range, zone: zone, generation: generation)
        async let hrv = Self.captureSource(enabled: needs.hrv, fallback: []) {
            try await loader.fetchHRVHistory(days: days, key: hrvKey)
        }
        async let rhr = Self.captureSource(enabled: needs.rhr, fallback: []) {
            try await loader.fetchRHRHistory(days: days, key: rhrKey)
        }
        async let sleep = Self.captureSource(enabled: needs.sleep, fallback: []) {
            try await loader.fetchSleepHistory(days: days, key: sleepKey)
        }
        async let weight = Self.captureSource(enabled: needs.weight, fallback: []) {
            try await loader.fetchWeightHistory(days: 365, key: weightKey)
        }
        async let baseline = Self.captureSource(
            enabled: needs.recoveryBaseline,
            fallback: Optional<HealthRecoveryBaseline>.none
        ) {
            try await loader.fetchRecoveryBaseline(key: baselineKey)
        }
        return try await FetchedLegacySources(
            hrv: hrv,
            rhr: rhr,
            sleep: sleep,
            weight: weight,
            baseline: baseline
        )
    }

    private func fetchTrainingSources(
        needs: HealthDataNeeds,
        context: HealthExplorerLoadContext
    ) async throws -> FetchedTrainingSources {
        let loader = self.loader
        let generation = self.dataGeneration
        let range = context.window.range
        let bounds = context.window.current
        let zone = context.window.timeZoneIdentifier
        let window = context.window
        let summaryKey = cacheKey(.trainingSummary, bounds: bounds, range: range, zone: zone, generation: generation)
        let calendarKey = cacheKey(.trainingCalendar, bounds: bounds, range: range, zone: zone, generation: generation)
        let cyclingKey = cacheKey(.cyclingVO2Max, bounds: bounds, range: range, zone: zone, generation: generation)
        async let summary = Self.captureSource(
            enabled: needs.trainingSummary,
            fallback: HealthTrainingSummary.empty
        ) {
            try await loader.fetchTrainingSummary(key: summaryKey)
        }
        async let calendar = Self.captureSource(
            enabled: needs.trainingCalendar,
            fallback: HealthTrainingCalendar(summary: .empty, entries: [])
        ) {
            try await loader.fetchTrainingCalendar(window: window, key: calendarKey)
        }
        async let cycling = Self.captureSource(enabled: needs.cyclingVO2Max, fallback: []) {
            try await loader.fetchCyclingVO2MaxHistory(key: cyclingKey)
        }
        return try await FetchedTrainingSources(
            summary: summary,
            calendar: calendar,
            cyclingVO2Max: cycling
        )
    }

    nonisolated static func captureSource<T: Sendable>(
        enabled: Bool,
        fallback: T,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> HealthExplorerSourceOutcome<T> {
        guard enabled else { return .success(fallback) }
        try Task.checkCancellation()
        do {
            let value = try await operation()
            try Task.checkCancellation()
            return .success(value)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as APIError {
            return .failure(failure(for: error))
        } catch {
            return .failure(
                HealthExplorerSourceFailure(
                    message: error.localizedDescription,
                    isUnavailable: false
                )
            )
        }
    }
}
