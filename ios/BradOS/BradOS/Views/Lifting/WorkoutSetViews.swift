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
    let isEditable: Bool
    let localEdits: [String: SetEditState]
    let onSetEdited: (String, Double, Int, EditedField) -> Void
    let onLogSet: (WorkoutSet) -> Void
    let onUnlogSet: (WorkoutSet) -> Void
    let onSkipSet: (WorkoutSet) -> Void
    let onAddSet: () -> Void
    let onRemoveSet: () -> Void
    let onRetryPreviousSession: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var isComparisonExpanded = false
    @State private var showingComparisonSheet = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(exercise.exerciseName)
                        .font(.headline)
                        .foregroundColor(Theme.textPrimary)

                    Text("Rest: \(exercise.formattedRestTime)")
                        .font(.caption)
                        .foregroundColor(Theme.textSecondary)

                    previousSessionDisclosure
                }

                Spacer()

                GenericBadge(
                    text: "\(completedSets)/\(exercise.totalSets) sets",
                    color: completedSets == exercise.totalSets ? Theme.success : Theme.interactivePrimary
                )
            }

            Divider()
                .background(Theme.divider)

            if isComparisonExpanded && !dynamicTypeSize.isAccessibilitySize {
                ViewThatFits(in: .horizontal) {
                    setTable(showsPreviousColumn: true)
                        .frame(minWidth: 300, alignment: .leading)

                    VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
                        Button("View previous session in a sheet") {
                            showingComparisonSheet = true
                        }
                        .font(.subheadline)
                        .foregroundColor(Theme.interactivePrimary)
                        .frame(minHeight: 44)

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
                        .font(.subheadline)
                        .foregroundColor(Theme.interactivePrimary)
                    }
                    .frame(minHeight: 44)

                    Spacer()

                    if canRemoveSet {
                        Button(action: onRemoveSet) {
                            HStack {
                                Image(systemName: "minus")
                                Text("Remove Set")
                            }
                            .font(.subheadline)
                            .foregroundColor(Theme.destructive)
                        }
                        .frame(minHeight: 44)
                    }
                }
            }
        }
        .daymarkSection(padding: Theme.Spacing.space4)
        .sheet(isPresented: $showingComparisonSheet) {
            PreviousExerciseSessionSheet(
                exercise: exercise,
                currentWorkoutId: currentWorkoutID,
                state: previousSessionState,
                onRetry: onRetryPreviousSession
            )
        }
    }

    private var previousSessionDisclosure: some View {
        Button {
            if dynamicTypeSize.isAccessibilitySize {
                showingComparisonSheet = true
            } else {
                isComparisonExpanded.toggle()
            }
        } label: {
            HStack(alignment: .top, spacing: Theme.Spacing.space2) {
                Text(disclosureSummary)
                    .font(.caption)
                    .foregroundColor(Theme.textSecondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .monospacedDigit()

                Spacer(minLength: 0)

                Image(systemName: dynamicTypeSize.isAccessibilitySize ? "arrow.up.right.and.arrow.down.left" : (isComparisonExpanded ? "chevron.up" : "chevron.down"))
                    .font(.caption.weight(.semibold))
                    .foregroundColor(Theme.interactivePrimary)
                    .padding(.top, 2)
            }
            .contentShape(Rectangle())
            .frame(minHeight: 44, alignment: .leading)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("previous-session-disclosure-\(exercise.exerciseId)")
        .accessibilityLabel(disclosureSummary)
        .accessibilityValue(isComparisonExpanded ? "Expanded" : "Collapsed")
        .accessibilityHint(
            dynamicTypeSize.isAccessibilitySize
                ? "Opens the previous-session comparison in a sheet."
                : "Shows the previous completed session beside today's sets."
        )
    }

    private var disclosureSummary: String {
        if let session = validPreviousSession {
            guard let previousSet = session.latestRecordedSet,
                  let weight = previousSet.actualWeight,
                  let reps = previousSet.actualReps else {
                return "Last completed: no sets recorded"
            }
            return "Last completed: \(formatWeight(weight)) lbs × \(reps) reps"
        }
        if previousSessionState.isUnavailable {
            if let lastSet {
                return "Last completed: comparison unavailable; last recorded \(formatWeight(lastSet.weight)) lbs × \(lastSet.reps) reps"
            }
            return "Last completed: comparison unavailable"
        }
        if previousSessionState.isLoading {
            return lastSet.map {
                "Last completed: loading; last recorded \(formatWeight($0.weight)) lbs × \($0.reps) reps"
            } ?? "Last completed: loading"
        }
        return "Last completed: no previous session"
    }

    private var validPreviousSession: PreviousExerciseSession? {
        guard let session = previousSessionState.session,
              session.exerciseId == exercise.exerciseId,
              session.workoutId != currentWorkoutID else { return nil }
        return session
    }

    @ViewBuilder
    private func setTable(showsPreviousColumn: Bool) -> some View {
        VStack(spacing: Theme.Spacing.space2) {
            if showsPreviousColumn {
                previousSessionStatus
            }

            HStack(spacing: showsPreviousColumn ? Theme.Spacing.space1 : Theme.Spacing.space2) {
                Text("Set")
                    .frame(width: 40)
                if showsPreviousColumn {
                    Text("Previous\n(lbs × reps)")
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: 84)
                }
                Text("Weight")
                    .frame(maxWidth: .infinity, minHeight: 32)
                Text("Reps")
                    .frame(maxWidth: .infinity, minHeight: 32)
                Text("")
                    .frame(width: 44)
            }
            .font(.caption)
            .foregroundColor(Theme.textSecondary)

            if !exercise.warmupSets.isEmpty {
                ForEach(exercise.warmupSets) { warmup in
                    WarmupSetRow(warmupSet: warmup, showsPreviousColumn: showsPreviousColumn)
                }

                Divider()
                    .background(Theme.divider)
                    .padding(.vertical, 2)
            }

            ForEach(exercise.sets.sorted { $0.setNumber < $1.setNumber }, id: \.id) { workoutSet in
                SetRow(
                    workoutSet: workoutSet,
                    isEditable: isEditable,
                    canLog: canLogSet(workoutSet),
                    localEdit: localEdits[workoutSet.id],
                    showsPreviousColumn: showsPreviousColumn,
                    previousSet: validPreviousSession?.set(forNumber: workoutSet.setNumber),
                    onEdited: { weight, reps, editedField in
                        onSetEdited(workoutSet.id, weight, reps, editedField)
                    },
                    onLog: { onLogSet(workoutSet) },
                    onUnlog: { onUnlogSet(workoutSet) },
                    onSkip: { onSkipSet(workoutSet) }
                )
            }

            if showsPreviousColumn, let session = validPreviousSession {
                let currentSetNumbers = Set(exercise.sets.map(\.setNumber))
                let previousOnlySetNumbers = session
                    .alignedSetNumbers(with: Array(currentSetNumbers))
                    .filter { !currentSetNumbers.contains($0) }
                ForEach(previousOnlySetNumbers, id: \.self) { setNumber in
                    if let previousSet = session.set(forNumber: setNumber) {
                        PreviousOnlySetRow(set: previousSet)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var previousSessionStatus: some View {
        if let session = validPreviousSession {
            VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                Text("Previous session · \(session.sessionDate.formatted(date: .abbreviated, time: .omitted))")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(Theme.textPrimary)
                    .accessibilityIdentifier("previous-session-date")
                if previousSessionState.isUnavailable {
                    Text("Refresh failed; showing the saved comparison from this session.")
                        .font(.caption)
                        .foregroundColor(Theme.textSecondary)
                } else if previousSessionState.isLoading {
                    Text("Refreshing saved comparison…")
                        .font(.caption)
                        .foregroundColor(Theme.textSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if previousSessionState.isLoading {
            Text("Loading previous session…")
                .font(.caption)
                .foregroundColor(Theme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if previousSessionState.isUnavailable {
            VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                Text("Previous-session comparison is unavailable.")
                    .font(.caption)
                    .foregroundColor(Theme.textSecondary)
                Button("Try again", action: onRetryPreviousSession)
                    .font(.caption.weight(.semibold))
                    .foregroundColor(Theme.interactivePrimary)
                    .frame(minHeight: 44)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text("No previous completed session for this exercise.")
                .font(.caption)
                .foregroundColor(Theme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var completedSets: Int {
        exercise.sets.filter { $0.status == .completed }.count
    }

    private var canRemoveSet: Bool {
        exercise.sets.count > 1 && exercise.sets.contains { $0.status == .pending }
    }

    private func formatWeight(_ weight: Double) -> String {
        let formattedWeight = String(weight)
        guard !formattedWeight.hasSuffix(".0") else {
            return String(formattedWeight.dropLast(2))
        }
        return formattedWeight
    }

    /// Determines if a set can be logged - only the first pending set can be logged
    private func canLogSet(_ workoutSet: WorkoutSet) -> Bool {
        guard workoutSet.status == .pending else { return false }
        let firstPendingSetNumber = exercise.sets
            .filter { $0.status == .pending }
            .map(\.setNumber)
            .min()
        return workoutSet.setNumber == firstPendingSetNumber
    }
}

/// Row displaying a single set with edit and action capabilities
struct SetRow: View {
    let workoutSet: WorkoutSet
    let isEditable: Bool
    let canLog: Bool
    let localEdit: SetEditState?
    let showsPreviousColumn: Bool
    let previousSet: PreviousExerciseSet?
    let onEdited: (Double, Int, EditedField) -> Void
    let onLog: () -> Void
    let onUnlog: () -> Void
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

                Text("\(workoutSet.setNumber)")
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundColor(workoutSet.status == .pending ? Theme.textPrimary : Theme.textOnAccent)
                    .monospacedDigit()
            }
            .frame(width: 40)

            if showsPreviousColumn {
                Text(previousSet?.comparisonText ?? "—")
                    .font(.caption)
                    .foregroundColor(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: 84)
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
                .monospacedDigit()
                .padding(Theme.Spacing.space2)
                .frame(height: Theme.Dimensions.inputHeight)
                .background(inputBackground)
                .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.md, style: .continuous))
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
                .monospacedDigit()
                .padding(Theme.Spacing.space2)
                .frame(height: Theme.Dimensions.inputHeight)
                .background(inputBackground)
                .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.md, style: .continuous))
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
        .opacity(workoutSet.status == .skipped ? 0.5 : (workoutSet.status == .completed ? 0.8 : 1))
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

    private var canEdit: Bool {
        isEditable && workoutSet.status == .pending
    }

    @ViewBuilder
    private var actionButton: some View {
        if workoutSet.status == .pending && isEditable && canLog {
            Button(action: onLog) {
                Image(systemName: "circle")
                    .font(.title2)
                    .foregroundColor(Theme.textSecondary)
            }
            .accessibilityLabel("Log set \(workoutSet.setNumber)")
            .accessibilityIdentifier("workout-set-\(workoutSet.id)-log")
            .frame(width: 44)
        } else if workoutSet.status == .pending && isEditable && !canLog {
            // Show disabled circle for pending sets that can't be logged yet
            Image(systemName: "circle")
                .font(.title2)
                .foregroundColor(Theme.textSecondary.opacity(0.3))
                .frame(width: 44)
        } else if workoutSet.status == .completed {
            Button(
                action: { showingActions = true },
                label: {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title2)
                        .foregroundColor(Theme.success)
                }
            )
            .frame(width: 44)
        } else if workoutSet.status == .skipped {
            Image(systemName: "forward.fill")
                .font(.caption)
                .foregroundColor(Theme.neutral)
                .frame(width: 44)
        } else {
            Spacer()
                .frame(width: 44)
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

                Text("W")
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundColor(Theme.textSecondary)
            }
            .frame(width: 40)

            if showsPreviousColumn {
                Text("Warm-up")
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: 84)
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
                .frame(width: 44)
        }
        .font(.subheadline)
        .foregroundColor(Theme.textSecondary)
        .opacity(0.6)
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
    .preferredColorScheme(.dark)
    .background(AuroraBackground().ignoresSafeArea())
}
