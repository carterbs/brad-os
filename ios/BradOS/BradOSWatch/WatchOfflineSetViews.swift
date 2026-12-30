import SwiftUI
import WatchKit

struct WatchOfflineCorrectionTarget: Identifiable {
    let attemptId: String
    let exerciseId: String
    let setId: String
    let setNumber: Int
    let weight: Double
    let reps: Int
    let unit: String?

    var id: String { "\(attemptId)-\(exerciseId)-\(setId)" }
}

struct WatchOfflineExerciseSetsSection: View {
    @EnvironmentObject var workoutManager: WorkoutManager
    let snapshot: OfflineWorkoutAttemptSnapshot
    let exercise: OfflineWorkoutProjectedExercise
    @Binding var correctionTarget: WatchOfflineCorrectionTarget?

    private var state: WatchOfflineWorkoutState {
        workoutManager.offlineState
    }

    private var attemptId: String {
        snapshot.attempt.attemptId
    }

    private var nextPendingSet: OfflineWorkoutProjectedSet? {
        exercise.activeSets.first { $0.status == .pending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let pendingSet = nextPendingSet {
                if let forwarded = state.pendingForwardedOperation(
                    attemptId: attemptId,
                    setId: pendingSet.id
                ) {
                    pendingForwardCard(pendingSet, entry: forwarded)
                } else if state.activeCanEdit {
                    WatchOfflineSetEntryCard(
                        snapshot: snapshot,
                        exercise: exercise,
                        projectedSet: pendingSet
                    )
                } else {
                    readOnlyPendingCard(pendingSet)
                }
            } else if !exercise.activeSets.isEmpty {
                Text("Exercise complete")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(exercise.activeSets) { projectedSet in
                WatchOfflineSetRow(
                    exercise: exercise,
                    projectedSet: projectedSet,
                    correctionTarget: $correctionTarget,
                    isEditable: state.activeCanEdit
                )
            }
        }
    }

    private func readOnlyPendingCard(_ projectedSet: OfflineWorkoutProjectedSet) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Next set \(projectedSet.setNumber)")
                .font(.caption)
            Text("Target \(WatchOfflineFormatting.targetSummary(projectedSet, exercise: exercise))")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(state.activeOwnership?.detail ?? "Read only")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Next set \(projectedSet.setNumber), target \(WatchOfflineFormatting.targetSummary(projectedSet, exercise: exercise)), read only")
    }

