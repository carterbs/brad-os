import Foundation

/// ViewModel for the Today Dashboard
/// Manages independent loading states for each card and parallel data fetching
@MainActor
public class DashboardViewModel: ObservableObject {
    private var activitiesDate: Date?
    private var activitiesRequestID = 0
    private static let mealPlanSessionIdKey = "mealPlanSessionId"

    // MARK: - Published State

    @Published public private(set) var todayActivities: [CalendarActivity] = []
    @Published public private(set) var activitiesError: APIError?
    @Published public private(set) var isLoadingActivities = false
    @Published public var workout: Workout?
    @Published public var latestStretchSession: StretchSession?
    @Published public var latestMeditationSession: MeditationSession?
    @Published public var todayMeals: [MealPlanEntry] = []
    @Published public var prepAheadMealIds: Set<String> = []
    @Published public var prepAheadMeals: [MealPlanEntry] = []

    // Independent loading states for each card
    @Published public var isLoadingWorkout = false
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

    // MARK: - Initialization

    public init(
        apiClient: APIClientProtocol,
        cacheService: MealPlanCacheServiceProtocol = MealPlanCacheService.shared,
        userDefaults: UserDefaultsProtocol = UserDefaults.standard,
        featureFlags: MealPlanFeatureFlags = .current
    ) {
        self.featureFlags = featureFlags
        self.apiClient = apiClient
        self.cacheService = cacheService
        self.userDefaults = userDefaults
    }

    // MARK: - Data Loading

    /// Load all dashboard data in parallel
    /// Each card shows its own loading state independently
    public func loadDashboard(date: Date = Date()) async {
        isLoading = true
        error = nil
        workoutError = nil
        stretchError = nil
        meditationError = nil

        // Load all data concurrently - each method manages its own loading state
        async let loadActivities: Void = loadTodayActivities(date: date)
        async let loadWorkout: Void = loadTodaysWorkout()
        async let loadStretch: Void = loadLatestStretch()
        async let loadMeditation: Void = loadLatestMeditation()
        async let loadMeals: Void = loadMealPlan()

        // Await all tasks - errors are handled individually
        await loadActivities
        await loadWorkout
        await loadStretch
        await loadMeditation
        await loadMeals

        isLoading = false
    }

    /// Refresh just the workout data
    public func refreshWorkout() async {
        await loadTodaysWorkout()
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
    public func refreshMealPlan(forceRefresh: Bool = false) async {
        if forceRefresh {
            cacheService.invalidate()
            userDefaults.removeObject(forKey: Self.mealPlanSessionIdKey)
        }
        await loadMealPlan()
    }

    // MARK: - Private Loading Methods

    private func loadTodayActivities(date now: Date) async {
        activitiesRequestID += 1
        let requestID = activitiesRequestID
        isLoadingActivities = true
        defer {
            if requestID == activitiesRequestID { isLoadingActivities = false }
        }
        let calendar = Calendar.current
        if let previousDate = activitiesDate, !calendar.isDate(previousDate, inSameDayAs: now) {
            todayActivities = []
        }
        do {
            let data = try await apiClient.getCalendarData(
                year: calendar.component(.year, from: now),
                month: calendar.component(.month, from: now),
                timezoneOffset: TimeZone.current.secondsFromGMT() / 60
            )
            guard requestID == activitiesRequestID else { return }
            let formatter = DateFormatter()
            formatter.calendar = Calendar(identifier: .gregorian)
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

    private func loadTodaysWorkout() async {
        isLoadingWorkout = true
        defer { isLoadingWorkout = false }

        do {
            workout = try await apiClient.getTodaysWorkout()
            workoutError = nil
        } catch let apiError as APIError {
            workoutError = apiError
            error = apiError
        } catch {
            let apiError = APIError.network(error)
            workoutError = apiError
            self.error = apiError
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

    private func loadMealPlan() async {
        isLoadingMealPlan = true
        defer { isLoadingMealPlan = false }

        // Check disk cache first
        if let cached = cacheService.getCachedSession(), cached.isFinalized {
            populateMealPlan(from: cached)
            return
        }

        // Fall through to API
        do {
            let session = try await apiClient.getLatestMealPlanSession()
            if let session = session, session.isFinalized {
                populateMealPlan(from: session)
                cacheService.cache(session)
            } else {
                todayMeals = []
                prepAheadMealIds = []
                prepAheadMeals = []
            }
        } catch {
            // Meal plan loading is best-effort; don't set an error
            todayMeals = []
            prepAheadMealIds = []
            prepAheadMeals = []
        }
    }

    private func populateMealPlan(from session: MealPlanSession) {
        let todayDayIndex = Self.calendarWeekdayToDayIndex()
        let ids = Self.extractPrepAheadIds(from: session)
        let plan = featureFlags.visibleEntries(in: session.plan)
        todayMeals = plan
            .filter { $0.dayIndex == todayDayIndex }
            .sorted { $0.slotSortOrder < $1.slotSortOrder }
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

    /// Extract meal IDs that are prep-ahead from a session's meals snapshot
    private static func extractPrepAheadIds(from session: MealPlanSession) -> Set<String> {
        Set(session.mealsSnapshot.filter { $0.prepAhead }.map { $0.id })
    }

    /// Convert Calendar weekday (1=Sun..7=Sat) to plan dayIndex (0=Mon..6=Sun)
    static func calendarWeekdayToDayIndex(date: Date = Date()) -> Int {
        let weekday = Calendar.current.component(.weekday, from: date)
        // Calendar: 1=Sun, 2=Mon, 3=Tue, 4=Wed, 5=Thu, 6=Fri, 7=Sat
        // DayIndex: 0=Mon, 1=Tue, 2=Wed, 3=Thu, 4=Fri, 5=Sat, 6=Sun
        return weekday == 1 ? 6 : weekday - 2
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
