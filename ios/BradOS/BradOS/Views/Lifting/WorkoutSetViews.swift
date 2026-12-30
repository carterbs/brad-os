import SwiftUI
import BradOSCore

/// Local state for editing a set before logging
struct SetEditState: Equatable {
    var weight: Double
    var reps: Double
}

/// Indicates which field was edited (for cascading)
enum EditedField {
    case weight
    case reps
}

/// Card displaying an exercise with its sets
struct ExerciseCard: View {
    let exercise: WorkoutExercise
    let lastSet: HistorySet?
    let currentWorkoutID: String
    let previousSessionState: PreviousSessionReferenceState
    let equipmentSetup: EquipmentSetupPresentation?
    let isEditable: Bool
    let isCompletedWorkout: Bool
    let localEdits: [String: SetEditState]
    let onSetEdited: (String, Double, Int, EditedField) -> Void
    let onLogSet: (WorkoutSet) -> Void
    let onUnlogSet: (WorkoutSet) -> Void
    let onCorrectSet: (WorkoutSet) -> Void
    let onSkipSet: (WorkoutSet) -> Void
    let onAddSet: () -> Void
    let onRemoveSet: () -> Void
    let onRetryPreviousSession: () -> Void
    let onEquipmentSetupTapped: () -> Void

    @Environment(\.dynamicTypeSize) var dynamicTypeSize
    @State var isComparisonExpanded = false
    @State var showingComparisonSheet = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(exercise.exerciseName)
                        .font(Theme.Font.headline)
                        .foregroundColor(Theme.textPrimary)
                        .accessibilityIdentifier("exercise-name-\(exercise.exerciseId)")

                    Text("Rest: \(exercise.formattedRestTime)")
                        .font(Theme.Font.caption)
                        .foregroundColor(Theme.textSecondary)

                    previousSessionDisclosure
                }

                Spacer()

                GenericBadge(
                    text: "\(completedSets)/\(exercise.totalSets) sets",
                    color: completedSets == exercise.totalSets ? Theme.success : Theme.interactivePrimary,
                    fill: completedSets == exercise.totalSets ? Theme.successFill : Theme.infoFill
                )
            }

            Divider()
                .background(Theme.divider)

            if !isCompletedWorkout,
               let equipmentSetup,
               equipmentSetup.setup.hasVisibleContent {
                WorkoutEquipmentSetupPreview(
                    presentation: equipmentSetup,
                    onTap: onEquipmentSetupTapped
                )
            }

            if isComparisonExpanded && !dynamicTypeSize.isAccessibilitySize {
                ViewThatFits(in: .horizontal) {
                    setTable(showsPreviousColumn: true)
                        .frame(minWidth: 300, alignment: .leading)

                    VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
                        Button("View previous session in a sheet") {
                            showingComparisonSheet = true
                        }
                        .font(Theme.Font.subheadline)
                        .foregroundColor(Theme.interactivePrimary)
                        .frame(minHeight: Theme.Dimensions.tapMin)

                        setTable(showsPreviousColumn: false)
                    }
                }
            } else {
                setTable(showsPreviousColumn: false)
            }

            if isEditable {
                HStack(spacing: Theme.Spacing.space4) {
                    Button(action: onAddSet) {
                        HStack {
                            Image(systemName: "plus")
                            Text("Add Set")
                        }
                        .font(Theme.Font.subheadline)
                        .foregroundColor(Theme.interactivePrimary)
                    }
                    .frame(minHeight: Theme.Dimensions.tapMin)

                    Spacer()

                    if canRemoveSet {
                        Button(action: onRemoveSet) {
                            HStack {
                                Image(systemName: "minus")
                                Text("Remove Set")
                            }
                            .font(Theme.Font.subheadline)
                            .foregroundColor(Theme.destructive)
                        }
                        .frame(minHeight: Theme.Dimensions.tapMin)
                    }
                }
            }
        }
        .stereoSection(padding: Theme.Spacing.space4)
        .sheet(isPresented: $showingComparisonSheet) {
            PreviousExerciseSessionSheet(
                exercise: exercise,
                currentWorkoutId: currentWorkoutID,
                state: previousSessionState,
                onRetry: onRetryPreviousSession
            )
        }
    }

    private var completedSets: Int {
        exercise.sets.filter { $0.status == .completed }.count
    }

    private var canRemoveSet: Bool {
        exercise.sets.count > 1 && exercise.sets.contains { $0.status == .pending }
    }
}