    @ViewBuilder
    private func pendingForwardCard(
        _ projectedSet: OfflineWorkoutProjectedSet,
        entry: WatchMirrorOutboxEntry
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Pending iPhone")
                .font(.caption)
            Text("Set \(projectedSet.setNumber) · \(WatchOfflineFormatting.weight(entry.operation.payload.actualWeight ?? projectedSet.targetWeight, unit: projectedSet.weightUnit ?? exercise.weightUnit)) × \(entry.operation.payload.actualReps ?? projectedSet.targetReps)")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text("Waiting for iPhone acceptance before advancing.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }
}

private struct WatchOfflineSetEntryCard: View {
    @EnvironmentObject var workoutManager: WorkoutManager
    let snapshot: OfflineWorkoutAttemptSnapshot
    let exercise: OfflineWorkoutProjectedExercise
    let projectedSet: OfflineWorkoutProjectedSet

    @State private var weight: Double = 0
    @State private var reps: Double = 0
    @State private var loadedSetId = ""

    private var state: WatchOfflineWorkoutState {
        workoutManager.offlineState
    }

    private var attemptId: String {
        snapshot.attempt.attemptId
    }

    private var isForwarding: Bool {
        state.activeIsForwardingToOwner
    }

    private var canEdit: Bool {
        state.activeCanEdit && !state.isSaving
    }

    private var weightStep: Double {
        let increment = exercise.weightIncrement ?? 5
        return increment > 0 ? increment : 5
    }

    private var weightUnit: String? {
        projectedSet.weightUnit ?? exercise.weightUnit
    }

    private var retryNeeded: Bool {
        state.failedDraft?.attemptId == attemptId
            && state.failedDraft?.setId == projectedSet.id
            && state.saveError != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            setHeader
            WatchOfflineActualAdjuster(
                title: "Weight (\(weightUnit ?? "lb"))",
                value: $weight,
                step: weightStep,
                range: 0...2000
            )
            WatchOfflineActualAdjuster(
                title: "Reps",
                value: $reps,
                step: 1,
                range: 0...999
            )
            actionRow
            if let saveError = state.saveError {
                Text(saveError)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(8)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .onAppear {
            loadDefaults()
        }
        .onChange(of: projectedSet.id) { _, _ in
            loadDefaults()
        }
        .onChange(of: state.failedDraft) { _, draft in
            guard let draft, draft.setId == projectedSet.id else { return }
            weight = draft.weight
            reps = Double(draft.reps)
        }
    }

    private var setHeader: some View {
        HStack {
            Text("Set \(projectedSet.setNumber)")
                .font(.caption)
            Spacer(minLength: 0)
            Text("Target \(WatchOfflineFormatting.targetSummary(projectedSet, exercise: exercise))")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var actionRow: some View {
        HStack(spacing: 8) {
            Button {
                log()
            } label: {
                if state.isSaving {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                } else {
                    Text(retryNeeded ? "Retry" : (isForwarding ? "Send to iPhone" : "Log Set"))
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canEdit)
            .accessibilityLabel(retryNeeded ? "Retry saving set" : (isForwarding ? "Send set to iPhone" : "Log set"))
            Button("Skip") {
                Task {
                    _ = await workoutManager.offlineWorkout?.skipSet(
                        attemptId: attemptId,
                        exerciseId: exercise.exerciseId,
                        setId: projectedSet.id
                    )
                }
            }
            .buttonStyle(.bordered)
            .disabled(!canEdit)
        }
    }

    private func loadDefaults() {
        guard loadedSetId != projectedSet.id else { return }
        loadedSetId = projectedSet.id
        if let draft = state.failedDraft, draft.setId == projectedSet.id {
            weight = draft.weight
            reps = Double(draft.reps)
        } else {
            weight = projectedSet.targetWeight
            reps = Double(projectedSet.targetReps)
        }
    }

    private func log() {
        let actualReps = max(0, Int(reps.rounded()))
        let actualWeight = weight
        Task {
            let outcome = await workoutManager.offlineWorkout?.logSet(
                attemptId: attemptId,
                exerciseId: exercise.exerciseId,
                setId: projectedSet.id,
                reps: actualReps,
                weight: actualWeight,
                operationId: retryNeeded ? state.failedDraft?.operationId : nil,
                timestamp: retryNeeded ? state.failedDraft?.timestamp : nil
            )
            switch outcome {
            case .savedLocally:
                WKInterfaceDevice.current().play(.success)
            case .pendingForward:
                WKInterfaceDevice.current().play(.click)
            case .failed, .none:
                break
            }
        }
    }
}

private struct WatchOfflineActualAdjuster: View {
    let title: String
    @Binding var value: Double
    let step: Double
    let range: ClosedRange<Double>

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Button {
                    adjust(by: -step)
                } label: {
                    Image(systemName: "minus")
                        .frame(minWidth: 34, minHeight: 34)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Decrease \(title)")
                TextField(title, value: $value, format: .number)
                    .multilineTextAlignment(.center)
                    .font(.system(.body, design: .rounded))
                    .monospacedDigit()
                    .frame(minWidth: 46)
                    .accessibilityLabel(title)
                Button {
                    adjust(by: step)
                } label: {
                    Image(systemName: "plus")
                        .frame(minWidth: 34, minHeight: 34)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Increase \(title)")
            }
        }
    }

    private func adjust(by delta: Double) {
        value = min(max(value + delta, range.lowerBound), range.upperBound)
    }
}

private struct WatchOfflineSetRow: View {
    @EnvironmentObject var workoutManager: WorkoutManager
    let exercise: OfflineWorkoutProjectedExercise
    let projectedSet: OfflineWorkoutProjectedSet
    @Binding var correctionTarget: WatchOfflineCorrectionTarget?
    let isEditable: Bool

    private var state: WatchOfflineWorkoutState {
        workoutManager.offlineState
    }

    private var attemptId: String? {
        state.activeSnapshot?.attempt.attemptId
    }

    var body: some View {
        HStack(spacing: 4) {
            if projectedSet.status == .completed, isEditable {
                Button {
                    correctionTarget = makeCorrectionTarget()
                } label: {
                    rowLabel
                }
                .buttonStyle(.plain)
            } else {
                rowLabel
            }
            Spacer(minLength: 0)
            if isEditable {
                WatchWorkoutActions("Set actions") {
                    menuContent
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.caption2)
                        .frame(minWidth: 30, minHeight: 30)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Set \(projectedSet.setNumber) actions")
            }
        }
        .padding(.vertical, 2)
    }

    private var rowLabel: some View {
        HStack(spacing: 4) {
            Image(systemName: WatchOfflineFormatting.statusSymbol(projectedSet.status))
                .font(.caption2)
            Text("Set \(projectedSet.setNumber)")
                .font(.caption2)
            Text(WatchOfflineFormatting.actualSummary(projectedSet, exercise: exercise))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Set \(projectedSet.setNumber), \(WatchOfflineFormatting.statusLabel(projectedSet.status)), \(WatchOfflineFormatting.actualSummary(projectedSet, exercise: exercise))")
    }

    @ViewBuilder
    private var menuContent: some View {
        if let attemptId {
            switch projectedSet.status {
            case .completed:
                Button("Correct set") {
                    correctionTarget = makeCorrectionTarget()
                }
                Button("Unlog set") {
                    Task {
                        _ = await workoutManager.offlineWorkout?.unlogSet(
                            attemptId: attemptId,
                            exerciseId: exercise.exerciseId,
                            setId: projectedSet.id
                        )
                    }
                }
            case .skipped:
                Button("Undo skip") {
                    Task {
                        _ = await workoutManager.offlineWorkout?.undoSkipSet(
                            attemptId: attemptId,
                            exerciseId: exercise.exerciseId,
                            setId: projectedSet.id
                        )
                    }
                }
            case .pending:
                Button("Skip set") {
                    Task {
                        _ = await workoutManager.offlineWorkout?.skipSet(
                            attemptId: attemptId,
                            exerciseId: exercise.exerciseId,
                            setId: projectedSet.id
                        )
                    }
                }
                Button("Remove set") {
                    Task {
                        _ = await workoutManager.offlineWorkout?.removeSet(
                            attemptId: attemptId,
                            exerciseId: exercise.exerciseId,
                            setId: projectedSet.id
                        )
                    }
                }
            }
        }
    }

    private func makeCorrectionTarget() -> WatchOfflineCorrectionTarget {
        WatchOfflineCorrectionTarget(
            attemptId: attemptId ?? state.activeAttemptId ?? "",
            exerciseId: exercise.exerciseId,
            setId: projectedSet.id,
            setNumber: projectedSet.setNumber,
            weight: projectedSet.actualWeight ?? projectedSet.targetWeight,
            reps: projectedSet.actualReps ?? projectedSet.targetReps,
            unit: projectedSet.weightUnit ?? exercise.weightUnit
        )
    }
}

struct WatchOfflineCorrectionSheet: View {
    @EnvironmentObject var workoutManager: WorkoutManager
    @Environment(\.dismiss) private var dismiss
    let target: WatchOfflineCorrectionTarget

    @State private var weight: Double
    @State private var reps: Double
    @State private var attempted = false

    init(target: WatchOfflineCorrectionTarget) {
        self.target = target
        _weight = State(initialValue: target.weight)
        _reps = State(initialValue: Double(target.reps))
    }

    private var state: WatchOfflineWorkoutState {
        workoutManager.offlineState
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text("Correct Set \(target.setNumber)")
                    .font(.headline)
                WatchOfflineActualAdjuster(
                    title: "Weight (\(target.unit ?? "lb"))",
                    value: $weight,
                    step: 2.5,
                    range: 0...2000
                )
                WatchOfflineActualAdjuster(
                    title: "Reps",
                    value: $reps,
                    step: 1,
                    range: 0...999
                )
                if attempted, let saveError = state.saveError {
                    Text(saveError)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Button(state.activeIsLocalWriter ? "Save Correction" : "Send correction") {
                    saveCorrection()
                }
                .buttonStyle(.borderedProminent)
                .disabled(state.isSaving)
                Button("Unlog Set") {
                    unlog()
                }
                .buttonStyle(.bordered)
                .disabled(state.isSaving)
                Button("Cancel", role: .cancel) {
                    dismiss()
                }
            }
            .padding(.horizontal)
        }
    }

    private func saveCorrection() {
        attempted = true
        let actualReps = max(0, Int(reps.rounded()))
        let actualWeight = weight
        Task {
            let saved = await workoutManager.offlineWorkout?.correctSet(
                attemptId: target.attemptId,
                exerciseId: target.exerciseId,
                setId: target.setId,
                reps: actualReps,
                weight: actualWeight
            ) ?? false
            if saved { dismiss() }
        }
    }

    private func unlog() {
        attempted = true
        Task {
            let saved = await workoutManager.offlineWorkout?.unlogSet(
                attemptId: target.attemptId,
                exerciseId: target.exerciseId,
                setId: target.setId
            ) ?? false
            if saved { dismiss() }
        }
    }
}

struct WatchOfflineRestCard: View {
    let rest: WatchOfflineRestPresentation
    let onDismiss: () -> Void
    @State private var previousRemaining: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(rest.isExpired ? "Go!" : "Rest")
                    .font(.headline)
                Spacer(minLength: 0)
                Text(rest.isExpired ? "Ready" : WatchOfflineFormatting.duration(Double(rest.remainingSeconds)))
                    .font(.system(.title3, design: .rounded))
                    .monospacedDigit()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(rest.isExpired ? "Rest complete. Ready" : "Rest \(rest.remainingSeconds) seconds remaining")
            if let name = rest.exerciseName, !name.isEmpty {
                Text(name)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if rest.isExpired {
                Button("Ready") {
                    onDismiss()
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(8)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .onAppear {
            previousRemaining = rest.remainingSeconds
        }
        .onChange(of: rest.remainingSeconds) { _, newValue in
            if let previousRemaining, previousRemaining > 0, newValue == 0 {
                WKInterfaceDevice.current().play(.notification)
            }
            previousRemaining = newValue
        }
    }
}
