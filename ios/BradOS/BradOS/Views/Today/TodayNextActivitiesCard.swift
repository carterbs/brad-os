import SwiftUI
import BradOSCore

enum TodayWorkoutsCopy {
    static let heading = "Workouts"
    static let nextSublabel = "Up next"
    static let completedSublabel = "Completed today"
}

struct TodayWorkoutRowPresentation: Equatable {
    let workoutId: String
    let title: String
    let subtitle: String
    let statusLabel: String
    let actionLabel: String
    let accessibilityLabel: String
    let accessibilityHint: String
    let isFuture: Bool
    let isContinuation: Bool
    let isCompleted: Bool

    init(workout: Workout, dateLabel: String?) {
        workoutId = workout.id
        title = workout.planDayName ?? "Lifting"
        isFuture = workout.status == .pending && dateLabel != nil && dateLabel != "Today"
        isContinuation = workout.status == .inProgress
        isCompleted = workout.status == .completed

        switch workout.status {
        case .pending:
            subtitle = "Week \(workout.weekNumber)"
            statusLabel = "Scheduled"
            actionLabel = "Open workout"
            accessibilityHint = "Opens workout details without starting it."
        case .inProgress:
            subtitle = "In progress · Week \(workout.weekNumber)"
            statusLabel = "In Progress"
            actionLabel = "Continue"
            accessibilityHint = "Opens this workout without changing its state."
        case .completed:
            subtitle = "Finished · Saved on this iPhone"
            statusLabel = "Completed"
            actionLabel = "View workout"
            accessibilityHint = "Opens workout details."
        case .skipped:
            subtitle = "Week \(workout.weekNumber)"
            statusLabel = "Skipped"
            actionLabel = "View workout"
            accessibilityHint = "Opens workout details."
        }

        let dateContext = isFuture ? dateLabel : nil
        let labelParts: [String?] = [title, dateContext, subtitle, statusLabel, actionLabel]
        accessibilityLabel = labelParts
            .compactMap { $0 }
            .joined(separator: ", ")
    }

    var rowAccessibilityIdentifier: String { "today.nextWorkout.\(workoutId)" }
    var actionAccessibilityIdentifier: String { "today.openWorkout.\(workoutId)" }
    var futureAccessibilityIdentifier: String { "today.futureWorkout.\(workoutId)" }
    var statusAccessibilityIdentifier: String {
        isFuture ? futureAccessibilityIdentifier : "today.workoutStatus.\(workoutId)"
    }
}

struct TodayActivityRowPresentation: Equatable {
    let activityId: String
    let title: String
    let detail: String?
    let statusLabel: String?
    let workoutId: String?

    init(activity: CalendarActivity) {
        activityId = activity.id
        title = Self.title(for: activity)
        detail = Self.detail(for: activity)
        statusLabel = activity.completedAt == nil ? nil : "Completed"
        workoutId = Self.workoutId(from: activity)
    }

    var rowAccessibilityIdentifier: String { "today.activity.\(activityId)" }

    var accessibilityLabel: String {
        [title, detail, statusLabel]
            .compactMap { $0 }
            .joined(separator: ", ")
    }

    private static func title(for activity: CalendarActivity) -> String {
        switch activity.type {
        case .workout:
            let name = activity.summary.dayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return name.isEmpty ? ActivityType.workout.displayName : name
        case .stretch, .meditation, .cycling:
            return activity.type.displayName
        }
    }

    private static func detail(for activity: CalendarActivity) -> String? {
        let summary = activity.summary
        switch activity.type {
        case .workout:
            var parts: [String] = []
            if let completed = summary.setsCompleted, let total = summary.totalSets, total > 0 {
                parts.append("\(completed)/\(total) sets")
            }
            if let week = summary.weekNumber, week > 0 {
                parts.append("Week \(week)")
            }
            return joined(parts)
        case .stretch:
            var parts: [String] = []
            if let regions = summary.regionsCompleted, regions > 0 {
                parts.append(regions == 1 ? "1 region" : "\(regions) regions")
            }
            if let duration = summary.totalDurationSeconds, duration > 0 {
                parts.append(durationLabel(duration))
            }
            return joined(parts)
        case .meditation:
            var parts: [String] = []
            if let type = summary.meditationType, !type.isEmpty {
                parts.append(meditationTitle(type))
            }
            if let duration = summary.durationSeconds, duration > 0 {
                parts.append(durationLabel(duration))
            }
            return joined(parts)
        case .cycling:
            var parts: [String] = []
            if let type = summary.cyclingType, !type.isEmpty {
                parts.append(cyclingTitle(type))
            }
            if let minutes = summary.durationMinutes, minutes > 0 {
                parts.append(minutes == 1 ? "1 min" : "\(minutes) min")
            } else if let tss = summary.tss, tss > 0 {
                parts.append("TSS \(tss)")
            }
            if let meters = summary.distanceMeters, meters > 0 {
                parts.append(String(format: "%.1f km", locale: Locale(identifier: "en_US_POSIX"), meters / 1000))
            }
            return joined(parts)
        }
    }

