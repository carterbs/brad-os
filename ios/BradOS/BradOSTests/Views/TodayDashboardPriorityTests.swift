import Foundation
import Testing
@testable import Brad_OS
import BradOSCore

@Suite("Today dashboard priority")
struct TodayDashboardPriorityTests {
    @Test("pending workouts lead with the Start Workout action")
    func pendingWorkoutIsPrimary() {
        let workout = priorityWorkout(status: .pending)
        let state = WorkoutDashboardCardState(workout: workout, isLoading: false)

        #expect(state.isReadyWorkout)
        #expect(state.badgeLabel == "Ready")
        #expect(state.actionLabel == "Start Workout")
        #expect(TodayDashboardPrimaryCard.first(workout: workout, isLoading: false) == .workout)
        #expect(TodayDashboardPrimaryCard.first(workout: workout, isLoading: true) == .workout)
    }

    @Test("loading and missing workouts keep meals first")
    func unavailableWorkoutKeepsMealsPrimary() {
        let loadingState = WorkoutDashboardCardState(workout: nil, isLoading: true)
        let emptyState = WorkoutDashboardCardState(workout: nil, isLoading: false)

        #expect(loadingState == .loading)
        #expect(loadingState.actionLabel == nil)
        #expect(emptyState == .noWorkout)
        #expect(emptyState.badgeLabel == nil)
        #expect(TodayDashboardPrimaryCard.first(workout: nil, isLoading: true) == .meals)
        #expect(TodayDashboardPrimaryCard.first(workout: nil, isLoading: false) == .meals)
    }

    @Test("in-progress workouts keep Continue available behind meals")
    func inProgressWorkoutKeepsContinueAction() {
        let workout = priorityWorkout(status: .inProgress)
        let state = WorkoutDashboardCardState(workout: workout, isLoading: false)

        #expect(state.badgeLabel == "In Progress")
        #expect(state.actionLabel == "Continue")
        #expect(TodayDashboardPrimaryCard.first(workout: workout, isLoading: false) == .meals)
    }

    @Test("completed and skipped workouts keep View available behind meals")
    func finishedWorkoutsKeepViewAction() {
        for status in [WorkoutStatus.completed, .skipped] {
            let workout = priorityWorkout(status: status)
            let state = WorkoutDashboardCardState(workout: workout, isLoading: false)

            #expect(state.actionLabel == "View")
            #expect(!state.isReadyWorkout)
            #expect(TodayDashboardPrimaryCard.first(workout: workout, isLoading: false) == .meals)
        }

        #expect(WorkoutDashboardCardState(status: .completed).badgeLabel == "Completed")
        #expect(WorkoutDashboardCardState(status: .skipped).badgeLabel == "Skipped")
    }
}

@Suite("Today dashboard layout")
struct TodayDashboardLayoutTests {
    @Test("recovery is the first card and workouts group precedes streak and meals")
    func recoveryLeadsDashboard() {
        #expect(TodayDashboardCardKind.allCases == [.recovery, .workouts, .trainingStreak, .meals])
        #expect(TodayWorkoutsCopy.heading == "Workouts")
        #expect(TodayWorkoutsCopy.nextSublabel == "Up next")
        #expect(TodayWorkoutsCopy.completedSublabel == "Completed today")
    }
}

@Suite("Today workout rows")
struct TodayWorkoutRowPresentationTests {
    @Test("tomorrow lifting opens the exact workout without offering to start it")
    func tomorrowLiftingOpensDetails() {
        let workout = priorityWorkout(
            id: "tomorrow-upper",
            status: .pending,
            planDayName: "Upper Body"
        )
        let row = TodayWorkoutRowPresentation(workout: workout, dateLabel: "Tomorrow")

        #expect(row.workoutId == "tomorrow-upper")
        #expect(row.title == "Upper Body")
        #expect(row.subtitle == "Week 1")
        #expect(row.statusLabel == "Scheduled")
        #expect(row.actionLabel == "Open workout")
        #expect(row.isFuture)
        #expect(row.accessibilityLabel.contains("Tomorrow"))
        #expect(!row.accessibilityLabel.localizedCaseInsensitiveContains("start"))
        #expect(row.accessibilityHint == "Opens workout details without starting it.")
        #expect(row.rowAccessibilityIdentifier == "today.nextWorkout.tomorrow-upper")
        #expect(row.actionAccessibilityIdentifier == "today.openWorkout.tomorrow-upper")
        #expect(row.futureAccessibilityIdentifier == "today.futureWorkout.tomorrow-upper")
    }

