import Foundation

/// ViewModel for the Today Dashboard
/// Manages independent loading states for each card and parallel data fetching
@MainActor
public class DashboardViewModel: ObservableObject {
    private var scopeGeneration = 0
    private var dashboardRequestID = 0
    private var activitiesDate: Date?
    private var activitiesRequestID = 0
    private var workoutRequestID = 0
    private var scheduleRequestID = 0
    private var intervalsRequestID = 0
    private var stretchRequestID = 0
    private var meditationRequestID = 0
    var vacationRequestID = 0
    var mealPlanRequestID = 0
    var scheduleWindowStart: String?
    var terminalWorkoutStatuses: [String: WorkoutStatus] = [:]
    static let mealPlanSessionIdKey = "mealPlanSessionId"

    // MARK: - Published State

    /// The card presenter snapshots only complete groups, independent of other cards.
    @Published public private(set) var scheduleGeneration = 0
    @Published public internal(set) var mealsGeneration = 0
    @Published public private(set) var hasLoadedDashboard = false
    @Published public private(set) var todayActivities: [CalendarActivity] = []
    @Published public private(set) var activitiesError: APIError?
    @Published public private(set) var isLoadingActivities = false
    @Published public var workout: Workout?
    @Published public internal(set) var scheduledWorkouts: [Workout] = []
    @Published public private(set) var scheduleError: APIError?
    @Published public internal(set) var intervalsPlan: IntervalsPlannedRidesResponse?
    @Published public private(set) var intervalsPlanError: APIError?
    @Published public private(set) var rideConfirmationError: APIError?
    @Published public var latestStretchSession: StretchSession?
    @Published public internal(set) var latestRecovery: RecoveryData?
    @Published public var latestMeditationSession: MeditationSession?
    @Published public var todayMeals: [MealPlanEntry] = []
    @Published public var prepAheadMealIds: Set<String> = []
    @Published public var prepAheadMeals: [MealPlanEntry] = []
    @Published public var prepFallsDuringVacationMealIds: Set<String> = []
    @Published public internal(set) var cachedMealPlanSnapshot: MealPlanCacheSnapshot?
    @Published public internal(set) var isShowingCachedMealPlan = false
    @Published public internal(set) var cachedMealPlanIsForCurrentWeek = true
    @Published public internal(set) var cachedMealPlanWeekIsVerified = false
    @Published public internal(set) var isMealPlanOffline = false
    @Published public internal(set) var mealPlanLoadFailed = false
    @Published public internal(set) var isTodayMealPlanAway = false
    @Published public internal(set) var vacationSnapshot: VacationSnapshot?
    @Published public internal(set) var vacationSnapshotError: APIError?
    @Published public internal(set) var isShowingCachedVacationSnapshot = false
    @Published public internal(set) var isVacationSnapshotStale = false
    @Published public internal(set) var vacationState: VacationState
    @Published public internal(set) var planningDate: String
    @Published public internal(set) var planningTimeZone: TimeZone
    @Published public internal(set) var planningCalendar: Calendar
    @Published public private(set) var todayDate: Date

    // Independent loading states for each card
    @Published public var isLoadingWorkout = false
    @Published public private(set) var isLoadingSchedule = false
    @Published public private(set) var isLoadingIntervalsPlan = false
    @Published public var isLoadingStretch = false
    @Published public var isLoadingMeditation = false
    @Published public internal(set) var isLoadingMealPlan = false

    // Combined loading state for pull-to-refresh
    @Published public var isLoading = false

    // Individual errors for each card
    @Published public var workoutError: APIError?
    @Published public var stretchError: APIError?
    @Published public var meditationError: APIError?

    // Legacy error property for backwards compatibility
    @Published public var error: APIError?

    // MARK: - Dependencies

