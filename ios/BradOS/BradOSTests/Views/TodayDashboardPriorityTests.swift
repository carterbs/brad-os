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

    @Test("meal widget links replace lifting navigation and repeat delivery")
    func mealWidgetLinkReplacesLiftingNavigation() throws {
        let appState = AppState()
        appState.selectedWorkoutId = "draft-workout"
        appState.isShowingLiftingContext = true
        let url = try #require(URL(string: "brados://mealplan?date=2026-07-06&sessionId=widget-session"))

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
}

@Suite("Recovery detail dismissal")
struct RecoveryDetailDismissalTests {
    @Test("closing clears the presenting state and dismisses the navigation stack")
    func closeClearsPresentation() {
        var isPresented = true
        var environmentDismissed = false

        RecoveryDetailCloseAction(
            closePresentation: { isPresented = false },
            dismissEnvironment: { environmentDismissed = true }
        ).perform()

        #expect(!isPresented)
        #expect(environmentDismissed)
    }
}

private func priorityWorkout(status: WorkoutStatus) -> Workout {
    Workout(
        id: "today-workout",
        mesocycleId: "mesocycle",
        planDayId: "plan-day",
        weekNumber: 1,
        scheduledDate: Date(timeIntervalSince1970: 0),
        status: status,
        planDayName: "Upper Body"
    )
}
