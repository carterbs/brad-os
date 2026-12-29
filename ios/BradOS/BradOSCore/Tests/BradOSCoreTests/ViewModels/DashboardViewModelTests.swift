import Testing
@testable import BradOSCore

@Suite("DashboardViewModel")
struct DashboardViewModelTests {

    @Test("An interrupted ride request keeps the current plan without reporting a connection failure")
    @MainActor
    func cancelledRideRefresh() async {
        let mock = MockAPIClient()
        let today = dashboardDate("2026-03-08", timeZone: .current)
        mock.mockIntervalsPlan = dashboardPlan(events: [dashboardRide(id: "ride", date: "2026-03-09")])
        let vm = DashboardViewModel(apiClient: mock)
        await vm.loadDashboard(date: today)

        mock.shouldFail = true
        mock.mockError = .network(URLError(.cancelled))
        let refresh = Task { @MainActor in await vm.refreshIntervalsPlan() }
        refresh.cancel()
        await refresh.value

        #expect(vm.nextScheduleRides.map(\.id) == ["ride"])
        #expect(vm.intervalsPlanError == nil)
        #expect(vm.nextScheduleStatusMessage == nil)
        #expect(!vm.isLoadingIntervalsPlan)
    }

    @Test("A failed refresh shows the prior ride as stale until the next successful pull")
    @MainActor
    func rideRefreshRecovery() async {
        let mock = MockAPIClient()
        let today = dashboardDate("2026-03-08", timeZone: .current)
        mock.mockIntervalsPlan = dashboardPlan(events: [dashboardRide(id: "old", date: "2026-03-09")])
        let vm = DashboardViewModel(apiClient: mock)
        await vm.loadDashboard(date: today)

        mock.shouldFail = true
        mock.mockError = .network(URLError(.timedOut))
        await vm.refreshIntervalsPlan()
        #expect(vm.nextScheduleRides.map(\.id) == ["old"])
        #expect(vm.intervalsPlan?.lastSuccessfulAt == mock.mockIntervalsPlan.lastSuccessfulAt)
        #expect(vm.intervalsPlan?.isStale == true)
        #expect(vm.nextScheduleStatusMessage != nil)
        #expect(!vm.showsRestToday)

        mock.shouldFail = false
        mock.mockIntervalsPlan = dashboardPlan(events: [dashboardRide(id: "new", date: "2026-03-10")])
        await vm.loadDashboard(date: today, forceRefreshIntervals: true)
        #expect(mock.capturedIntervalsPlanRequests.last?.forceRefresh == true)
        #expect(vm.nextScheduleRides.map(\.id) == ["new"])
        #expect(vm.nextScheduleStatusMessage == nil)
        #expect(vm.intervalsPlan?.isStale == false)
    }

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

    @Test("Today uses the captured local date and continues the exact in-progress lift")
    @MainActor
    func localDateAndInProgressPriority() async {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let today = dashboardDate("2026-03-08", timeZone: calendar.timeZone)
        let inProgress = dashboardWorkout(id: "active-lift", date: "2026-03-07", status: .inProgress, timeZone: calendar.timeZone)
        let pendingToday = dashboardWorkout(id: "due-lift", date: "2026-03-08", timeZone: calendar.timeZone)
        let mock = MockAPIClient()
        mock.mockWorkout = inProgress
        mock.mockWorkoutSchedule = [pendingToday]
        mock.mockIntervalsPlan = dashboardPlan(events: [dashboardRide(id: "monday-ride", date: "2026-03-09")])
        let vm = DashboardViewModel(
            apiClient: mock,
            calendar: calendar,
            locale: Locale(identifier: "en_US"),
            todayDate: today
        )

        await vm.loadDashboard(date: today)

        #expect(vm.workout?.id == "active-lift")
        #expect(vm.workout?.status == .inProgress)
        #expect(vm.nextScheduleDate == "2026-03-08")
        #expect(vm.nextScheduleWorkouts.map(\.id) == ["active-lift", "due-lift"])
        #expect(mock.capturedTodayWorkoutDates == ["2026-03-08"])
        #expect(mock.capturedWorkoutScheduleRequests.first?.startDate == "2026-03-08")
        #expect(mock.capturedWorkoutScheduleRequests.first?.endDate == "2026-03-21")
        #expect(mock.capturedIntervalsPlanRequests.first?.startDate == "2026-03-08")
        #expect(mock.capturedIntervalsPlanRequests.first?.endDate == "2026-03-21")
    }