    let featureFlags: MealPlanFeatureFlags
    let apiClient: APIClientProtocol
    let cacheService: MealPlanCacheServiceProtocol
    let vacationCacheService: VacationCacheServiceProtocol?
    let userDefaults: UserDefaultsProtocol
    public let calendar: Calendar
    public let locale: Locale
    private let watchPresentation: DashboardWatchPresentation
    private let recoveryLoader: (@MainActor () async throws -> RecoveryData?)?

    // MARK: - Initialization

    public init(
        apiClient: APIClientProtocol,
        cacheService: MealPlanCacheServiceProtocol = MealPlanCacheService.shared,
        userDefaults: UserDefaultsProtocol = UserDefaults.standard,
        featureFlags: MealPlanFeatureFlags = .current,
        calendar: Calendar = .current,
        locale: Locale = .current,
        todayDate: Date = Date(),
        vacationCacheService: VacationCacheServiceProtocol? = nil,
        watchPresentation: DashboardWatchPresentation? = nil,
        recoveryLoader: (@MainActor () async throws -> RecoveryData?)? = nil
    ) {
        self.featureFlags = featureFlags
        self.apiClient = apiClient
        self.cacheService = cacheService
        self.vacationCacheService = vacationCacheService
        self.userDefaults = userDefaults
        self.calendar = calendar
        self.locale = locale
        self.todayDate = todayDate
        self.watchPresentation = watchPresentation ?? DashboardWatchPresentation(scopeTokenProvider: { cacheService.currentScopeToken() })
        self.recoveryLoader = recoveryLoader
        let initialContext = VacationPlanningContext(instant: todayDate, snapshot: nil, fallbackCalendar: calendar)
        self.planningDate = initialContext.planningDate
        self.planningTimeZone = initialContext.planningTimeZone
        self.planningCalendar = initialContext.planningCalendar
        self.vacationState = .unknown(
            planningDate: initialContext.planningDate,
            planningTimeZone: initialContext.planningTimeZoneIdentifier
        )
    }

    // MARK: - Data Loading

    /// Load dashboard data for one captured device-local date.
    /// Each source keeps an independent loading and failure state.
    public func loadDashboard(
        date: Date = Date(),
        forceRefreshIntervals: Bool = false,
        vacation: VacationViewModel? = nil
    ) async {
        guard !Task.isCancelled else { return }
        dashboardRequestID += 1
        let requestID = dashboardRequestID
        todayDate = date
        isLoading = true
        defer { if requestID == dashboardRequestID { isLoading = false } }
        if let vacation {
            if forceRefreshIntervals {
                await vacation.refresh()
            } else {
                await vacation.loadIfNeeded()
            }
            guard requestID == dashboardRequestID, !Task.isCancelled else { return }
            applyVacationSnapshot(vacation.snapshot)
            if vacation.showsStaleWarning {
                isShowingCachedVacationSnapshot = true
                isVacationSnapshotStale = true
                vacationSnapshotError = vacation.error
            }
        } else {
            await loadVacationSnapshot()
            guard requestID == dashboardRequestID, !Task.isCancelled else { return }
            updatePlanningContext(for: date)
        }
        let startDate = planningDate
        let endDate = scheduleWindowEndForPlanning(startDate: startDate)
        if scheduleWindowStart != startDate {
            resetCardGenerations()
            scheduledWorkouts = []
            intervalsPlan = nil
            scheduleWindowStart = startDate
        }
        clearErrors()

        async let loadActivities: Void = loadTodayActivities(date: date)
        async let loadWorkout: Void = loadTodaysWorkout(localDate: startDate)
        async let loadSchedule: Void = loadScheduledWorkouts(startDate: startDate, endDate: endDate)
        async let loadIntervals: Void = loadIntervalsPlannedRides(
            startDate: startDate,
            endDate: endDate,
            forceRefresh: forceRefreshIntervals
        )
        async let loadStretch: Void = loadLatestStretch()
        async let loadRecovery: Void = loadLatestRecovery(requestID: requestID)
        async let loadMeditation: Void = loadLatestMeditation()
        async let loadMeals: Void = loadMealPlan(at: date)

        await loadActivities
        await loadWorkout
        await loadSchedule
        await loadIntervals
        guard requestID == dashboardRequestID, !Task.isCancelled else { return }
        scheduleGeneration += 1
        watchPresentation.publish(from: self)
        await loadStretch
        await loadRecovery
        guard requestID == dashboardRequestID, !Task.isCancelled else { return }
        watchPresentation.publishGlance(from: self)
        await loadMeditation
        await loadMeals
        guard requestID == dashboardRequestID, !Task.isCancelled else { return }
        hasLoadedDashboard = true
    }

