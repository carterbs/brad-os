import Foundation

extension HealthExplorerModel {
    func cacheKey(
        _ slot: HealthExplorerCacheSlot,
        bounds: HealthDateBounds,
        range: HealthTimeRange,
        zone: String,
        generation: Int
    ) -> HealthExplorerCacheKey {
        HealthExplorerCacheKey(
            scope: self.scope,
            range: range,
            startDay: bounds.startDay,
            endDay: bounds.endDay,
            timeZoneIdentifier: zone,
            generation: generation,
            slot: slot
        )
    }

    static func accessState(for status: HealthHistorySyncStatus) -> HealthHistoryAccessState {
        if !status.configured { return .notConfigured }
        if status.deletionPending { return .deletionPending }
        if !status.enrolled { return .notEnrolled }
        if !status.enabled { return .disabled }
        return .enabled
    }

    static func accessState(for error: APIError) -> HealthHistoryAccessState {
        switch error.code {
        case .healthSyncNotConfigured: return .notConfigured
        case .notEnrolled: return .notEnrolled
        case .deletionPending: return .deletionPending
        case .forbidden:
            return .failed("Apple Health history request was not authorized by App Check.")
        default:
            return .failed(message(for: error))
        }
    }

    static func canReadHistory(_ accessState: HealthHistoryAccessState) -> Bool {
        accessState == .enabled || accessState == .disabled
    }

    nonisolated static func message(for error: APIError) -> String {
        switch error.code {
        case .healthSyncNotConfigured:
            return "Apple Health history is not configured on this server."
        case .forbidden:
            return "Apple Health history request was not authorized by App Check."
        default:
            return error.localizedDescription
        }
    }

    nonisolated static func failure(for error: APIError) -> HealthExplorerSourceFailure {
        switch error.code {
        case .notEnrolled, .healthSyncNotConfigured, .deletionPending:
            return HealthExplorerSourceFailure(message: message(for: error), isUnavailable: true)
        default:
            return HealthExplorerSourceFailure(message: message(for: error), isUnavailable: false)
        }
    }

    func makeSnapshot(
        needs: HealthDataNeeds,
        context: HealthExplorerLoadContext,
        fetched: FetchedHealthSources
    ) -> HealthExplorerSnapshot {
        var sourceStates: [HealthSourceKind: HealthSourceState] = [:]
        var notes: [String] = []
        let history = historyValues(fetched)
        applyHistoryStates(
            needs: needs,
            context: context,
            fetched: fetched.history,
            values: history,
            to: &sourceStates
        )
        if needs.legacyActivities, let failure = fetched.history.legacyActivities.failure {
            notes.append("BradOS and Strava legacy activities are unavailable: \(failure.message)")
        }
        applyLegacyStates(
            needs: needs,
            fetched: fetched.legacy,
            to: &sourceStates
        )
        let training = trainingValues(
            needs: needs,
            fetched: fetched.training,
            sourceStates: &sourceStates
        )
        let baseline: HealthRecoveryBaseline?
        switch fetched.legacy.baseline {
        case .success(let value): baseline = value
        case .failure: baseline = nil
        }
        if needs.recoveryBaseline, let failure = fetched.legacy.baseline.failure {
            notes.append("Stored recovery baseline is unavailable: \(failure.message)")
        }
        if let statusError = context.statusError, context.status == nil {
            notes.append(statusError)
        }
        return HealthExplorerSnapshot(
            window: context.window,
            now: nowProvider(),
            status: context.status,
            accessState: context.accessState,
            dailyMovement: history.daily,
            workouts: history.workouts,
            measurements: history.measurements,
            overnightVitals: history.overnight,
            legacyActivities: history.legacy.activities,
            hrv: fetched.legacy.hrv.value ?? [],
            rhr: fetched.legacy.rhr.value ?? [],
            sleep: fetched.legacy.sleep.value ?? [],
            weight: fetched.legacy.weight.value ?? [],
            recoveryBaseline: baseline,
            trainingSummary: training.summary,
            trainingCalendar: training.calendar,
            trainingSummaryState: training.summaryState,
            trainingCalendarState: training.calendarState,
            cyclingVO2Max: fetched.training.cyclingVO2Max.value ?? [],
            sourceStates: sourceStates,
            freshness: context.freshness,
            notes: Array(Set(notes)).sorted()
        )
    }

    private struct HistoryValues {
        let daily: [DailyMovementRecord]
        let workouts: [ImportedWorkoutRecord]
        let measurements: [DiscreteMeasurementRecord]
        let overnight: [OvernightVitalsRecord]
        let legacy: LegacyActivitiesResponse
    }

