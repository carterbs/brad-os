import SwiftUI
import BradOSCore

struct HealthTrainingCategoryView: View {
    let data: HealthTrainingData
    let onRetry: () -> Void
    let onOpenCalendar: () -> Void
    let onOpenHistory: () -> Void
    let onOpenSource: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var previewDays: [HealthTrainingStripDayPresentation] {
        HealthTrainingPresentation.previewDays(from: data)
    }

    private var recentActivities: [HealthRecentActivity] {
        (data.confirmedActivities + data.uncertainActivities)
            .sorted { lhs, rhs in
                if lhs.date != rhs.date { return lhs.date > rhs.date }
                return lhs.id < rhs.id
            }
    }

    private var hasContent: Bool {
        data.summary != nil
            || !data.entries.isEmpty
            || !data.confirmedActivities.isEmpty
            || !data.uncertainActivities.isEmpty
    }

    var body: some View {
        VStack(spacing: Theme.Spacing.space6) {
            if data.state == .loading && !hasContent {
                LoadingView(message: "Loading training…")
                    .frame(minHeight: 240)
            } else if showsFailure {
                failureState
            } else if data.state == .notEnrolled && !hasContent {
                notEnrolledState
            } else if data.state == .unavailable && !hasContent {
                unavailableState
            } else if data.state == .empty && !hasContent {
                EmptyStateView(
                    iconName: "calendar",
                    title: "No training data",
                    message: "No scheduled or recorded training is available for this range.",
                    buttonTitle: "Try Again",
                    buttonAction: onRetry
                )
            } else {
                summarySection
                stripSection
                activitySection
                recentSection
                HealthCategoryNotesView(notes: HealthTrainingPresentation.displayNotes(for: data))
            }
        }
    }

    private var showsFailure: Bool {
        guard case .failed = data.state else { return false }
        return !hasContent
    }

    private var failureState: some View {
        let message: String
        if case .failed(let reason) = data.state {
            message = reason
        } else {
            message = "Training data could not be loaded."
        }
        return ErrorStateView(message: message, retryAction: onRetry)
    }

    private var notEnrolledState: some View {
        VStack(spacing: Theme.Spacing.space4) {
            EmptyStateView(
                iconName: "heart.text.square",
                title: "Health history is not enabled",
                message: "Apple Health history is not enrolled for this server. Training consistency remains available in the full calendar.",
                buttonTitle: "Open Health Sync",
                buttonAction: onOpenSource
            )
            Button("Open training calendar", action: onOpenCalendar)
                .buttonStyle(SecondaryButtonStyle())
        }
    }

    private var unavailableState: some View {
        VStack(spacing: Theme.Spacing.space4) {
            EmptyStateView(
                iconName: "calendar.badge.exclamationmark",
                title: "Training data unavailable",
                message: "Training data could not be loaded right now. Check Health Sync or try again.",
                buttonTitle: "Try Again",
                buttonAction: onRetry
            )
            Button("Open Health Sync", action: onOpenSource)
                .buttonStyle(SecondaryButtonStyle())
        }
    }
}