    private func resetCardGenerations() {
        hasLoadedDashboard = false
        scheduleGeneration = 0
        mealsGeneration = 0
    }

    private func clearErrors() {
        error = nil
        activitiesError = nil
        workoutError = nil
        scheduleError = nil
        intervalsPlanError = nil
        rideConfirmationError = nil
        stretchError = nil
        meditationError = nil
    }

    func cancelDashboardForScopeChange() {
        scopeGeneration += 1
        dashboardRequestID += 1
        scheduleRequestID += 1
        workoutRequestID += 1
        intervalsRequestID += 1
        activitiesRequestID += 1
        stretchRequestID += 1
        meditationRequestID += 1
        isLoading = false
        isLoadingSchedule = false
        isLoadingWorkout = false
        isLoadingIntervalsPlan = false
        isLoadingActivities = false
        isLoadingStretch = false
        isLoadingMeditation = false
        workout = nil
        todayActivities = []
        activitiesDate = nil
        latestStretchSession = nil
        latestMeditationSession = nil
        clearErrors()
        resetCardGenerations()
    }

    public func refreshIntervalsPlan() async {
        let startDate = planningDate
        await loadIntervalsPlannedRides(
            startDate: startDate,
            endDate: scheduleWindowEndForPlanning(startDate: startDate),
            forceRefresh: true,
            publish: true
        )
    }

    public func confirmPlannedRide(providerId: String, activityId: String) async throws {
        let scope = scopeGeneration
        let startDate = planningDate
        let endDate = scheduleWindowEndForPlanning(startDate: startDate)
        do {
            let confirmed = try await apiClient.confirmIntervalsPlannedRide(
                providerId: providerId,
                activityId: activityId,
                startDate: startDate,
                endDate: endDate
            )
            guard scope == scopeGeneration else { throw CancellationError() }
            if var response = intervalsPlan {
                if let index = response.events.firstIndex(where: { $0.providerId == providerId }) {
                    response.events[index] = confirmed
                    intervalsPlan = response
                }
            }
            rideConfirmationError = nil
            scheduleGeneration += 1
            watchPresentation.publish(from: self)
        } catch {
            guard scope == scopeGeneration else { throw CancellationError() }
            let apiError = error as? APIError ?? .network(error)
            rideConfirmationError = apiError
            throw apiError
        }
    }

    /// Refresh just the workout data
    public func refreshWorkout() async {
        await loadTodaysWorkout(localDate: planningDate, publish: true)
    }

    /// Refresh just the stretch data
    public func refreshStretch() async {
        await loadLatestStretch(publish: true)
    }

    /// Refresh just the meditation data
    public func refreshMeditation() async {
        await loadLatestMeditation()
    }