    private static func meditationTitle(_ value: String?) -> String {
        guard let value else { return "Meditation" }
        if value == "basic-breathing" { return "Breathing" }
        if value.hasPrefix("reactivity-") { return "Reactivity Series" }
        return "Meditation"
    }

    private static func cyclingTitle(_ value: String?) -> String {
        guard let value, !value.isEmpty else { return "Cycling" }
        return value
            .replacingOccurrences(of: "-", with: " ")
            .capitalized
    }

    private static func durationLabel(_ seconds: Int) -> String {
        if seconds < 60 { return "< 1 min" }
        return "\(seconds / 60) min"
    }

    private static func workoutId(from activity: CalendarActivity) -> String? {
        guard activity.type == .workout, activity.id.hasPrefix("workout-") else { return nil }
        let workoutId = String(activity.id.dropFirst("workout-".count))
        return workoutId.isEmpty ? nil : workoutId
    }

    private static func joined(_ parts: [String]) -> String? {
        parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

struct TodayNextActivitiesCard: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let dateLabel: String?
    let workouts: [Workout]
    let rides: [IntervalsPlannedRide]
    let isLoading: Bool
    let isRestToday: Bool
    let calendarStatus: IntervalsCalendarStatus?
    let isCalendarStale: Bool
    let lastSuccessfulAt: Date?
    let statusMessage: String?
    let onWorkoutTap: (String) -> Void
    var pausedWorkoutCount = 0
    var pausedRideCount = 0
    var onViewPausedPlans: (() -> Void)?
    var vacationEmptyMessage: String?
    var activities: [CalendarActivity] = []
    var isLoadingActivities = false
    var hasActivitiesError = false
    var savedWorkouts: [Workout] = []

    private var isCalendarReady: Bool { calendarStatus == .connected && !isCalendarStale }

    private var usesAccessibilityLayout: Bool { dynamicTypeSize.isAccessibilitySize }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            Text(TodayWorkoutsCopy.heading)
                .font(Theme.Font.section)
                .foregroundStyle(Theme.textPrimary)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("today.workoutsHeading")

            nextSection

            Rectangle()
                .fill(Theme.divider)
                .frame(height: 1)

            activitiesSection
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .stereoSection()
        .modifier(TodayCardReveal(loading: isLoading))
    }

