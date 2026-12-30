import SwiftUI

struct WatchOfflinePackageDetailView: View {
    @EnvironmentObject var workoutManager: WorkoutManager
    @Environment(\.dismiss) private var dismiss
    let entry: WatchOfflineScheduleEntry

    private var state: WatchOfflineWorkoutState {
        workoutManager.offlineState
    }

    private var package: OfflineWorkoutPackage {
        entry.cached.package
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                packageHeader
                if entry.availability == .stale {
                    staleWarning
                }
                exerciseList
                actionSection
                if state.isSaving {
                    ProgressView("Saving")
                        .accessibilityLabel("Starting workout")
                }
                if let error = state.errorMessage {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 8)
        }
        .navigationTitle("Plan")
    }

    private var packageHeader: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(entry.scheduledDateLabel)
                .font(.headline)
            Text("\(package.scheduledLocalDate) · \(package.scheduledTimeZone)")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text("Plan revision \(package.planRevision)")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text("Last synced \(WatchOfflineFormatting.dateTime(entry.cached.verifiedAt))")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var staleWarning: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Saved plan · Last synced \(WatchOfflineFormatting.dateTime(entry.cached.verifiedAt))")
                .font(.caption)
            Text("Check the scheduled date and revision before using this saved plan.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }

    private var exerciseList: some View {
        ForEach(package.exercises.sorted { $0.order < $1.order }) { exercise in
            VStack(alignment: .leading, spacing: 4) {
                Text(exercise.name)
                    .font(.subheadline)
                Text(exerciseSummary(exercise))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if let warmups = WatchOfflineFormatting.warmupSummary(exercise.warmupSets) {
                    Text("Warmup \(warmups)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                WatchEquipmentCueView(
                    cue: workoutManager.offlineWorkout?.equipmentCue(
                        forExerciseId: exercise.exerciseId,
                        workoutId: package.workoutId
                    )
                )
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    @ViewBuilder
    private var actionSection: some View {
        switch entry.action {
        case .start:
            Button("Start") {
                Task {
                    _ = await workoutManager.offlineWorkout?.startAttempt(workoutId: package.workoutId)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(state.isSaving)
        case .confirmStaleStart:
            Button("Use saved plan") {
                Task {
                    _ = await workoutManager.offlineWorkout?.startAttempt(
                        workoutId: package.workoutId,
                        allowStalePackage: true
                    )
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(state.isSaving)
        case .resume:
            Button("Resume") {
                dismiss()
            }
            .buttonStyle(.borderedProminent)
        case .viewPendingResult, .viewSynced:
            if let attemptId = entry.attempt?.attempt.attemptId {
                NavigationLink {
                    WatchOfflineSummaryView(attemptId: attemptId)
                } label: {
                    Text("View summary")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        case .blocked(let reason):
            Text(reason)
                .font(.caption)
                .foregroundStyle(.secondary)
            if reason == "Finish current workout first" {
                Button("Go to current workout") {
                    dismiss()
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private func exerciseSummary(_ exercise: OfflineWorkoutPackageExercise) -> String {
        let ordered = exercise.sets.sorted { $0.setNumber < $1.setNumber }
        guard let first = ordered.first else {
            return "No sets"
        }
        let firstTarget = "\(WatchOfflineFormatting.weight(first.targetWeight, unit: first.weightUnit ?? exercise.weightUnit)) × \(first.targetReps)"
        if ordered.count == 1 {
            return "1 set · \(firstTarget)"
        }
        return "\(ordered.count) sets · \(firstTarget)"
    }
}
