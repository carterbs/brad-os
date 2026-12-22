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