/// Row displaying a single set with edit and action capabilities
struct SetRow: View {
    let workoutSet: WorkoutSet
    let isEditable: Bool
    let canCorrectCompletedSet: Bool
    let canLog: Bool
    let localEdit: SetEditState?
    let showsPreviousColumn: Bool
    let previousSet: PreviousExerciseSet?
    let onEdited: (Double, Int, EditedField) -> Void
    let onLog: () -> Void
    let onUnlog: () -> Void
    let onCorrect: () -> Void
    let onSkip: () -> Void

    @State private var weightText: String = ""
    @State private var repsText: String = ""
    @State private var showingActions = false
    // Track if user is actively editing to avoid overwriting their input with cascaded values
    @State private var isUserEditingWeight = false
    @State private var isUserEditingReps = false

    var body: some View {
        HStack(spacing: showsPreviousColumn ? Theme.Spacing.space1 : Theme.Spacing.space2) {
            // Set number with status indicator
            ZStack {
                Circle()
                    .fill(statusColor)
                    .frame(width: 28, height: 28)
                    .overlay {
                        if workoutSet.status == .pending {
                            Circle().stroke(Theme.controlEdge, lineWidth: 1)
                        }
                    }

                Text("\(workoutSet.setNumber)")
                    .font(Theme.Font.badge)
                    .foregroundColor(workoutSet.status == .pending ? Theme.textPrimary : Theme.textOnAccent)
                    .monospacedDigit()
            }
            .frame(width: Theme.Dimensions.setNumberWidth)

            if showsPreviousColumn {
                Text(previousSet?.comparisonText ?? "—")
                    .font(Theme.Font.caption)
                    .foregroundColor(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: Theme.Dimensions.previousWidth)
                    .accessibilityLabel(
                        "Set \(workoutSet.setNumber) previous: \(previousSet?.comparisonText ?? "no previous set")"
                    )
            }

            // Weight input
            TextField("Weight", text: $weightText, onEditingChanged: { editing in
                isUserEditingWeight = editing
            })
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.center)
                .font(Theme.Font.entry)
                .foregroundColor(inputTextColor)
                .padding(.horizontal, Theme.Spacing.space1)
                .frame(minHeight: Theme.Dimensions.inputHeight)
                .background(inputBackground)
                .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.md, style: .continuous))
                .overlay {
                    if workoutSet.status == .pending {
                        RoundedRectangle(cornerRadius: Theme.CornerRadius.md, style: .continuous)
                            .stroke(Theme.controlEdge, lineWidth: 1)
                    }
                }
                .disabled(!canEdit)
                .accessibilityIdentifier("workout-set-\(workoutSet.id)-weight")
                .frame(minWidth: 48, maxWidth: .infinity)
                .onChange(of: weightText) { _, newValue in
                    if isUserEditingWeight, let weight = Double(newValue) {
                        onEdited(weight, Int(repsText) ?? workoutSet.targetReps, .weight)
                    }
                }

            // Reps input
            TextField("Reps", text: $repsText, onEditingChanged: { editing in
                isUserEditingReps = editing
            })
                .keyboardType(.numberPad)
                .multilineTextAlignment(.center)
                .font(Theme.Font.entry)
                .foregroundColor(inputTextColor)
                .padding(.horizontal, Theme.Spacing.space1)
                .frame(minHeight: Theme.Dimensions.inputHeight)
                .background(inputBackground)
                .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.md, style: .continuous))
                .overlay {
                    if workoutSet.status == .pending {
                        RoundedRectangle(cornerRadius: Theme.CornerRadius.md, style: .continuous)
                            .stroke(Theme.controlEdge, lineWidth: 1)
                    }
                }
                .disabled(!canEdit)
                .accessibilityIdentifier("workout-set-\(workoutSet.id)-reps")
                .frame(minWidth: 48, maxWidth: .infinity)
                .onChange(of: repsText) { _, newValue in
                    if isUserEditingReps, let reps = Int(newValue) {
                        onEdited(Double(weightText) ?? workoutSet.targetWeight, reps, .reps)
                    }
                }

            // Action button
            actionButton
        }
        .onAppear {
            initializeTextFields()
        }
        .onChange(of: localEdit) { _, newEdit in
            // Update text fields when localEdit changes externally (from cascading)
            // Only update if user is not actively editing this field
            if let edit = newEdit {
                if !isUserEditingWeight {
                    weightText = formatWeight(edit.weight)
                }
                if !isUserEditingReps {
                    repsText = "\(Int(edit.reps))"
                }
            }
        }
        .onChange(of: workoutSet.actualWeight) { _, newWeight in
            guard workoutSet.status == .completed, !isUserEditingWeight,
                  let newWeight else { return }
            weightText = formatWeight(newWeight)
        }
        .onChange(of: workoutSet.actualReps) { _, newReps in
            guard workoutSet.status == .completed, !isUserEditingReps,
                  let newReps else { return }
            repsText = "\(newReps)"
        }
        .confirmationDialog("Set Actions", isPresented: $showingActions) {
            if workoutSet.status == .completed {
                Button("Unlog Set") { onUnlog() }
            } else if workoutSet.status == .pending {
                Button("Skip Set", role: .destructive) { onSkip() }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var statusColor: Color {
        switch workoutSet.status {
        case .completed: return Theme.success
        case .skipped: return Theme.neutral
        case .pending: return Theme.Background.surface
        }
    }

    private var inputBackground: Color {
        workoutSet.status == .pending ? Theme.Background.surface : Color.clear
    }

    private var inputTextColor: Color {
        workoutSet.status == .skipped ? Theme.textSecondary : Theme.textPrimary
    }

    private var canEdit: Bool {
        isEditable && workoutSet.status == .pending
    }

    @ViewBuilder
    private var actionButton: some View {
        if workoutSet.status == .pending && isEditable && canLog {
            Button(action: onLog) {
                Image(systemName: "circle")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundColor(Theme.textSecondary)
            }
            .accessibilityLabel("Log set \(workoutSet.setNumber)")
            .accessibilityIdentifier("workout-set-\(workoutSet.id)-log")
            .frame(width: Theme.Dimensions.actionWidth)
            .accessibilityIdentifier("set-log-\(workoutSet.id)")
        } else if workoutSet.status == .pending && isEditable && !canLog {
            // Show disabled circle for pending sets that can't be logged yet
            Image(systemName: "circle")
                .font(.system(size: 24, weight: .medium))
                .foregroundColor(Theme.textTertiary)
                .frame(width: Theme.Dimensions.actionWidth)
        } else if workoutSet.status == .completed && canCorrectCompletedSet &&
            workoutSet.actualReps != nil && workoutSet.actualWeight != nil {
            Button(action: onCorrect) {
                Image(systemName: "pencil.circle.fill")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundColor(Theme.interactivePrimary)
            }
            .accessibilityLabel("Correct set")
            .accessibilityIdentifier("correct-set-\(workoutSet.id)")
            .frame(width: Theme.Dimensions.actionWidth)
        } else if workoutSet.status == .completed {
            Button(
                action: { showingActions = true },
                label: {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 24, weight: .medium))
                        .foregroundColor(Theme.success)
                }
            )
            .frame(width: Theme.Dimensions.actionWidth)
            .accessibilityLabel("Actions for set \(workoutSet.setNumber)")
            .accessibilityIdentifier("workout.set.actions.\(workoutSet.id)")
        } else if workoutSet.status == .skipped {
            Image(systemName: "forward.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(Theme.neutral)
                .frame(width: Theme.Dimensions.actionWidth)
        } else {
            Spacer()
                .frame(width: Theme.Dimensions.actionWidth)
        }
    }

    private func initializeTextFields() {
        // Use local edit if available, otherwise use actual (for completed) or target values
        if let edit = localEdit {
            weightText = formatWeight(edit.weight)
            repsText = "\(Int(edit.reps))"
        } else if workoutSet.status == .completed {
            weightText = formatWeight(workoutSet.actualWeight ?? workoutSet.targetWeight)
            repsText = "\(workoutSet.actualReps ?? workoutSet.targetReps)"
        } else {
            weightText = formatWeight(workoutSet.targetWeight)
            repsText = "\(workoutSet.targetReps)"
        }
    }

    private func formatWeight(_ weight: Double) -> String {
        if weight.truncatingRemainder(dividingBy: 1) == 0 {
            return "\(Int(weight))"
        }
        return String(format: "%.1f", weight)
    }
}

