import BradOSCore
import Combine
import Foundation

struct TodayPlanningKey: Equatable {
    let date: String
    let revision: Int?

    func needsReload(previous: Self, loadedAt: Date?, now: Date) -> Bool {
        guard self == previous, let loadedAt else { return true }
        return now.timeIntervalSince(loadedAt) >= 300 || now < loadedAt
    }
}

/// Publish one coherent result for each section. Intermediate HTTP results and loading
/// flags belong to the model and must not repeatedly lay out an unrelated section.
@MainActor
final class TodayDashboardPresentation: ObservableObject {
    let model: DashboardViewModel
    @Published private(set) var schedule: TodayScheduleSnapshot?
    @Published private(set) var meals: TodayMealsSnapshot?
    @Published private(set) var lastLoadTime: Date?
    private var subscriptions = Set<AnyCancellable>()
    private var activeLoad: Task<Void, Never>?

    init(model: DashboardViewModel) {
        self.model = model
        model.$scheduleGeneration.sink { [weak self] generation in
            guard let self else { return }
            let snapshot = generation == 0 ? nil : TodayScheduleSnapshot.capture(self.model, previous: self.schedule)
            if self.schedule != snapshot { self.schedule = snapshot }
        }.store(in: &subscriptions)
        model.$mealsGeneration.sink { [weak self] generation in
            guard let self else { return }
            let snapshot = generation == 0 ? nil : TodayMealsSnapshot(self.model)
            if self.meals != snapshot { self.meals = snapshot }
        }.store(in: &subscriptions)
    }

    func invalidate() {
        activeLoad?.cancel()
        activeLoad = nil
        lastLoadTime = nil
    }

    /// Join the cold load if the app's vacation policy resolves while it is running.
    /// A deliberate pull still gets a fresh Intervals request, even after a warm return.
    func load(
        vacation: VacationViewModel,
        forceRefreshIntervals: Bool = false,
        afterDashboard: @escaping @MainActor () async -> Void
    ) async {
        if let activeLoad { await activeLoad.value }
        guard !Task.isCancelled, activeLoad == nil else { return }
        let now = Date()
        vacation.rolloverIfNeeded(at: now)
        let requested = TodayPlanningKey(date: vacation.planningDate, revision: vacation.snapshot?.revision)
        let displayed = TodayPlanningKey(date: model.planningDate, revision: model.vacationSnapshot?.revision)
        if !forceRefreshIntervals, model.hasLoadedDashboard, meals != nil, schedule != nil,
           !requested.needsReload(previous: displayed, loadedAt: lastLoadTime, now: now) {
            model.restoreCurrentMealsIfChanged(at: now)
            return
        }

        // A different day or policy can make previous meals and lifts ineligible.
        if requested != displayed {
            schedule = nil
            meals = nil
        }
        let task = Task { @MainActor in
            await model.loadDashboard(date: now, forceRefreshIntervals: forceRefreshIntervals, vacation: vacation)
            guard !Task.isCancelled else { return }
            await afterDashboard()
            guard !Task.isCancelled else { return }
            lastLoadTime = Date()
            activeLoad = nil
        }
        activeLoad = task
        await task.value
    }
}

struct TodayScheduleSnapshot: Equatable {
    let day: String
    let revision: Int?
    var dateLabel: String?
    var workouts: [Workout] = []
    var savedWorkouts: [Workout] = []
    var rides: [IntervalsPlannedRide] = []
    var activities: [CalendarActivity] = []
    var scheduleFailed = false
    var activitiesFailed = false
    var isRestToday = false
    var calendarStatus: IntervalsCalendarStatus?
    var isCalendarStale = false
    var lastSuccessfulAt: Date?
    var statusMessage: String?
    var pausedWorkoutCount = 0
    var pausedRideCount = 0
    var vacationEmptyMessage: String?

