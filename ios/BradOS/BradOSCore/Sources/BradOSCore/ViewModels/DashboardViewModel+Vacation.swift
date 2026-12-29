import Foundation

extension DashboardViewModel {
    struct MealPlanProjection {
        let todayMeals: [MealPlanEntry]
        let prepAheadMealIds: Set<String>
        let prepAheadMeals: [MealPlanEntry]
        let prepFallsDuringVacationMealIds: Set<String>
        let isVerifiedWeek: Bool
        let isCurrentWeek: Bool
        let isTodayAway: Bool
    }

    // MARK: - Vacation eligibility

    public var isTrainingPausedToday: Bool {
        vacationState.pausedScopes.contains(.training)
    }

    public var isMealPlanningPausedToday: Bool {
        vacationState.pausedScopes.contains(.meals) || isTodayMealPlanAway
    }

    public var pausedWorkouts: [Workout] {
        var items = scheduledWorkouts.filter { isWorkoutPaused($0) }
        if let workout, isWorkoutPaused(workout) {
            items.append(workout)
        }
        var seen = Set<String>()
        return items
            .filter { seen.insert($0.id).inserted }
            .sorted { lhs, rhs in
                let left = localDateString(for: lhs.scheduledDate)
                let right = localDateString(for: rhs.scheduledDate)
                return left == right ? lhs.id < rhs.id : left < right
            }
    }

    public var pausedRides: [IntervalsPlannedRide] {
        (intervalsPlan?.events ?? [])
            .filter { $0.confirmedActivityId == nil && isRidePaused($0) }
            .sorted { lhs, rhs in
                lhs.date == rhs.date ? lhs.providerId < rhs.providerId : lhs.date < rhs.date
            }
    }

    func isTerminalWorkoutStatus(_ status: WorkoutStatus) -> Bool {
        status == .completed || status == .skipped
    }

    func isWorkoutPaused(_ workout: Workout) -> Bool {
        guard workout.status == .pending else { return false }
        if workout.vacationPause != nil { return true }
        guard let snapshot = vacationSnapshot, snapshot.isValid else { return false }
        let date = localDateString(for: workout.scheduledDate)
        return snapshot.isPaused(on: date, scope: .training)
    }

    func isRidePaused(_ ride: IntervalsPlannedRide) -> Bool {
        guard let snapshot = vacationSnapshot, snapshot.isValid else { return false }
        return snapshot.isPaused(on: ride.date, scope: .training)
    }

    func eligibleOutstandingWorkouts() -> [Workout] {
        var items = scheduledWorkouts.filter { $0.status == .pending || $0.status == .inProgress }
        if let workout, workout.status == .pending || workout.status == .inProgress {
            items.append(workout)
        }
        var seen = Set<String>()
        return items
            .filter { item in
                if item.status == .inProgress { return true }
                if terminalWorkoutStatuses[item.id] != nil { return false }
                return !isWorkoutPaused(item)
            }
            .filter { seen.insert($0.id).inserted }
            .sorted { lhs, rhs in
                if lhs.status != rhs.status { return lhs.status == .inProgress }
                let left = localDateString(for: lhs.scheduledDate)
                let right = localDateString(for: rhs.scheduledDate)
                return left == right ? lhs.id < rhs.id : left < right
            }
    }

    func scheduleWindowEndForPlanning(startDate: String) -> String {
        let baseEnd = VacationDates.offset(startDate, by: 13) ?? startDate
        guard let snapshot = vacationSnapshot, snapshot.isValid,
              snapshot.isPaused(on: baseEnd, scope: .training) else {
            return baseEnd
        }
        let maximumEnd = VacationDates.offset(startDate, by: 30) ?? baseEnd
        var candidate = baseEnd
        while candidate < maximumEnd, snapshot.isPaused(on: candidate, scope: .training) {
            guard let next = VacationDates.offset(candidate, by: 1) else { break }
            candidate = next
        }
        return candidate > baseEnd ? candidate : maximumEnd
    }

    // MARK: - Planning context and policy lifecycle

    func updatePlanningContext(for date: Date) {
        let context = VacationPlanningContext(instant: date, snapshot: vacationSnapshot, fallbackCalendar: calendar)
        planningDate = context.planningDate
        planningTimeZone = context.planningTimeZone
        planningCalendar = context.planningCalendar
        if let snapshot = vacationSnapshot, snapshot.isValid {
            vacationState = snapshot.state(on: context.planningDate)
        } else {
            vacationState = .unknown(
                planningDate: context.planningDate,
                planningTimeZone: context.planningTimeZoneIdentifier
            )
        }
    }