/// Row displaying a warm-up set (non-interactive visual reminder)
struct WarmupSetRow: View {
    let warmupSet: WarmupSet
    let showsPreviousColumn: Bool

    var body: some View {
        HStack(spacing: showsPreviousColumn ? Theme.Spacing.space1 : Theme.Spacing.space2) {
            // "W" badge instead of set number
            ZStack {
                Circle()
                    .fill(Theme.Background.surface)
                    .frame(width: 28, height: 28)
                    .overlay(Circle().stroke(Theme.controlEdge, lineWidth: 1))

                Text("W")
                    .font(Theme.Font.badge)
                    .foregroundColor(Theme.textSecondary)
            }
            .frame(width: Theme.Dimensions.setNumberWidth)

            if showsPreviousColumn {
                Text("Warm-up")
                    .font(Theme.Font.caption)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: Theme.Dimensions.previousWidth)
                    .frame(minHeight: Theme.Dimensions.inputHeight)
                    .accessibilityLabel("Warm-up set, not included in previous-session comparison")
            }

            // Weight (read-only)
            Text(formatWeight(warmupSet.targetWeight))
                .frame(maxWidth: .infinity)
                .padding(Theme.Spacing.space2)
                .monospacedDigit()

            // Reps (read-only)
            Text("\(warmupSet.targetReps)")
                .frame(maxWidth: .infinity)
                .padding(Theme.Spacing.space2)
                .monospacedDigit()

            // Empty action column
            Spacer()
                .frame(width: Theme.Dimensions.actionWidth)
        }
        .font(Theme.Font.detail)
        .foregroundColor(Theme.textSecondary)
    }

    private func formatWeight(_ weight: Double) -> String {
        if weight.truncatingRemainder(dividingBy: 1) == 0 {
            return "\(Int(weight))"
        }
        return String(format: "%.1f", weight)
    }
}

