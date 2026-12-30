import SwiftUI
import BradOSCore

// MARK: - Floating Action Button Views

extension WorkoutView {
    var isVacationPaused: Bool {
        guard let workout, workout.status == .pending else { return false }
        if workout.vacationPause != nil { return true }
        guard vacationPolicyAvailable, let snapshot = appState.vacationViewModel.snapshot, snapshot.isValid else { return false }
        let date = VacationDates.planningDate(
            for: workout.scheduledDate,
            in: appState.vacationViewModel.planningTimeZone
        )
        return snapshot.isPaused(on: date, scope: .training)
    }

    var vacationPauseRevision: Int? {
        workout?.vacationPause?.revision ?? appState.vacationViewModel.snapshot?.revision
    }

    var isFutureVacationWorkout: Bool {
        guard isVacationPaused, let workout else { return false }
        let date = VacationDates.planningDate(
            for: workout.scheduledDate,
            in: appState.vacationViewModel.planningTimeZone
        )
        return date > appState.vacationViewModel.planningDate
    }

    var vacationPauseNotice: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            VacationStatusBadge(
                text: "Planned for an away date",
                systemImage: "pause.circle",
                tone: .neutral
            )
            Text(isFutureVacationWorkout
                ? "This plan is scheduled for an away date in the future. You can review it now; it can’t be started before its date."
                : "Vacation mode paused this scheduled obligation. Starting it is voluntary and does not restore normal obligations automatically.")
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Spacing.space4)
        .background(Theme.Background.surface)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                .stroke(Theme.strokeSubtle, lineWidth: 1)
        )
        .accessibilityIdentifier("workout.vacationPaused")
    }

    var loadingContent: some View {
        VStack(spacing: Theme.Spacing.space4) {
            ProgressView()
                .scaleEffect(1.5)
            Text("Loading workout...")
                .font(Theme.Font.subheadline)
                .foregroundColor(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity, minHeight: 300)
    }

    func errorContent(_ error: Error) -> some View {
        VStack(spacing: Theme.Spacing.space4) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: Theme.Typography.iconLG))
                .foregroundColor(Theme.destructive)

            Text("Failed to load workout")
                .font(Theme.Font.headline)
                .foregroundColor(Theme.textPrimary)

            Text(error.localizedDescription)
                .font(Theme.Font.subheadline)
                .foregroundColor(Theme.textSecondary)
                .multilineTextAlignment(.center)

            Button("Retry") {
                Task { await loadWorkout() }
            }
            .buttonStyle(PrimaryButtonStyle())
        }
        .padding(Theme.Spacing.space6)
        .frame(maxWidth: .infinity, minHeight: 300)
    }

    var emptyContent: some View {
        VStack(spacing: Theme.Spacing.space4) {
            Image(systemName: "questionmark.circle")
                .font(.system(size: Theme.Typography.iconLG))
                .foregroundColor(Theme.textSecondary)

            Text("Workout not found")
                .font(Theme.Font.headline)
                .foregroundColor(Theme.textPrimary)
        }
        .frame(maxWidth: .infinity, minHeight: 300)
    }

    @ViewBuilder
    var pendingActionButtons: some View {
        HStack(spacing: Theme.Spacing.space4) {
            Button(
                action: { Task { await startWorkout() } },
                label: {
                    HStack {
                        if isStarting {
                            ProgressView()
                                .tint(Theme.textOnAccent)
                        } else {
                            Image(systemName: "play.fill")
                        }
                        Text(startButtonTitle)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Theme.Spacing.space2)
                }
            )
            .buttonStyle(PrimaryButtonStyle())
            .disabled(isStarting || isFutureVacationWorkout)
            .accessibilityIdentifier("workout.start")

            skipButton
        }
        .padding(.horizontal, Theme.Spacing.space4)
    }

    private var startButtonTitle: String {
        if isFutureVacationWorkout { return "Scheduled" }
        return isVacationPaused ? "Train anyway" : "Start Workout"
    }

    @ViewBuilder
    var inProgressActionButtons: some View {
        HStack(spacing: Theme.Spacing.space4) {
            Button(
                action: { showingCompleteAlert = true },
                label: {
                    HStack {
                        if isCompleting {
                            ProgressView()
                                .tint(Theme.textOnAccent)
                        } else {
                            Image(systemName: "checkmark")
                        }
                        Text("Complete")
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Theme.Spacing.space2)
                }
            )
            .buttonStyle(PrimaryButtonStyle())
            .disabled(isCompleting)
            .accessibilityIdentifier("workout.complete")

            if offlineCoordinator?.activeAttempt(forWorkoutId: workoutId) == nil {
                skipButton
            }
        }
        .padding(.horizontal, Theme.Spacing.space4)
    }

    @ViewBuilder
    private var skipButton: some View {
        Button(
            action: { showingSkipAlert = true },
            label: {
                Text("Skip")
                    .padding(.horizontal, Theme.Spacing.space4)
                    .padding(.vertical, Theme.Spacing.space2)
            }
        )
        .buttonStyle(SecondaryButtonStyle())
        .disabled(isSkipping)
        .accessibilityIdentifier("workout.skip")
    }
}
