import Foundation

/// Serializes the Today schedule into a versioned Watch presentation snapshot.
@MainActor
public final class DashboardWatchPresentation {
    public typealias EventPublisher = @MainActor (WatchSchedulePublicationEvent) -> Void
    public typealias GlancePublisher = @MainActor (WatchDailyGlanceSnapshot?) -> Void

    private struct SourceCoverage {
        let window: WatchScheduleWindow
        let timeZoneIdentifier: String
    }

    private let scopeTokenProvider: () -> String?
    private let clock: () -> Date
    private let publishEvent: EventPublisher
    private let publishGlanceEvent: GlancePublisher
    private var lastPublished: WatchScheduleSnapshot?
    private var lastPublishedGlance: WatchDailyGlanceSnapshot?
    private var lastPublishedGlanceScope: String?
    private var revision: UInt64 = 0
    private var liftLastSuccessfulSyncAt: Date?
    private var liftCoverage: SourceCoverage?
    private var rideCoverage: SourceCoverage?
    private var clearPublished = false

    public init(
        scopeTokenProvider: @escaping () -> String?,
        clock: @escaping () -> Date = Date.init,
        publishEvent: @escaping EventPublisher = { WatchSchedulePublicationHub.shared.publish($0) },
        publishGlance: @escaping GlancePublisher = { WatchDailyGlancePublicationHub.shared.publish($0) }
    ) {
        self.scopeTokenProvider = scopeTokenProvider
        self.clock = clock
        self.publishEvent = publishEvent
        self.publishGlanceEvent = publishGlance
    }

    func recordLiftSuccess(
        windowStart: String,
        windowEnd: String,
        timeZoneIdentifier: String
    ) {
        liftLastSuccessfulSyncAt = clock()
        liftCoverage = SourceCoverage(
            window: WatchScheduleWindow(startDate: windowStart, endDate: windowEnd),
            timeZoneIdentifier: timeZoneIdentifier
        )
    }

    func recordRideSuccess(
        windowStart: String,
        windowEnd: String,
        timeZoneIdentifier: String
    ) {
        rideCoverage = SourceCoverage(
            window: WatchScheduleWindow(startDate: windowStart, endDate: windowEnd),
            timeZoneIdentifier: timeZoneIdentifier
        )
    }

    public func publish(from viewModel: DashboardViewModel) {
        let now = clock()
        guard let scope = normalizedScope(scopeTokenProvider()) else {
            clearIfNeeded()
            return
        }
        clearPublished = false
        guard let window = scheduleWindow(for: viewModel) else { return }
        let timeZone = viewModel.planningCalendar.timeZone.identifier
        let provisional = makeSnapshot(
            viewModel: viewModel,
            scope: scope,
            window: window,
            timeZone: timeZone,
            now: now
        )
        if let lastPublished,
           lastPublished.scopeToken == scope,
           lastPublished.hasSameContent(as: provisional) {
            return
        }
        let previousRevision = lastPublished?.scopeToken == scope ? (lastPublished?.revision ?? 0) : 0
        let nextRevision = WatchPresentationRevision.next(
            at: now,
            after: max(revision, previousRevision)
        )
        let stamped = provisional.replacingRevision(nextRevision, generatedAt: now)
        revision = nextRevision
        lastPublished = stamped
        publishEvent(.snapshot(stamped))
    }

    public func publishGlance(from viewModel: DashboardViewModel) {
        guard let scope = normalizedScope(scopeTokenProvider()) else {
            lastPublishedGlanceScope = nil
            publishGlanceIfChanged(nil)
            return
        }
        if lastPublishedGlanceScope != scope {
            lastPublishedGlance = nil
            lastPublishedGlanceScope = scope
        }
        publishGlanceIfChanged(makeDailyGlance(viewModel: viewModel))
    }

    private func publishGlanceIfChanged(_ glance: WatchDailyGlanceSnapshot?) {
        guard glance != lastPublishedGlance else { return }
        lastPublishedGlance = glance
        publishGlanceEvent(glance)
    }

    private func makeDailyGlance(viewModel: DashboardViewModel) -> WatchDailyGlanceSnapshot? {
        let localDate = viewModel.planningDate
        guard WatchLocalDate.isValid(localDate) else { return nil }
        let recovery = recoveryMetrics(viewModel: viewModel, localDate: localDate)
        let lift = liftCompletion(viewModel: viewModel, localDate: localDate)
        let stretch = stretchCompletion(viewModel: viewModel, localDate: localDate)
        let glance = WatchDailyGlanceSnapshot(
            localDate: localDate,
            recoveryPercent: recovery.percent,
            sleepMinutes: recovery.sleepMinutes,
            liftCompletion: lift,
            stretchCompletion: stretch
        )
        return glance.hasAnyData ? glance : nil
    }