    @Test("Completed lift stays in history while the next scheduled ride is tomorrow")
    @MainActor
    func completedLiftAndTomorrowRide() async {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        let today = dashboardDate("2026-12-24", timeZone: calendar.timeZone)
        let completed = CalendarActivity(
            id: "workout-completed-lift",
            type: .workout,
            date: today,
            completedAt: today,
            summary: ActivitySummary(dayName: "Upper Body")
        )
        let mock = MockAPIClient()
        mock.mockWorkout = nil
        mock.mockCalendarData = dashboardCalendarData(date: today, activities: [completed], calendar: calendar)
        mock.mockIntervalsPlan = dashboardPlan(events: [dashboardRide(id: "holiday-ride", date: "2026-12-25")])
        let vm = DashboardViewModel(
            apiClient: mock,
            calendar: calendar,
            locale: Locale(identifier: "en_US"),
            todayDate: today
        )

        await vm.loadDashboard(date: today)

        #expect(vm.todayActivities.map(\.id) == ["workout-completed-lift"])
        #expect(vm.todayActivities.first?.completedAt == today)
        #expect(vm.nextScheduleDate == "2026-12-25")
        #expect(vm.scheduleDateLabel("2026-12-25") == "Tomorrow")
        #expect(vm.nextScheduleRides.map(\.providerId) == ["holiday-ride"])
        #expect(!vm.showsRestToday)
    }

    @Test("Confirmed weekend rest keeps next Monday visible")
    @MainActor
    func weekendRestKeepsNextMonday() async {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        let monday = dashboardWorkout(id: "monday-lift", date: "2026-12-28", timeZone: calendar.timeZone)
        let mock = MockAPIClient()
        mock.mockWorkout = nil
        mock.mockWorkoutSchedule = [monday]
        mock.mockIntervalsPlan = dashboardPlan()
        let vm = DashboardViewModel(
            apiClient: mock,
            calendar: calendar,
            locale: Locale(identifier: "en_US"),
            todayDate: dashboardDate("2026-12-26", timeZone: calendar.timeZone)
        )

        for dateString in ["2026-12-26", "2026-12-27"] {
            let date = dashboardDate(dateString, timeZone: calendar.timeZone)
            await vm.loadDashboard(date: date)
            #expect(vm.showsRestToday)
            #expect(vm.nextScheduleDate == "2026-12-28")
            let expectedLabel = dateString == "2026-12-27" ? "Tomorrow" : "Monday, Dec 28"
            #expect(vm.scheduleDateLabel("2026-12-28") == expectedLabel)
            #expect(vm.nextScheduleWorkouts.map(\.id) == ["monday-lift"])
        }
    }

    @Test("Same-day planned ride and lift remain separate outstanding activities")
    @MainActor
    func overlappingLiftAndRide() async {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        let today = dashboardDate("2026-12-24", timeZone: calendar.timeZone)
        let lift = dashboardWorkout(id: "today-lift", date: "2026-12-24", timeZone: calendar.timeZone)
        let ride = dashboardRide(id: "today-ride", date: "2026-12-24")
        let mock = MockAPIClient()
        mock.mockWorkout = lift
        mock.mockWorkoutSchedule = [lift]
        mock.mockIntervalsPlan = dashboardPlan(events: [ride])
        let vm = DashboardViewModel(apiClient: mock, calendar: calendar, todayDate: today)

        await vm.loadDashboard(date: today)

        #expect(vm.nextScheduleDate == "2026-12-24")
        #expect(vm.scheduleDateLabel("2026-12-24") == "Today")
        #expect(vm.nextScheduleWorkouts.map(\.id) == ["today-lift"])
        #expect(vm.nextScheduleRides.map(\.providerId) == ["today-ride"])
        #expect(!vm.showsRestToday)
    }

