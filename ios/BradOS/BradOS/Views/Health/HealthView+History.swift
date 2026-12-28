import SwiftUI
import BradOSCore

extension HealthView {
    // MARK: - Daily Movement Section

    @ViewBuilder
    var dailyMovementSection: some View {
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

    func movementRow(_ entry: (date: String, record: DailyMovementRecord?)) -> some View {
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

    func movementDayLabel(_ dateString: String) -> String {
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
    var weeklyActivitySection: some View {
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

    var weekRangeLabel: String {
        let end = healthHistoryViewModel.weekEnd(for: selectedWeekStart)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = healthHistoryViewModel.reportingTimeZone
        formatter.dateFormat = "MMM d"
        return "\(formatter.string(from: selectedWeekStart)) – \(formatter.string(from: end))"
    }

    func reconciledActivityRow(_ activity: ReconciledActivity) -> some View {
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

    func activityDetail(_ activity: ReconciledActivity) -> String {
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

    func formattedDuration(_ seconds: Double) -> String {
        let totalMinutes = Int((seconds / 60).rounded())
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        return "\(minutes)m"
    }
}