    /// Refresh meal plan data, optionally bypassing cache
    public func refreshMealPlan(forceRefresh: Bool = false, date: Date = Date()) async {
        todayDate = date
        updatePlanningContext(for: date)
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
                year: planningCalendar.component(.year, from: now),
                month: planningCalendar.component(.month, from: now),
                timezoneOffset: planningTimeZone.secondsFromGMT(for: now) / 60
            )
            guard requestID == activitiesRequestID, !Task.isCancelled else { return }
            todayActivities = (data.days[planningDate]?.activities ?? [])
                .sorted { ($0.date, $0.id) < ($1.date, $1.id) }
            activitiesDate = now
            activitiesError = nil
        } catch {
            guard requestID == activitiesRequestID, !Task.isCancelled else { return }
            todayActivities = []
            activitiesError = error as? APIError ?? .network(error)
        }
    }

    private func loadTodaysWorkout(localDate: String, publish: Bool = false) async {
        workoutRequestID += 1
        let requestID = workoutRequestID
        isLoadingWorkout = true
        defer {
            if requestID == workoutRequestID { isLoadingWorkout = false }
        }

        do {
            let loadedWorkout = try await apiClient.getTodaysWorkout(localDate: localDate)
            guard requestID == workoutRequestID, !Task.isCancelled else { return }
            if let loadedWorkout, isTerminalWorkoutStatus(loadedWorkout.status) {
                terminalWorkoutStatuses[loadedWorkout.id] = loadedWorkout.status
            }
            if let loadedWorkout, terminalWorkoutStatuses[loadedWorkout.id] != nil,
               !isTerminalWorkoutStatus(loadedWorkout.status), loadedWorkout.status != .inProgress {
                return
            }
            workout = loadedWorkout
            workoutError = nil
        } catch {
            guard requestID == workoutRequestID, !Task.isCancelled else { return }
            let apiError = error as? APIError ?? .network(error)
            workoutError = apiError
            self.error = apiError
        }
        if publish {
            scheduleGeneration += 1
            watchPresentation.publish(from: self)
            watchPresentation.publishGlance(from: self)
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
            guard requestID == scheduleRequestID, !Task.isCancelled else { return }
            scheduledWorkouts = loaded
                .filter { $0.status == .pending || $0.status == .inProgress }
                .filter { !isTerminalWorkoutStatus($0.status) || $0.status == .inProgress }
                .filter { terminalWorkoutStatuses[$0.id] == nil || $0.status == .inProgress }
                .sorted { localDateString(for: $0.scheduledDate) == localDateString(for: $1.scheduledDate)
                    ? $0.id < $1.id
                    : localDateString(for: $0.scheduledDate) < localDateString(for: $1.scheduledDate) }
            for item in loaded where isTerminalWorkoutStatus(item.status) {
                terminalWorkoutStatuses[item.id] = item.status
            }
            scheduleError = nil
            watchPresentation.recordLiftSuccess(windowStart: startDate, windowEnd: endDate, timeZoneIdentifier: planningTimeZone.identifier)
        } catch {
            guard requestID == scheduleRequestID, !Task.isCancelled else { return }
            scheduledWorkouts = []
            scheduleError = error as? APIError ?? .network(error)
        }
    }

    private func loadIntervalsPlannedRides(
        startDate: String,
        endDate: String,
        forceRefresh: Bool,
        publish: Bool = false
    ) async {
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
            guard requestID == intervalsRequestID, !Task.isCancelled else { return }
            intervalsPlan = loaded
            intervalsPlanError = nil
            rideConfirmationError = nil
            if loaded.status == .connected && !loaded.isStale {
                watchPresentation.recordRideSuccess(windowStart: startDate, windowEnd: endDate, timeZoneIdentifier: planningTimeZone.identifier)
            }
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
        if publish {
            scheduleGeneration += 1
            watchPresentation.publish(from: self)
        }
    }

    private func loadLatestStretch(publish: Bool = false) async {
        stretchRequestID += 1
        let requestID = stretchRequestID
        isLoadingStretch = true
        defer { if requestID == stretchRequestID { isLoadingStretch = false } }
        do {
            let session = try await apiClient.getLatestStretchSession()
            guard requestID == stretchRequestID, !Task.isCancelled else { return }
            latestStretchSession = session
            stretchError = nil
        } catch {
            guard requestID == stretchRequestID, !Task.isCancelled else { return }
            stretchError = error as? APIError ?? .network(error)
        }
        if publish { watchPresentation.publishGlance(from: self) }
    }

    private func loadLatestRecovery(requestID: Int) async {
        guard let recoveryLoader else { return }
        do {
            let reading = try await recoveryLoader()
            guard requestID == dashboardRequestID, !Task.isCancelled else { return }
            latestRecovery = reading
        } catch {
            return
        }
    }

    private func loadLatestMeditation() async {
        meditationRequestID += 1
        let requestID = meditationRequestID
        isLoadingMeditation = true
        defer { if requestID == meditationRequestID { isLoadingMeditation = false } }
        do {
            let session = try await apiClient.getLatestMeditationSession()
            guard requestID == meditationRequestID, !Task.isCancelled else { return }
            latestMeditationSession = session
            meditationError = nil
        } catch {
            guard requestID == meditationRequestID, !Task.isCancelled else { return }
            meditationError = error as? APIError ?? .network(error)
        }
    }

    /// Clears in-memory Today data after an installation or API-environment reset.
    public func resetMealPlanForScopeChange() {
        mealPlanRequestID += 1
        mealsGeneration = 0
        cachedMealPlanSnapshot = nil
        isShowingCachedMealPlan = false
        cachedMealPlanIsForCurrentWeek = true
        cachedMealPlanWeekIsVerified = false
        isMealPlanOffline = false
        mealPlanLoadFailed = false
        isTodayMealPlanAway = false
        clearCurrentWeekMeals()
        userDefaults.removeObject(forKey: Self.mealPlanSessionIdKey)
        isLoadingMealPlan = false
    }

    /// Convert the calendar weekday to the Monday-first meal plan slot index.
    static func calendarWeekdayToDayIndex(date: Date, calendar: Calendar = .current) -> Int {
        MealPlanDateContext(instant: date, calendar: calendar).dayIndex
    }
}