    @Test("Unavailable or stale calendar data never confirms rest")
    @MainActor
    func unavailableAndStalePlan() async {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        let today = dashboardDate("2026-12-24", timeZone: calendar.timeZone)
        let mock = MockAPIClient()
        mock.mockWorkout = nil
        mock.mockIntervalsPlan = IntervalsPlannedRidesResponse(
            status: .unauthorized,
            events: [dashboardRide(id: "cached-ride", date: "2026-12-25")],
            lastSuccessfulAt: Date(timeIntervalSince1970: 1_766_500_000),
            isStale: true,
            message: "Intervals.icu rejected the server API key. Rotate the key in Secret Manager."
        )
        let vm = DashboardViewModel(apiClient: mock, calendar: calendar, todayDate: today)

        await vm.loadDashboard(date: today)

        #expect(!vm.showsRestToday)
        #expect(vm.nextScheduleDate == "2026-12-25")
        #expect(vm.nextScheduleRides.map(\.providerId) == ["cached-ride"])
        #expect(vm.nextScheduleStatusMessage?.contains("Rotate the key") == true)

        mock.mockIntervalsPlan = IntervalsPlannedRidesResponse(
            status: .notConfigured,
            events: [],
            lastSuccessfulAt: nil,
            isStale: true,
            message: "Intervals.icu is not configured. Store the API key in Secret Manager."
        )
        await vm.loadDashboard(date: today)
        #expect(!vm.showsRestToday)
        #expect(vm.nextScheduleDate == nil)
        #expect(vm.nextScheduleStatusMessage?.contains("not configured") == true)
    }

    @Test("Device-local midnight changes the workout date and DST window remains calendar based")
    @MainActor
    func localMidnightAndDSTWindow() async {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let formatter = ISO8601DateFormatter()
        let beforeMidnight = formatter.date(from: "2026-12-24T07:59:00Z")!
        let afterMidnight = formatter.date(from: "2026-12-24T08:01:00Z")!
        let mock = MockAPIClient()
        mock.mockWorkout = nil
        mock.mockIntervalsPlan = dashboardPlan()
        let vm = DashboardViewModel(apiClient: mock, calendar: calendar, todayDate: beforeMidnight)

        await vm.loadDashboard(date: beforeMidnight)
        await vm.loadDashboard(date: afterMidnight)

        #expect(mock.capturedTodayWorkoutDates == ["2026-12-23", "2026-12-24"])
        #expect(mock.capturedWorkoutScheduleRequests.map { $0.startDate } == ["2026-12-23", "2026-12-24"])
        #expect(mock.capturedWorkoutScheduleRequests.map { $0.endDate } == ["2027-01-05", "2027-01-06"])

        let dstDay = dashboardDate("2026-03-08", timeZone: calendar.timeZone)
        await vm.loadDashboard(date: dstDay)
        #expect(mock.capturedIntervalsPlanRequests.last?.startDate == "2026-03-08")
        #expect(mock.capturedIntervalsPlanRequests.last?.endDate == "2026-03-21")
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

    @Test("force meal plan refresh preserves the cache and reloads latest finalized plan")
    @MainActor
    func forceMealPlanRefreshClearsSavedSessionIdAndReloadsLatestPlan() async {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let todayDayIndex = DashboardViewModel.calendarWeekdayToDayIndex(date: now)
        let staleSession = MealPlanSession(
            id: "stale-session",
            plan: [
                MealPlanEntry(dayIndex: todayDayIndex, mealType: .breakfast, mealId: "meal-1", mealName: "Old Breakfast")
            ],
            mealsSnapshot: [dashboardMeal(id: "meal-1", name: "Old Breakfast", type: .breakfast, date: now)],
            history: [],
            isFinalized: true,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            weekStart: MealPlanWeekDate.currentWeekStart(for: now, calendar: .current)
        )
        let latestSession = MealPlanSession(
            id: "latest-session",
            plan: [
                MealPlanEntry(dayIndex: todayDayIndex, mealType: .dinner, mealId: "meal-2", mealName: "New Dinner")
            ],
            mealsSnapshot: [dashboardMeal(id: "meal-2", name: "New Dinner", type: .dinner, date: now)],
            history: [],
            isFinalized: true,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            weekStart: MealPlanWeekDate.currentWeekStart(for: now, calendar: .current)
        )

        let mock = MockAPIClient()
        mock.mockLatestMealPlanSession = latestSession

        let cacheService = RecordingMealPlanCacheService(cachedSession: staleSession)
        let defaults = MockUserDefaults()
        defaults.set("stale-session", forKey: "mealPlanSessionId")

        let vm = DashboardViewModel(
            apiClient: mock,
            cacheService: cacheService,
            userDefaults: defaults,
            todayDate: now
        )

        await vm.refreshMealPlan(forceRefresh: true, date: now)

        #expect(cacheService.invalidateCallCount == 0)
        #expect(cacheService.cachedSession == latestSession)
        #expect(defaults.string(forKey: "mealPlanSessionId") == "stale-session")
        #expect(vm.todayMeals.map(\.mealName) == ["New Dinner"])
    }

    @Test("failed refresh keeps the current-scope last success visible")
    @MainActor
    func failedRefreshKeepsCachedMealPlan() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let dayIndex = DashboardViewModel.calendarWeekdayToDayIndex(date: now)
        let cached = MealPlanSession(
            id: "cached-session",
            plan: [MealPlanEntry(dayIndex: dayIndex, mealType: .dinner, mealId: "meal-1", mealName: "Saved Dinner")],
            mealsSnapshot: [],
            history: [],
            isFinalized: true,
            createdAt: now,
            updatedAt: now,
            weekStart: MealPlanWeekDate.currentWeekStart(for: now, calendar: .current)
        )
        let apiClient = MockAPIClient()
        apiClient.shouldFail = true
        let cacheService = RecordingMealPlanCacheService(cachedSession: cached)
        let viewModel = DashboardViewModel(
            apiClient: apiClient,
            cacheService: cacheService,
            userDefaults: MockUserDefaults(),
            todayDate: now
        )

        await viewModel.refreshMealPlan(forceRefresh: true, date: now)

        #expect(cacheService.invalidateCallCount == 0)
        #expect(viewModel.isShowingCachedMealPlan)
        #expect(viewModel.todayMeals.map(\.mealName) == ["Saved Dinner"])
        #expect(cacheService.cachedSession == cached)
    }

