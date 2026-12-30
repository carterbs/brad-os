import Foundation

extension MealPlanViewModel {
    public var planningCalendar: Calendar {
        VacationPlanningContext(
            instant: nowProvider(),
            snapshot: vacationSnapshot,
            fallbackCalendar: calendar
        ).planningCalendar
    }

    public var planningTimeZone: TimeZone {
        vacationSnapshot?.planningZone ?? calendar.timeZone
    }

    public var planningDate: String {
        VacationDates.planningDate(for: nowProvider(), in: planningTimeZone)
    }

    public var planningWeekStart: String? {
        VacationDates.weekStart(for: planningDate)
    }

    public var planningDayIndex: Int? {
        VacationDates.dayIndex(for: planningDate)
    }

    public var verifiedSessionWeekStart: String? {
        if let week = session?.weekStart, MealPlanWeekDate.isValidMonday(week) {
            return week
        }
        if let snapshot = cachedSnapshot,
           snapshot.session.id == session?.id,
           let week = snapshot.resolvedWeekStart(calendar: planningCalendar) {
            return week
        }
        return session?.resolvedWeekStart(calendar: planningCalendar)
    }

    public var isCurrentWeekVerified: Bool {
        guard let verified = verifiedSessionWeekStart, let current = planningWeekStart else { return false }
        return verified == current
    }

    public var hasVerifiedWeek: Bool {
        verifiedSessionWeekStart != nil
    }

    public var currentVacationMask: MealPlanVacationMask {
        guard let session else {
            return MealPlanVacationMask(
                weekStart: planningWeekStart,
                policyRevision: vacationSnapshot?.revision,
                awayDayIndices: [],
                hasVerifiedWeek: false
            )
        }
        return session.vacationMask(
            vacationSnapshot: vacationSnapshot,
            resolvedWeekStart: verifiedSessionWeekStart,
            calendar: planningCalendar
        )
    }

    public var awayDayIndices: Set<Int> {
        currentVacationMask.awayDayIndices
    }

    public func isAwayDay(_ dayIndex: Int) -> Bool {
        currentVacationMask.isAway(dayIndex)
    }

    public var isCurrentDayAway: Bool {
        guard isCurrentWeekVerified, let dayIndex = planningDayIndex else { return false }
        return currentVacationMask.isAway(dayIndex)
    }

    public var isEntireWeekAway: Bool {
        (isCurrentWeekVerified && currentVacationMask.isAllAway) || planningWeekPausedByPolicy
    }

    public var planningWeekPausedByPolicy: Bool {
        guard let snapshot = vacationSnapshot, snapshot.isValid, let week = planningWeekStart else { return false }
        return snapshot.awayDayIndices(forWeekStarting: week, scope: .meals).count == 7
    }

    public var isMealPlanningPausedForCurrentWeek: Bool {
        planningWeekPausedByPolicy
            || planningPausedWeekStart == planningWeekStart
            || (isCurrentWeekVerified && currentVacationMask.isAllAway)
    }

    public var isShowingArchivedPlan: Bool {
        session != nil && (isCurrentDayAway || isEntireWeekAway)
    }

    public var archivedPlan: [MealPlanEntry] {
        visiblePlan
    }

    public var eligiblePlan: [MealPlanEntry] {
        guard isCurrentWeekVerified else { return visiblePlan }
        return visiblePlan.filter { !currentVacationMask.isAway($0.dayIndex) }
    }

    public func isPrepFallsDuringVacation(for entry: MealPlanEntry) -> Bool {
        guard isPrepAheadForEntry(entry) else { return false }
        return currentVacationMask.isPrepFallsDuringVacation(
            forDayIndex: entry.dayIndex,
            vacationSnapshot: vacationSnapshot
        )
    }

    public var prepDuringVacationMealIds: Set<String> {
        Set(visiblePlan.compactMap { entry -> String? in
            guard let mealId = entry.mealId, isPrepFallsDuringVacation(for: entry) else { return nil }
            return mealId
        })
    }

    public var policyRevisionForMutation: Int? {
        vacationSnapshot?.revision ?? session?.policyRevision
    }

    public func updateVacationSnapshot(_ snapshot: VacationSnapshot?) {
        vacationSnapshot = snapshot
        if planningPausedWeekStart == planningWeekStart, !planningWeekPausedByPolicy {
            planningPausedWeekStart = nil
        }
    }

    func sessionHasCurrentWeek(_ candidate: MealPlanSession) -> Bool {
        guard let week = candidate.resolvedWeekStart(calendar: planningCalendar),
              let current = planningWeekStart else { return false }
        return week == current
    }

    func nextLoadGeneration() -> Int {
        loadGeneration += 1
        return loadGeneration
    }

    public var archivedShoppingList: [ShoppingListSection] {
        ShoppingListBuilder.build(fromMealIds: archivedPlan.compactMap(\.mealId), using: recipeCache)
    }
}
