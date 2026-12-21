import SwiftUI
import BradOSCore

enum WorkoutDashboardCardState: Equatable {
    case loading
    case noWorkout
    case pending
    case inProgress
    case completed
    case skipped

    init(workout: Workout?, isLoading: Bool) {
        guard let workout else {
            self = isLoading ? .loading : .noWorkout
            return
        }

        self.init(status: workout.status)
    }

    init(status: WorkoutStatus) {
        switch status {
        case .pending:
            self = .pending
        case .inProgress:
            self = .inProgress
        case .completed:
            self = .completed
        case .skipped:
            self = .skipped
        }
    }

    var isReadyWorkout: Bool {
        self == .pending
    }

    var badgeLabel: String? {
        switch self {
        case .pending: "Ready"
        case .inProgress: "In Progress"
        case .completed: "Completed"
        case .skipped: "Skipped"
        case .loading, .noWorkout: nil
        }
    }

    var actionLabel: String? {
        switch self {
        case .pending: "Start Workout"
        case .inProgress: "Continue"
        case .completed, .skipped: "View"
        case .loading, .noWorkout: nil
        }
    }

    var accessibilityHint: String {
        switch self {
        case .pending: "Opens today's workout to start it."
        case .inProgress: "Opens today's workout to continue."
        case .completed, .skipped: "Opens today's workout details."
        case .loading: "Workout details are loading."
        case .noWorkout: "No workout is scheduled today."
        }
    }
}

/// Dashboard card displaying today's workout with proper states
struct WorkoutDashboardCard: View {
    let workout: Workout?
    let isLoading: Bool
    let onTap: () -> Void

    private var state: WorkoutDashboardCardState {
        WorkoutDashboardCardState(workout: workout, isLoading: isLoading)
    }