    private func recoveryMetrics(
        viewModel: DashboardViewModel,
        localDate: String
    ) -> (percent: Int?, sleepMinutes: Int?) {
        guard let recovery = viewModel.latestRecovery,
              WatchLocalDate.string(from: recovery.date, calendar: viewModel.planningCalendar) == localDate else {
            return (nil, nil)
        }
        let percent = (0...100).contains(recovery.score) ? recovery.score : nil
        let minutes = (0...24).contains(recovery.sleepHours)
            ? Int((recovery.sleepHours * 60).rounded())
            : 0
        return (percent, minutes > 0 ? minutes : nil)
    }

    private func liftCompletion(
        viewModel: DashboardViewModel,
        localDate: String
    ) -> WatchCompletionState {
        // The upcoming schedule drops completed workouts. The calendar records the day actually lifted.
        if viewModel.todayActivities.contains(where: { $0.type == .workout }) { return .completed }
        if let workout = viewModel.workout, workout.status == .completed,
           let completedAt = workout.completedAt,
           WatchLocalDate.string(from: completedAt, calendar: viewModel.planningCalendar) == localDate {
            return .completed
        }
        guard viewModel.activitiesError == nil, !viewModel.isLoadingActivities else { return .unavailable }
        return .notCompleted
    }

    private func stretchCompletion(
        viewModel: DashboardViewModel,
        localDate: String
    ) -> WatchCompletionState {
        if viewModel.todayActivities.contains(where: { $0.type == .stretch }) { return .completed }
        guard !viewModel.isLoadingStretch, viewModel.stretchError == nil else { return .unavailable }
        guard let completedAt = viewModel.latestStretchSession?.completedAt,
              WatchLocalDate.string(from: completedAt, calendar: viewModel.planningCalendar) == localDate else {
            return .notCompleted
        }
        return .completed
    }

    private func clearIfNeeded() {
        lastPublishedGlanceScope = nil
        publishGlanceIfChanged(nil)
        guard lastPublished != nil || !clearPublished else { return }
        lastPublished = nil
        clearPublished = true
        publishEvent(.clear)
    }

