import Foundation

/// ViewModel for the Today Dashboard
/// Manages independent loading states for each card and parallel data fetching
@MainActor
public class DashboardViewModel: ObservableObject {
    private var activitiesDate: Date?
    private var activitiesRequestID = 0
    private var workoutRequestID = 0
    private var scheduleRequestID = 0
    private var intervalsRequestID = 0
    private var scheduleWindowStart: String?
    private static let mealPlanSessionIdKey = "mealPlanSessionId"

    // MARK: - Published State

    @Published public private(set) var todayActivities: [CalendarActivity] = []
    @Published public private(set) var activitiesError: APIError?
    @Published public private(set) var isLoadingActivities = false
    @Published public var workout: Workout?
    @Published public private(set) var scheduledWorkouts: [Workout] = []
    @Published public private(set) var scheduleError: APIError?
    @Published public private(set) var intervalsPlan: IntervalsPlannedRidesResponse?
    @Published public private(set) var intervalsPlanError: APIError?
    @Published public private(set) var rideConfirmationError: APIError?
    @Published public var latestStretchSession: StretchSession?
    @Published public var latestMeditationSession: MeditationSession?
    @Published public var todayMeals: [MealPlanEntry] = []
    @Published public var prepAheadMealIds: Set<String> = []
    @Published public var prepAheadMeals: [MealPlanEntry] = []
    @Published public private(set) var cachedMealPlanSnapshot: MealPlanCacheSnapshot?
    @Published public private(set) var isShowingCachedMealPlan = false
    @Published public private(set) var cachedMealPlanIsForCurrentWeek = true
    @Published public private(set) var todayDate: Date

    // Independent loading states for each card
    @Published public var isLoadingWorkout = false
    @Published public private(set) var isLoadingSchedule = false
    @Published public private(set) var isLoadingIntervalsPlan = false
    @Published public var isLoadingStretch = false
    @Published public var isLoadingMeditation = false
    @Published public var isLoadingMealPlan = false

    // Combined loading state for pull-to-refresh
    @Published public var isLoading = false

    // Individual errors for each card
    @Published public var workoutError: APIError?
    @Published public var stretchError: APIError?
    @Published public var meditationError: APIError?

    // Legacy error property for backwards compatibility
    @Published public var error: APIError?

    // MARK: - Dependencies

    private let featureFlags: MealPlanFeatureFlags
    private let apiClient: APIClientProtocol
    private let cacheService: MealPlanCacheServiceProtocol
    private let userDefaults: UserDefaultsProtocol
    public let calendar: Calendar
    public let locale: Locale

    // MARK: - Initialization

    public init(
        apiClient: APIClientProtocol,
        cacheService: MealPlanCacheServiceProtocol = MealPlanCacheService.shared,
        userDefaults: UserDefaultsProtocol = UserDefaults.standard,
        featureFlags: MealPlanFeatureFlags = .current,
        calendar: Calendar = .current,
        locale: Locale = .current,
        todayDate: Date = Date()
    ) {
        self.featureFlags = featureFlags
        self.apiClient = apiClient
        self.cacheService = cacheService
        self.userDefaults = userDefaults
        self.calendar = calendar
        self.locale = locale
        self.todayDate = todayDate
    }

    // MARK: - Data Loading

    /// Load dashboard data for one captured device-local date.
    /// Each source keeps an independent loading and failure state.
    public func loadDashboard(date: Date = Date(), forceRefreshIntervals: Bool = false) async {
        todayDate = date
        let startDate = localDateString(for: date)
        let endDate = scheduleWindowEnd(for: date)
        if scheduleWindowStart != startDate {
            scheduledWorkouts = []
            intervalsPlan = nil
            scheduleWindowStart = startDate
        }
        isLoading = true
        error = nil
        workoutError = nil
        scheduleError = nil
        intervalsPlanError = nil
        rideConfirmationError = nil
        stretchError = nil
        meditationError = nil

        async let loadActivities: Void = loadTodayActivities(date: date)
        async let loadWorkout: Void = loadTodaysWorkout(localDate: startDate)
        async let loadSchedule: Void = loadScheduledWorkouts(startDate: startDate, endDate: endDate)
        async let loadIntervals: Void = loadIntervalsPlannedRides(
            startDate: startDate,
            endDate: endDate,
            forceRefresh: forceRefreshIntervals
        )
        async let loadStretch: Void = loadLatestStretch()
        async let loadMeditation: Void = loadLatestMeditation()
        async let loadMeals: Void = loadMealPlan(at: date)

        await loadActivities
        await loadWorkout
        await loadSchedule
        await loadIntervals
        await loadStretch
        await loadMeditation
        await loadMeals

        isLoading = false
    }