    private func historyValues(_ fetched: FetchedHealthSources) -> HistoryValues {
        HistoryValues(
            daily: fetched.history.dailyMovement.value ?? [],
            workouts: fetched.history.workouts.value ?? [],
            measurements: fetched.history.measurements.value ?? [],
            overnight: fetched.history.overnightVitals.value ?? [],
            legacy: fetched.history.legacyActivities.value
                ?? LegacyActivitiesResponse(legacyOwnerConfigured: false, activities: [])
        )
    }

    private func applyHistoryStates(
        needs: HealthDataNeeds,
        context: HealthExplorerLoadContext,
        fetched: FetchedHistorySources,
        values: HistoryValues,
        to states: inout [HealthSourceKind: HealthSourceState]
    ) {
        if needs.dailyMovement {
            applyHistoryState(
                source: .dailyMovement,
                outcome: fetched.dailyMovement,
                access: context.accessState,
                isEmpty: values.daily.isEmpty,
                to: &states
            )
        }
        if needs.workouts {
            applyHistoryState(
                source: .workouts,
                outcome: fetched.workouts,
                access: context.accessState,
                isEmpty: values.workouts.isEmpty,
                to: &states
            )
        }
        if needs.measurements {
            applyHistoryState(
                source: .measurements,
                outcome: fetched.measurements,
                access: context.accessState,
                isEmpty: values.measurements.isEmpty,
                to: &states
            )
        }
        if needs.overnightVitals {
            applyHistoryState(
                source: .overnightVitals,
                outcome: fetched.overnightVitals,
                access: context.accessState,
                isEmpty: values.overnight.isEmpty,
                to: &states
            )
        }
    }

    private func applyHistoryState<T: Sendable>(
        source: HealthSourceKind,
        outcome: HealthExplorerSourceOutcome<T>,
        access: HealthHistoryAccessState,
        isEmpty: Bool,
        to states: inout [HealthSourceKind: HealthSourceState]
    ) {
        if Self.canReadHistory(access) {
            states[source] = Self.state(for: outcome, isEmpty: isEmpty)
        } else {
            states[source] = Self.historyUnavailableState(access)
        }
    }

    private func applyLegacyStates(
        needs: HealthDataNeeds,
        fetched: FetchedLegacySources,
        to states: inout [HealthSourceKind: HealthSourceState]
    ) {
        if needs.hrv {
            states[.hrv] = Self.state(for: fetched.hrv, isEmpty: (fetched.hrv.value ?? []).isEmpty)
        }
        if needs.rhr {
            states[.restingHeartRate] = Self.state(for: fetched.rhr, isEmpty: (fetched.rhr.value ?? []).isEmpty)
        }
        if needs.sleep {
            states[.sleep] = Self.state(for: fetched.sleep, isEmpty: (fetched.sleep.value ?? []).isEmpty)
        }
        if needs.weight {
            states[.weight] = Self.state(for: fetched.weight, isEmpty: (fetched.weight.value ?? []).isEmpty)
        }
    }

    private func trainingValues(
        needs: HealthDataNeeds,
        fetched: FetchedTrainingSources,
        sourceStates: inout [HealthSourceKind: HealthSourceState]
    ) -> (
        summary: HealthTrainingSummary?,
        calendar: HealthTrainingCalendar?,
        summaryState: HealthSourceState?,
        calendarState: HealthSourceState?
    ) {
        var summary: HealthTrainingSummary?
        var calendar: HealthTrainingCalendar?
        var summaryState: HealthSourceState?
        var calendarState: HealthSourceState?
        if needs.trainingSummary {
            summary = fetched.summary.value
            summaryState = Self.state(for: fetched.summary, isEmpty: false)
        }
        if needs.trainingCalendar {
            calendar = fetched.calendar.value
            let isEmpty = (fetched.calendar.value?.entries ?? []).isEmpty
            calendarState = Self.state(for: fetched.calendar, isEmpty: isEmpty)
        }
        if needs.cyclingVO2Max {
            sourceStates[.cyclingVO2Max] = Self.state(
                for: fetched.cyclingVO2Max,
                isEmpty: (fetched.cyclingVO2Max.value ?? []).isEmpty
            )
        }
        let trainingState = summaryState ?? calendarState
        if let trainingState {
            sourceStates[.training] = trainingState
        }
        return (summary, calendar, summaryState, calendarState)
    }

    private static func state<T: Sendable>(
        for outcome: HealthExplorerSourceOutcome<T>,
        isEmpty: Bool
    ) -> HealthSourceState {
        switch outcome {
        case .success:
            return isEmpty ? .empty : .available
        case .failure(let failure):
            return failure.isUnavailable ? .unavailable : .failed(failure.message)
        }
    }

    private static func historyUnavailableState(
        _ access: HealthHistoryAccessState
    ) -> HealthSourceState {
        switch access {
        case .notConfigured, .notEnrolled, .deletionPending:
            return .notEnrolled
        case .failed(let message):
            return .failed(message)
        case .disabled, .enabled, .unknown:
            return .unavailable
        }
    }
}
