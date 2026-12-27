import SwiftUI
import BradOSCore

struct TodayNextActivitiesCard: View {
    let dateLabel: String?
    let workouts: [Workout]
    let rides: [IntervalsPlannedRide]
    let isLoading: Bool
    let isRestToday: Bool
    let calendarStatus: IntervalsCalendarStatus?
    let isCalendarStale: Bool
    let lastSuccessfulAt: Date?
    let statusMessage: String?
    let localRideActivities: [CalendarActivity]
    let onWorkoutTap: (String) -> Void
    let onConfirmRide: (String, String) -> Void

    private var isCalendarReady: Bool {
        calendarStatus == .connected && !isCalendarStale
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            Text("Next")
                .font(.title3)
                .foregroundStyle(Theme.textPrimary)

            if isRestToday && dateLabel != "Today" {
                Label("Rest today", systemImage: "moon.zzz")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.textSecondary)
                    .accessibilityIdentifier("today.restDay")
            }

            if isLoading && dateLabel == nil {
                ProgressView()
                    .accessibilityIdentifier("today.nextLoading")
            } else if let dateLabel {
                Text(dateLabel)
                    .font(.headline)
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
                    .font(.headline)
                    .foregroundStyle(Theme.textPrimary)
                    .accessibilityIdentifier("today.restDay")
            } else if !isLoading {
                Text("Next activity unavailable")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.textSecondary)
                    .accessibilityIdentifier("today.nextUnavailable")
            }

            if let statusMessage {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("today.intervalsStatus")
                if isCalendarStale, let lastSuccessfulAt {
                    Text("Cached plan · Last confirmed \(relativeFreshness(lastSuccessfulAt))")
                        .font(.caption2)
                        .foregroundStyle(Theme.textTertiary)
                        .accessibilityIdentifier("today.intervalsFreshness")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .daymarkSection()
    }

    @ViewBuilder
    private func workoutRow(_ workout: Workout) -> some View {
        let isContinuation = workout.status == .inProgress
        let isDueToday = dateLabel == "Today"
        HStack(alignment: .top, spacing: Theme.Spacing.space3) {
            Image(systemName: "dumbbell.fill")
                .foregroundStyle(Theme.lifting)
                .frame(width: Theme.Dimensions.iconFrameSM)
            VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                Text(workout.planDayName ?? "Lifting")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text(isContinuation ? "In progress · Week \(workout.weekNumber)" : "Week \(workout.weekNumber)")
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                if isContinuation || isDueToday {
                    Button(isContinuation ? "Continue" : "Open workout") {
                        onWorkoutTap(workout.id)
                    }
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Theme.interactivePrimary)
                    .accessibilityIdentifier("today.openWorkout.\(workout.id)")
                } else {
                    Text("Scheduled")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.textSecondary)
                        .accessibilityIdentifier("today.futureWorkout.\(workout.id)")
                }
            }
            Spacer(minLength: 0)
            Text(isContinuation ? "In Progress" : "Lifting")
                .font(.caption.weight(.medium))
                .foregroundStyle(isContinuation ? Theme.warning : Theme.textSecondary)
        }
        .accessibilityIdentifier("today.nextWorkout.\(workout.id)")
    }

    @ViewBuilder
    private func rideRow(_ ride: IntervalsPlannedRide) -> some View {
        let matchingRides = localRideActivities.filter { activity in
            activity.type == .cycling && activity.id.hasPrefix("cycling-")
        }
        HStack(alignment: .top, spacing: Theme.Spacing.space3) {
            Image(systemName: "figure.outdoor.cycle")
                .foregroundStyle(Theme.cycling)
                .frame(width: Theme.Dimensions.iconFrameSM)
            VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                Text(ride.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text(rideDuration(ride))
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
                if dateLabel == "Today" {
                    if isCalendarReady && !matchingRides.isEmpty {
                        Menu("Link recorded ride") {
                            ForEach(matchingRides) { activity in
                                Button(rideActivityLabel(activity)) {
                                    let id = String(activity.id.dropFirst("cycling-".count))
                                    onConfirmRide(ride.providerId, id)
                                }
                                .accessibilityIdentifier("today.linkRide.\(ride.providerId).\(activity.id)")
                            }
                        }
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(Theme.interactivePrimary)
                        .accessibilityIdentifier("today.linkRide.\(ride.providerId)")
                    } else if isCalendarReady {
                        Text("Waiting for ride to sync")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
            }
            Spacer(minLength: 0)
            Text("Planned")
                .font(.caption.weight(.medium))
                .foregroundStyle(Theme.textSecondary)
        }
        .accessibilityIdentifier("today.nextRide.\(ride.providerId)")
    }

    private func rideDuration(_ ride: IntervalsPlannedRide) -> String {
        guard let minutes = ride.durationMinutes else { return ride.activityType }
        return "\(ride.activityType) · \(minutes) min"
    }

    private func rideActivityLabel(_ activity: CalendarActivity) -> String {
        let name = activity.summary.cyclingType ?? "Recorded ride"
        if let minutes = activity.summary.durationMinutes {
            return "\(name) · \(minutes) min"
        }
        return name
    }

    private func relativeFreshness(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = .current
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}