    @Test("a saved week is not relabeled when local Monday or timezone changes")
    @MainActor
    func cachedWeekDoesNotRelabelAcrossMondayAndTimezoneChange() async throws {
        var losAngeles = Calendar(identifier: .gregorian)
        losAngeles.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = try #require(TimeZone(identifier: "Asia/Tokyo"))
        let monday = try #require(losAngeles.date(from: DateComponents(year: 2026, month: 7, day: 13, hour: 9)))
        let plan = [MealPlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "meal-1", mealName: "Prior Monday Oats")]
        let cached = MealPlanSession(
            id: "prior-week",
            plan: plan,
            mealsSnapshot: [],
            history: [],
            isFinalized: true,
            createdAt: monday,
            updatedAt: monday
        )
        let snapshot = MealPlanCacheSnapshot(
            session: cached,
            verifiedAt: monday,
            weekStartDate: "2026-07-06",
            generationToken: nil
        )
        let cacheService = RecordingMealPlanCacheService(cachedSnapshot: snapshot)
        let viewModel = DashboardViewModel(
            apiClient: MockAPIClient(),
            cacheService: cacheService,
            userDefaults: MockUserDefaults(),
            calendar: losAngeles,
            todayDate: monday
        )

        await viewModel.refreshMealPlan(date: monday)