    @Test("in-progress, completed, and skipped rows keep their own states")
    func workoutStatesRemainDistinct() {
        let inProgress = TodayWorkoutRowPresentation(
            workout: priorityWorkout(id: "active", status: .inProgress, planDayName: "Pull Day"),
            dateLabel: "Today"
        )
        #expect(inProgress.title == "Pull Day")
        #expect(inProgress.statusLabel == "In Progress")
        #expect(inProgress.subtitle == "In progress · Week 1")
        #expect(inProgress.actionLabel == "Continue")
        #expect(!inProgress.isFuture)
        #expect(!inProgress.accessibilityLabel.localizedCaseInsensitiveContains("start"))

        let completed = TodayWorkoutRowPresentation(
            workout: priorityWorkout(id: "local-complete", status: .completed, planDayName: "Upper Body"),
            dateLabel: "Today"
        )
        #expect(completed.subtitle == "Finished · Saved on this iPhone")
        #expect(completed.statusLabel == "Completed")
        #expect(completed.actionLabel == "View workout")
        #expect(completed.isCompleted)

        let skipped = TodayWorkoutRowPresentation(
            workout: priorityWorkout(id: "skipped", status: .skipped, planDayName: "Legs"),
            dateLabel: "Today"
        )
        #expect(skipped.statusLabel == "Skipped")
        #expect(skipped.actionLabel == "View workout")
        #expect(!skipped.isCompleted)
    }

    @Test("row navigation preserves the exact scheduled workout id")
    @MainActor
    func rowNavigationUsesWorkoutId() {
        let row = TodayWorkoutRowPresentation(
            workout: priorityWorkout(id: "tomorrow-lower", status: .pending, planDayName: "Lower Body"),
            dateLabel: "Tomorrow"
        )
        let appState = AppState()

        appState.navigateToWorkout(row.workoutId)

        #expect(appState.rootDestination == .lifting)
        #expect(appState.selectedWorkoutId == "tomorrow-lower")
        #expect(appState.liftingNavigationPath.count == 1)
        #expect(!row.actionLabel.localizedCaseInsensitiveContains("start"))
    }
}

@Suite("Today completed activities")
struct TodayActivityRowPresentationTests {
    @Test("completed activity summaries are meaningful by activity type")
    func completedActivitySummaries() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let workout = CalendarActivity(
            id: "workout-upper-1",
            type: .workout,
            date: date,
            completedAt: date,
            summary: ActivitySummary(
                dayName: "Push Day",
                exerciseCount: 5,
                setsCompleted: 15,
                totalSets: 15,
                weekNumber: 2
            )
        )
        let workoutRow = TodayActivityRowPresentation(activity: workout)
        #expect(workoutRow.title == "Push Day")
        #expect(workoutRow.detail == "15/15 sets · Week 2")
        #expect(workoutRow.statusLabel == "Completed")
        #expect(workoutRow.workoutId == "upper-1")
        #expect(workoutRow.rowAccessibilityIdentifier == "today.activity.workout-upper-1")

        let stretch = CalendarActivity(
            id: "stretch-1",
            type: .stretch,
            date: date,
            completedAt: date,
            summary: ActivitySummary(totalDurationSeconds: 480, regionsCompleted: 8)
        )
        let stretchRow = TodayActivityRowPresentation(activity: stretch)
        #expect(stretchRow.title == "Stretch")
        #expect(stretchRow.detail == "8 regions · 8 min")
        #expect(stretchRow.statusLabel == "Completed")
        #expect(stretchRow.workoutId == nil)

        let meditation = CalendarActivity(
            id: "meditation-1",
            type: .meditation,
            date: date,
            completedAt: date,
            summary: ActivitySummary(durationSeconds: 600, meditationType: "basic-breathing")
        )
        let meditationRow = TodayActivityRowPresentation(activity: meditation)
        #expect(meditationRow.title == "Meditate")
        #expect(meditationRow.detail == "Breathing · 10 min")

        let cycling = CalendarActivity(
            id: "cycling-1",
            type: .cycling,
            date: date,
            completedAt: date,
            summary: ActivitySummary(durationMinutes: 45, distanceMeters: 18_500, tss: 64, cyclingType: "threshold")
        )
        let cyclingRow = TodayActivityRowPresentation(activity: cycling)
        #expect(cyclingRow.title == "Cycling")
        #expect(cyclingRow.detail == "Threshold · 45 min · 18.5 km")
    }

    @Test("missing summaries omit placeholders and incomplete activities omit completion")
    func missingSummaryDoesNotInventValues() {
        let activity = CalendarActivity(
            id: "stretch-empty",
            type: .stretch,
            date: Date(),
            summary: ActivitySummary()
        )
        let row = TodayActivityRowPresentation(activity: activity)

        #expect(row.title == "Stretch")
        #expect(row.detail == nil)
        #expect(row.statusLabel == nil)
        #expect(row.accessibilityLabel == "Stretch")
        #expect(row.workoutId == nil)
    }
}