    public func applyVacationSnapshot(_ snapshot: VacationSnapshot?) {
        if let snapshot, snapshot.isValid {
            if let existing = vacationSnapshot {
                if snapshot.revision < existing.revision { return }
                if snapshot.revision == existing.revision, snapshot.verifiedAt < existing.verifiedAt { return }
            }
            vacationSnapshot = snapshot
            vacationSnapshotError = nil
            isShowingCachedVacationSnapshot = false
            isVacationSnapshotStale = false
        } else if snapshot == nil {
            vacationSnapshot = nil
            vacationSnapshotError = nil
            isShowingCachedVacationSnapshot = false
            isVacationSnapshotStale = false
        }
        updatePlanningContext(for: todayDate)
    }

    func loadVacationSnapshot() async {
        vacationRequestID += 1
        let requestID = vacationRequestID
        let scopeToken = vacationCacheService?.currentScopeToken()
        if vacationSnapshot == nil,
           let cached = vacationCacheService?.getCachedSnapshot(),
           vacationCacheService?.isCurrentScope(token: cached.generationToken) == true,
           cached.snapshot.isValid {
            vacationSnapshot = cached.snapshot
            isShowingCachedVacationSnapshot = true
            isVacationSnapshotStale = true
        }
        do {
            let loaded = try await apiClient.getVacationSnapshot()
            guard requestID == vacationRequestID, scopeUnchangedForVacation(scopeToken) else { return }
            guard loaded.isValid else {
                vacationSnapshotError = APIError.unknown("Verified vacation policy is invalid.", statusCode: nil)
                if vacationSnapshot != nil { isVacationSnapshotStale = true }
                return
            }
            if let existing = vacationSnapshot {
                if loaded.revision < existing.revision { return }
                if loaded.revision == existing.revision, loaded.verifiedAt < existing.verifiedAt { return }
            }
            vacationSnapshot = loaded
            vacationSnapshotError = nil
            isShowingCachedVacationSnapshot = false
            isVacationSnapshotStale = false
            vacationCacheService?.cache(loaded)
        } catch {
            guard requestID == vacationRequestID, scopeUnchangedForVacation(scopeToken), !Task.isCancelled else { return }
            vacationSnapshotError = error as? APIError ?? APIError.network(error)
            if vacationSnapshot != nil {
                isVacationSnapshotStale = true
                isShowingCachedVacationSnapshot = true
            }
        }
    }

    private func scopeUnchangedForVacation(_ token: String?) -> Bool {
        guard let vacationCacheService else { return true }
        return vacationCacheService.isCurrentScope(token: token)
    }

    public func resetForScopeChange() {
        vacationRequestID += 1
        vacationSnapshot = nil
        vacationSnapshotError = nil
        isShowingCachedVacationSnapshot = false
        isVacationSnapshotStale = false
        terminalWorkoutStatuses = [:]
        scheduledWorkouts = []
        intervalsPlan = nil
        scheduleWindowStart = nil
        resetMealPlanForScopeChange()
        updatePlanningContext(for: todayDate)
    }

    public func refreshForForeground(at date: Date = Date()) async {
        await loadDashboard(date: date)
    }

    // MARK: - Dated Today meals

    static func projectMeals(
        session: MealPlanSession,
        planningDate: String,
        planningWeekStart: String?,
        featureFlags: MealPlanFeatureFlags,
        vacationSnapshot: VacationSnapshot?
    ) -> MealPlanProjection {
        let mask = session.vacationMask(vacationSnapshot: vacationSnapshot)
        let isCurrentWeek = mask.hasVerifiedWeek && mask.weekStart == planningWeekStart
        let dayIndex = VacationDates.dayIndex(for: planningDate) ?? 0
        let isTodayAway = isCurrentWeek && mask.isAway(dayIndex)
        let visible = featureFlags.visibleEntries(in: session.plan)
        let prepAheadIds = Set(session.mealsSnapshot.filter(\.prepAhead).map(\.id))
        var prepDuringVacation = Set<String>()
        for entry in visible {
            guard let mealId = entry.mealId, prepAheadIds.contains(mealId) else { continue }
            if mask.isPrepFallsDuringVacation(forDayIndex: entry.dayIndex, vacationSnapshot: vacationSnapshot) {
                prepDuringVacation.insert(mealId)
            }
        }
        let todayMeals = isCurrentWeek && !isTodayAway
            ? visible.filter { $0.dayIndex == dayIndex }.sorted { $0.slotSortOrder < $1.slotSortOrder }
            : []
        let prepAheadMeals = visible
            .filter { entry in
                guard !isTodayAway, entry.dayIndex != dayIndex, !mask.isAway(entry.dayIndex),
                      let mealId = entry.mealId, prepAheadIds.contains(mealId) else { return false }
                return !prepDuringVacation.contains(mealId)
            }
            .sorted { $0.dayIndex == $1.dayIndex ? $0.slotSortOrder < $1.slotSortOrder : $0.dayIndex < $1.dayIndex }
        return MealPlanProjection(
            todayMeals: todayMeals,
            prepAheadMealIds: prepAheadIds,
            prepAheadMeals: prepAheadMeals,
            prepFallsDuringVacationMealIds: prepDuringVacation,
            isVerifiedWeek: mask.hasVerifiedWeek,
            isCurrentWeek: isCurrentWeek,
            isTodayAway: isTodayAway
        )
    }