    private func normalizedScope(_ token: String?) -> String? {
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private func scheduleWindow(for viewModel: DashboardViewModel) -> WatchScheduleWindow? {
        guard let start = WatchLocalDate.string(from: viewModel.todayDate, calendar: viewModel.planningCalendar),
              let end = WatchLocalDate.addingDays(
                  WatchPresentationPolicy.scheduleWindowDayCount - 1,
                  to: start,
                  calendar: viewModel.planningCalendar
              ) else { return nil }
        return WatchScheduleWindow(startDate: start, endDate: end)
    }

    private func makeSnapshot(
        viewModel: DashboardViewModel,
        scope: String,
        window: WatchScheduleWindow,
        timeZone: String,
        now: Date
    ) -> WatchScheduleSnapshot {
        let input = WatchScheduleBuildInput(
            scopeToken: scope,
            revision: 0,
            generatedAt: now,
            calendar: viewModel.planningCalendar,
            todayLocalDate: window.startDate,
            windowStartDate: window.startDate,
            windowEndDate: window.endDate,
            liftSource: makeLiftSource(viewModel: viewModel, window: window, timeZone: timeZone),
            rideSource: makeRideSource(viewModel: viewModel, window: window, timeZone: timeZone),
            liftCandidates: makeLiftCandidates(viewModel: viewModel),
            rideCandidates: makeRideCandidates(viewModel: viewModel)
        )
        return WatchScheduleSnapshotBuilder.build(input)
    }

    private func makeLiftSource(
        viewModel: DashboardViewModel,
        window: WatchScheduleWindow,
        timeZone: String
    ) -> WatchScheduleSourceSnapshot {
        let coverage = matchingCoverage(liftCoverage, timeZone: timeZone, window: window)
        return WatchScheduleSourceSnapshot(
            source: .lifts,
            status: liftStatus(viewModel),
            lastSuccessfulSyncAt: liftLastSuccessfulSyncAt,
            coveredStartDate: coverage?.startDate,
            coveredEndDate: coverage?.endDate
        )
    }

    private func makeRideSource(
        viewModel: DashboardViewModel,
        window: WatchScheduleWindow,
        timeZone: String
    ) -> WatchScheduleSourceSnapshot {
        let coverage = matchingCoverage(rideCoverage, timeZone: timeZone, window: window)
        return WatchScheduleSourceSnapshot(
            source: .rides,
            status: rideStatus(viewModel),
            lastSuccessfulSyncAt: viewModel.intervalsPlan?.lastSuccessfulAt,
            coveredStartDate: coverage?.startDate,
            coveredEndDate: coverage?.endDate
        )
    }

    private func matchingCoverage(
        _ coverage: SourceCoverage?,
        timeZone: String,
        window: WatchScheduleWindow? = nil
    ) -> WatchScheduleWindow? {
        guard let coverage, coverage.timeZoneIdentifier == timeZone else { return nil }
        if let window,
           coverage.window.startDate > window.startDate || coverage.window.endDate < window.endDate {
            return nil
        }
        return coverage.window
    }

    private func liftStatus(_ viewModel: DashboardViewModel) -> WatchScheduleSourceStatus {
        if let error = viewModel.scheduleError { return mapError(error) }
        if let error = viewModel.workoutError {
            return liftLastSuccessfulSyncAt == nil ? mapError(error) : .stale
        }
        if viewModel.isVacationSnapshotStale || viewModel.vacationSnapshotError != nil { return .stale }
        if viewModel.isLoadingSchedule || viewModel.isLoadingWorkout {
            return liftLastSuccessfulSyncAt == nil ? .loading : .fresh
        }
        return liftLastSuccessfulSyncAt == nil ? .unknown : .fresh
    }

    private func rideStatus(_ viewModel: DashboardViewModel) -> WatchScheduleSourceStatus {
        if let plan = viewModel.intervalsPlan {
            if plan.isStale, let error = viewModel.intervalsPlanError { return mapError(error) }
            switch plan.status {
            case .connected:
                let policyUnknown = viewModel.isVacationSnapshotStale || viewModel.vacationSnapshotError != nil
                return plan.isStale || policyUnknown ? .stale : .fresh
            case .notConfigured: return .notConfigured
            case .unauthorized: return .unauthorized
            case .forbidden: return .forbidden
            case .unavailable:
                return viewModel.intervalsPlanError.map(mapError) ?? .unavailable
            }
        }
        if let error = viewModel.intervalsPlanError { return mapError(error) }
        return viewModel.isLoadingIntervalsPlan ? .loading : .unknown
    }

    private func mapError(_ error: APIError) -> WatchScheduleSourceStatus {
        if error.code == .networkError { return .offline }
        if error.statusCode == 401 { return .unauthorized }
        if error.code == .forbidden || error.statusCode == 403 { return .forbidden }
        return .unavailable
    }

    private func makeLiftCandidates(viewModel: DashboardViewModel) -> [WatchLiftCandidate] {
        var byID: [String: Workout] = [:]
        for workout in viewModel.scheduledWorkouts {
            byID[workout.id] = workout
        }
        if let workout = viewModel.workout {
            byID[workout.id] = workout
        }
        return byID.values.filter { !viewModel.isWorkoutPaused($0) }.map { workout in
            let localDate = WatchLocalDate.string(
                from: workout.scheduledDate,
                calendar: viewModel.planningCalendar
            ) ?? ""
            return WatchLiftCandidate(
                id: workout.id,
                localDate: localDate,
                title: workout.planDayName,
                status: mapLiftStatus(workout.status)
            )
        }
    }

    private func mapLiftStatus(_ status: WorkoutStatus) -> WatchLiftCandidateStatus {
        switch status {
        case .pending: return .pending
        case .inProgress: return .inProgress
        case .completed: return .completed
        case .skipped: return .skipped
        }
    }

    private func makeRideCandidates(viewModel: DashboardViewModel) -> [WatchRideCandidate] {
        (viewModel.intervalsPlan?.events ?? []).filter { !viewModel.isRidePaused($0) }.map { ride in
            WatchRideCandidate(
                id: ride.providerId,
                localDate: ride.date,
                title: ride.title,
                durationMinutes: ride.durationMinutes,
                status: ride.confirmedActivityId == nil ? .planned : .confirmed
            )
        }
    }
}