    @MainActor
    static func capture(_ model: DashboardViewModel, previous: Self?) -> Self {
        var result = Self(day: model.planningDate, revision: model.vacationSnapshot?.revision)
        result.dateLabel = model.nextScheduleDate.map(model.scheduleDateLabel)
        result.workouts = model.nextScheduleWorkouts
        result.rides = model.nextScheduleRides
        result.activities = model.todayActivities
        result.scheduleFailed = model.scheduleError != nil
        result.activitiesFailed = model.activitiesError != nil
        result.isRestToday = model.showsRestToday && model.vacationState.phase != .unknown
        result.calendarStatus = model.intervalsPlan?.status
        result.isCalendarStale = model.intervalsPlan?.isStale ?? false
        result.lastSuccessfulAt = model.intervalsPlan?.lastSuccessfulAt
        result.statusMessage = model.nextScheduleStatusMessage
        result.pausedWorkoutCount = model.pausedWorkouts.count
        result.pausedRideCount = model.pausedRides.count
        if model.isTrainingPausedToday, result.dateLabel == nil, !result.scheduleFailed,
           model.workoutError == nil, result.calendarStatus == .connected, !result.isCalendarStale,
           model.vacationSnapshot != nil {
            result.vacationEmptyMessage = result.pausedWorkoutCount + result.pausedRideCount == 0
                ? "No eligible plans in the loaded range. Refresh to check further ahead."
                : "No eligible plans during vacation. Paused plans remain available."
        }
        result.retainUnavailableData(from: previous, latestWorkout: model.workout)
        return result
    }

    mutating func retainUnavailableData(from previous: Self?, latestWorkout: Workout?) {
        guard let previous, day == previous.day, revision == previous.revision else { return }
        if activitiesFailed { activities = previous.activities }
        guard scheduleFailed, workouts.isEmpty, rides.isEmpty else { return }
        // A saved schedule is informational only. Never offer an action for an unverified lift.
        savedWorkouts = (previous.workouts + previous.savedWorkouts).filter { workout in
            if let latestWorkout, latestWorkout.id == workout.id { return false }
            return !activities.contains { $0.id == "workout-\(workout.id)" }
        }
        if !savedWorkouts.isEmpty { dateLabel = previous.dateLabel }
        isRestToday = false
    }
}

struct TodayMealsSnapshot: Equatable {
    let todayMeals: [MealPlanEntry]
    let prepAheadMealIds: Set<String>
    let prepAheadMeals: [MealPlanEntry]
    let prepDuringVacationMealIds: Set<String>
    let isShowingCachedPlan: Bool
    let cachedPlanIsForCurrentWeek: Bool
    let cachedPlanWeekIsVerified: Bool
    let isOffline: Bool
    let cachedPlanVerifiedAt: Date?
    let date: Date
    let calendar: Calendar
    let locale: Locale
    let isMealPlanningPaused: Bool
    let hasSavedPlan: Bool
    let failed: Bool

    @MainActor
    init(_ model: DashboardViewModel) {
        todayMeals = model.todayMeals
        prepAheadMealIds = model.prepAheadMealIds
        prepAheadMeals = model.prepAheadMeals
        prepDuringVacationMealIds = model.prepFallsDuringVacationMealIds
        isShowingCachedPlan = model.isShowingCachedMealPlan
        cachedPlanIsForCurrentWeek = model.cachedMealPlanIsForCurrentWeek
        cachedPlanWeekIsVerified = model.cachedMealPlanWeekIsVerified
        isOffline = model.isMealPlanOffline
        cachedPlanVerifiedAt = model.cachedMealPlanSnapshot?.verifiedAt
        date = model.todayDate
        calendar = model.planningCalendar
        locale = model.locale
        isMealPlanningPaused = model.isMealPlanningPausedToday
        hasSavedPlan = model.cachedMealPlanSnapshot?.session.isFinalized == true
        failed = model.mealPlanLoadFailed
    }
}