        #expect(viewModel.cachedMealPlanSnapshot?.weekStartDate == "2026-07-06")
        #expect(!viewModel.cachedMealPlanIsForCurrentWeek)
        #expect(viewModel.todayMeals.isEmpty)
        #expect(MealPlanWeekDate.currentWeekStart(for: monday, calendar: tokyo) == "2026-07-13")
    }

    @Test("late response from a retired environment cannot repopulate Today")
    @MainActor
    func lateOldScopeResponseIsDiscarded() async throws {
        let containerURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cacheService = MealPlanCacheService(containerURL: containerURL)
        let installationID = "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b"
        let productionURL = try #require(URL(string: "https://api.example.test/api/prod"))
        let developmentURL = try #require(URL(string: "https://api.example.test/api/dev"))
        let production = try #require(MealPlanCacheScope(
            installationIdentifier: installationID,
            apiBaseURL: productionURL
        ))
        let development = try #require(MealPlanCacheScope(
            installationIdentifier: installationID,
            apiBaseURL: developmentURL
        ))
        #expect(cacheService.activate(scope: production))
        let apiClient = MockAPIClient()
        apiClient.delay = 0.1
        apiClient.mockLatestMealPlanSession = dashboardWeekdaySession()
        let viewModel = DashboardViewModel(
            apiClient: apiClient,
            cacheService: cacheService,
            userDefaults: MockUserDefaults()
        )

        let refresh = Task { await viewModel.refreshMealPlan(forceRefresh: true) }
        await Task.yield()
        #expect(cacheService.activate(scope: development))
        await refresh.value

        #expect(viewModel.todayMeals.isEmpty)
        #expect(viewModel.cachedMealPlanSnapshot == nil)
        #expect(cacheService.getCachedSnapshot() == nil)
    }

    @Test("Today respects the breakfast flag from API and cache", arguments: [false, true], [false, true])
    @MainActor
    func todayMealsPreservesBothBreakfastTracks(enabled: Bool, cached: Bool) async {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let todayDayIndex = DashboardViewModel.calendarWeekdayToDayIndex(date: now)
        let latestSession = MealPlanSession(
            id: "latest-session",
            plan: [
                MealPlanEntry(dayIndex: todayDayIndex, mealTrack: .adult, mealType: .breakfast, mealId: "meal-2", mealName: "Protein Oats"),
                MealPlanEntry(dayIndex: todayDayIndex, mealType: .breakfast, mealId: "meal-1", mealName: "Pancakes"),
                MealPlanEntry(dayIndex: todayDayIndex, mealType: .lunch, mealId: "meal-3", mealName: "Wrap"),
            ],
            mealsSnapshot: [],
            history: [],
            isFinalized: true,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            weekStart: MealPlanWeekDate.currentWeekStart(for: now, calendar: .current)
        )
        let mock = MockAPIClient()
        mock.mockLatestMealPlanSession = latestSession
        let vm = DashboardViewModel(
            apiClient: mock,
            cacheService: RecordingMealPlanCacheService(cachedSession: cached ? latestSession : nil),
            userDefaults: MockUserDefaults(),
            featureFlags: MealPlanFeatureFlags(adultBreakfastEnabled: enabled),
            todayDate: now
        )

        await vm.refreshMealPlan(date: now)

        #expect(vm.todayMeals.map(\.mealTrack) == (enabled ? [.family, .adult, .family] : [.family, .family]))
        #expect(vm.todayMeals.map(\.mealName) == (enabled ? ["Pancakes", "Protein Oats", "Wrap"] : ["Pancakes", "Wrap"]))
    }

    @Test("Prep reminders respect the breakfast flag", arguments: [false, true])
    @MainActor
    func prepRemindersRespectFlag(enabled: Bool) async {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let todayDayIndex = DashboardViewModel.calendarWeekdayToDayIndex(date: now)
        let tomorrow = (todayDayIndex + 1) % 7
        let session = MealPlanSession(
            id: "prep-session",
            plan: [
                MealPlanEntry(dayIndex: tomorrow, mealType: .breakfast, mealId: "kids", mealName: "Kids Oats"),
                MealPlanEntry(dayIndex: tomorrow, mealTrack: .adult, mealType: .breakfast, mealId: "adult", mealName: "Adult Oats")
            ],
            mealsSnapshot: ["kids", "adult"].map { id in
                Meal(id: id, name: id, mealType: .breakfast, effort: 1, hasRedMeat: false,
                     prepAhead: true, createdAt: now, updatedAt: now)
            },
            history: [], isFinalized: true, createdAt: now, updatedAt: now,
            weekStart: MealPlanWeekDate.currentWeekStart(for: now, calendar: .current)
        )
        let vm = DashboardViewModel(
            apiClient: MockAPIClient(),
            cacheService: RecordingMealPlanCacheService(cachedSession: session),
            userDefaults: MockUserDefaults(),
            featureFlags: MealPlanFeatureFlags(adultBreakfastEnabled: enabled),
            todayDate: now
        )
        await vm.refreshMealPlan(date: now)
        #expect(vm.prepAheadMeals.map(\.mealId) == (enabled ? ["kids", "adult"] : ["kids"]))
    }

    @Test("meal loading uses the captured New York day across midnight, Monday, and DST boundaries")
    @MainActor
    func mealLoadingUsesCapturedLocalDate() async throws {
        let (calendar, locale) = try dashboardNewYorkCalendar()
        let plan = dashboardWeekdayMealPlan()
        for boundaryCase in dashboardDateBoundaryCases() {
            let instant = try dashboardFixedDate(boundaryCase.instant)
            let expectedLocalDayStart = try dashboardFixedDate(boundaryCase.localDayStart)
            let expectedWeekStart = try dashboardFixedDate(boundaryCase.weekStart)
            let weekStart = try #require(MealPlanWeekDate.localDate(for: expectedWeekStart, calendar: calendar))
            let session = MealPlanSession(
                id: "finalized-week",
                plan: plan,
                mealsSnapshot: [],
                history: [],
                isFinalized: true,
                createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
                weekStart: weekStart
            )
            let apiClient = MockAPIClient()
            apiClient.mockLatestMealPlanSession = session
            let viewModel = DashboardViewModel(
                apiClient: apiClient,
                cacheService: RecordingMealPlanCacheService(),
                userDefaults: MockUserDefaults(),
                calendar: calendar,
                locale: locale,
                todayDate: instant
            )

            await viewModel.loadDashboard(date: instant)

            #expect(viewModel.todayDate == instant)
            #expect(calendar.startOfDay(for: viewModel.todayDate) == expectedLocalDayStart)
            #expect(MealPlanDateContext(instant: viewModel.todayDate, calendar: calendar, locale: locale).dayIndex == boundaryCase.weekdayIndex)
            #expect(viewModel.todayMeals.map(\.dayIndex) == [boundaryCase.weekdayIndex])
            #expect(viewModel.todayMeals.compactMap(\.mealId) == [boundaryCase.mealId])
            #expect(
                MealPlanDateContext(instant: viewModel.todayDate, calendar: calendar, locale: locale)
                    .weekdayName == boundaryCase.weekdayName
            )
            #expect(
                MealPlanDateContext(instant: viewModel.todayDate, calendar: calendar, locale: locale)
                    .mondayWeekStart == expectedWeekStart
            )
        }
    }
}