    var body: some View {
        Button(action: onTap) {
            cardContent
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(state == .loading)
        .accessibilityIdentifier("today.workoutCard")
        .accessibilityHint(state.accessibilityHint)
    }

    @ViewBuilder
    private var cardContent: some View {
        switch state {
        case .loading:
            loadingState
        case .noWorkout:
            noWorkoutState
        case .pending, .inProgress, .completed, .skipped:
            if let workout {
                workoutContent(workout)
            } else {
                noWorkoutState
            }
        }
    }

    // MARK: - Loading State

    private var loadingState: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            cardHeader(iconColor: Theme.lifting)

            Text("Loading workout...")
                .font(.subheadline)
                .foregroundColor(Theme.textSecondary)
        }
        .daymarkSection()
    }

    // MARK: - No Workout State

    private var noWorkoutState: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            cardHeader(iconColor: Theme.textSecondary)

            Text("No workout scheduled for today.")
                .font(.subheadline)
                .foregroundColor(Theme.textSecondary)
        }
        .daymarkSection()
    }

    // MARK: - Workout Content

    @ViewBuilder
    private func workoutContent(_ workout: Workout) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            // Header with badge
            HStack {
                cardHeaderIcon(color: Theme.lifting)
                Text("Lifting")
                    .font(.title3)
                    .foregroundColor(Theme.textPrimary)
                Spacer()
                statusBadge(for: workout.status)
            }

            // Plan day name and details
            VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                Text(workout.planDayName ?? "Workout")
                    .font(.title3)
                    .fontWeight(.medium)
                    .foregroundColor(Theme.textPrimary)

                Text("Week \(workout.weekNumber) \u{2022} \(exerciseCount(workout)) exercises")
                    .font(.subheadline)
                    .foregroundColor(Theme.textSecondary)
                    .monospacedDigit()
            }

            // Progress indicator for in-progress workouts
            if workout.status == .inProgress {
                let progress = workoutProgress(workout)
                Text("Progress: \(progress.completed)/\(progress.total) sets")
                    .font(.subheadline)
                    .foregroundColor(Theme.textSecondary)
                    .monospacedDigit()
            }

            // Action link
            actionLink(for: workout.status)
        }
        .daymarkSection()
        .auroraGlow(Theme.lifting)
    }

    // MARK: - Card Header

    private func cardHeader(iconColor: Color) -> some View {
        HStack {
            cardHeaderIcon(color: iconColor)
            Text("Lifting")
                .font(.title3)
                .foregroundColor(Theme.textPrimary)
            Spacer()
        }
    }

    private func cardHeaderIcon(color: Color) -> some View {
        Image(systemName: "dumbbell.fill")
            .font(.system(size: Theme.Typography.cardHeaderIcon))
            .foregroundColor(color)
            .frame(width: Theme.Dimensions.iconFrameMD, height: Theme.Dimensions.iconFrameMD)
            .background(color.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))
    }

    // MARK: - Helpers

    @ViewBuilder
    private func statusBadge(for status: WorkoutStatus) -> some View {
        let config = badgeConfig(for: status)
        if let label = WorkoutDashboardCardState(status: status).badgeLabel {
            Text(label)
                .font(.caption)
                .fontWeight(.medium)
                .padding(.horizontal, Theme.Spacing.space2)
                .padding(.vertical, Theme.Spacing.space1)
                .background(config.color.opacity(0.2))
                .foregroundColor(config.foregroundColor)
                .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))
        }
    }

    private func badgeConfig(for status: WorkoutStatus) -> (color: Color, foregroundColor: Color) {
        switch status {
        case .pending:
            return (Theme.neutral, Theme.textSecondary)
        case .inProgress:
            return (Theme.warning, Theme.textSecondary)
        case .completed:
            return (Theme.success, Theme.textSecondary)
        case .skipped:
            return (Theme.neutral, Theme.textSecondary)
        }
    }

    @ViewBuilder
    private func actionLink(for status: WorkoutStatus) -> some View {
        if let actionLabel = WorkoutDashboardCardState(status: status).actionLabel {
            HStack(spacing: Theme.Spacing.space2) {
                Text(actionLabel)
                    .font(.callout.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Image(systemName: "arrow.right")
                    .font(.caption.weight(.semibold))
            }
            .foregroundColor(Theme.interactivePrimary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Spacing.space3)
            .padding(.vertical, Theme.Spacing.space2)
            .background(Theme.interactivePrimary.opacity(status == .pending ? 0.14 : 0.08))
            .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))
        }
    }

    private func exerciseCount(_ workout: Workout) -> Int {
        workout.exercises?.count ?? 0
    }

    private func workoutProgress(_ workout: Workout) -> (completed: Int, total: Int) {
        guard let exercises = workout.exercises else { return (0, 0) }
        let completed = exercises.reduce(0) { $0 + $1.completedSets }
        let total = exercises.reduce(0) { $0 + $1.totalSets }
        return (completed, total)
    }
}

// MARK: - Previews

#Preview("Loading") {
    WorkoutDashboardCard(
        workout: nil,
        isLoading: true,
        onTap: {}
    )
    .padding()
    .background(AuroraBackground().ignoresSafeArea())
    .preferredColorScheme(.light)
}

#Preview("No Workout") {
    WorkoutDashboardCard(
        workout: nil,
        isLoading: false,
        onTap: {}
    )
    .padding()
    .background(AuroraBackground().ignoresSafeArea())
    .preferredColorScheme(.light)
}

#Preview("Pending") {
    WorkoutDashboardCard(
        workout: Workout.mockTodayWorkout,
        isLoading: false,
        onTap: {}
    )
    .padding()
    .background(AuroraBackground().ignoresSafeArea())
    .preferredColorScheme(.light)
}

#Preview("In Progress") {
    var workout = Workout.mockTodayWorkout
    workout.status = .inProgress
    return WorkoutDashboardCard(
        workout: workout,
        isLoading: false,
        onTap: {}
    )
    .padding()
    .background(AuroraBackground().ignoresSafeArea())
    .preferredColorScheme(.light)
}

#Preview("Completed") {
    var workout = Workout.mockTodayWorkout
    workout.status = .completed
    return WorkoutDashboardCard(
        workout: workout,
        isLoading: false,
        onTap: {}
    )
    .padding()
    .background(AuroraBackground().ignoresSafeArea())
    .preferredColorScheme(.light)
}
