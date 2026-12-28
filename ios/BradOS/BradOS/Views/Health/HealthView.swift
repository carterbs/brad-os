import SwiftUI
import BradOSCore

/// Grid view of available health activities and metrics
struct HealthView: View {
    @EnvironmentObject var appState: AppState
    @StateObject private var viewModel: CalendarViewModel
    @State var healthHistoryViewModel: HealthHistoryViewModel
    @State var selectedWeekStart = Date()
    @State private var isShowingHistory = false

    init(apiClient: APIClientProtocol? = nil) {
        let client = apiClient ?? DefaultAPIClient.instance
        let historyClient = (client as? any HealthHistoryAPIProviding) ?? MockAPIClient()
        _viewModel = StateObject(wrappedValue: CalendarViewModel(apiClient: client))
        _healthHistoryViewModel = State(initialValue: HealthHistoryViewModel(apiClient: historyClient))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Theme.Spacing.space6) {
                    activitySection

                    // Recent Activity Section
                    recentActivitySection

                    // Apple Health movement and weekly activity
                    dailyMovementSection

                    weeklyActivitySection

                    // Health Metrics Section
                    healthMetricsSection
                }
                .padding(Theme.Spacing.space5)
            }
            .background(AuroraBackground().ignoresSafeArea())
            .navigationTitle("Health")
            .navigationBarTitleDisplayMode(.large)
            .toolbarBackground(.hidden, for: .navigationBar)
            .navigationDestination(isPresented: $isShowingHistory) {
                HistoryView()
            }
            .task {
                await viewModel.fetchMonth()
                await healthHistoryViewModel.load()
                selectedWeekStart = healthHistoryViewModel.weekStart(for: Date())
            }
        }
    }

    // MARK: - Recent Activity Section

    private var activitySection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Activities")

            VStack(spacing: 0) {
                ActivityCard(activityType: .workout) {
                    appState.isShowingLiftingContext = true
                }

                rowDivider

                ActivityCard(activityType: .stretch) {
                    appState.isShowingStretch = true
                }

                rowDivider

                ActivityCard(activityType: .meditation) {
                    appState.isShowingMeditation = true
                }
            }
            .daymarkListGroup()
        }
    }

    @ViewBuilder
    private var recentActivitySection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(
                title: "Recent Activity",
                actionTitle: "See All",
                action: { isShowingHistory = true }
            )

            if viewModel.isLoading {
                // Show loading placeholders
                VStack(spacing: 0) {
                    ForEach(0..<3, id: \.self) { index in
                        if index > 0 {
                            rowDivider
                        }
                        RecentActivityRowPlaceholder()
                    }
                }
                .daymarkListGroup()
            } else {
                let activities = viewModel.recentActivities(limit: 3)
                if activities.isEmpty {
                    Text("No recent activities")
                        .font(.subheadline)
                        .foregroundColor(Theme.textSecondary)
                        .padding(Theme.Spacing.space4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(minHeight: Theme.Dimensions.listRowMinHeight)
                        .daymarkListGroup()
                } else {
                    VStack(spacing: 0) {
                        ForEach(activities.indices, id: \.self) { index in
                            if index > 0 {
                                rowDivider
                            }
                            RecentActivityRow(activity: activities[index])
                        }
                    }
                    .daymarkListGroup()
                }
            }
        }
    }

    // MARK: - Health Metrics Section

    @ViewBuilder
    private var healthMetricsSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Health Metrics")

            VStack(spacing: 0) {
                NavigationLink(destination: TrainingConsistencyView()) {
                    HealthMetricHistoryRow(
                        title: "Training consistency",
                        subtitle: "Streak, adherence and activity calendar",
                        iconName: "calendar.badge.checkmark",
                        iconColor: Theme.interactivePrimary
                    )
                }
                .contentShape(Rectangle())
                .buttonStyle(.plain)
                .accessibilityIdentifier("health.trainingConsistency")

                rowDivider

                NavigationLink(destination: HealthMetricHistoryView(.hrv)) {
                    HealthMetricHistoryRow(
                        title: "HRV History",
                        subtitle: "Heart rate variability trends",
                        iconName: "waveform.path.ecg",
                        iconColor: Theme.interactivePrimary
                    )
                }
                .contentShape(Rectangle())
                .buttonStyle(.plain)

                rowDivider

                NavigationLink(destination: HealthMetricHistoryView(.rhr)) {
                    HealthMetricHistoryRow(
                        title: "RHR History",
                        subtitle: "Resting heart rate trends",
                        iconName: "heart.fill",
                        iconColor: Theme.destructive
                    )
                }
                .contentShape(Rectangle())
                .buttonStyle(.plain)

                rowDivider

                NavigationLink(destination: SleepHistoryView()) {
                    HealthMetricHistoryRow(
                        title: "Sleep History",
                        subtitle: "Sleep duration and stage trends",
                        iconName: "bed.double.fill",
                        iconColor: Theme.interactiveSecondary
                    )
                }
                .contentShape(Rectangle())
                .buttonStyle(.plain)

                rowDivider

                NavigationLink(destination: HealthMetricHistoryView(.bodyFat)) {
                    HealthMetricHistoryRow(
                        title: "Body Fat",
                        subtitle: "Dated scale readings",
                        iconName: "percent",
                        iconColor: ThemeColors.lifting
                    )
                }
                .contentShape(Rectangle())
                .buttonStyle(.plain)

                rowDivider

                NavigationLink(destination: HealthMetricHistoryView(.leanMass)) {
                    HealthMetricHistoryRow(
                        title: "Lean Mass",
                        subtitle: "Measured or derived from paired weigh-ins",
                        iconName: "figure.stand",
                        iconColor: ThemeColors.stretch
                    )
                }
                .contentShape(Rectangle())
                .buttonStyle(.plain)

                rowDivider

                NavigationLink(destination: HealthMetricHistoryView(.vo2Max)) {
                    HealthMetricHistoryRow(
                        title: "Cardio Fitness",
                        subtitle: "Apple cardio fitness trend",
                        iconName: "lungs.fill",
                        iconColor: ThemeColors.cycling
                    )
                }
                .contentShape(Rectangle())
                .buttonStyle(.plain)

                rowDivider

                NavigationLink(destination: HealthMetricHistoryView(.hrRecovery)) {
                    HealthMetricHistoryRow(
                        title: "Heart-Rate Recovery",
                        subtitle: "One-minute recovery after workouts",
                        iconName: "heart.circle.fill",
                        iconColor: Theme.destructive
                    )
                }
                .contentShape(Rectangle())
                .buttonStyle(.plain)

                rowDivider

                NavigationLink(destination: HealthMetricHistoryView(.respiratoryRate)) {
                    HealthMetricHistoryRow(
                        title: "Overnight Respiratory Rate",
                        subtitle: "Median breaths per minute",
                        iconName: "wind",
                        iconColor: ThemeColors.meditation
                    )
                }
                .contentShape(Rectangle())
                .buttonStyle(.plain)

                rowDivider

                NavigationLink(destination: HealthMetricHistoryView(.wristTemperature)) {
                    HealthMetricHistoryRow(
                        title: "Wrist Temperature",
                        subtitle: "Overnight absolute value and BradOS deviation",
                        iconName: "thermometer.medium",
                        iconColor: ThemeColors.mealPlan
                    )
                }
                .contentShape(Rectangle())
                .buttonStyle(.plain)
            }
            .daymarkListGroup()
        }
    }

    var rowDivider: some View {
        Divider()
            .overlay(Theme.divider)
            .padding(.leading, Theme.Spacing.space4 + 36 + Theme.Spacing.space3)
    }
}

