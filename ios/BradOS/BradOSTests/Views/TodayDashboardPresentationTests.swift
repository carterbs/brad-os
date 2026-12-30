import Foundation
import Testing
@testable import Brad_OS
import BradOSCore

@Suite("Today loading and presentation")
@MainActor
struct TodayDashboardPresentationTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("New tabs have placeholders, not an empty meal plan or a rest day")
    func coldStart() {
        let model = makeModel()
        let presentation = TodayDashboardPresentation(model: model)
        #expect(presentation.schedule == nil)
        #expect(presentation.meals == nil)
        model.workout = Workout.mockTodayWorkout
        model.todayMeals = [MealPlanEntry(dayIndex: 0, mealType: .lunch, mealId: "soup", mealName: "Soup")]
        #expect(presentation.schedule == nil)
        #expect(presentation.meals == nil)
    }

    @Test("Unrelated state changes leave the visible cards alone, scope reset clears them")
    func publishOnlySettledResults() async {
        let model = makeModel()
        let presentation = TodayDashboardPresentation(model: model)
        await model.loadDashboard()
        let schedule = presentation.schedule
        let meals = presentation.meals
        #expect(schedule != nil)
        #expect(meals != nil)
        model.workout = Workout.mockTodayWorkout
        model.todayMeals = [MealPlanEntry(dayIndex: 0, mealType: .lunch, mealId: "soup", mealName: "Soup")]
        #expect(presentation.schedule == schedule)
        #expect(presentation.meals == meals)
        model.resetMealPlanForScopeChange()
        #expect(presentation.meals == nil)
        #expect(presentation.schedule == schedule)
        model.resetForScopeChange()
        #expect(presentation.schedule == nil)
    }

    @Test("Same-context refresh failures retain last known workouts read only and completed activities")
    func refreshFailure() {
        let previous = previousSchedule()
        var failed = TodayScheduleSnapshot(day: previous.day, revision: previous.revision)
        failed.scheduleFailed = true
        failed.activitiesFailed = true
        failed.retainUnavailableData(from: previous, latestWorkout: nil)
        #expect(failed.activities == previous.activities)
        #expect(failed.savedWorkouts == previous.workouts)
        #expect(failed.workouts.isEmpty)
        #expect(!failed.isRestToday)
    }

    @Test("Changed policy, day, or confirmed completion never restores an obsolete workout")
    func staleContext() {
        let previous = previousSchedule()
        for (day, revision) in [("2027-01-07", 8), ("2027-01-08", 7)] {
            var changed = TodayScheduleSnapshot(day: day, revision: revision)
            changed.scheduleFailed = true
            changed.activitiesFailed = true
            changed.retainUnavailableData(from: previous, latestWorkout: nil)
            #expect(changed.activities.isEmpty)
            #expect(changed.savedWorkouts.isEmpty)
        }
        var updated = TodayScheduleSnapshot(day: previous.day, revision: previous.revision)
        updated.scheduleFailed = true
        var workout = Workout.mockTodayWorkout
        workout.status = .completed
        updated.retainUnavailableData(from: previous, latestWorkout: workout)
        #expect(updated.savedWorkouts.isEmpty)
        #expect(updated.activities.isEmpty)
    }

    @Test("Repeated tab visits use the five-minute freshness window, day and policy")
    func warmReturn() {
        let key = TodayPlanningKey(date: "2027-01-07", revision: 7)
        #expect(!key.needsReload(previous: key, loadedAt: now, now: now.addingTimeInterval(299)))
        #expect(key.needsReload(previous: key, loadedAt: now, now: now.addingTimeInterval(300)))
        #expect(key.needsReload(previous: key, loadedAt: nil, now: now))
        #expect(key.needsReload(previous: TodayPlanningKey(date: "2027-01-06", revision: 7), loadedAt: now, now: now))
        #expect(key.needsReload(previous: TodayPlanningKey(date: key.date, revision: 8), loadedAt: now, now: now))
    }

    @Test("Overlapping starts and a fresh return share one load, pull to refresh loads again")
    func joinActiveLoad() async {
        let model = makeModel()
        let presentation = TodayDashboardPresentation(model: model)
        let client = MockAPIClient.empty
        let vacation = VacationViewModel(apiClient: client)
        async let first: Void = presentation.load(vacation: vacation) {}
        async let second: Void = presentation.load(vacation: vacation) {}
        _ = await (first, second)
        await presentation.load(vacation: vacation) {}
        #expect(model.scheduleGeneration == 1)
        #expect(client.capturedVacationSnapshotRequestCount == 1)

        await presentation.load(vacation: vacation, forceRefreshIntervals: true) {}
        #expect(model.scheduleGeneration == 2)
        #expect(client.capturedVacationSnapshotRequestCount == 2)
    }

    private func makeModel() -> DashboardViewModel {
        let container = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return DashboardViewModel(
            apiClient: MockAPIClient.empty,
            cacheService: MealPlanCacheService(containerURL: container),
            userDefaults: MockUserDefaults()
        )
    }

    private func previousSchedule() -> TodayScheduleSnapshot {
        var previous = TodayScheduleSnapshot(day: "2027-01-07", revision: 7)
        previous.workouts = [Workout.mockTodayWorkout]
        previous.dateLabel = "Today"
        previous.activities = [CalendarActivity(id: "ride", type: .cycling, date: now, summary: ActivitySummary())]
        return previous
    }
}