#Preview {
    NavigationStack {
        WorkoutView(workoutId: "1")
    }
    .environment(\.apiClient, MockAPIClient())
    .preferredColorScheme(.light)
    .background(AppBackground().ignoresSafeArea())
}

/// Allows correcting the measured values of one completed workout set.
struct CompletedSetCorrectionSheet: View {
    let set: WorkoutSet
    let onSave: (Int, Double) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var repsText: String
    @State private var weightText: String
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(set: WorkoutSet, onSave: @escaping (Int, Double) async throws -> Void) {
        self.set = set
        self.onSave = onSave
        _repsText = State(initialValue: String(set.actualReps ?? set.targetReps))
        _weightText = State(initialValue: Self.formattedWeight(set.actualWeight ?? set.targetWeight))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Set \(set.setNumber)") {
                    TextField("Reps", text: $repsText)
                        .keyboardType(.numberPad)
                        .modifier(StereoFieldModifier())
                        .accessibilityIdentifier("completed-set-reps")
                    TextField("Weight (lbs)", text: $weightText)
                        .keyboardType(.decimalPad)
                        .modifier(StereoFieldModifier())
                        .accessibilityIdentifier("completed-set-weight")
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(Theme.Font.footnote)
                        .foregroundColor(Theme.destructive)
                        .accessibilityIdentifier("completed-set-error")
                }
            }
            .stereoFormChrome()
            .navigationTitle("Correct Set")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save Correction") {
                        Task { await saveCorrection() }
                    }
                    .disabled(isSaving)
                    .accessibilityIdentifier("save-set-correction")
                }
            }
        }
    }

    @MainActor
    private func saveCorrection() async {
        guard !isSaving else { return }
        guard let reps = Int(repsText), reps >= 0 else {
            errorMessage = "Enter a whole number of reps that is zero or greater."
            return
        }
        guard let weight = Double(weightText), weight.isFinite, weight >= 0 else {
            errorMessage = "Enter a valid weight that is zero or greater."
            return
        }

        isSaving = true
        errorMessage = nil
        do {
            try await onSave(reps, weight)
            dismiss()
        } catch {
            errorMessage = "Could not save the correction. Your draft is still here. Try again."
            isSaving = false
        }
    }

    private static func formattedWeight(_ weight: Double) -> String {
        let formatted = String(weight)
        guard formatted.hasSuffix(".0") else { return formatted }
        return String(formatted.dropLast(2))
    }
}
