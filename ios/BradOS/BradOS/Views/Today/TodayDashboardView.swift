import SwiftUI
import BradOSCore

/// Main dashboard showing today's scheduled activities
struct TodayDashboardView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var healthKitManager: HealthKitService
    @EnvironmentObject var offlineCoordinator: OfflineWorkoutService
    @StateObject private var viewModel = ViewModelFactory.makeDashboardViewModel()

    @StateObject private var training = TrainingViewModel()
    @State private var showingVacationSettings = false
    @AppStorage("vacationEndedAcknowledgedWindowId") private var acknowledgedVacationEndWindowId = ""

    /// Track last dashboard load to avoid redundant reloads on foreground
    @State private var lastLoadTime: Date?
    private let foregroundReloadInterval: TimeInterval = 300 // 5 min

    var body: some View {
        NavigationStack {
            lifecycleModifiers(todayContent)
        }
    }

    private var todayContent: some View {
        VStack(spacing: 0) {
            todayHeader

            ScrollView {
                VStack(spacing: 0) {
                    primaryDashboardCards

                    ReadinessCard()

                    TodayActivitiesCard(
                        activities: viewModel.todayActivities,
                        isLoading: viewModel.isLoadingActivities,
                        hasError: viewModel.activitiesError != nil
                    )
                }
            }
        }
        .background(AppBackground().ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .refreshable {
            // Updating Today can cancel SwiftUI's refresh task mid-request.
            // Let this user-initiated load finish and await it for the spinner.
            await Task { @MainActor in
                await loadToday(forceRefreshIntervals: true)
            }.value
        }
        .task {
            await loadToday(forceRefreshIntervals: false)
        }
    }

    private func lifecycleModifiers<Content: View>(_ content: Content) -> some View {
        content
            .onChange(of: appState.isShowingLiftingContext) { _, showing in
                guard !showing else { return }
                Task {
                    await appState.vacationViewModel.load()
                    await viewModel.loadDashboard()
                    await offlineCoordinator.prefetchUpcomingWorkouts()
                    await training.refreshSummary()
                }
            }
            .onChange(of: appState.vacationViewModel.snapshot?.revision) { _, _ in
                Task { await loadToday(forceRefreshIntervals: false) }
            }
            .onChange(of: appState.vacationViewModel.planningDate) { _, _ in
                Task { await loadToday(forceRefreshIntervals: false) }
            }
            .onChange(of: healthKitManager.setupStatus) { _, newStatus in
                guard newStatus == .requestCompleted else { return }
                Task { await healthKitManager.refresh() }
            }
            .onReceive(NotificationCenter.default.publisher(for: MealPlanCacheService.scopeDidChangeNotification)) { _ in
                viewModel.resetMealPlanForScopeChange()
            }
            .onReceive(NotificationCenter.default.publisher(for: VacationCacheService.scopeDidChangeNotification)) { _ in
                viewModel.resetForScopeChange()
                Task { await loadToday(forceRefreshIntervals: false) }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                Task { await handleForegroundReturn() }
            }
            .navigationDestination(isPresented: $showingVacationSettings) {
                VacationSettingsView(viewModel: appState.vacationViewModel)
            }
    }

    private func handleForegroundReturn() async {
        let now = Date()
        appState.vacationViewModel.rolloverIfNeeded()
        let crossedLocalDay = !viewModel.calendar.isDate(now, inSameDayAs: viewModel.todayDate)
        if !crossedLocalDay,
           let lastLoad = lastLoadTime,
           Date().timeIntervalSince(lastLoad) < foregroundReloadInterval {
            return
        }
        await viewModel.loadDashboard(date: now)
        await offlineCoordinator.prefetchUpcomingWorkouts(now: now)
        await training.refreshSummary()
        lastLoadTime = Date()
    }

    private func loadToday(forceRefreshIntervals: Bool) async {
        appState.vacationViewModel.rolloverIfNeeded()
        await viewModel.loadDashboard(forceRefreshIntervals: forceRefreshIntervals)
        await offlineCoordinator.prefetchUpcomingWorkouts()
        await training.refreshSummary()
        lastLoadTime = Date()
        if healthKitManager.isHealthDataAvailable && healthKitManager.hasCompletedAuthorizationRequest {
            await healthKitManager.refresh()
        }
    }

    private var todayHeader: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
            Text("Today")
                .font(Theme.Font.screenTitle)
            Text(VacationDateText.format(
                viewModel.planningDate,
                template: "EEEE MMMM d",
                locale: viewModel.locale
            ) ?? viewModel.planningDate)
                .font(Theme.Font.detail)
                .foregroundStyle(Theme.textSecondary)
        }
        .foregroundStyle(Theme.textPrimary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Theme.Spacing.space5)
        .padding(.vertical, Theme.Spacing.space4)
        .background(Theme.Background.base)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Theme.divider)
                .frame(height: 1)
        }
    }

    @ViewBuilder
    private var primaryDashboardCards: some View {
        vacationBanner
        nextActivitiesCard
        TrainingStreakRow(summary: training.summary, failed: training.failed)
        mealPlanDashboardCard
    }

    @ViewBuilder
    private var vacationBanner: some View {
        if let window = viewModel.vacationState.activeWindow ?? viewModel.vacationState.upcomingWindow {
            activeOrUpcomingBanner(window)
                .padding(.horizontal, Theme.Spacing.space5)
                .padding(.top, Theme.Spacing.space4)
        } else if viewModel.vacationState.phase == .returned,
                  let returned = viewModel.vacationState.returnedWindow,
                  acknowledgedVacationEndWindowId != returned.id {
            endedBanner(returned)
                .padding(.horizontal, Theme.Spacing.space5)
                .padding(.top, Theme.Spacing.space4)
        } else if viewModel.vacationSnapshot == nil, viewModel.vacationSnapshotError != nil {
            VacationNoticeView(
                text: "Vacation status is unavailable. Refresh to verify your saved dates.",
                systemImage: "wifi.exclamationmark",
                tone: .warning,
                actionTitle: "Refresh",
                action: { Task { await loadToday(forceRefreshIntervals: false) } }
            )
            .padding(.horizontal, Theme.Spacing.space5)
            .padding(.top, Theme.Spacing.space4)
        }
    }

    private func activeOrUpcomingBanner(_ window: VacationWindow) -> some View {
        let zone = viewModel.planningTimeZone.identifier
        let range = window.dateRange(planningTimeZone: zone)
        let isStale = viewModel.isVacationSnapshotStale || viewModel.isShowingCachedVacationSnapshot
        let status = viewModel.vacationStatusMessage
            ?? (isStale ? VacationCopy.staleStatus(
                verifiedAt: viewModel.vacationSnapshot?.verifiedAt ?? Date(),
                locale: viewModel.locale
            ) : nil)
        return VacationBannerView(
            title: VacationCopy.bannerTitle(for: viewModel.vacationState.phase.rawValue) ?? "Vacation mode",
            dateRange: window.formattedRange(planningTimeZone: zone, locale: viewModel.locale),
            progress: viewModel.vacationState.isActive
                ? range?.dayProgress(planningDate: viewModel.planningDate)
                : nil,
            detail: window.scopeSummary(),
            returnText: window.returnSummary(planningTimeZone: zone, locale: viewModel.locale),
            statusText: status,
            isStale: isStale,
            onEdit: { showingVacationSettings = true },
            accessibilityIdentifier: "today.vacationBanner"
        )
    }

    private func endedBanner(_ window: VacationWindow) -> some View {
        VacationBannerView(
            title: "Vacation ended",
            dateRange: window.formattedRange(
                planningTimeZone: viewModel.planningTimeZone.identifier,
                locale: viewModel.locale
            ),
            detail: "Normal plans have resumed.",
            onEdit: { acknowledgedVacationEndWindowId = window.id },
            editLabel: "Dismiss",
            editAccessibilityLabel: "Dismiss vacation ended notice",
            accessibilityIdentifier: "today.vacationEndedBanner"
        )
    }

    private var nextActivitiesCard: some View {
        TodayNextActivitiesCard(
            dateLabel: displayedScheduleDateLabel,
            workouts: displayedScheduleWorkouts,
            rides: viewModel.nextScheduleRides,
            isLoading: viewModel.isLoadingWorkout || viewModel.isLoadingSchedule || viewModel.isLoadingIntervalsPlan,
            isRestToday: localOverlaysForToday.isEmpty && viewModel.showsRestToday && viewModel.vacationState.phase != .unknown,
            calendarStatus: viewModel.intervalsPlan?.status,
            isCalendarStale: viewModel.intervalsPlan?.isStale ?? false,
            lastSuccessfulAt: viewModel.intervalsPlan?.lastSuccessfulAt,
            statusMessage: localOverlaysForToday.isEmpty ? viewModel.nextScheduleStatusMessage : nil,
            onWorkoutTap: { workoutId in
                appState.navigateToWorkout(workoutId)
            },
            pausedWorkoutCount: viewModel.pausedWorkouts.count,
            pausedRideCount: viewModel.pausedRides.count,
            onViewPausedPlans: viewPausedPlans,
            vacationEmptyMessage: vacationEmptyMessage
        )
    }

    private var vacationEmptyMessage: String? {
        guard viewModel.isTrainingPausedToday,
              viewModel.nextScheduleDate == nil,
              viewModel.scheduleError == nil,
              viewModel.workoutError == nil,
              let intervals = viewModel.intervalsPlan,
              intervals.status == .connected,
              !intervals.isStale,
              viewModel.vacationSnapshot != nil
        else { return nil }
        if viewModel.pausedWorkouts.isEmpty, viewModel.pausedRides.isEmpty {
            return "No eligible plans in the loaded range. Refresh to check further ahead."
        }
        return "No eligible plans during vacation. Paused plans remain available."
    }

    private func viewPausedPlans() {
        if !viewModel.pausedWorkouts.isEmpty {
            appState.isShowingLiftingContext = true
        } else {
            appState.selectedTab = .health
        }
    }

    private var localOverlaysForToday: [Workout] {
        var overlays = offlineCoordinator.pendingWorkoutOverlays
        for workoutId in offlineCoordinator.packagesByWorkoutId.keys
        where offlineCoordinator.latestAttempt(forWorkoutId: workoutId) == nil {
            if let workout = offlineCoordinator.workoutForDisplay(workoutId: workoutId) {
                overlays.append(workout)
            }
        }
        return overlays.filter { workout in
            workout.status == .inProgress
                || viewModel.calendar.isDate(workout.scheduledDate, inSameDayAs: viewModel.todayDate)
        }
    }

    private var displayedScheduleWorkouts: [Workout] {
        var byId = Dictionary(
            uniqueKeysWithValues: viewModel.nextScheduleWorkouts.map { ($0.id, $0) }
        )
        for overlay in localOverlaysForToday {
            byId[overlay.id] = overlay
        }
        return byId.values.sorted { lhs, rhs in
            if lhs.status != rhs.status {
                return lhs.status == .inProgress
            }
            if lhs.scheduledDate != rhs.scheduledDate {
                return lhs.scheduledDate < rhs.scheduledDate
            }
            return lhs.id < rhs.id
        }
    }

    private var displayedScheduleDateLabel: String? {
        if !localOverlaysForToday.isEmpty {
            let formatter = DateFormatter()
            formatter.calendar = viewModel.calendar
            formatter.timeZone = viewModel.calendar.timeZone
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd"
            return viewModel.scheduleDateLabel(formatter.string(from: viewModel.todayDate))
        }
        return viewModel.nextScheduleDate.map(viewModel.scheduleDateLabel)
    }

    private var mealPlanDashboardCard: some View {
        MealPlanDashboardCard(
            todayMeals: viewModel.todayMeals,
            isLoading: viewModel.isLoadingMealPlan,
            onTap: {
                if viewModel.isMealPlanningPausedToday,
                   viewModel.cachedMealPlanSnapshot?.session.isFinalized == true {
                    appState.mealPlanShowsSavedPlan = true
                }
                appState.selectedTab = .meals
            },
            onLongPress: {
                Task {
                    await viewModel.refreshMealPlan(forceRefresh: true)
                }
            },
            prepAheadMealIds: viewModel.prepAheadMealIds,
            prepAheadMeals: viewModel.prepAheadMeals,
            prepDuringVacationMealIds: viewModel.prepFallsDuringVacationMealIds,
            isShowingCachedPlan: viewModel.isShowingCachedMealPlan,
            cachedPlanIsForCurrentWeek: viewModel.cachedMealPlanIsForCurrentWeek,
            cachedPlanWeekIsVerified: viewModel.cachedMealPlanWeekIsVerified,
            cachedPlanVerifiedAt: viewModel.cachedMealPlanSnapshot?.verifiedAt,
            date: viewModel.todayDate,
            calendar: viewModel.planningCalendar,
            locale: viewModel.locale,
            isMealPlanningPaused: viewModel.isMealPlanningPausedToday,
            hasSavedPlan: viewModel.cachedMealPlanSnapshot?.session.isFinalized == true
        )
    }

    // MARK: - Navigation

    private func navigateToWorkout() {
        if let workoutId = viewModel.workout?.id {
            appState.navigateToWorkout(workoutId)
        }
    }
}