    public func refreshIntervalsPlan() async {
        let startDate = localDateString(for: todayDate)
        await loadIntervalsPlannedRides(
            startDate: startDate,
            endDate: scheduleWindowEnd(for: todayDate),
            forceRefresh: true
        )
    }

    public func confirmPlannedRide(providerId: String, activityId: String) async throws {
        let startDate = localDateString(for: todayDate)
        let endDate = scheduleWindowEnd(for: todayDate)
        do {
            let confirmed = try await apiClient.confirmIntervalsPlannedRide(
                providerId: providerId,
                activityId: activityId,
                startDate: startDate,
                endDate: endDate
            )
            if var response = intervalsPlan {
                if let index = response.events.firstIndex(where: { $0.providerId == providerId }) {
                    response.events[index] = confirmed
                    intervalsPlan = response
                }
            }
            rideConfirmationError = nil
        } catch let apiError as APIError {
            rideConfirmationError = apiError
            throw apiError
        } catch {
            let apiError = APIError.network(error)
            rideConfirmationError = apiError
            throw apiError
        }
    }

    /// Refresh just the workout data
    public func refreshWorkout() async {
        await loadTodaysWorkout(localDate: localDateString(for: todayDate))
    }

    /// Refresh just the stretch data
    public func refreshStretch() async {
        await loadLatestStretch()
    }

    /// Refresh just the meditation data
    public func refreshMeditation() async {
        await loadLatestMeditation()
    }

    /// Refresh meal plan data, optionally bypassing cache
    public func refreshMealPlan(forceRefresh: Bool = false, date: Date = Date()) async {
        todayDate = date
        await loadMealPlan(at: date, forceRefresh: forceRefresh)
    }

    // MARK: - Private Loading Methods

    private func loadTodayActivities(date now: Date) async {
        activitiesRequestID += 1
        let requestID = activitiesRequestID
        isLoadingActivities = true
        defer {
            if requestID == activitiesRequestID { isLoadingActivities = false }
        }
        let calendar = self.calendar
        if let previousDate = activitiesDate, !calendar.isDate(previousDate, inSameDayAs: now) {
            todayActivities = []
        }
        do {
            let data = try await apiClient.getCalendarData(
                year: calendar.component(.year, from: now),
                month: calendar.component(.month, from: now),
                timezoneOffset: calendar.timeZone.secondsFromGMT(for: now) / 60
            )
            guard requestID == activitiesRequestID else { return }
            let formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd"
            todayActivities = (data.days[formatter.string(from: now)]?.activities ?? [])
                .sorted { ($0.date, $0.id) < ($1.date, $1.id) }
            activitiesDate = now
            activitiesError = nil
        } catch let apiError as APIError {
            guard requestID == activitiesRequestID else { return }
            todayActivities = []
            activitiesError = apiError
        } catch {
            guard requestID == activitiesRequestID else { return }
            todayActivities = []
            activitiesError = APIError.network(error)
        }
    }

    private func loadTodaysWorkout(localDate: String) async {
        workoutRequestID += 1
        let requestID = workoutRequestID
        isLoadingWorkout = true
        defer {
            if requestID == workoutRequestID { isLoadingWorkout = false }
        }

        do {
            let loadedWorkout = try await apiClient.getTodaysWorkout(localDate: localDate)
            guard requestID == workoutRequestID else { return }
            workout = loadedWorkout
            workoutError = nil
        } catch let apiError as APIError {
            guard requestID == workoutRequestID else { return }
            workoutError = apiError
            error = apiError
        } catch {
            guard requestID == workoutRequestID else { return }
            let apiError = APIError.network(error)
            workoutError = apiError
            self.error = apiError
        }
    }

