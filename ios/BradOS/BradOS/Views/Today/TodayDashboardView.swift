import SwiftUI
import BradOSCore

/// Main dashboard showing today's scheduled activities
struct TodayDashboardView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var healthKitManager: HealthKitService
    @EnvironmentObject var offlineCoordinator: OfflineWorkoutService
    @StateObject private var presentation = TodayDashboardPresentation(model: ViewModelFactory.makeDashboardViewModel())
    @Environment(\.isTabActive) private var isTabActive
    private var viewModel: DashboardViewModel { presentation.model }

    @StateObject private var training = TrainingViewModel()
    @State private var showingVacationSettings = false
    @State private var recoveryLoadStatus = HealthDataLoadStatus.idle
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.launchUXRecorder) private var launchUXRecorder
    @AppStorage("vacationEndedAcknowledgedWindowId") private var acknowledgedVacationEndWindowId = ""

    // Foreground verification can change the saved-policy warning without changing
    // the policy revision. Observe the shared store directly for all banner state.
    private var vacation: VacationViewModel { appState.vacationViewModel }

    private var planningKey: TodayPlanningKey {
        TodayPlanningKey(date: vacation.planningDate, revision: vacation.snapshot?.revision)
    }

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
        .task(id: isTabActive) {
            guard isTabActive else { return }
            await loadToday()
        }
        .onChange(of: todayUXState, initial: true) { _, state in
            guard let state else { return }
            launchUXRecorder?.updateToday(content: state.content, outcome: state.outcome)
        }
        .onDisappear {
            launchUXRecorder?.abandonToday()
        }
    }

    private func lifecycleModifiers<Content: View>(_ content: Content) -> some View {
        content
            .onChange(of: appState.isShowingLiftingContext) { _, showing in
                guard !showing, isTabActive else { return }
                presentation.invalidate()
                Task { await loadToday() }
            }
            .onChange(of: planningKey) { _, _ in
                guard isTabActive else { return }
                Task { await loadToday() }
            }
            .onChange(of: healthKitManager.setupStatus) { _, newStatus in
                guard newStatus == .requestCompleted else { return }
                Task { await healthKitManager.refresh() }
            }
            .onReceive(NotificationCenter.default.publisher(for: MealPlanCacheService.scopeDidChangeNotification)) { _ in
                viewModel.resetMealPlanForScopeChange()
                if isTabActive { Task { await loadToday() } }
            }
            .onReceive(NotificationCenter.default.publisher(for: VacationCacheService.scopeDidChangeNotification)) { _ in
                presentation.invalidate()
                viewModel.resetForScopeChange()
                if isTabActive { Task { await loadToday() } }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                if isTabActive { Task { await loadToday() } }
            }
            .navigationDestination(isPresented: $showingVacationSettings) {
                VacationSettingsView(viewModel: appState.vacationViewModel)
            }
    }

    private func loadToday(forceRefreshIntervals: Bool = false) async {
        await presentation.load(
            vacation: appState.vacationViewModel,
            forceRefreshIntervals: forceRefreshIntervals
        ) {
            async let trainingRefresh: Void = training.refreshSummary()
            await offlineCoordinator.prefetchUpcomingWorkouts()
            await trainingRefresh
            if healthKitManager.isHealthDataAvailable && healthKitManager.hasCompletedAuthorizationRequest {
                await healthKitManager.refresh()
            }
        }
    }

    private var todayUXState: TodayUXState? {
        guard isTabActive, scenePhase == .active, let launchUXRecorder, launchUXRecorder.isMeasuringToday else { return nil }
        var content: Set<TodayUXContent> = []
        if recoveryLoadStatus == .loaded { content.insert(.recovery) }
        if !workoutsWithOverlays(localOverlaysForToday).isEmpty { content.insert(.workout) }
        if presentation.schedule?.rides.isEmpty == false { content.insert(.plannedRide) }
        if presentation.schedule?.activities.isEmpty == false { content.insert(.completedActivity) }
        if training.summary != nil { content.insert(.training) }
        if hasVisibleMealData { content.insert(.meals) }
        if hasVisibleVacationBanner { content.insert(.vacation) }
        return TodayUXState(content: content, outcome: todayUXOutcome)
    }

    private var hasVisibleVacationBanner: Bool {
        let state = vacation.state
        if state.activeWindow != nil || state.upcomingWindow != nil { return true }
        return state.phase == .returned && state.returnedWindow.map { $0.id != acknowledgedVacationEndWindowId } == true
    }

    private var hasVisibleMealData: Bool {
        guard let meals = presentation.meals, !meals.isMealPlanningPaused else { return false }
        return !MealPlanFeatureFlags.current.visibleEntries(in: meals.todayMeals).isEmpty || !meals.prepAheadMeals.isEmpty
    }

    private var todayUXOutcome: TelemetryOutcome? {
        guard presentation.lastLoadTime != nil, !viewModel.isLoading, !viewModel.isLoadingMealPlan,
              !training.loading, recoveryLoadStatus != .idle, recoveryLoadStatus != .loading else { return nil }

        let failed = recoveryLoadStatus == .failed || training.failed || viewModel.mealPlanLoadFailed
            || viewModel.activitiesError != nil || viewModel.workoutError != nil || viewModel.scheduleError != nil
            || viewModel.intervalsPlanError != nil || (vacation.showsStaleWarning && vacation.error != nil)
        if failed { return .error }
        if viewModel.intervalsPlan?.status != .connected || viewModel.intervalsPlan?.isStale == true {
            return .unavailable
        }
        return .success
    }

    private var todayHeader: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
            Text("Today")
                .font(Theme.Font.screenTitle)
                #if DEBUG && targetEnvironment(simulator)
                .modifier(LaunchUXDiagnosticView())
                #endif
            Text(VacationDateText.format(
                vacation.planningDate,
                template: "EEEE MMMM d",
                locale: viewModel.locale
            ) ?? vacation.planningDate)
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
        VStack(spacing: 0) {
            vacationBanner
            ForEach(TodayDashboardCardKind.allCases, id: \.self) { kind in
                dashboardCard(kind)
            }
        }
    }

    @ViewBuilder
    private func dashboardCard(_ kind: TodayDashboardCardKind) -> some View {
        switch kind {
        case .recovery:
            ReadinessCard { recoveryLoadStatus = $0 }
        case .workouts:
            workoutsCard
        case .trainingStreak:
            TrainingStreakRow(summary: training.summary, failed: training.failed)
        case .meals:
            mealPlanDashboardCard
        }
    }

    @ViewBuilder
    private var vacationBanner: some View {
        if let window = vacation.state.activeWindow ?? vacation.state.upcomingWindow {
            activeOrUpcomingBanner(window)
                .padding(.horizontal, Theme.Spacing.space5)
                .padding(.top, Theme.Spacing.space4)
        } else if vacation.state.phase == .returned,
                  let returned = vacation.state.returnedWindow,
                  acknowledgedVacationEndWindowId != returned.id {
            endedBanner(returned)
                .padding(.horizontal, Theme.Spacing.space5)
                .padding(.top, Theme.Spacing.space4)
        }
    }

    private func activeOrUpcomingBanner(_ window: VacationWindow) -> some View {
        let zone = vacation.planningTimeZone.identifier
        let range = window.dateRange(planningTimeZone: zone)
        let isStale = vacation.showsStaleWarning
        let status = isStale ? VacationCopy.staleStatus(
            verifiedAt: vacation.lastVerifiedAt ?? Date(),
            locale: viewModel.locale
        ) : nil
        return VacationBannerView(
            title: VacationCopy.bannerTitle(for: vacation.state.phase.rawValue) ?? "Vacation mode",
            dateRange: window.formattedRange(planningTimeZone: zone, locale: viewModel.locale),
            progress: vacation.state.isActive
                ? range?.dayProgress(planningDate: vacation.planningDate)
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
                planningTimeZone: vacation.planningTimeZone.identifier,
                locale: viewModel.locale
            ),
            detail: "Normal plans have resumed.",
            onEdit: { acknowledgedVacationEndWindowId = window.id },
            editLabel: "Dismiss",
            editAccessibilityLabel: "Dismiss vacation ended notice",
            accessibilityIdentifier: "today.vacationEndedBanner"
        )
    }

    private var workoutsCard: some View {
        let schedule = presentation.schedule
        let overlays = localOverlaysForToday
        return TodayNextActivitiesCard(
            dateLabel: overlays.isEmpty ? schedule?.dateLabel : "Today",
            workouts: workoutsWithOverlays(overlays),
            rides: schedule?.rides ?? [],
            isLoading: schedule == nil,
            isRestToday: overlays.isEmpty && schedule?.isRestToday == true,
            calendarStatus: schedule?.calendarStatus,
            isCalendarStale: schedule?.isCalendarStale ?? false,
            lastSuccessfulAt: schedule?.lastSuccessfulAt,
            statusMessage: overlays.isEmpty ? schedule?.statusMessage : nil,
            onWorkoutTap: { appState.navigateToWorkout($0) },
            pausedWorkoutCount: schedule?.pausedWorkoutCount ?? 0,
            pausedRideCount: schedule?.pausedRideCount ?? 0,
            onViewPausedPlans: viewPausedPlans,
            vacationEmptyMessage: schedule?.vacationEmptyMessage,
            activities: schedule?.activities ?? [],
            isLoadingActivities: schedule == nil,
            hasActivitiesError: schedule?.activitiesFailed ?? false,
            savedWorkouts: overlays.isEmpty ? schedule?.savedWorkouts ?? [] : []
        )
    }

    private func viewPausedPlans() {
        if let schedule = presentation.schedule, schedule.pausedWorkoutCount > 0 {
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

    private func workoutsWithOverlays(_ overlays: [Workout]) -> [Workout] {
        var byId = Dictionary(
            uniqueKeysWithValues: (presentation.schedule?.workouts ?? []).map { ($0.id, $0) }
        )
        for overlay in overlays {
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

    private var mealPlanDashboardCard: some View {
        let meals = presentation.meals
        return MealPlanDashboardCard(
            todayMeals: meals?.todayMeals ?? [],
            isLoading: meals == nil,
            onTap: {
                if meals?.isMealPlanningPaused == true, meals?.hasSavedPlan == true {
                    appState.mealPlanShowsSavedPlan = true
                }
                appState.selectedTab = .meals
            },
            onLongPress: {
                Task { await viewModel.refreshMealPlan(forceRefresh: true) }
            },
            prepAheadMealIds: meals?.prepAheadMealIds ?? [],
            prepAheadMeals: meals?.prepAheadMeals ?? [],
            prepDuringVacationMealIds: meals?.prepDuringVacationMealIds ?? [],
            isShowingCachedPlan: meals?.isShowingCachedPlan ?? false,
            cachedPlanIsForCurrentWeek: meals?.cachedPlanIsForCurrentWeek ?? false,
            cachedPlanWeekIsVerified: meals?.cachedPlanWeekIsVerified ?? false,
            isOffline: meals?.isOffline ?? false,
            cachedPlanVerifiedAt: meals?.cachedPlanVerifiedAt,
            date: meals?.date ?? viewModel.todayDate,
            calendar: meals?.calendar ?? viewModel.planningCalendar,
            locale: meals?.locale ?? viewModel.locale,
            isMealPlanningPaused: meals?.isMealPlanningPaused ?? false,
            hasSavedPlan: meals?.hasSavedPlan ?? false,
            failed: meals?.failed ?? false
        )
    }
}

private struct TodayUXState: Equatable {
    let content: Set<TodayUXContent>
    let outcome: TelemetryOutcome?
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

enum TodayDashboardCardKind: CaseIterable, Hashable {
    case recovery
    case workouts
    case trainingStreak
    case meals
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