    private var nextSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            sectionLabel(TodayWorkoutsCopy.nextSublabel, identifier: "today.nextSectionLabel")
            if isRestToday && dateLabel != "Today" {
                Label("Rest today", systemImage: "moon.zzz")
                    .font(Theme.Font.entry)
                    .foregroundStyle(Theme.textSecondary)
                    .accessibilityIdentifier("today.restDay")
            }
            nextScheduleContent
            statusContent
            pausedPlansButton
        }
    }

    @ViewBuilder
    private var nextScheduleContent: some View {
        if isLoading && dateLabel == nil {
            TodaySchedulePlaceholder()
        } else if let dateLabel {
            Text(dateLabel)
                .font(Theme.Font.headline)
                .foregroundStyle(Theme.textSecondary)
                .accessibilityIdentifier("today.nextDate")

            ForEach(savedWorkouts) { workout in
                Text("Last known workout · \(workout.planDayName ?? "Lifting")")
                    .font(Theme.Font.entry)
                    .foregroundStyle(Theme.textSecondary)
            }
            ForEach(workouts) { workout in
                workoutRow(workout)
            }
            ForEach(rides) { ride in
                rideRow(ride)
            }
        } else if isRestToday {
            Label("Rest", systemImage: "moon.zzz")
                .font(Theme.Font.headline)
                .foregroundStyle(Theme.textPrimary)
                .accessibilityIdentifier("today.restDay")
        } else if let vacationEmptyMessage {
            Text(vacationEmptyMessage)
                .font(Theme.Font.entry)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("today.vacationNextStatus")
        } else if !isLoading {
            Text("Next activity unavailable")
                .font(Theme.Font.entry)
                .foregroundStyle(Theme.textSecondary)
                .accessibilityIdentifier("today.nextUnavailable")
        }
    }

    @ViewBuilder
    private var statusContent: some View {
        if let statusMessage {
            Text(statusMessage)
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("today.intervalsStatus")
            if isCalendarStale, let lastSuccessfulAt {
                Text("Cached plan · Last confirmed \(relativeFreshness(lastSuccessfulAt))")
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textTertiary)
                    .accessibilityIdentifier("today.intervalsFreshness")
            }
        }
    }

    @ViewBuilder
    private var pausedPlansButton: some View {
        if pausedWorkoutCount + pausedRideCount > 0, let onViewPausedPlans {
            Button(action: onViewPausedPlans) {
                HStack(spacing: Theme.Spacing.space1) {
                    Text(pausedWorkoutCount > 0 ? "View paused lifts" : "View paused rides")
                        .font(Theme.Font.button)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.system(.caption2).weight(.semibold))
                }
                .foregroundStyle(Theme.interactivePrimary)
                .frame(minHeight: Theme.Dimensions.tapMin)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("today.viewPausedPlans")
            .accessibilityHint("Paused plans stay available for deliberate review.")
        }
    }

    private var activitiesSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            sectionLabel(TodayWorkoutsCopy.completedSublabel, identifier: "today.completedSectionLabel")
            activitiesContent
        }
    }

    @ViewBuilder
    private var activitiesContent: some View {
        if isLoadingActivities && activities.isEmpty {
            Text("Completed activity today").font(Theme.Font.entry)
                .redacted(reason: .placeholder)
                .accessibilityLabel("Loading completed activities")
                .accessibilityIdentifier("today.activitiesLoading")
        } else if hasActivitiesError && activities.isEmpty {
            Text("Activities unavailable")
                .font(Theme.Font.entry)
                .foregroundStyle(Theme.textSecondary)
                .accessibilityIdentifier("today.activitiesUnavailable")
        } else if activities.isEmpty {
            Text("No other activities recorded today")
                .font(Theme.Font.entry)
                .foregroundStyle(Theme.textSecondary)
                .accessibilityIdentifier("today.activitiesEmpty")
        } else {
            if hasActivitiesError {
                Text("Showing saved activities. Pull to refresh.")
                    .font(Theme.Font.caption).foregroundStyle(Theme.textSecondary)
            }
            ForEach(activities) { activity in
                activityRow(activity)
            }
        }
    }

    private func sectionLabel(_ text: String, identifier: String) -> some View {
        Text(text)
            .font(Theme.Font.caption)
            .foregroundStyle(Theme.textSecondary)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier(identifier)
    }

    private func workoutRow(_ workout: Workout) -> some View {
        let presentation = TodayWorkoutRowPresentation(workout: workout, dateLabel: dateLabel)
        return Button {
            onWorkoutTap(presentation.workoutId)
        } label: {
            workoutRowContent(presentation)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, minHeight: Theme.Dimensions.tapMin, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityLabel(presentation.accessibilityLabel)
        .accessibilityHint(presentation.accessibilityHint)
        .accessibilityIdentifier(presentation.rowAccessibilityIdentifier)
    }

    @ViewBuilder
    private func workoutRowContent(_ presentation: TodayWorkoutRowPresentation) -> some View {
        if usesAccessibilityLayout {
            VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                HStack(alignment: .top, spacing: Theme.Spacing.space3) {
                    activityIcon("dumbbell.fill", color: Theme.lifting)
                    workoutTitle(presentation.title)
                    Spacer(minLength: Theme.Spacing.space2)
                    workoutStatusLabel(presentation)
                }
                workoutSubtitle(presentation.subtitle)
                workoutActionLabel(presentation)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(alignment: .top, spacing: Theme.Spacing.space3) {
                activityIcon("dumbbell.fill", color: Theme.lifting)
                VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                    workoutTitle(presentation.title)
                    workoutSubtitle(presentation.subtitle)
                    workoutActionLabel(presentation)
                }
                Spacer(minLength: Theme.Spacing.space2)
                workoutStatusLabel(presentation)
            }
        }
    }

    private func workoutTitle(_ title: String) -> some View {
        Text(title)
            .font(Theme.Font.headline)
            .foregroundStyle(Theme.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func workoutSubtitle(_ subtitle: String) -> some View {
        Text(subtitle)
            .font(Theme.Font.caption)
            .foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func workoutStatusLabel(_ presentation: TodayWorkoutRowPresentation) -> some View {
        Text(presentation.statusLabel)
            .font(Theme.Font.caption)
            .foregroundStyle(workoutStatusColor(presentation))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(presentation.statusAccessibilityIdentifier)
    }

    private func workoutStatusColor(_ presentation: TodayWorkoutRowPresentation) -> Color {
        if presentation.isContinuation { return Theme.warning }
        if presentation.isCompleted { return Theme.success }
        return Theme.textSecondary
    }

    private func workoutActionLabel(_ presentation: TodayWorkoutRowPresentation) -> some View {
        HStack(spacing: Theme.Spacing.space1) {
            Text(presentation.actionLabel)
                .font(Theme.Font.detail)
                .foregroundStyle(Theme.interactivePrimary)
                .accessibilityIdentifier(presentation.actionAccessibilityIdentifier)
            Image(systemName: "chevron.right")
                .font(.system(.caption2).weight(.semibold))
                .foregroundStyle(Theme.interactivePrimary)
        }
    }

    @ViewBuilder
    private func activityRow(_ activity: CalendarActivity) -> some View {
        let presentation = TodayActivityRowPresentation(activity: activity)
        if let workoutId = presentation.workoutId {
            Button {
                onWorkoutTap(workoutId)
            } label: {
                activityRowContent(activity, presentation: presentation)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, minHeight: Theme.Dimensions.tapMin, alignment: .leading)
            .contentShape(Rectangle())
            .accessibilityLabel(presentation.accessibilityLabel)
            .accessibilityHint("Opens workout details.")
            .accessibilityIdentifier(presentation.rowAccessibilityIdentifier)
        } else {
            activityRowContent(activity, presentation: presentation)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(presentation.accessibilityLabel)
                .accessibilityIdentifier(presentation.rowAccessibilityIdentifier)
        }
    }

    private func activityRowContent(
        _ activity: CalendarActivity,
        presentation: TodayActivityRowPresentation
    ) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.space3) {
            activityIcon(activity.type.iconName, color: activityColor(activity.type))
            VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                Text(presentation.title)
                    .font(Theme.Font.headline)
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = presentation.detail {
                    Text(detail)
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            if let statusLabel = presentation.statusLabel {
                Label(statusLabel, systemImage: "checkmark.circle")
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func activityColor(_ type: ActivityType) -> Color {
        switch type {
        case .workout:
            return Theme.lifting
        case .stretch:
            return Theme.stretch
        case .meditation:
            return Theme.meditation
        case .cycling:
            return Theme.cycling
        }
    }

    @ViewBuilder
    private func rideRow(_ ride: IntervalsPlannedRide) -> some View {
        if usesAccessibilityLayout {
            accessibilityRideRow(ride)
                .accessibilityIdentifier("today.nextRide.\(ride.providerId)")
        } else {
            standardRideRow(ride)
                .accessibilityIdentifier("today.nextRide.\(ride.providerId)")
        }
    }

    private func standardRideRow(_ ride: IntervalsPlannedRide) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.space3) {
            activityIcon("figure.outdoor.cycle", color: Theme.cycling)
            VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                rideTitle(ride)
                rideDurationText(ride)
                rideSyncMessage
            }
            Spacer(minLength: 0)
            rideStatus
        }
    }

    private func accessibilityRideRow(_ ride: IntervalsPlannedRide) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            HStack(alignment: .top, spacing: Theme.Spacing.space3) {
                activityIcon("figure.outdoor.cycle", color: Theme.cycling)
                rideTitle(ride)
            }
            rideDurationText(ride)
            rideSyncMessage
            rideStatus
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func activityIcon(_ systemName: String, color: Color) -> some View {
        Image(systemName: systemName)
            .font(.system(size: Theme.Typography.listRowIcon, weight: .medium))
            .foregroundStyle(color)
            .frame(width: Theme.Dimensions.iconFrameSM)
    }

    private func rideTitle(_ ride: IntervalsPlannedRide) -> some View {
        Text(ride.title)
            .font(Theme.Font.headline)
            .foregroundStyle(Theme.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func rideDurationText(_ ride: IntervalsPlannedRide) -> some View {
        Text(rideDuration(ride))
            .font(Theme.Font.caption)
            .foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var rideSyncMessage: some View {
        if dateLabel == "Today", isCalendarReady {
            Text("Waiting for ride to sync")
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var rideStatus: some View {
        Text("Planned")
            .font(Theme.Font.caption)
            .foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func rideDuration(_ ride: IntervalsPlannedRide) -> String {
        guard let minutes = ride.durationMinutes else { return ride.activityType }
        return "\(ride.activityType) · \(minutes) min"
    }

    private func relativeFreshness(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = .current
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}