    private func loadScheduledWorkouts(startDate: String, endDate: String) async {
        scheduleRequestID += 1
        let requestID = scheduleRequestID
        isLoadingSchedule = true
        defer {
            if requestID == scheduleRequestID { isLoadingSchedule = false }
        }
        do {
            let loaded = try await apiClient.getWorkoutSchedule(startDate: startDate, endDate: endDate)
            guard requestID == scheduleRequestID else { return }
            scheduledWorkouts = loaded
                .filter { $0.status == .pending || $0.status == .inProgress }
                .sorted { localDateString(for: $0.scheduledDate) == localDateString(for: $1.scheduledDate)
                    ? $0.id < $1.id
                    : localDateString(for: $0.scheduledDate) < localDateString(for: $1.scheduledDate) }
            scheduleError = nil
        } catch let apiError as APIError {
            guard requestID == scheduleRequestID else { return }
            scheduledWorkouts = []
            scheduleError = apiError
        } catch {
            guard requestID == scheduleRequestID else { return }
            scheduledWorkouts = []
            scheduleError = APIError.network(error)
        }
    }

    private func loadIntervalsPlannedRides(startDate: String, endDate: String, forceRefresh: Bool) async {
        intervalsRequestID += 1
        let requestID = intervalsRequestID
        isLoadingIntervalsPlan = true
        defer {
            if requestID == intervalsRequestID { isLoadingIntervalsPlan = false }
        }
        do {
            let loaded = try await apiClient.getIntervalsPlannedRides(
                startDate: startDate,
                endDate: endDate,
                forceRefresh: forceRefresh
            )
            guard requestID == intervalsRequestID else { return }
            intervalsPlan = loaded
            intervalsPlanError = nil
            rideConfirmationError = nil
        } catch {
            guard requestID == intervalsRequestID, !Task.isCancelled, !(error is CancellationError) else { return }
            intervalsPlanError = error as? APIError ?? .network(error)
            if let prior = intervalsPlan, prior.status == .connected {
                intervalsPlan = IntervalsPlannedRidesResponse(
                    status: .unavailable,
                    events: prior.events,
                    lastSuccessfulAt: prior.lastSuccessfulAt,
                    isStale: true,
                    message: "Couldn’t refresh Intervals.icu. Pull down to try again."
                )
            }
        }
    }

    private func loadLatestStretch() async {
        isLoadingStretch = true
        defer { isLoadingStretch = false }

        do {
            latestStretchSession = try await apiClient.getLatestStretchSession()
            stretchError = nil
        } catch let apiError as APIError {
            stretchError = apiError
        } catch {
            stretchError = APIError.network(error)
        }
    }

    private func loadLatestMeditation() async {
        isLoadingMeditation = true
        defer { isLoadingMeditation = false }

        do {
            latestMeditationSession = try await apiClient.getLatestMeditationSession()
            meditationError = nil
        } catch let apiError as APIError {
            meditationError = apiError
        } catch {
            meditationError = APIError.network(error)
        }
    }

    private func loadMealPlan(at now: Date, forceRefresh: Bool = false) async {
        isLoadingMealPlan = true
        defer { isLoadingMealPlan = false }
        let scopeToken = cacheService.currentScopeToken()

        // Check disk cache first
        if !forceRefresh, let cached = cacheService.getCachedSnapshot(), cached.session.isFinalized,
           cacheService.isCurrentScope(token: cached.generationToken) {
            populateMealPlan(from: cached, at: now, isCached: true)
            return
        }
        let currentSnapshot = cachedMealPlanSnapshot ?? (forceRefresh ? cacheService.getCachedSnapshot() : nil)
        if forceRefresh, let cached = currentSnapshot, cached.session.isFinalized,
           cacheService.isCurrentScope(token: cached.generationToken) {
            populateMealPlan(from: cached, at: now, isCached: true)
        }

        // Fall through to API
        do {
            let session = try await apiClient.getLatestMealPlanSession()
            guard cacheService.isCurrentScope(token: scopeToken) else { return }
            if let session = session, session.isFinalized {
                let verifiedAt = Date()
                let weekStartDate = MealPlanWeekDate.currentWeekStart(for: now, calendar: calendar)
                let snapshot = MealPlanCacheSnapshot(
                    session: session,
                    verifiedAt: verifiedAt,
                    weekStartDate: weekStartDate,
                    generationToken: cacheService.currentScopeToken()
                )
                cacheService.cache(session, verifiedAt: verifiedAt, weekStartDate: weekStartDate)
                populateMealPlan(from: snapshot, at: now, isCached: false)
            } else {
                clearCurrentWeekMeals()
                cachedMealPlanSnapshot = nil
                isShowingCachedMealPlan = false
            }
        } catch {
            guard cacheService.isCurrentScope(token: scopeToken) else { return }
            // Meal plan loading is best-effort; don't set an error
            if cachedMealPlanSnapshot == nil {
                clearCurrentWeekMeals()
            }
        }
    }