    func loadMealPlan(at now: Date, forceRefresh: Bool = false) async {
        mealPlanRequestID += 1
        let requestID = mealPlanRequestID
        isLoadingMealPlan = true
        defer { if requestID == mealPlanRequestID { isLoadingMealPlan = false } }
        let scopeToken = cacheService.currentScopeToken()
        let context = VacationPlanningContext(instant: now, snapshot: vacationSnapshot, fallbackCalendar: calendar)
        let cached = cacheService.getCachedSnapshot().flatMap {
            cacheService.isCurrentScope(token: $0.generationToken) ? $0 : nil
        }
        if let cached, cached.session.isFinalized {
            populateMealPlan(from: cached, at: now, isCached: true)
            if !forceRefresh, cached.session.weekStart == context.weekStart { return }
        } else if forceRefresh, let current = cachedMealPlanSnapshot,
                  cacheService.isCurrentScope(token: current.generationToken) {
            populateMealPlan(from: current, at: now, isCached: true)
        }

        do {
            let session = try await apiClient.getLatestMealPlanSession(weekStart: context.weekStart)
            guard requestID == mealPlanRequestID, cacheService.isCurrentScope(token: scopeToken) else { return }
            if let session, session.isFinalized, session.weekStart == context.weekStart {
                let verifiedAt = Date()
                let snapshot = MealPlanCacheSnapshot(
                    session: session,
                    verifiedAt: verifiedAt,
                    weekStartDate: session.weekStart,
                    generationToken: cacheService.currentScopeToken()
                )
                cacheService.cache(session, verifiedAt: verifiedAt, weekStartDate: session.weekStart)
                populateMealPlan(from: snapshot, at: now, isCached: false)
            } else if cached == nil {
                clearCurrentWeekMeals()
                cachedMealPlanSnapshot = nil
                isShowingCachedMealPlan = false
                cachedMealPlanIsForCurrentWeek = false
                cachedMealPlanWeekIsVerified = false
            } else {
                clearCurrentWeekMeals()
                cachedMealPlanIsForCurrentWeek = false
            }
        } catch {
            guard requestID == mealPlanRequestID, cacheService.isCurrentScope(token: scopeToken) else { return }
            if cachedMealPlanSnapshot == nil {
                clearCurrentWeekMeals()
            }
        }
    }

    func populateMealPlan(from snapshot: MealPlanCacheSnapshot, at now: Date, isCached: Bool) {
        let context = VacationPlanningContext(instant: now, snapshot: vacationSnapshot, fallbackCalendar: calendar)
        let projection = Self.projectMeals(
            session: snapshot.session,
            planningDate: context.planningDate,
            planningWeekStart: context.weekStart,
            featureFlags: featureFlags,
            vacationSnapshot: vacationSnapshot
        )
        cachedMealPlanSnapshot = snapshot
        isShowingCachedMealPlan = isCached
        cachedMealPlanWeekIsVerified = projection.isVerifiedWeek
        cachedMealPlanIsForCurrentWeek = projection.isCurrentWeek
        isTodayMealPlanAway = projection.isTodayAway
        todayMeals = projection.todayMeals
        prepAheadMealIds = projection.prepAheadMealIds
        prepAheadMeals = projection.prepAheadMeals
        prepFallsDuringVacationMealIds = projection.prepFallsDuringVacationMealIds
    }

    func clearCurrentWeekMeals() {
        todayMeals = []
        prepAheadMealIds = []
        prepAheadMeals = []
        prepFallsDuringVacationMealIds = []
        isTodayMealPlanAway = false
    }
}