extension DashboardViewModel {
    // MARK: - Workout Actions

    /// Start today's workout
    public func startWorkout() async throws {
        guard let workoutId = workout?.id else {
            throw APIError.validation("No workout to start")
        }
        if let workout, isWorkoutPaused(workout) {
            throw APIError(code: .conflict, message: "Workout is paused for vacation; confirm Train anyway to start.", statusCode: 409)
        }

        let scope = scopeGeneration
        do {
            let started = try await apiClient.startWorkout(id: workoutId)
            guard scope == scopeGeneration else { throw CancellationError() }
            workoutRequestID += 1
            scheduleRequestID += 1
            workout = started
            scheduleGeneration += 1
            watchPresentation.publish(from: self)
            watchPresentation.publishGlance(from: self)
        } catch {
            guard scope == scopeGeneration else { throw CancellationError() }
            let apiError = error as? APIError ?? .network(error)
            self.error = apiError
            throw apiError
        }
    }

    /// Skip today's workout
    public func skipWorkout() async throws {
        guard let workoutId = workout?.id else {
            throw APIError.validation("No workout to skip")
        }

        let scope = scopeGeneration
        do {
            let skipped = try await apiClient.skipWorkout(id: workoutId)
            guard scope == scopeGeneration else { throw CancellationError() }
            workoutRequestID += 1
            scheduleRequestID += 1
            terminalWorkoutStatuses[skipped.id] = .skipped
            workout = skipped
            scheduleGeneration += 1
            watchPresentation.publish(from: self)
            watchPresentation.publishGlance(from: self)
        } catch {
            guard scope == scopeGeneration else { throw CancellationError() }
            let apiError = error as? APIError ?? .network(error)
            self.error = apiError
            throw apiError
        }
    }
}

extension DashboardViewModel {
    // MARK: - Computed Properties

    public var hasWorkoutScheduled: Bool {
        workout != nil
    }

    public var canStartWorkout: Bool {
        guard let workout, workout.status == .pending else { return false }
        return !isWorkoutPaused(workout)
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