private func dashboardMeal(id: String, name: String, type: MealType, date: Date) -> Meal {
    Meal(
        id: id,
        name: name,
        mealType: type,
        effort: 1,
        hasRedMeat: false,
        prepAhead: false,
        createdAt: date,
        updatedAt: date
    )
}

private struct DashboardDateBoundaryCase {
    let instant: String
    let localDayStart: String
    let weekdayIndex: Int
    let weekdayName: String
    let mealId: String
    let weekStart: String

    init(_ instant: String, _ dayStart: String, _ index: Int, _ name: String, _ mealId: String, _ weekStart: String) {
        self.instant = instant
        self.localDayStart = dayStart
        self.weekdayIndex = index
        self.weekdayName = name
        self.mealId = mealId
        self.weekStart = weekStart
    }
}

private func dashboardDateBoundaryCases() -> [DashboardDateBoundaryCase] {
    [
        DashboardDateBoundaryCase("2026-01-15T04:59:59Z", "2026-01-14T05:00:00Z", 2, "Wednesday", "meal-wednesday", "2026-01-12T05:00:00Z"),
        DashboardDateBoundaryCase("2026-01-15T05:00:00Z", "2026-01-15T05:00:00Z", 3, "Thursday", "meal-thursday", "2026-01-12T05:00:00Z"),
        DashboardDateBoundaryCase("2026-03-02T04:59:59Z", "2026-03-01T05:00:00Z", 6, "Sunday", "meal-sunday", "2026-02-23T05:00:00Z"),
        DashboardDateBoundaryCase("2026-03-02T05:00:00Z", "2026-03-02T05:00:00Z", 0, "Monday", "meal-monday", "2026-03-02T05:00:00Z"),
        DashboardDateBoundaryCase("2026-03-08T06:59:59Z", "2026-03-08T05:00:00Z", 6, "Sunday", "meal-sunday", "2026-03-02T05:00:00Z"),
        DashboardDateBoundaryCase("2026-03-08T07:00:00Z", "2026-03-08T05:00:00Z", 6, "Sunday", "meal-sunday", "2026-03-02T05:00:00Z")
    ]
}

