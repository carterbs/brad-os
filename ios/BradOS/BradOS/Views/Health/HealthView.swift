// swiftlint:disable file_length
import SwiftUI
import BradOSCore

/// Grid view of available health activities and metrics
struct HealthView: View {
    @EnvironmentObject var appState: AppState
    @StateObject private var viewModel: CalendarViewModel
    @State private var healthHistoryViewModel: HealthHistoryViewModel
    @State private var selectedWeekStart = Date()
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


    // MARK: - Daily Movement Section

    @ViewBuilder
    private var dailyMovementSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Daily Movement")

            if let message = healthHistoryViewModel.unavailableMessage {
                Text(message)
                    .font(.caption)
                    .foregroundColor(Theme.textSecondary)
                    .padding(Theme.Spacing.space4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .daymarkListGroup()
            } else if healthHistoryViewModel.isLoading && healthHistoryViewModel.dailyMovement.isEmpty {
                VStack(spacing: 0) {
                    RecentActivityRowPlaceholder()
                }
                .daymarkListGroup()
            } else {
                let recent = healthHistoryViewModel.recentMovementDays(count: 7)
                VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
                    Text("Reporting time zone: \(healthHistoryViewModel.reportingTimeZone.identifier)")
                        .font(.caption)
                        .foregroundColor(Theme.textTertiary)
                    VStack(spacing: 0) {
                        ForEach(Array(recent.enumerated()), id: \.offset) { index, entry in
                            if index > 0 {
                                rowDivider
                            }
                            movementRow(entry)
                        }
                    }
                    .daymarkListGroup()
                    NavigationLink(destination: DailyMovementHistoryView()) {
                        HStack {
                            Text("View 30-day movement")
                                .font(.subheadline)
                                .foregroundColor(Theme.interactivePrimary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(Theme.textTertiary)
                        }
                        .padding(.horizontal, Theme.Spacing.space1)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func movementRow(_ entry: (date: String, record: DailyMovementRecord?)) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.space3) {
            Image(systemName: "figure.walk")
                .font(.system(size: Theme.Typography.iconSM, weight: .medium))
                .foregroundColor(Theme.interactivePrimary)
                .frame(width: 36, height: 36)
                .background(Theme.interactivePrimary.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(movementDayLabel(entry.date))
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .foregroundColor(Theme.textPrimary)
                if let record = entry.record {
                    Text("Steps: \(record.steps.map { String($0) } ?? "—") · Walked: \(record.walkingMinutes.map { String(format: "%.1f min", $0) } ?? "—")")
                        .font(.caption)
                        .foregroundColor(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("No readable data")
                        .font(.caption)
                        .foregroundColor(Theme.textTertiary)
                }
            }
            Spacer()
            if let coverage = entry.record?.coverage, coverage != .full {
                Text(coverage == .none ? "Gap" : "Partial")
                    .font(.caption2)
                    .foregroundColor(Theme.textTertiary)
            }
        }
        .padding(Theme.Spacing.space4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(minHeight: Theme.Dimensions.listRowMinHeight)
    }

    private func movementDayLabel(_ dateString: String) -> String {
        guard let date = HealthHistoryDates.parseDay(
            dateString,
            timeZone: healthHistoryViewModel.reportingTimeZone
        ) else { return dateString }
        if Calendar.current.isDateInToday(date) { return "Today" }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    }

    // MARK: - Weekly Activity Section

    @ViewBuilder
    private var weeklyActivitySection: some View {
        let weekActivities = healthHistoryViewModel.activities(inWeekStarting: selectedWeekStart)
        let totalDuration = healthHistoryViewModel.totalDurationSeconds(inWeekStarting: selectedWeekStart)
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Weekly Activity")

            VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
                HStack(spacing: Theme.Spacing.space3) {
                    Button {
                        selectedWeekStart = HealthHistoryDates.addingDays(
                            -7,
                            to: selectedWeekStart,
                            timeZone: healthHistoryViewModel.reportingTimeZone
                        )
                    } label: {
                        Image(systemName: "chevron.left")
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(Theme.interactivePrimary)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(weekRangeLabel)
                            .font(.subheadline)
                            .fontWeight(.semibold)
                            .foregroundColor(Theme.textPrimary)
                        Text("Total recorded duration: \(formattedDuration(totalDuration))")
                            .font(.caption)
                            .foregroundColor(Theme.textSecondary)
                    }
                    Spacer()
                    Button {
                        selectedWeekStart = HealthHistoryDates.addingDays(
                            7,
                            to: selectedWeekStart,
                            timeZone: healthHistoryViewModel.reportingTimeZone
                        )
                    } label: {
                        Image(systemName: "chevron.right")
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(Theme.interactivePrimary)
                }

                if weekActivities.isEmpty {
                    Text("No recorded activities this week")
                        .font(.subheadline)
                        .foregroundColor(Theme.textSecondary)
                        .padding(Theme.Spacing.space4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(minHeight: Theme.Dimensions.listRowMinHeight)
                        .daymarkListGroup()
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(weekActivities.enumerated()), id: \.offset) { index, activity in
                            if index > 0 {
                                rowDivider
                            }
                            reconciledActivityRow(activity)
                        }
                    }
                    .daymarkListGroup()
                }
            }
        }
    }

    private var weekRangeLabel: String {
        let end = healthHistoryViewModel.weekEnd(for: selectedWeekStart)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = healthHistoryViewModel.reportingTimeZone
        formatter.dateFormat = "MMM d"
        return "\(formatter.string(from: selectedWeekStart)) – \(formatter.string(from: end))"
    }

    private func reconciledActivityRow(_ activity: ReconciledActivity) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.space3) {
            Image(systemName: activity.activityType.iconName)
                .font(.system(size: Theme.Typography.iconSM, weight: .medium))
                .foregroundColor(Theme.interactiveSecondary)
                .frame(width: 36, height: 36)
                .background(Theme.interactiveSecondary.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: Theme.Spacing.space2) {
                    Text(activity.title)
                        .font(.subheadline)
                        .fontWeight(.medium)
                        .foregroundColor(Theme.textPrimary)
                    if activity.isMatched {
                        Text("Matched")
                            .font(.caption2)
                            .foregroundColor(Theme.success)
                    }
                    if activity.isAmbiguous {
                        Text("Possible duplicate")
                            .font(.caption2)
                            .foregroundColor(Theme.warning)
                    }
                }
                Text(activityDetail(activity))
                    .font(.caption)
                    .foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(activity.sourceLabel)
                    .font(.caption2)
                    .foregroundColor(Theme.textTertiary)
            }
            Spacer()
            Text(activity.date.formatted(.dateTime.weekday(.abbreviated)))
                .font(.caption)
                .foregroundColor(Theme.textTertiary)
        }
        .padding(Theme.Spacing.space4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(minHeight: Theme.Dimensions.listRowMinHeight)
    }

    private func activityDetail(_ activity: ReconciledActivity) -> String {
        var parts: [String] = []
        if let duration = activity.durationSeconds, duration > 0 {
            parts.append(formattedDuration(duration))
        }
        if let distance = activity.distanceMeters, distance > 0 {
            parts.append(String(format: "%.1f km", distance / 1000))
        }
        if activity.environment != .unknown {
            parts.append(activity.environment.rawValue.capitalized)
        }
        return parts.joined(separator: " · ")
    }

    private func formattedDuration(_ seconds: Double) -> String {
        let totalMinutes = Int((seconds / 60).rounded())
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        return "\(minutes)m"
    }

    // MARK: - Health Metrics Section

    @ViewBuilder
    private var healthMetricsSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Health Metrics")

            VStack(spacing: 0) {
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

    private var rowDivider: some View {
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