enum TodayDashboardPrimaryCard: Equatable {
    case workout
    case meals

    static func first(workout: Workout?, isLoading: Bool) -> Self {
        WorkoutDashboardCardState(workout: workout, isLoading: isLoading).isReadyWorkout
            ? .workout
            : .meals
    }
}

// MARK: - Previews

#Preview("With Data") {
    TodayDashboardView()
        .environmentObject(AppState())
        .environmentObject(HealthKitManager())
        .environmentObject(HealthKitSyncService(healthKitManager: HealthKitManager()))
        .preferredColorScheme(.light)
}

#Preview("Loading") {
    TodayDashboardView()
        .environmentObject(AppState())
        .environmentObject(HealthKitManager())
        .environmentObject(HealthKitSyncService(healthKitManager: HealthKitManager()))
        .preferredColorScheme(.light)
}

#Preview("Empty (Rest Day)") {
    TodayDashboardView()
        .environmentObject(AppState())
        .environmentObject(HealthKitManager())
        .environmentObject(HealthKitSyncService(healthKitManager: HealthKitManager()))
        .preferredColorScheme(.light)
}

/// Calendar records for today, with completion shown exactly as recorded.
private struct TodayActivitiesCard: View {
    let activities: [CalendarActivity]
    let isLoading: Bool
    let hasError: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            Text("Activities")
                .font(Theme.Font.section)
                .foregroundStyle(Theme.textPrimary)
            if isLoading && activities.isEmpty {
                ProgressView()
            } else if hasError && activities.isEmpty {
                Text("Activities unavailable")
                    .foregroundStyle(Theme.textSecondary)
            } else if activities.isEmpty {
                Text("No other activities recorded today")
                    .foregroundStyle(Theme.textSecondary)
            } else {
                ForEach(activities) { activity in
                    HStack {
                        Image(systemName: activity.type.iconName)
                        Text(activity.summary.dayName ?? activity.type.displayName)
                        Spacer()
                        if activity.completedAt != nil {
                            Label("Completed", systemImage: "checkmark.circle")
                                .font(Theme.Font.caption)
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .foregroundStyle(Theme.textPrimary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .stereoSection()
    }
}