private extension HealthTrainingCategoryView {
    var summarySection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            SectionHeader(title: "Consistency")
            if let summary = data.summary {
                summaryCard(summary)
            } else {
                summaryUnavailableCard
            }
            calendarButton
        }
    }

    func summaryCard(_ summary: HealthTrainingSummaryData) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Spacing.space4))
            : AnyLayout(HStackLayout(alignment: .top, spacing: Theme.Spacing.space4))
        return layout {
            streakBlock(summary)
                .frame(maxWidth: .infinity, alignment: .leading)
            adherenceBlock(summary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(Theme.Spacing.space4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Background.surface)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                .stroke(Theme.divider, lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary(summary))
    }

    func streakBlock(_ summary: HealthTrainingSummaryData) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
            Text("CURRENT STREAK")
                .font(Theme.Font.badge)
                .tracking(1)
                .foregroundColor(Theme.textSecondary)
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.space1) {
                Text("\(summary.currentStreak)")
                    .font(Theme.Font.screenTitle)
                    .monospacedDigit()
                    .foregroundColor(Theme.textPrimary)
                Text(summary.currentStreak == 1 ? "session" : "sessions")
                    .font(Theme.Font.subheadline)
                    .foregroundColor(Theme.textSecondary)
            }
            if summary.todayCredit > 0 {
                HealthTag(title: "+\(summary.todayCredit) today", tone: .neutral)
            }
            if summary.pendingCount > 0 {
                HealthTag(title: "\(summary.pendingCount) pending · no credit", tone: .warning)
            }
            if summary.isDelayed {
                HealthTag(title: "Sync delayed", tone: .warning)
            }
        }
    }

    func adherenceBlock(_ summary: HealthTrainingSummaryData) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
            Text("PERIOD ADHERENCE")
                .font(Theme.Font.badge)
                .tracking(1)
                .foregroundColor(Theme.textSecondary)
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.space2) {
                Text(HealthTrainingPresentation.adherenceSummary(summary, calendarState: data.calendarState))
                    .font(Theme.Font.headline)
                    .foregroundColor(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if let percent = HealthTrainingPresentation.adherencePercent(summary) {
                    Text(percent)
                        .font(Theme.Font.timerCompact)
                        .monospacedDigit()
                        .foregroundColor(Theme.textPrimary)
                }
            }
            Text(data.window.displayLabel())
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)
            Text("Only resolved scheduled lift and ride sessions count toward period adherence.")
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    var summaryUnavailableCard: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            Text("Training summary unavailable")
                .font(Theme.Font.headline)
                .foregroundColor(Theme.textPrimary)
            Text("The authoritative streak could not be loaded. Recorded activity below may still be available.")
                .font(Theme.Font.subheadline)
                .foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Theme.Spacing.space4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Background.surface)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                .stroke(Theme.divider, lineWidth: 1)
        )
    }

    var calendarButton: some View {
        Button(action: onOpenCalendar) {
            HStack(spacing: Theme.Spacing.space2) {
                Image(systemName: "calendar")
                    .accessibilityHidden(true)
                Text("Open training calendar")
                Spacer(minLength: Theme.Spacing.space2)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .font(Theme.Font.headline)
            .foregroundColor(Theme.interactivePrimary)
            .padding(.horizontal, Theme.Spacing.space4)
            .frame(minHeight: Theme.Dimensions.tapMin)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("health.training.calendar")
    }

    func accessibilitySummary(_ summary: HealthTrainingSummaryData) -> String {
        var parts = [
            "Current streak \(summary.currentStreak) \(summary.currentStreak == 1 ? "session" : "sessions")",
            "Period adherence \(HealthTrainingPresentation.adherenceSummary(summary, calendarState: data.calendarState))"
        ]
        if let percent = HealthTrainingPresentation.adherencePercent(summary) {
            parts.append(percent)
        }
        if summary.pendingCount > 0 {
            parts.append("\(summary.pendingCount) pending, not counted toward completion")
        }
        if summary.isDelayed {
            parts.append("sync delayed")
        }
        return parts.joined(separator: ". ")
    }
}

private extension HealthTrainingCategoryView {
    var stripSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            SectionHeader(title: "Recent training", actionTitle: "Full calendar", action: onOpenCalendar)
            Text(stripContextLabel)
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)
            HealthTrainingLegend()
            HealthTrainingStripView(days: previewDays)
            Text("Pending sessions do not earn completion credit. Rest days and recovery activity do not break a scheduled-session streak.")
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    var stripContextLabel: String {
        let range = HealthTrainingPresentation.previewRangeLabel(
            previewDays,
            timeZone: data.window.timeZone
        )
        return range.isEmpty ? "Last 7 days" : "Last 7 days · \(range)"
    }

    var activitySection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            SectionHeader(title: "Recorded activity")
            Text("Selected period · \(data.window.displayLabel()) · \(HealthOverviewPresentation.coverageLabel(data.coverage))")
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            activityTotal
            if !data.breakdown.isEmpty {
                activityBreakdown
            }
            if let missing = missingDurationSummary {
                Text(missing)
                    .font(Theme.Font.caption)
                    .foregroundColor(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var missingDurationSummary: String? {
        guard data.totalRecordedSeconds > 0 else { return nil }
        let count = data.confirmedActivities.filter { ($0.durationSeconds ?? 0) <= 0 }.count
        guard count > 0 else { return nil }
        return "\(count) confirmed \(count == 1 ? "activity has" : "activities have") no recorded duration."
    }

    @ViewBuilder
    var activityTotal: some View {
        let confirmedCount = data.confirmedActivities.count
        if data.totalRecordedSeconds > 0 {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.space2) {
                Text(HealthTrainingPresentation.durationLabel(seconds: data.totalRecordedSeconds))
                    .font(Theme.Font.screenTitle)
                    .monospacedDigit()
                    .foregroundColor(Theme.textPrimary)
                Text("confirmed activity time")
                    .font(Theme.Font.subheadline)
                    .foregroundColor(Theme.textSecondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(
                "\(HealthTrainingPresentation.durationLabel(seconds: data.totalRecordedSeconds)) confirmed activity time"
            )
        } else if confirmedCount > 0 {
            Text("Duration unavailable")
                .font(Theme.Font.headline)
                .foregroundColor(Theme.textSecondary)
            Text("\(confirmedCount) confirmed \(confirmedCount == 1 ? "activity has" : "activities have") no recorded duration.")
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textTertiary)
        } else {
            if data.uncertainActivities.isEmpty {
                Text("No recorded activity in this range")
                    .font(Theme.Font.subheadline)
                    .foregroundColor(Theme.textSecondary)
                    .padding(Theme.Spacing.space4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(minHeight: Theme.Dimensions.listRowMinHeight)
                    .stereoListGroup()
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text("No confirmed recorded activity")
                        .font(Theme.Font.headline)
                        .foregroundColor(Theme.textPrimary)
                    Text("Unresolved possible duplicates are excluded from confirmed totals.")
                        .font(Theme.Font.caption)
                        .foregroundColor(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(Theme.Spacing.space4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(minHeight: Theme.Dimensions.listRowMinHeight)
                .stereoListGroup()
            }
        }
    }

    var activityBreakdown: some View {
        VStack(spacing: 0) {
            ForEach(Array(data.breakdown.enumerated()), id: \.element.id) { index, item in
                if index > 0 {
                    Divider().background(Theme.divider)
                }
                HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.space2) {
                    Text(item.kind.title)
                        .font(Theme.Font.subheadline)
                        .foregroundColor(Theme.textSecondary)
                    Spacer(minLength: Theme.Spacing.space2)
                    Text(breakdownDurationText(item))
                        .font(Theme.Font.headline)
                        .monospacedDigit()
                        .foregroundColor(Theme.textPrimary)
                }
                .padding(.horizontal, Theme.Spacing.space4)
                .padding(.vertical, Theme.Spacing.space3)
                .frame(minHeight: Theme.Dimensions.tapMin)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(HealthTrainingPresentation.breakdownAccessibilityLabel(item))
            }
        }
        .stereoListGroup()
    }

    func breakdownDurationText(_ item: HealthActivityBreakdownItem) -> String {
        item.durationSeconds > 0
            ? HealthTrainingPresentation.durationLabel(seconds: item.durationSeconds)
            : "Duration unavailable"
    }

    var recentSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            SectionHeader(title: "Recent activity", actionTitle: "History", action: onOpenHistory)
            let activities = Array(recentActivities.prefix(5))
            if activities.isEmpty {
                Text("No reconciled activities in this range")
                    .font(Theme.Font.subheadline)
                    .foregroundColor(Theme.textSecondary)
                    .padding(Theme.Spacing.space4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(minHeight: Theme.Dimensions.listRowMinHeight)
                    .stereoListGroup()
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(activities.enumerated()), id: \.element.id) { index, activity in
                        if index > 0 {
                            Divider().background(Theme.divider)
                        }
                        Button(action: onOpenHistory) {
                            HealthTrainingActivityRow(activity: activity, timeZone: data.window.timeZone)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("health.training.activity.\(activity.id)")
                    }
                }
                .stereoListGroup()
                if recentActivities.count > activities.count {
                    Button("See all activity history", action: onOpenHistory)
                        .font(Theme.Font.button)
                        .foregroundColor(Theme.interactivePrimary)
                        .frame(minHeight: Theme.Dimensions.tapMin)
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("health.training.history")
                }
            }
        }
    }
}
