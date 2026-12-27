import SwiftUI
import BradOSCore

/// Main dashboard showing today's scheduled activities
struct TodayDashboardView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var healthKitManager: HealthKitService
    @StateObject private var viewModel = ViewModelFactory.makeDashboardViewModel()

    /// Track last dashboard load to avoid redundant reloads on foreground
    @State private var lastLoadTime: Date?
    private let foregroundReloadInterval: TimeInterval = 300 // 5 min

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                daymarkHeader

                ScrollView {
                    VStack(spacing: 0) {
                        primaryDashboardCards

                        ReadinessCard()

                        TodayActivitiesCard(
                            activities: viewModel.todayActivities.filter { $0.type != .workout },
                            isLoading: viewModel.isLoadingActivities,
                            hasError: viewModel.activitiesError != nil
                        )
                    }
                }
            }
            .background(AuroraBackground().ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .refreshable {
                // Pull-to-refresh always forces a reload
                await viewModel.loadDashboard()
                await healthKitManager.refresh()
                lastLoadTime = Date()
            }
            .task {
                await viewModel.loadDashboard()
                lastLoadTime = Date()
                // Keep refreshing HealthKit for users who have already completed setup.
                if healthKitManager.isHealthDataAvailable
                    && healthKitManager.hasCompletedAuthorizationRequest {
                    await healthKitManager.refresh()
                }
            }
            .onChange(of: healthKitManager.setupStatus) { _, newStatus in
                guard newStatus == .requestCompleted else { return }
                Task {
                    await healthKitManager.refresh()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: MealPlanCacheService.scopeDidChangeNotification)) { _ in
                viewModel.resetMealPlanForScopeChange()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                Task {
                    // Skip reload if we loaded recently (API cache handles staleness)
                    if let lastLoad = lastLoadTime,
                       Date().timeIntervalSince(lastLoad) < foregroundReloadInterval {
                        return
                    }
                    await viewModel.loadDashboard()
                    lastLoadTime = Date()
                }
            }
        }
    }

    private var daymarkHeader: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
            Text("Today")
                .font(.system(size: 34, weight: .bold))
            Text(
                MealPlanDateContext(
                    instant: viewModel.todayDate,
                    calendar: viewModel.calendar,
                    locale: viewModel.locale
                ).formattedDate(template: "EEEE MMMM d")
            )
                .font(.subheadline.weight(.semibold))
                .textCase(.uppercase)
                .tracking(0.8)
                .opacity(0.88)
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
        if TodayDashboardPrimaryCard.first(
            workout: viewModel.workout,
            isLoading: viewModel.isLoadingWorkout
        ) == .workout {
            workoutDashboardCard
            mealPlanDashboardCard
        } else {
            mealPlanDashboardCard
            workoutDashboardCard
        }
    }

    private var workoutDashboardCard: some View {
        WorkoutDashboardCard(
            workout: viewModel.workout,
            isLoading: viewModel.isLoadingWorkout
        ) {
            navigateToWorkout()
        }
    }

    private var mealPlanDashboardCard: some View {
        MealPlanDashboardCard(
            todayMeals: viewModel.todayMeals,
            isLoading: viewModel.isLoadingMealPlan,
            onTap: {
                appState.selectedTab = .meals
            },
            onLongPress: {
                Task {
                    await viewModel.refreshMealPlan(forceRefresh: true)
                }
            },
            prepAheadMealIds: viewModel.prepAheadMealIds,
            prepAheadMeals: viewModel.prepAheadMeals,
            isShowingCachedPlan: viewModel.isShowingCachedMealPlan,
            cachedPlanIsForCurrentWeek: viewModel.cachedMealPlanIsForCurrentWeek,
            cachedPlanVerifiedAt: viewModel.cachedMealPlanSnapshot?.verifiedAt,
            date: viewModel.todayDate,
            calendar: viewModel.calendar,
            locale: viewModel.locale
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
                .font(.title3)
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
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .foregroundStyle(Theme.textPrimary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .daymarkSection()
    }
}
