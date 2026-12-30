import Foundation
import Testing
@testable import BradOSCore

@Suite("DashboardViewModel vacation eligibility")
@MainActor
struct DashboardViewModelVacationTests {
    private func calendar(_ zone: String) throws -> Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = try #require(TimeZone(identifier: zone))
        value.locale = Locale(identifier: "en_US_POSIX")
        value.firstWeekday = 2
        return value
    }

    private func iso(_ value: String) throws -> Date {
        try #require(ISO8601DateFormatter().date(from: value))
    }

    private func snapshot(
        revision: Int = 3,
        planningDate: String = "2027-01-20",
        windows: [VacationWindow]? = nil
    ) -> VacationSnapshot {
        VacationSnapshot(
            revision: revision,
            planningDate: planningDate,
            planningTimeZone: "America/New_York",
            verifiedAt: Date(timeIntervalSince1970: 1_800_000_000),
            windows: windows ?? [
                VacationWindow(id: "window-1", startDate: "2027-01-16", lastAwayDate: "2027-01-24", scopes: [.training, .meals])
            ]
        )
    }

    private func workout(id: String, date: Date, status: WorkoutStatus = .pending, pause: WorkoutVacationPause? = nil) -> Workout {
        Workout(
            id: id,
            mesocycleId: "meso-1",
            planDayId: "day-1",
            weekNumber: 3,
            scheduledDate: date,
            status: status,
            vacationPause: pause
        )
    }

    @Test("Today consumes the verified app policy and publishes one revision per settled section")
    func dashboardPublishesSettledSections() async throws {
        let today = try iso("2027-01-19T15:00:00Z")
        let mock = MockAPIClient()
        mock.mockVacationSnapshot = snapshot(windows: [])
        let policy = VacationViewModel(apiClient: mock, now: { today })
        await policy.load()
        let cache = VacationRecordingMealPlanCacheService()
        let vm = DashboardViewModel(
            apiClient: mock, cacheService: cache, userDefaults: MockUserDefaults(),
            calendar: try calendar("America/New_York"), todayDate: today
        )
        #expect(!vm.hasLoadedDashboard)
        #expect(vm.scheduleGeneration == 0 && vm.mealsGeneration == 0)
        await vm.loadDashboard(date: today, vacation: policy)
        #expect(mock.capturedVacationSnapshotRequestCount == 1)
        #expect(vm.vacationSnapshot == policy.snapshot)
        #expect(vm.hasLoadedDashboard)
        #expect(vm.scheduleGeneration == 1 && vm.mealsGeneration == 1)
        let plan = MealPlanSession(
            id: "fresh", plan: [MealPlanEntry(dayIndex: 1, mealType: .lunch, mealId: "lunch", mealName: "Lunch")],
            mealsSnapshot: [], history: [], isFinalized: true, createdAt: today, updatedAt: today
        )
        cache.cache(plan, verifiedAt: today, weekStartDate: "2027-01-18")
        vm.restoreCurrentMealsIfChanged(at: today)
        vm.restoreCurrentMealsIfChanged(at: today)
        #expect(vm.todayMeals.map(\.mealId) == ["lunch"])
        #expect(vm.mealsGeneration == 2)
        cache.invalidate()
        vm.restoreCurrentMealsIfChanged(at: today)
        vm.restoreCurrentMealsIfChanged(at: today)
        #expect(vm.cachedMealPlanSnapshot == nil)
        #expect(vm.todayMeals.isEmpty)
        #expect(vm.mealsGeneration == 3)
        await vm.refreshIntervalsPlan()
        #expect(vm.scheduleGeneration == 2)
        vm.resetForScopeChange()
        #expect(!vm.hasLoadedDashboard)
        #expect(vm.scheduleGeneration == 0 && vm.mealsGeneration == 0)
    }

    @Test("paused pending lifts and rides are excluded from Next but retained for explicit review")
    func pausedPlansExcludedFromNext() async throws {
        let newYork = try calendar("America/New_York")
        let today = try iso("2027-01-18T15:00:00Z")
        let pausedLift = workout(
            id: "paused-lift",
            date: try iso("2027-01-18T05:00:00Z"),
            pause: WorkoutVacationPause(
                windowId: "window-1",
                revision: 3,
                scope: .training,
                startDate: "2027-01-16",
                lastAwayDate: "2027-01-24",
                activatedAt: try iso("2027-01-16T05:00:00Z")
            )
        )
        let eligibleLift = workout(id: "return-lift", date: try iso("2027-01-25T05:00:00Z"))
        let pausedRide = IntervalsPlannedRide(providerId: "paused-ride", date: "2027-01-19", title: "Tempo", activityType: "Ride")
        let eligibleRide = IntervalsPlannedRide(providerId: "return-ride", date: "2027-01-25", title: "Endurance", activityType: "Ride")
        let mock = MockAPIClient()
        mock.mockVacationSnapshot = snapshot()
        mock.mockWorkout = nil
        mock.mockWorkoutSchedule = [pausedLift, eligibleLift]
        mock.mockIntervalsPlan = IntervalsPlannedRidesResponse(
            status: .connected,
            events: [pausedRide, eligibleRide],
            lastSuccessfulAt: today,
            isStale: false,
            message: "Connected"
        )
        let vm = DashboardViewModel(
            apiClient: mock,
            calendar: newYork,
            locale: Locale(identifier: "en_US_POSIX"),
            todayDate: today
        )

        await vm.loadDashboard(date: today)

        #expect(vm.vacationState.phase == .active)
        #expect(vm.isTrainingPausedToday)
        #expect(vm.isMealPlanningPausedToday)
        #expect(vm.nextScheduleDate == "2027-01-25")
        #expect(vm.nextScheduleWorkouts.map(\.id) == ["return-lift"])
        #expect(vm.nextScheduleRides.map(\.providerId) == ["return-ride"])
        #expect(vm.pausedWorkouts.map(\.id) == ["paused-lift"])
        #expect(vm.pausedRides.map(\.providerId) == ["paused-ride"])
        #expect(!vm.showsRestToday)
    }

    @Test("in-progress workout continuation wins across vacation midnight")
    func activeWorkoutContinuationWins() async throws {
        let newYork = try calendar("America/New_York")
        let today = try iso("2027-01-20T15:00:00Z")
        let active = workout(id: "active-lift", date: try iso("2027-01-15T05:00:00Z"), status: .inProgress)
        let mock = MockAPIClient()
        mock.mockVacationSnapshot = snapshot()
        mock.mockWorkout = active
        mock.mockWorkoutSchedule = []
        mock.mockIntervalsPlan = IntervalsPlannedRidesResponse(
            status: .connected,
            events: [],
            lastSuccessfulAt: today,
            isStale: false,
            message: "Connected"
        )
        let vm = DashboardViewModel(apiClient: mock, calendar: newYork, todayDate: today)

        await vm.loadDashboard(date: today)

        #expect(vm.nextScheduleDate == "2027-01-20")
        #expect(vm.nextScheduleWorkouts.map(\.id) == ["active-lift"])
        #expect(vm.pausedWorkouts.isEmpty)
        #expect(!vm.showsRestToday)
    }

    @Test("long vacations fetch a bounded return-date preview")
    func longVacationExtendsBoundedScheduleWindow() async throws {
        let newYork = try calendar("America/New_York")
        let today = try iso("2027-02-01T15:00:00Z")
        let mock = MockAPIClient()
        mock.mockVacationSnapshot = snapshot(
            planningDate: "2027-02-01",
            windows: [VacationWindow(id: "long", startDate: "2027-02-01", lastAwayDate: "2027-02-20", scopes: [.training, .meals])]
        )
        mock.mockWorkout = nil
        mock.mockIntervalsPlan = IntervalsPlannedRidesResponse(
            status: .connected,
            events: [IntervalsPlannedRide(providerId: "return-ride", date: "2027-02-21", title: "Ride", activityType: "Ride")],
            lastSuccessfulAt: today,
            isStale: false,
            message: "Connected"
        )
        let vm = DashboardViewModel(apiClient: mock, calendar: newYork, todayDate: today)

        await vm.loadDashboard(date: today)

        #expect(mock.capturedWorkoutScheduleRequests.last?.startDate == "2027-02-01")
        #expect(mock.capturedWorkoutScheduleRequests.last?.endDate == "2027-02-21")
        #expect(mock.capturedIntervalsPlanRequests.last?.endDate == "2027-02-21")
        #expect(vm.nextScheduleDate == "2027-02-21")
        #expect(vm.nextScheduleRides.map(\.providerId) == ["return-ride"])
    }

    @Test("planning date follows the policy zone instead of the traveling device")
    func planningDateFollowsPolicyZone() async throws {
        let tokyo = try calendar("Asia/Tokyo")
        let instant = try iso("2027-01-25T00:30:00Z")
        let mock = MockAPIClient()
        mock.mockVacationSnapshot = snapshot(planningDate: "2027-01-24")
        mock.mockWorkout = nil
        mock.mockIntervalsPlan = IntervalsPlannedRidesResponse(
            status: .connected,
            events: [],
            lastSuccessfulAt: instant,
            isStale: false,
            message: "Connected"
        )
        let vm = DashboardViewModel(apiClient: mock, calendar: tokyo, todayDate: instant)

        await vm.loadDashboard(date: instant)

        #expect(vm.planningDate == "2027-01-24")
        #expect(vm.planningTimeZone.identifier == "America/New_York")
        #expect(mock.capturedTodayWorkoutDates.last == "2027-01-24")
        #expect(mock.capturedWorkoutScheduleRequests.last?.startDate == "2027-01-24")
        #expect(vm.isTrainingPausedToday)
        #expect(!vm.showsRestToday)
    }

    @Test("stale policy keeps suppressing paused plans and reports a caveat")
    func staleVacationPolicyKeepsSuppression() async throws {
        let newYork = try calendar("America/New_York")
        let today = try iso("2027-01-18T15:00:00Z")
        let pausedLift = workout(id: "paused-lift", date: try iso("2027-01-18T05:00:00Z"))
        let mock = MockAPIClient()
        mock.mockVacationSnapshot = snapshot()
        mock.mockWorkout = nil
        mock.mockWorkoutSchedule = [pausedLift]
        mock.mockIntervalsPlan = IntervalsPlannedRidesResponse(
            status: .unavailable,
            events: [],
            lastSuccessfulAt: nil,
            isStale: true,
            message: "Intervals.icu unavailable"
        )
        let vm = DashboardViewModel(apiClient: mock, calendar: newYork, todayDate: today)
        await vm.loadDashboard(date: today)
        #expect(vm.nextScheduleDate == nil)
        #expect(vm.pausedWorkouts.map(\.id) == ["paused-lift"])

        mock.mockVacationSnapshotError = APIError.network(URLError(.timedOut))
        await vm.loadDashboard(date: today)
        #expect(vm.vacationSnapshot?.revision == 3)
        #expect(vm.isVacationSnapshotStale)
        #expect(vm.vacationStatusMessage != nil)
        #expect(vm.pausedWorkouts.map(\.id) == ["paused-lift"])
        #expect(!vm.showsRestToday)
    }

    @Test("unavailable policy without saved dates defaults to ordinary off behavior")
    func unavailablePolicyDefaultsToOff() async throws {
        let newYork = try calendar("America/New_York")
        let today = try iso("2027-01-18T15:00:00Z")
        let mock = MockAPIClient()
        mock.mockVacationSnapshotError = APIError.network(URLError(.timedOut))
        mock.mockWorkout = nil
        mock.mockWorkoutSchedule = []
        mock.mockIntervalsPlan = IntervalsPlannedRidesResponse(
            status: .connected,
            events: [],
            lastSuccessfulAt: today,
            isStale: false,
            message: "Connected"
        )
        let vm = DashboardViewModel(apiClient: mock, calendar: newYork, todayDate: today)

        await vm.loadDashboard(date: today)

        #expect(vm.vacationSnapshot == nil)
        #expect(vm.vacationSnapshotError == nil)
        #expect(vm.vacationState.phase == .off)
        #expect(!vm.isTrainingPausedToday)
        #expect(!vm.isMealPlanningPausedToday)
        #expect(vm.vacationStatusMessage == nil)
        #expect(vm.showsRestToday)
    }

    @Test("cached off policy stays ordinary without a stale warning")
    func cachedOffPolicyStaysOrdinary() async throws {
        let newYork = try calendar("America/New_York")
        let today = try iso("2027-01-18T15:00:00Z")
        let mock = MockAPIClient()
        mock.mockVacationSnapshot = snapshot(planningDate: "2027-01-18", windows: [])
        mock.mockWorkout = nil
        mock.mockWorkoutSchedule = []
        mock.mockIntervalsPlan = IntervalsPlannedRidesResponse(
            status: .connected,
            events: [],
            lastSuccessfulAt: today,
            isStale: false,
            message: "Connected"
        )
        let vm = DashboardViewModel(apiClient: mock, calendar: newYork, todayDate: today)
        await vm.loadDashboard(date: today)

        mock.mockVacationSnapshotError = APIError.network(URLError(.timedOut))
        await vm.loadDashboard(date: today)

        #expect(vm.vacationSnapshot?.revision == 3)
        #expect(vm.vacationState.phase == .off)
        #expect(!vm.isVacationSnapshotStale)
        #expect(!vm.isShowingCachedVacationSnapshot)
        #expect(vm.vacationStatusMessage == nil)
    }

    @Test("Today meals suppress away dates, retain home slots, and flag prep during vacation")
    func datedMealsSuppressAwayAndPrepDuringVacation() async throws {
        let newYork = try calendar("America/New_York")
        let today = try iso("2027-01-19T15:00:00Z")
        let session = MealPlanSession(
            id: "dated-week",
            plan: [
                MealPlanEntry(dayIndex: 1, mealType: .breakfast, mealId: "tue-breakfast", mealName: "Oats"),
                MealPlanEntry(dayIndex: 2, mealType: .lunch, mealId: "wed-lunch", mealName: "Soup"),
                MealPlanEntry(dayIndex: 5, mealType: .dinner, mealId: "sat-home", mealName: "Saturday Curry"),
                MealPlanEntry(dayIndex: 6, mealType: .dinner, mealId: "sun-home", mealName: "Sunday Roast")
            ],
            mealsSnapshot: [
                Meal(id: "sat-home", name: "Saturday Curry", mealType: .dinner, effort: 2, hasRedMeat: false, prepAhead: true, createdAt: today, updatedAt: today),
                Meal(id: "sun-home", name: "Sunday Roast", mealType: .dinner, effort: 2, hasRedMeat: false, prepAhead: true, createdAt: today, updatedAt: today)
            ],
            history: [],
            isFinalized: true,
            createdAt: today,
            updatedAt: today,
            weekStart: "2027-01-18",
            policyRevision: 3,
            awayDayIndices: [1, 2]
        )
        let mock = MockAPIClient()
        mock.mockVacationSnapshot = snapshot(
            planningDate: "2027-01-19",
            windows: [VacationWindow(id: "window-1", startDate: "2027-01-19", lastAwayDate: "2027-01-22", scopes: [.meals])]
        )
        mock.mockLatestMealPlanSession = session
        let vm = DashboardViewModel(
            apiClient: mock,
            cacheService: VacationRecordingMealPlanCacheService(),
            userDefaults: MockUserDefaults(),
            calendar: newYork,
            locale: Locale(identifier: "en_US_POSIX"),
            todayDate: today
        )

        await vm.loadDashboard(date: today)

        #expect(vm.isTodayMealPlanAway)
        #expect(vm.todayMeals.isEmpty)
        #expect(vm.prepAheadMeals.isEmpty)
        #expect(vm.prepFallsDuringVacationMealIds.contains("sat-home"))
        #expect(vm.cachedMealPlanSnapshot?.session.id == "dated-week")

        let homeDay = try iso("2027-01-24T15:00:00Z")
        await vm.loadDashboard(date: homeDay)
        #expect(!vm.isTodayMealPlanAway)
        #expect(vm.todayMeals.map(\.mealId) == ["sun-home"])
        #expect(vm.prepFallsDuringVacationMealIds.contains("sat-home"))
    }

    @Test("legacy current-week responses resolve the planning week and show today's meals")
    func legacyCurrentWeekIsProjected() async throws {
        let newYork = try calendar("America/New_York")
        let today = try iso("2027-01-19T15:00:00Z")
        let legacy = MealPlanSession(
            id: "legacy-current",
            plan: [
                MealPlanEntry(dayIndex: 1, mealType: .lunch, mealId: "legacy-lunch", mealName: "Taco Bowl"),
                MealPlanEntry(dayIndex: 2, mealType: .dinner, mealId: "legacy-wed", mealName: "Wednesday")
            ],
            mealsSnapshot: [],
            history: [],
            isFinalized: true,
            createdAt: today,
            updatedAt: today
        )
        let mock = MockAPIClient()
        mock.mockLatestMealPlanSession = legacy
        let vm = DashboardViewModel(
            apiClient: mock,
            cacheService: VacationRecordingMealPlanCacheService(),
            userDefaults: MockUserDefaults(),
            calendar: newYork,
            locale: Locale(identifier: "en_US_POSIX"),
            todayDate: today
        )

        await vm.loadDashboard(date: today)

        #expect(vm.todayMeals.map(\.mealId) == ["legacy-lunch"])
        #expect(vm.cachedMealPlanIsForCurrentWeek)
        #expect(vm.cachedMealPlanWeekIsVerified)
        #expect(vm.cachedMealPlanSnapshot?.weekStartDate == "2027-01-18")
        #expect(!vm.isMealPlanOffline)
    }

    @Test("legacy older-week responses stay saved without projecting today's meals")
    func legacyOlderWeekIsNotProjected() async throws {
        let newYork = try calendar("America/New_York")
        let today = try iso("2027-01-19T15:00:00Z")
        let lastWeek = try iso("2027-01-12T15:00:00Z")
        let legacy = MealPlanSession(
            id: "legacy-old",
            plan: [
                MealPlanEntry(dayIndex: 1, mealType: .lunch, mealId: "old-lunch", mealName: "Old Lunch"),
                MealPlanEntry(dayIndex: 2, mealType: .dinner, mealId: "old-wed", mealName: "Old Wednesday")
            ],
            mealsSnapshot: [
                Meal(
                    id: "old-wed",
                    name: "Old Wednesday",
                    mealType: .dinner,
                    effort: 2,
                    hasRedMeat: false,
                    prepAhead: true,
                    createdAt: lastWeek,
                    updatedAt: lastWeek
                )
            ],
            history: [],
            isFinalized: true,
            createdAt: lastWeek,
            updatedAt: lastWeek
        )
        let mock = MockAPIClient()
        mock.mockLatestMealPlanSession = legacy
        let vm = DashboardViewModel(
            apiClient: mock,
            cacheService: VacationRecordingMealPlanCacheService(),
            userDefaults: MockUserDefaults(),
            calendar: newYork,
            locale: Locale(identifier: "en_US_POSIX"),
            todayDate: today
        )

        await vm.loadDashboard(date: today)

        #expect(vm.todayMeals.isEmpty)
        #expect(vm.prepAheadMeals.isEmpty)
        #expect(!vm.cachedMealPlanIsForCurrentWeek)
        #expect(vm.cachedMealPlanWeekIsVerified)
        #expect(vm.cachedMealPlanSnapshot?.session.id == "legacy-old")
        #expect(vm.cachedMealPlanSnapshot?.weekStartDate == "2027-01-11")
    }

    @Test("legacy cached snapshots use captured week metadata for today's meals")
    func legacyCachedSnapshotWeekMetadataProjectsToday() async throws {
        let newYork = try calendar("America/New_York")
        let today = try iso("2027-01-19T15:00:00Z")
        let staleUpdatedAt = try iso("2026-12-15T15:00:00Z")
        let cached = MealPlanSession(
            id: "cached-legacy",
            plan: [MealPlanEntry(dayIndex: 1, mealType: .lunch, mealId: "cached-lunch", mealName: "Cached Lunch")],
            mealsSnapshot: [],
            history: [],
            isFinalized: true,
            createdAt: staleUpdatedAt,
            updatedAt: staleUpdatedAt
        )
        let cacheService = VacationRecordingMealPlanCacheService()
        cacheService.cache(cached, verifiedAt: today, weekStartDate: "2027-01-18")
        let mock = MockAPIClient()
        mock.shouldFail = true
        let vm = DashboardViewModel(
            apiClient: mock,
            cacheService: cacheService,
            userDefaults: MockUserDefaults(),
            calendar: newYork,
            locale: Locale(identifier: "en_US_POSIX"),
            todayDate: today
        )

        await vm.loadDashboard(date: today)

        #expect(vm.todayMeals.map(\.mealId) == ["cached-lunch"])
        #expect(vm.cachedMealPlanIsForCurrentWeek)
        #expect(vm.cachedMealPlanWeekIsVerified)
        #expect(vm.cachedMealPlanSnapshot?.weekStartDate == "2027-01-18")
    }

    @Test("legacy current-week away overrides survive week resolution")
    func legacyAwayOverrideIsPreserved() async throws {
        let newYork = try calendar("America/New_York")
        let today = try iso("2027-01-19T15:00:00Z")
        let session = MealPlanSession(
            id: "legacy-away",
            plan: [
                MealPlanEntry(dayIndex: 1, mealType: .lunch, mealId: "tue", mealName: "Tuesday"),
                MealPlanEntry(dayIndex: 5, mealType: .dinner, mealId: "sat", mealName: "Saturday")
            ],
            mealsSnapshot: [],
            history: [],
            isFinalized: true,
            createdAt: today,
            updatedAt: today,
            weekStart: nil,
            policyRevision: 5,
            awayDayIndices: [1]
        )
        let mock = MockAPIClient()
        mock.mockLatestMealPlanSession = session
        mock.mockVacationSnapshot = snapshot(revision: 4, planningDate: "2027-01-19", windows: [])
        let vm = DashboardViewModel(
            apiClient: mock,
            cacheService: VacationRecordingMealPlanCacheService(),
            userDefaults: MockUserDefaults(),
            calendar: newYork,
            locale: Locale(identifier: "en_US_POSIX"),
            todayDate: today
        )

        await vm.loadDashboard(date: today)

        #expect(vm.isTodayMealPlanAway)
        #expect(vm.todayMeals.isEmpty)
        #expect(vm.cachedMealPlanSnapshot?.weekStartDate == "2027-01-18")

        let saturday = try iso("2027-01-23T15:00:00Z")
        await vm.loadDashboard(date: saturday)

        #expect(!vm.isTodayMealPlanAway)
        #expect(vm.todayMeals.map(\.mealId) == ["sat"])
    }

    @Test("offline refresh keeps the saved current plan visible and marks the card offline")
    func offlineCachedPlanRemainsVisible() async throws {
        let newYork = try calendar("America/New_York")
        let today = try iso("2027-01-19T15:00:00Z")
        let cached = MealPlanSession(
            id: "cached-current",
            plan: [MealPlanEntry(dayIndex: 1, mealType: .dinner, mealId: "tue-dinner", mealName: "Tuesday Dinner")],
            mealsSnapshot: [],
            history: [],
            isFinalized: true,
            createdAt: today,
            updatedAt: today,
            weekStart: "2027-01-18"
        )
        let cacheService = VacationRecordingMealPlanCacheService()
        cacheService.cache(cached, verifiedAt: today, weekStartDate: "2027-01-18")
        let mock = MockAPIClient()
        mock.shouldFail = true
        mock.mockError = APIError.network(URLError(.notConnectedToInternet))
        let vm = DashboardViewModel(
            apiClient: mock,
            cacheService: cacheService,
            userDefaults: MockUserDefaults(),
            calendar: newYork,
            locale: Locale(identifier: "en_US_POSIX"),
            todayDate: today
        )

        await vm.refreshMealPlan(forceRefresh: true, date: today)

        #expect(vm.isMealPlanOffline)
        #expect(vm.isShowingCachedMealPlan)
        #expect(vm.todayMeals.map(\.mealId) == ["tue-dinner"])
        #expect(vm.cachedMealPlanIsForCurrentWeek)
    }

    @Test("terminal workout states cannot be resurrected by a stale schedule or load")
    func terminalWorkoutCannotBeResurrected() async throws {
        let newYork = try calendar("America/New_York")
        let today = try iso("2027-01-18T15:00:00Z")
        let pending = workout(id: "terminal-lift", date: try iso("2027-01-18T05:00:00Z"))
        let mock = MockAPIClient()
        mock.mockWorkout = pending
        mock.mockWorkoutSchedule = [pending]
        mock.mockIntervalsPlan = IntervalsPlannedRidesResponse(
            status: .connected,
            events: [],
            lastSuccessfulAt: today,
            isStale: false,
            message: "Connected"
        )
        let vm = DashboardViewModel(apiClient: mock, calendar: newYork, todayDate: today)
        await vm.loadDashboard(date: today)
        try await vm.skipWorkout()
        #expect(vm.workout?.status == .skipped)

        mock.mockWorkout = pending
        mock.mockWorkoutSchedule = [pending]
        await vm.loadDashboard(date: today)

        #expect(vm.workout?.status == .skipped)
        #expect(vm.nextScheduleWorkouts.map(\.id).contains("terminal-lift") == false)
    }
}

private final class VacationRecordingMealPlanCacheService: MealPlanCacheServiceProtocol, @unchecked Sendable {
    private var snapshot: MealPlanCacheSnapshot?

    func getCachedSession() -> MealPlanSession? { snapshot?.session }
    func cache(_ session: MealPlanSession) {}
    func invalidate() { snapshot = nil }
    func isCached(sessionId: String) -> Bool { snapshot?.session.id == sessionId }
    func getCachedSnapshot() -> MealPlanCacheSnapshot? { snapshot }
    func cache(_ session: MealPlanSession, verifiedAt: Date, weekStartDate: String?) {
        snapshot = MealPlanCacheSnapshot(
            session: session,
            verifiedAt: verifiedAt,
            weekStartDate: weekStartDate,
            generationToken: nil
        )
    }
}
