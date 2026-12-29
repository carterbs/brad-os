import Foundation

extension DashboardViewModel {
    /// The first date to show in Today: continuation first, then the earliest outstanding date.
    public var nextScheduleDate: String? {
        let today = planningDate
        if workout?.status == .inProgress { return today }
        let workoutDates = eligibleOutstandingWorkouts()
            .map { localDateString(for: $0.scheduledDate) }
            .filter { $0 >= today }
        let rideDates = (intervalsPlan?.events ?? [])
            .filter { $0.confirmedActivityId == nil && $0.date >= today && !isRidePaused($0) }
            .map(\.date)
        return (workoutDates + rideDates).min()
    }

    public var nextScheduleWorkouts: [Workout] {
        guard let nextDate = nextScheduleDate else { return [] }
        var workouts = eligibleOutstandingWorkouts().filter { localDateString(for: $0.scheduledDate) == nextDate }
        if workout?.status == .inProgress, let current = workout {
            workouts.append(current)
        }
        var seen = Set<String>()
        return workouts
            .filter { seen.insert($0.id).inserted }
            .sorted { lhs, rhs in
                if lhs.status != rhs.status { return lhs.status == .inProgress }
                return lhs.id < rhs.id
            }
    }

    public var nextScheduleRides: [IntervalsPlannedRide] {
        guard let nextDate = nextScheduleDate else { return [] }
        return (intervalsPlan?.events ?? [])
            .filter { $0.date == nextDate && $0.confirmedActivityId == nil && !isRidePaused($0) }
            .sorted { $0.providerId < $1.providerId }
    }

    public var showsRestToday: Bool {
        guard !vacationState.isActive else { return false }
        guard
            !isLoadingWorkout,
            !isLoadingSchedule,
            !isLoadingIntervalsPlan,
            !isLoadingActivities,
            workoutError == nil,
            scheduleError == nil,
            activitiesError == nil,
            let intervalsPlan,
            intervalsPlan.status == .connected,
            !intervalsPlan.isStale
        else { return false }
        let today = planningDate
        let hasLift = eligibleOutstandingWorkouts().contains { localDateString(for: $0.scheduledDate) == today }
            || workout?.status == .inProgress
        let hasRide = intervalsPlan.events.contains {
            $0.date == today && $0.confirmedActivityId == nil && !isRidePaused($0)
        }
        let hasCompletedLiftOrRide = todayActivities.contains { $0.type == .workout || $0.type == .cycling }
        return !hasLift && !hasRide && !hasCompletedLiftOrRide
    }

    public func scheduleDateLabel(_ date: String) -> String {
        let today = planningDate
        if date == today { return "Today" }
        let tomorrow = VacationDates.offset(today, by: 1)
        if date == tomorrow { return "Tomorrow" }
        guard let localDate = dateFromLocalDateString(date) else { return date }
        let formatter = DateFormatter()
        formatter.calendar = planningCalendar
        formatter.timeZone = planningTimeZone
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate("EEEE, MMM d")
        return formatter.string(from: localDate)
    }

    public var nextScheduleStatusMessage: String? {
        if scheduleError != nil || workoutError != nil {
            return "Workout schedule is unavailable. Refresh to try again."
        }
        if rideConfirmationError != nil {
            return "Could not link the recorded ride. Refresh the calendar and try again."
        }
        if let intervalsPlan {
            return intervalsPlan.status == .connected && !intervalsPlan.isStale ? nil : intervalsPlan.message
        }
        if intervalsPlanError != nil {
            return "Intervals.icu calendar is unavailable. Check the connection and refresh."
        }
        return nil
    }

    public var vacationStatusMessage: String? {
        if vacationSnapshot != nil {
            if isVacationSnapshotStale || isShowingCachedVacationSnapshot {
                return "Showing saved vacation policy. Refresh to confirm current status."
            }
            return nil
        }
        if vacationSnapshotError != nil {
            return "Vacation status is unavailable. Regular plans are shown."
        }
        return nil
    }

    func localDateString(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = planningCalendar
        formatter.timeZone = planningTimeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private func dateFromLocalDateString(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.calendar = planningCalendar
        formatter.timeZone = planningTimeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: value)
    }
}