@Suite("Content view navigation")
@MainActor
struct ContentViewNavigationTests {
    @Test("explicit stretch and meal plan contexts outrank a restored workout")
    func explicitContextOutranksRestoredWorkout() {
        let appState = AppState()
        appState.isShowingLiftingContext = true

        appState.isShowingStretch = true
        #expect(appState.rootDestination == .stretch)

        appState.isShowingStretch = false
        appState.isShowingMealPlan = true
        #expect(appState.rootDestination == .mealPlan)
    }

    @Test("workout routes reopen the exact workout through the lifting context")
    func repeatedWorkoutRouteReopensExactWorkout() {
        let appState = AppState()
        let workoutId = "synthetic-active-workout"
        appState.isShowingMealPlan = true

        appState.navigateToWorkout(workoutId)
        #expect(appState.rootDestination == .lifting)
        #expect(appState.selectedWorkoutId == workoutId)
        #expect(appState.workoutRouteRevision == 1)
        #expect(appState.liftingNavigationPath.count == 1)

        appState.selectedWorkoutId = nil
        appState.navigateToWorkout(workoutId)
        #expect(appState.rootDestination == .lifting)
        #expect(appState.selectedWorkoutId == workoutId)
        #expect(appState.workoutRouteRevision == 2)
        #expect(appState.liftingNavigationPath.count == 1)
    }

    @Test("meal widget links replace lifting navigation and repeat delivery")
    func mealWidgetLinkReplacesLiftingNavigation() throws {
        let cacheService = try makeScopedCacheService(environment: "https://api.example.test/api/dev")
        let appState = AppState(mealPlanCacheService: cacheService)
        appState.selectedWorkoutId = "draft-workout"
        appState.isShowingLiftingContext = true
        let scopeToken = try #require(cacheService.currentScopeToken())
        let url = try #require(URL(string: "brados://mealplan?date=2026-07-06&sessionId=widget-session&scope=\(scopeToken)"))

        appState.openMealPlan(from: url)
        let firstDelivery = try #require(appState.mealPlanWidgetRouteDelivery)

        #expect(appState.rootDestination == .mainTabs)
        #expect(appState.selectedTab == .meals)
        #expect(!appState.isShowingLiftingContext)
        #expect(appState.selectedWorkoutId == "draft-workout")
        #expect(firstDelivery.route?.localDate == "2026-07-06")

        appState.openMealPlan(from: url)
        let repeatedDelivery = try #require(appState.mealPlanWidgetRouteDelivery)

        #expect(repeatedDelivery.id != firstDelivery.id)
        #expect(repeatedDelivery.route == firstDelivery.route)
        #expect(appState.rootDestination == .mainTabs)
        #expect(appState.selectedWorkoutId == "draft-workout")
    }

    @Test("widget links from a retired API environment do not navigate")
    func oldEnvironmentWidgetLinkIsIgnored() throws {
        let cacheService = try makeScopedCacheService(environment: "https://api.example.test/api/prod")
        let oldToken = try #require(cacheService.currentScopeToken())
        let appState = AppState(mealPlanCacheService: cacheService)
        appState.selectedTab = .today
        let oldURL = try #require(URL(string: "brados://mealplan?date=2026-07-06&sessionId=same-session&scope=\(oldToken)"))

        #expect(cacheService.activate(scope: try makeCacheScope("https://api.example.test/api/dev")))
        appState.openMealPlan(from: oldURL)

        #expect(appState.selectedTab == .today)
        #expect(appState.mealPlanWidgetRouteDelivery == nil)
        #expect(!appState.isShowingMealPlan)
    }

    @Test("unlinked launch restores lifting and stretch links retain the workout")
    func unlinkedLaunchRestoresLiftingAndStretchKeepsWorkout() {
        let appState = AppState()
        appState.selectedWorkoutId = "draft-workout"
        appState.isShowingLiftingContext = true

        #expect(appState.rootDestination == .lifting)

        appState.openStretch()

        #expect(appState.rootDestination == .stretch)
        #expect(!appState.isShowingLiftingContext)
        #expect(appState.selectedWorkoutId == "draft-workout")
    }

    private func makeScopedCacheService(environment: String) throws -> MealPlanCacheService {
        let containerURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let service = MealPlanCacheService(containerURL: containerURL)
        #expect(service.activate(scope: try makeCacheScope(environment)))
        return service
    }

    private func makeCacheScope(_ environment: String) throws -> MealPlanCacheScope {
        let apiBaseURL = try #require(URL(string: environment))
        let scope = MealPlanCacheScope(
            installationIdentifier: "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b",
            apiBaseURL: apiBaseURL
        )
        return try #require(scope)
    }
}

private func priorityWorkout(
    id: String = "today-workout",
    status: WorkoutStatus,
    planDayName: String? = "Upper Body"
) -> Workout {
    Workout(
        id: id,
        mesocycleId: "mesocycle",
        planDayId: "plan-day",
        weekNumber: 1,
        scheduledDate: Date(timeIntervalSince1970: 0),
        status: status,
        planDayName: planDayName
    )
}