/// Placeholder row for loading state
struct RecentActivityRowPlaceholder: View {
    var body: some View {
        HStack(spacing: Theme.Spacing.space4) {
            RoundedRectangle(cornerRadius: Theme.CornerRadius.sm)
                .fill(Theme.Background.surface)
                .frame(width: 36, height: 36)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                RoundedRectangle(cornerRadius: Theme.CornerRadius.sm)
                    .fill(Theme.Background.surface)
                    .frame(width: 100, height: 14)

                RoundedRectangle(cornerRadius: Theme.CornerRadius.sm)
                    .fill(Theme.Background.surface)
                    .frame(width: 60, height: 12)
            }

            Spacer()

            RoundedRectangle(cornerRadius: Theme.CornerRadius.sm)
                .fill(Theme.Background.surface)
                .frame(width: 50, height: 12)
                .accessibilityHidden(true)
        }
        .padding(Theme.Spacing.space4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(minHeight: Theme.Dimensions.listRowMinHeight)
        .accessibilityHidden(true)
    }
}

/// Row displaying a recent activity
struct RecentActivityRow: View {
    let activity: CalendarActivity
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.space3) {
            // Activity type icon
            Image(systemName: activity.type.iconName)
                .font(.system(size: Theme.Typography.iconSM, weight: .medium))
                .foregroundColor(activity.type.color)
                .frame(width: 36, height: 36)
                .background(activity.type.color.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))
                .accessibilityHidden(true)

            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                    activityDetails
                    dateLabel
                }
                .layoutPriority(1)
            } else {
                activityDetails
                    .layoutPriority(1)

                Spacer(minLength: Theme.Spacing.space2)

                dateLabel
            }
        }
        .padding(Theme.Spacing.space4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(minHeight: Theme.Dimensions.listRowMinHeight)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var activityDetails: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
            Text(activityTitle)
                .font(.headline)
                .fontWeight(.medium)
                .foregroundColor(Theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)

            if !activitySubtitle.isEmpty {
                Text(activitySubtitle)
                    .font(.subheadline)
                    .foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var dateLabel: some View {
        Text(formattedDate)
            .font(.subheadline)
            .foregroundColor(Theme.textSecondary)
            .multilineTextAlignment(dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel("Date: \(formattedDate)")
    }

    private var activityTitle: String {
        switch activity.type {
        case .workout:
            return activity.summary.dayName ?? "Workout"
        case .stretch:
            return "Stretch Session"
        case .meditation:
            if let meditationType = activity.summary.meditationType {
                return DayActivityCard.formatMeditationType(meditationType)
            }
            return "Meditation"
        case .cycling:
            if let cyclingType = activity.summary.cyclingType {
                return formatCyclingActivityTitle(cyclingType)
            }
            return "Cycling"
        }
    }

    private var activitySubtitle: String {
        switch activity.type {
        case .workout:
            if let sets = activity.summary.setsCompleted, let total = activity.summary.totalSets {
                return "\(sets)/\(total) sets completed"
            }
            return ""
        case .stretch:
            if let completed = activity.summary.regionsCompleted, completed > 0 {
                return "\(completed) \(completed == 1 ? "region" : "regions")"
            }
            return ""
        case .meditation:
            if let duration = activity.summary.durationSeconds, duration > 0 {
                if duration < 60 {
                    return "< 1 minute"
                } else {
                    let minutes = duration / 60
                    return "\(minutes) \(minutes == 1 ? "minute" : "minutes")"
                }
            }
            return ""
        case .cycling:
            let durationMinutes = activity.summary.durationMinutes ?? 0
            let durationText = durationMinutes > 0 ? DayActivityCard.formatActivityMinutes(durationMinutes) : nil
            if let tss = activity.summary.tss {
                if let durationText {
                    return "\(durationText), \(tss) TSS"
                }
                return "\(tss) TSS"
            }
            return durationText ?? ""
        }
    }

    private var formattedDate: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(activity.date) {
            return "Today"
        } else if calendar.isDateInYesterday(activity.date) {
            return "Yesterday"
        } else {
            let formatter = DateFormatter()
            formatter.dateFormat = "MMM d"
            return formatter.string(from: activity.date)
        }
    }

    private func formatCyclingActivityTitle(_ cyclingType: String) -> String {
        if cyclingType.isEmpty {
            return "Cycling"
        }
        let title = cyclingType
            .replacingOccurrences(of: "-", with: " ")
            .capitalized
        return "Cycling (\(title))"
    }
}

private struct HealthMetricHistoryRow: View {
    let title: String
    let subtitle: String
    let iconName: String
    let iconColor: Color

    var body: some View {
        HStack(spacing: Theme.Spacing.space3) {
            Image(systemName: iconName)
                .font(.system(size: Theme.Typography.iconSM, weight: .medium))
                .foregroundColor(iconColor)
                .frame(width: 36, height: 36)
                .background(iconColor.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                Text(title)
                    .font(.headline)
                    .foregroundColor(Theme.textPrimary)

                Text(subtitle)
                    .font(.subheadline)
                    .foregroundColor(Theme.textSecondary)
            }
            .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: Theme.Spacing.space2)

            Image(systemName: "chevron.right")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Theme.textTertiary)
                .accessibilityHidden(true)
        }
        .padding(Theme.Spacing.space4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(minHeight: Theme.Dimensions.listRowMinHeight)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

#Preview("Health") {
    HealthView(apiClient: MockAPIClient())
        .environmentObject(AppState())
        .background(AuroraBackground().ignoresSafeArea())
        .preferredColorScheme(.light)
}

#Preview("Health - Loading") {
    HealthView(apiClient: MockAPIClient.withDelay(10.0))
        .environmentObject(AppState())
        .background(AuroraBackground().ignoresSafeArea())
        .preferredColorScheme(.light)
}

#Preview("Health - Empty") {
    HealthView(apiClient: MockAPIClient.empty)
        .environmentObject(AppState())
        .background(AuroraBackground().ignoresSafeArea())
        .preferredColorScheme(.light)
}
