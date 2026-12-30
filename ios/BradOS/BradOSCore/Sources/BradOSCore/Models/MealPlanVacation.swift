import Foundation

/// Resolved dated mask for one Monday-through-Sunday meal plan week.
public struct MealPlanVacationMask: Equatable, Sendable {
    public let weekStart: String?
    public let policyRevision: Int?
    public let awayDayIndices: Set<Int>
    public let hasVerifiedWeek: Bool

    public init(
        weekStart: String?,
        policyRevision: Int?,
        awayDayIndices: Set<Int>,
        hasVerifiedWeek: Bool
    ) {
        self.weekStart = weekStart
        self.policyRevision = policyRevision
        self.awayDayIndices = awayDayIndices
        self.hasVerifiedWeek = hasVerifiedWeek
    }

    public func isAway(_ dayIndex: Int) -> Bool {
        hasVerifiedWeek && awayDayIndices.contains(dayIndex)
    }

    public var isAllAway: Bool {
        hasVerifiedWeek && awayDayIndices.count == 7
    }

    public func isPrepFallsDuringVacation(
        forDayIndex dayIndex: Int,
        vacationSnapshot: VacationSnapshot?
    ) -> Bool {
        guard hasVerifiedWeek, let weekStart, !isAway(dayIndex) else { return false }
        let snapshotIsCurrent = vacationSnapshot.map { snapshot in
            snapshot.isValid && (policyRevision == nil || snapshot.revision >= (policyRevision ?? 0))
        } ?? false
        if snapshotIsCurrent, let snapshot = vacationSnapshot,
           let prepDate = VacationDates.offset(weekStart, by: dayIndex - 1) {
            return snapshot.isPaused(on: prepDate, scope: .meals)
        }
        guard dayIndex > 0 else { return false }
        return awayDayIndices.contains(dayIndex - 1)
    }
}

public extension MealPlanSession {
    /// Resolve away dates from the policy snapshot when it is at least as new as
    /// the session's policy revision; otherwise retain the server-provided mask.
    /// The week falls back to the cache week and legacy update-date inference.
    func vacationMask(
        vacationSnapshot: VacationSnapshot?,
        resolvedWeekStart: String? = nil,
        calendar: Calendar = .current
    ) -> MealPlanVacationMask {
        let weekStart = resolvedWeekStart.flatMap { MealPlanWeekDate.isValidMonday($0) ? $0 : nil }
            ?? self.resolvedWeekStart(calendar: calendar)
        guard let weekStart else {
            return MealPlanVacationMask(
                weekStart: nil,
                policyRevision: policyRevision,
                awayDayIndices: [],
                hasVerifiedWeek: false
            )
        }
        let snapshotIsCurrent = vacationSnapshot.map { snapshot in
            snapshot.isValid && (policyRevision == nil || snapshot.revision >= (policyRevision ?? 0))
        } ?? false
        let resolved: Set<Int>
        if snapshotIsCurrent, let snapshot = vacationSnapshot {
            resolved = Set(snapshot.awayDayIndices(forWeekStarting: weekStart, scope: .meals))
        } else {
            resolved = Set(awayDayIndices ?? [])
        }
        return MealPlanVacationMask(
            weekStart: weekStart,
            policyRevision: policyRevision,
            awayDayIndices: resolved,
            hasVerifiedWeek: true
        )
    }

    func awayDayIndices(
        vacationSnapshot: VacationSnapshot?,
        resolvedWeekStart: String? = nil,
        calendar: Calendar = .current
    ) -> Set<Int> {
        vacationMask(
            vacationSnapshot: vacationSnapshot,
            resolvedWeekStart: resolvedWeekStart,
            calendar: calendar
        ).awayDayIndices
    }
}
