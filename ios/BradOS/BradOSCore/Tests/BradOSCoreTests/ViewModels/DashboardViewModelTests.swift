import Testing
@testable import BradOSCore

@Suite("DashboardViewModel")
struct DashboardViewModelTests {

    @Test("Dashboard shows only today's calendar activities with completion intact")
    @MainActor
    func loadsTodayActivities() async {
        let mock = MockAPIClient()
        let today = Date()
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: today) ?? today
        let completed = CalendarActivity(id: "stretch", type: .stretch, date: today, completedAt: today, summary: ActivitySummary())
        let old = CalendarActivity(id: "old", type: .meditation, date: yesterday, summary: ActivitySummary())
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        mock.mockCalendarData = CalendarData(startDate: "", endDate: "", days: [
            formatter.string(from: today): CalendarDayData(date: today, activities: [completed]),
            formatter.string(from: yesterday): CalendarDayData(date: yesterday, activities: [old])
        ])
        let vm = DashboardViewModel(apiClient: mock)
        await vm.loadDashboard()
        #expect(vm.todayActivities.map(\.id) == ["stretch"])
        #expect(vm.todayActivities.first?.completedAt == today)
    }

    @Test("Empty calendar produces no activities")
    @MainActor
    func emptyCalendar() async {
        let vm = DashboardViewModel(apiClient: MockAPIClient.empty)
        await vm.loadDashboard()
        #expect(vm.todayActivities.isEmpty)
    }

    @Test("Failed refresh after midnight clears yesterday's activities")
    @MainActor
    func failedRefreshAfterMidnight() async {
        let mock = MockAPIClient()
        let day = Date()
        let nextDay = Calendar.current.date(byAdding: .day, value: 1, to: day) ?? day
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let activity = CalendarActivity(id: "stretch", type: .stretch, date: day, completedAt: day, summary: ActivitySummary())
        mock.mockCalendarData = CalendarData(startDate: "", endDate: "", days: [
            formatter.string(from: day): CalendarDayData(date: day, activities: [activity])
        ])
        let vm = DashboardViewModel(apiClient: mock)
        await vm.loadDashboard(date: day)
        #expect(vm.todayActivities.count == 1)
        mock.shouldFail = true
        await vm.loadDashboard(date: nextDay)
        #expect(vm.todayActivities.isEmpty)
        #expect(vm.activitiesError != nil)
    }

    @Test("Older calendar responses cannot replace the current day", arguments: [false, true])
    @MainActor
    func outOfOrderCalendarResponses(olderFails: Bool) async {
        let requests = ControlledCalendarRequests()
        let mock = MockAPIClient()
        mock.calendarDataHandler = { try await requests.request() }
        let vm = DashboardViewModel(apiClient: mock)
        let day = Date()
        let nextDay = Calendar.current.date(byAdding: .day, value: 1, to: day) ?? day
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let activity = CalendarActivity(id: "new", type: .stretch, date: nextDay, summary: ActivitySummary())
        let data = CalendarData(startDate: "", endDate: "", days: [
            formatter.string(from: nextDay): CalendarDayData(date: nextDay, activities: [activity])
        ])

        let older = Task { await vm.loadDashboard(date: day) }
        await requests.waitForCount(1)
        let newer = Task { await vm.loadDashboard(date: nextDay) }
        await requests.waitForCount(2)
        await requests.complete(1, with: .success(data))
        await newer.value
        #expect(vm.todayActivities.map(\.id) == ["new"])
        await requests.complete(0, with: olderFails ? .failure(APIError.validation("old")) : .success(data))
        await older.value
        #expect(vm.todayActivities.map(\.id) == ["new"])
        #expect(vm.activitiesError == nil)
        #expect(!vm.isLoadingActivities)
    }

    // MARK: - Loading States

    @Test("initial state has no data")
    @MainActor
    func initialStateHasNoData() {
        let vm = DashboardViewModel(apiClient: MockAPIClient.empty)

        #expect(vm.workout == nil)
        #expect(vm.latestStretchSession == nil)
        #expect(vm.latestMeditationSession == nil)
        #expect(vm.isLoading == false)
    }

    @Test("loadDashboard fetches all data")
    @MainActor
    func loadDashboardFetchesAllData() async {
        let mock = MockAPIClient()
        mock.mockWorkout = Workout.mockTodayWorkout
        mock.mockStretchSession = StretchSession.mockRecentSession
        mock.mockMeditationSession = MeditationSession.mockRecentSession

        let vm = DashboardViewModel(apiClient: mock)
        await vm.loadDashboard()

        #expect(vm.workout != nil)
        #expect(vm.latestStretchSession != nil)
        #expect(vm.latestMeditationSession != nil)
        #expect(vm.isLoading == false)
    }

    @Test("loadDashboard handles API error")
    @MainActor
    func loadDashboardHandlesError() async {
        let mock = MockAPIClient.failing(with: .network(NSError(domain: "", code: -1)))

        let vm = DashboardViewModel(apiClient: mock)
        await vm.loadDashboard()

        #expect(vm.workoutError != nil)
        #expect(vm.isLoading == false)
    }

    @Test("individual card errors are independent")
    @MainActor
    func individualCardErrorsIndependent() async {
        let mock = MockAPIClient()
        mock.mockWorkout = nil
        mock.mockStretchSession = StretchSession.mockRecentSession
        mock.mockMeditationSession = MeditationSession.mockRecentSession

        let vm = DashboardViewModel(apiClient: mock)
        await vm.loadDashboard()

        // Workout is nil but not an error
        #expect(vm.workout == nil)
        #expect(vm.latestStretchSession != nil)
        #expect(vm.latestMeditationSession != nil)
    }

    // MARK: - Computed Properties

    @Test("hasWorkoutScheduled is true when workout exists")
    @MainActor
    func hasWorkoutScheduledTrue() {
        let vm = DashboardViewModel(apiClient: MockAPIClient())
        vm.workout = Workout.mockTodayWorkout

        #expect(vm.hasWorkoutScheduled == true)
    }

    @Test("hasWorkoutScheduled is false when no workout")
    @MainActor
    func hasWorkoutScheduledFalse() {
        let vm = DashboardViewModel(apiClient: MockAPIClient())

        #expect(vm.hasWorkoutScheduled == false)
    }

    @Test("canStartWorkout is true when status is pending")
    @MainActor
    func canStartWorkoutPending() {
        let vm = DashboardViewModel(apiClient: MockAPIClient())
        var workout = Workout.mockTodayWorkout
        workout.status = .pending
        vm.workout = workout

        #expect(vm.canStartWorkout == true)
    }

    @Test("canStartWorkout is false when status is in_progress")
    @MainActor
    func canStartWorkoutInProgress() {
        let vm = DashboardViewModel(apiClient: MockAPIClient())
        var workout = Workout.mockTodayWorkout
        workout.status = .inProgress
        vm.workout = workout

        #expect(vm.canStartWorkout == false)
    }

    @Test("canContinueWorkout is true when status is in_progress")
    @MainActor
    func canContinueWorkoutInProgress() {
        let vm = DashboardViewModel(apiClient: MockAPIClient())
        var workout = Workout.mockTodayWorkout
        workout.status = .inProgress
        vm.workout = workout

        #expect(vm.canContinueWorkout == true)
    }

    // MARK: - Actions

    @Test("startWorkout throws when no workout")
    @MainActor
    func startWorkoutThrowsWhenNoWorkout() async {
        let vm = DashboardViewModel(apiClient: MockAPIClient())

        await #expect(throws: APIError.self) {
            try await vm.startWorkout()
        }
    }

    @Test("startWorkout updates workout status")
    @MainActor
    func startWorkoutUpdatesStatus() async throws {
        let mock = MockAPIClient()
        var workout = Workout.mockTodayWorkout
        workout.status = .pending
        mock.mockWorkout = workout

        let vm = DashboardViewModel(apiClient: mock)
        vm.workout = workout

        try await vm.startWorkout()

        #expect(vm.workout?.status == .inProgress)
    }

    @Test("skipWorkout throws when no workout")
    @MainActor
    func skipWorkoutThrowsWhenNoWorkout() async {
        let vm = DashboardViewModel(apiClient: MockAPIClient())

        await #expect(throws: APIError.self) {
            try await vm.skipWorkout()
        }
    }

    @Test("skipWorkout updates workout status")
    @MainActor
    func skipWorkoutUpdatesStatus() async throws {
        let mock = MockAPIClient()
        var workout = Workout.mockTodayWorkout
        workout.status = .pending
        mock.mockWorkout = workout

        let vm = DashboardViewModel(apiClient: mock)
        vm.workout = workout

        try await vm.skipWorkout()

        #expect(vm.workout?.status == .skipped)
    }

    @Test("force meal plan refresh clears saved session id and reloads latest finalized plan")
    @MainActor
    func forceMealPlanRefreshClearsSavedSessionIdAndReloadsLatestPlan() async {
        let staleSession = MealPlanSession(
            id: "stale-session",
            plan: [
                MealPlanEntry(dayIndex: DashboardViewModel.calendarWeekdayToDayIndex(), mealType: .breakfast, mealId: "meal-1", mealName: "Old Breakfast")
            ],
            mealsSnapshot: [
                Meal(
                    id: "meal-1",
                    name: "Old Breakfast",
                    mealType: .breakfast,
                    effort: 1,
                    hasRedMeat: false,
                    prepAhead: false,
                    createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                    updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
                )
            ],
            history: [],
            isFinalized: true,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let latestSession = MealPlanSession(
            id: "latest-session",
            plan: [
                MealPlanEntry(dayIndex: DashboardViewModel.calendarWeekdayToDayIndex(), mealType: .dinner, mealId: "meal-2", mealName: "New Dinner")
            ],
            mealsSnapshot: [
                Meal(
                    id: "meal-2",
                    name: "New Dinner",
                    mealType: .dinner,
                    effort: 1,
                    hasRedMeat: false,
                    prepAhead: false,
                    createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                    updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
                )
            ],
            history: [],
            isFinalized: true,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let mock = MockAPIClient()
        mock.mockLatestMealPlanSession = latestSession

        let cacheService = RecordingMealPlanCacheService(cachedSession: staleSession)
        let defaults = MockUserDefaults()
        defaults.set("stale-session", forKey: "mealPlanSessionId")

        let vm = DashboardViewModel(
            apiClient: mock,
            cacheService: cacheService,
            userDefaults: defaults
        )

        await vm.refreshMealPlan(forceRefresh: true)

        #expect(cacheService.invalidateCallCount == 1)
        #expect(cacheService.cachedSession == latestSession)
        #expect(defaults.string(forKey: "mealPlanSessionId") == nil)
        #expect(vm.todayMeals.map(\.mealName) == ["New Dinner"])
    }

    @Test("Today respects the breakfast flag from API and cache", arguments: [false, true], [false, true])
    @MainActor
    func todayMealsPreservesBothBreakfastTracks(enabled: Bool, cached: Bool) async {
        let latestSession = MealPlanSession(
            id: "latest-session",
            plan: [
                MealPlanEntry(dayIndex: DashboardViewModel.calendarWeekdayToDayIndex(), mealTrack: .adult, mealType: .breakfast, mealId: "meal-2", mealName: "Protein Oats"),
                MealPlanEntry(dayIndex: DashboardViewModel.calendarWeekdayToDayIndex(), mealType: .breakfast, mealId: "meal-1", mealName: "Pancakes"),
                MealPlanEntry(dayIndex: DashboardViewModel.calendarWeekdayToDayIndex(), mealType: .lunch, mealId: "meal-3", mealName: "Wrap"),
            ],
            mealsSnapshot: [],
            history: [],
            isFinalized: true,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let mock = MockAPIClient()
        mock.mockLatestMealPlanSession = latestSession
        let vm = DashboardViewModel(
            apiClient: mock,
            cacheService: RecordingMealPlanCacheService(cachedSession: cached ? latestSession : nil),
            userDefaults: MockUserDefaults(),
            featureFlags: MealPlanFeatureFlags(adultBreakfastEnabled: enabled)
        )

        await vm.refreshMealPlan()

        #expect(vm.todayMeals.map(\.mealTrack) == (enabled ? [.family, .adult, .family] : [.family, .family]))
        #expect(vm.todayMeals.map(\.mealName) == (enabled ? ["Pancakes", "Protein Oats", "Wrap"] : ["Pancakes", "Wrap"]))
    }

    @Test("Prep reminders respect the breakfast flag", arguments: [false, true])
    @MainActor
    func prepRemindersRespectFlag(enabled: Bool) async {
        let tomorrow = (DashboardViewModel.calendarWeekdayToDayIndex() + 1) % 7
        let session = MealPlanSession(
            id: "prep-session",
            plan: [
                MealPlanEntry(dayIndex: tomorrow, mealType: .breakfast, mealId: "kids", mealName: "Kids Oats"),
                MealPlanEntry(dayIndex: tomorrow, mealTrack: .adult, mealType: .breakfast, mealId: "adult", mealName: "Adult Oats")
            ],
            mealsSnapshot: ["kids", "adult"].map { id in
                Meal(id: id, name: id, mealType: .breakfast, effort: 1, hasRedMeat: false,
                     prepAhead: true, createdAt: Date(), updatedAt: Date())
            },
            history: [], isFinalized: true, createdAt: Date(), updatedAt: Date()
        )
        let vm = DashboardViewModel(
            apiClient: MockAPIClient(),
            cacheService: RecordingMealPlanCacheService(cachedSession: session),
            userDefaults: MockUserDefaults(),
            featureFlags: MealPlanFeatureFlags(adultBreakfastEnabled: enabled)
        )
        await vm.refreshMealPlan()
        #expect(vm.prepAheadMeals.map(\.mealId) == (enabled ? ["kids", "adult"] : ["kids"]))
    }

}

private final class RecordingMealPlanCacheService: MealPlanCacheServiceProtocol, @unchecked Sendable {
    private(set) var cachedSession: MealPlanSession?
    private(set) var cacheCallCount = 0
    private(set) var invalidateCallCount = 0

    init(cachedSession: MealPlanSession? = nil) {
        self.cachedSession = cachedSession
    }

    func getCachedSession() -> MealPlanSession? {
        cachedSession
    }

    func cache(_ session: MealPlanSession) {
        cacheCallCount += 1
        cachedSession = session
    }

    func invalidate() {
        invalidateCallCount += 1
        cachedSession = nil
    }

    func isCached(sessionId: String) -> Bool {
        cachedSession?.id == sessionId
    }
}

private actor ControlledCalendarRequests {
    private var pending: [Int: CheckedContinuation<CalendarData, Error>] = [:]
    private var count = 0

    func request() async throws -> CalendarData {
        let index = count
        count += 1
        return try await withCheckedThrowingContinuation { pending[index] = $0 }
    }

    func waitForCount(_ expected: Int) async {
        while pending.count < expected { await Task.yield() }
    }

    func complete(_ index: Int, with result: Result<CalendarData, Error>) {
        pending.removeValue(forKey: index)?.resume(with: result)
    }
}
