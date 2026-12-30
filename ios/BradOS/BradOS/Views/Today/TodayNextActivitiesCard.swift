import SwiftUI
import BradOSCore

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

    private var isCalendarReady: Bool {
        calendarStatus == .connected && !isCalendarStale
    }

    private var usesAccessibilityLayout: Bool {
        dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            Text("Next")
                .font(Theme.Font.section)
                .foregroundStyle(Theme.textPrimary)

            if isRestToday && dateLabel != "Today" {
                Label("Rest today", systemImage: "moon.zzz")
                    .font(Theme.Font.entry)
                    .foregroundStyle(Theme.textSecondary)
                    .accessibilityIdentifier("today.restDay")
            }

            if isLoading && dateLabel == nil {
                ProgressView()
                    .accessibilityIdentifier("today.nextLoading")
            } else if let dateLabel {
                Text(dateLabel)
                    .font(Theme.Font.headline)
                    .foregroundStyle(Theme.textSecondary)
                    .accessibilityIdentifier("today.nextDate")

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
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("today.viewPausedPlans")
                .accessibilityHint("Paused plans stay available for deliberate review.")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .stereoSection()
    }

    @ViewBuilder
    private func workoutRow(_ workout: Workout) -> some View {
        let isContinuation = workout.status == .inProgress
        let isDueToday = dateLabel == "Today"
        if usesAccessibilityLayout {
            accessibilityWorkoutRow(
                workout,
                isContinuation: isContinuation,
                isDueToday: isDueToday
            )
            .accessibilityIdentifier("today.nextWorkout.\(workout.id)")
        } else {
            standardWorkoutRow(
                workout,
                isContinuation: isContinuation,
                isDueToday: isDueToday
            )
            .accessibilityIdentifier("today.nextWorkout.\(workout.id)")
        }
    }

    private func standardWorkoutRow(
        _ workout: Workout,
        isContinuation: Bool,
        isDueToday: Bool
    ) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.space3) {
            activityIcon("dumbbell.fill", color: Theme.lifting)
            VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                workoutTitle(workout)
                workoutProgress(workout, isContinuation: isContinuation)
                workoutAction(
                    workout,
                    isContinuation: isContinuation,
                    isDueToday: isDueToday
                )
            }
            Spacer(minLength: 0)
            workoutStatus(isContinuation: isContinuation)
        }
    }

    private func accessibilityWorkoutRow(
        _ workout: Workout,
        isContinuation: Bool,
        isDueToday: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            HStack(alignment: .top, spacing: Theme.Spacing.space3) {
                activityIcon("dumbbell.fill", color: Theme.lifting)
                workoutTitle(workout)
            }
            workoutProgress(workout, isContinuation: isContinuation)
            workoutAction(
                workout,
                isContinuation: isContinuation,
                isDueToday: isDueToday
            )
            workoutStatus(isContinuation: isContinuation)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func workoutTitle(_ workout: Workout) -> some View {
        Text(workout.planDayName ?? "Lifting")
            .font(Theme.Font.headline)
            .foregroundStyle(Theme.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func workoutProgress(_ workout: Workout, isContinuation: Bool) -> some View {
        Text(workoutProgressText(workout, isContinuation: isContinuation))
            .font(Theme.Font.caption)
            .foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func workoutProgressText(_ workout: Workout, isContinuation: Bool) -> String {
        if workout.status == .completed {
            return "Finished · Saved on this iPhone"
        }
        return isContinuation ? "In progress · Week \(workout.weekNumber)" : "Week \(workout.weekNumber)"
    }

    @ViewBuilder
    private func workoutAction(
        _ workout: Workout,
        isContinuation: Bool,
        isDueToday: Bool
    ) -> some View {
        if isContinuation || isDueToday {
            Button(isContinuation ? "Continue" : "Open workout") {
                onWorkoutTap(workout.id)
            }
            .font(Theme.Font.button)
            .foregroundStyle(Theme.interactivePrimary)
            .accessibilityIdentifier("today.openWorkout.\(workout.id)")
        } else {
            Text("Scheduled")
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("today.futureWorkout.\(workout.id)")
        }
    }

    private func workoutStatus(isContinuation: Bool) -> some View {
        Text(isContinuation ? "In Progress" : "Lifting")
            .font(Theme.Font.caption)
            .foregroundStyle(isContinuation ? Theme.warning : Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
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