    private func populateMealPlan(from snapshot: MealPlanCacheSnapshot, at now: Date, isCached: Bool) {
        let session = snapshot.session
        cachedMealPlanSnapshot = snapshot
        isShowingCachedMealPlan = isCached
        cachedMealPlanIsForCurrentWeek = snapshot.weekStartDate.map {
            MealPlanWeekDate.isCurrentWeek($0, at: now, calendar: calendar)
        } ?? true
        guard cachedMealPlanIsForCurrentWeek else {
            clearCurrentWeekMeals()
            return
        }
        let dateContext = MealPlanDateContext(instant: now, calendar: calendar, locale: locale)
        let todayDayIndex = dateContext.dayIndex
        let ids = Self.extractPrepAheadIds(from: session)
        let plan = featureFlags.visibleEntries(in: session.plan)
        todayMeals = dateContext.visibleEntries(
            on: todayDayIndex,
            from: session.plan,
            featureFlags: featureFlags
        )
        prepAheadMealIds = ids
        prepAheadMeals = plan
            .filter { $0.dayIndex != todayDayIndex }
            .filter { entry in
                guard let mealId = entry.mealId else { return false }
                return ids.contains(mealId)
            }
            .sorted {
                if $0.dayIndex != $1.dayIndex {
                    return $0.dayIndex < $1.dayIndex
                }
                return $0.slotSortOrder < $1.slotSortOrder
            }
    }

    /// Clears in-memory Today data after an installation or API-environment reset.
    public func resetMealPlanForScopeChange() {
        cachedMealPlanSnapshot = nil
        isShowingCachedMealPlan = false
        cachedMealPlanIsForCurrentWeek = true
        clearCurrentWeekMeals()
        userDefaults.removeObject(forKey: Self.mealPlanSessionIdKey)
        isLoadingMealPlan = false
    }

    private func clearCurrentWeekMeals() {
        todayMeals = []
        prepAheadMealIds = []
        prepAheadMeals = []
    }

    /// Extract meal IDs that are prep-ahead from a session's meals snapshot
    private static func extractPrepAheadIds(from session: MealPlanSession) -> Set<String> {
        Set(session.mealsSnapshot.filter { $0.prepAhead }.map { $0.id })
    }

    /// Convert the calendar weekday to the Monday-first meal plan slot index.
    static func calendarWeekdayToDayIndex(date: Date, calendar: Calendar = .current) -> Int {
        MealPlanDateContext(instant: date, calendar: calendar).dayIndex
    }

    // MARK: - Workout Actions

    /// Start today's workout
    public func startWorkout() async throws {
        guard let workoutId = workout?.id else {
            throw APIError.validation("No workout to start")
        }

        do {
            workout = try await apiClient.startWorkout(id: workoutId)
        } catch let apiError as APIError {
            error = apiError
            throw apiError
        } catch {
            let apiError = APIError.network(error)
            self.error = apiError
            throw apiError
        }
    }

    /// Skip today's workout
    public func skipWorkout() async throws {
        guard let workoutId = workout?.id else {
            throw APIError.validation("No workout to skip")
        }

        do {
            workout = try await apiClient.skipWorkout(id: workoutId)
        } catch let apiError as APIError {
            error = apiError
            throw apiError
        } catch {
            let apiError = APIError.network(error)
            self.error = apiError
            throw apiError
        }
    }

    // MARK: - Computed Properties

    public var hasWorkoutScheduled: Bool {
        workout != nil
    }

    public var canStartWorkout: Bool {
        workout?.status == .pending
    }

    public var canContinueWorkout: Bool {
        workout?.status == .inProgress
    }

    /// The first date to show in Today: continuation first, then the earliest outstanding date.
    public var nextScheduleDate: String? {
        let today = localDateString(for: todayDate)
        if workout?.status == .inProgress { return today }
        let workoutDates = outstandingWorkouts
            .map { localDateString(for: $0.scheduledDate) }
            .filter { $0 >= today }
        let rideDates = (intervalsPlan?.events ?? [])
            .filter { $0.confirmedActivityId == nil && $0.date >= today }
            .map(\.date)
        return (workoutDates + rideDates).min()
    }