private func dashboardNewYorkCalendar() throws -> (Calendar, Locale) {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
    calendar.locale = Locale(identifier: "en_US_POSIX")
    calendar.firstWeekday = 2
    return (calendar, Locale(identifier: "en_US_POSIX"))
}

private func dashboardFixedDate(_ value: String) throws -> Date {
    try #require(ISO8601DateFormatter().date(from: value))
}

private func dashboardWeekdayMealPlan() -> [MealPlanEntry] {
    let weekdayNames = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
    return weekdayNames.enumerated().map { dayIndex, weekday in
        MealPlanEntry(
            dayIndex: dayIndex,
            mealType: .lunch,
            mealId: "meal-\(weekday)",
            mealName: "\(weekday.capitalized) lunch"
        )
    }
}

private func dashboardWeekdaySession() -> MealPlanSession {
    let now = Date()
    return MealPlanSession(
        id: "late-scope-session",
        plan: dashboardWeekdayMealPlan(),
        mealsSnapshot: [],
        history: [],
        isFinalized: true,
        createdAt: now,
        updatedAt: now
    )
}

private final class RecordingMealPlanCacheService: MealPlanCacheServiceProtocol, @unchecked Sendable {
    private(set) var cachedSession: MealPlanSession?
    private var cachedSnapshot: MealPlanCacheSnapshot?
    private(set) var cacheCallCount = 0
    private(set) var invalidateCallCount = 0

    init(cachedSession: MealPlanSession? = nil, cachedSnapshot: MealPlanCacheSnapshot? = nil) {
        self.cachedSession = cachedSession
        self.cachedSnapshot = cachedSnapshot
    }

    func getCachedSession() -> MealPlanSession? {
        cachedSession
    }

    func getCachedSnapshot() -> MealPlanCacheSnapshot? {
        if let cachedSnapshot { return cachedSnapshot }
        return cachedSession.map {
            MealPlanCacheSnapshot(session: $0, verifiedAt: $0.updatedAt, weekStartDate: nil, generationToken: nil)
        }
    }

    func cache(_ session: MealPlanSession) {
        cacheCallCount += 1
        cachedSession = session
        cachedSnapshot = nil
    }

    func invalidate() {
        invalidateCallCount += 1
        cachedSession = nil
        cachedSnapshot = nil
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

private func dashboardDate(_ value: String, timeZone: TimeZone) -> Date {
    let formatter = DateFormatter()
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.timeZone = timeZone
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd"
    guard let date = formatter.date(from: value) else {
        preconditionFailure("Invalid test date: \(value)")
    }
    return date
}

private func dashboardWorkout(
    id: String,
    date: String,
    status: WorkoutStatus = .pending,
    timeZone: TimeZone
) -> Workout {
    Workout(
        id: id,
        mesocycleId: "mesocycle-1",
        planDayId: "plan-day-1",
        weekNumber: 2,
        scheduledDate: dashboardDate(date, timeZone: timeZone),
        status: status,
        startedAt: status == .inProgress ? dashboardDate(date, timeZone: timeZone) : nil,
        planDayName: "Strength"
    )
}

private func dashboardRide(id: String, date: String) -> IntervalsPlannedRide {
    IntervalsPlannedRide(
        providerId: id,
        date: date,
        title: "Planned ride",
        activityType: "Ride",
        durationMinutes: 60
    )
}

private func dashboardPlan(events: [IntervalsPlannedRide] = []) -> IntervalsPlannedRidesResponse {
    IntervalsPlannedRidesResponse(
        status: .connected,
        events: events,
        lastSuccessfulAt: Date(timeIntervalSince1970: 1_766_500_000),
        isStale: false,
        message: "Intervals.icu calendar is up to date."
    )
}

private func dashboardCalendarData(
    date: Date,
    activities: [CalendarActivity],
    calendar: Calendar
) -> CalendarData {
    let formatter = DateFormatter()
    formatter.calendar = calendar
    formatter.timeZone = calendar.timeZone
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd"
    let key = formatter.string(from: date)
    return CalendarData(
        startDate: key,
        endDate: key,
        days: [key: CalendarDayData(date: date, activities: activities)]
    )
}