    public var nextScheduleWorkouts: [Workout] {
        guard let nextDate = nextScheduleDate else { return [] }
        var workouts = outstandingWorkouts.filter { localDateString(for: $0.scheduledDate) == nextDate }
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
            .filter { $0.date == nextDate && $0.confirmedActivityId == nil }
            .sorted { $0.providerId < $1.providerId }
    }

    public var showsRestToday: Bool {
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
        let today = localDateString(for: todayDate)
        let hasLift = outstandingWorkouts.contains { localDateString(for: $0.scheduledDate) == today }
            || workout?.status == .inProgress
        let hasRide = intervalsPlan.events.contains { $0.date == today && $0.confirmedActivityId == nil }
        let hasCompletedLiftOrRide = todayActivities.contains { $0.type == .workout || $0.type == .cycling }
        return !hasLift && !hasRide && !hasCompletedLiftOrRide
    }

    public func scheduleDateLabel(_ date: String) -> String {
        let today = localDateString(for: todayDate)
        if date == today { return "Today" }
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: todayDate))
            .map { localDateString(for: $0) }
        if date == tomorrow { return "Tomorrow" }
        guard let localDate = dateFromLocalDateString(date) else { return date }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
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

    private var outstandingWorkouts: [Workout] {
        var workouts = scheduledWorkouts.filter { $0.status == .pending || $0.status == .inProgress }
        if let workout, workout.status == .pending || workout.status == .inProgress {
            workouts.append(workout)
        }
        var seen = Set<String>()
        return workouts.filter { seen.insert($0.id).inserted }
    }

    private func localDateString(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private func scheduleWindowEnd(for date: Date) -> String {
        let endDate = calendar.date(byAdding: .day, value: 13, to: calendar.startOfDay(for: date)) ?? date
        return localDateString(for: endDate)
    }

    private func dateFromLocalDateString(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: value)
    }

    public var formattedLastStretchDate: String? {
        guard let date = latestStretchSession?.completedAt else { return nil }
        return formatRelativeDate(date)
    }

    public var formattedLastMeditationDate: String? {
        guard let date = latestMeditationSession?.completedAt else { return nil }
        return formatRelativeDate(date)
    }

    // MARK: - Helpers

    private func formatRelativeDate(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return "Today"
        } else if calendar.isDateInYesterday(date) {
            return "Yesterday"
        } else {
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .short
            return formatter.localizedString(for: date, relativeTo: Date())
        }
    }
}

// MARK: - Preview Support

public extension DashboardViewModel {
    /// Create a view model with mock data for previews
    static var preview: DashboardViewModel {
        let viewModel = DashboardViewModel(apiClient: MockAPIClient())
        viewModel.workout = Workout.mockTodayWorkout
        viewModel.latestStretchSession = StretchSession.mockRecentSession
        viewModel.latestMeditationSession = MeditationSession.mockRecentSession
        viewModel.todayMeals = [
            MealPlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "m1", mealName: "Scrambled Eggs"),
            MealPlanEntry(dayIndex: 0, mealTrack: .adult, mealType: .breakfast, mealId: "m4", mealName: "Protein Oats"),
            MealPlanEntry(dayIndex: 0, mealType: .lunch, mealId: "m2", mealName: "Chicken Caesar Salad"),
            MealPlanEntry(dayIndex: 0, mealType: .dinner, mealId: "m3", mealName: "Salmon with Rice"),
        ]
        return viewModel
    }

    /// Create a view model simulating loading state for all cards
    static var loading: DashboardViewModel {
        let viewModel = DashboardViewModel(apiClient: MockAPIClient.withDelay(2.0))
        viewModel.isLoading = true
        viewModel.isLoadingWorkout = true
        viewModel.isLoadingStretch = true
        viewModel.isLoadingMeditation = true
        return viewModel
    }

    /// Create a view model simulating error state
    static var error: DashboardViewModel {
        let viewModel = DashboardViewModel(apiClient: MockAPIClient.failing())
        let networkError = APIError.network(NSError(domain: "", code: -1, userInfo: [
            NSLocalizedDescriptionKey: "Unable to connect to server"
        ]))
        viewModel.error = networkError
        viewModel.workoutError = networkError
        viewModel.stretchError = networkError
        viewModel.meditationError = networkError
        return viewModel
    }

    /// Create a view model with no data (rest day)
    static var empty: DashboardViewModel {
        DashboardViewModel(apiClient: MockAPIClient.empty)
    }
}
