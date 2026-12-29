import SwiftUI
import BradOSCore

struct PreviousSessionReferenceState: Equatable {
    private(set) var session: PreviousExerciseSession?
    private(set) var isUnavailable = false
    private(set) var isLoading = true

    mutating func beginLoading() {
        isLoading = true
        isUnavailable = false
    }

    mutating func receive(
        _ session: PreviousExerciseSession?,
        for exerciseId: String,
        excluding workoutId: String
    ) {
        if let session, session.exerciseId == exerciseId, session.workoutId != workoutId {
            self.session = session
        } else {
            self.session = nil
        }
        isUnavailable = false
        isLoading = false
    }

    mutating func markUnavailable() {
        isUnavailable = true
        isLoading = false
    }
}

enum ExerciseSetComparisonRow: Identifiable {
    enum ID: Hashable {
        case currentSet(String)
        case previousOnlySet(Int)
    }

    case currentSet(WorkoutSet)
    case previousOnlySet(PreviousExerciseSet)

    var id: ID {
        switch self {
        case .currentSet(let set): .currentSet(set.id)
        case .previousOnlySet(let set): .previousOnlySet(set.setNumber)
        }
    }

    var setNumber: Int {
        switch self {
        case .currentSet(let set): set.setNumber
        case .previousOnlySet(let set): set.setNumber
        }
    }
}

func alignedExerciseSetComparisonRows(
    currentSets: [WorkoutSet],
    previousSession: PreviousExerciseSession?,
    showsPreviousColumn: Bool
) -> [ExerciseSetComparisonRow] {
    let currentRows = currentSets.map(ExerciseSetComparisonRow.currentSet)
    guard showsPreviousColumn, let previousSession else {
        return currentRows.sorted { $0.setNumber < $1.setNumber }
    }

    let currentSetNumbers = Set(currentSets.map(\.setNumber))
    let previousOnlyRows = previousSession.sets
        .filter { !currentSetNumbers.contains($0.setNumber) }
        .map(ExerciseSetComparisonRow.previousOnlySet)

    return (currentRows + previousOnlyRows)
        .sorted { $0.setNumber < $1.setNumber }
}

struct PreviousOnlySetRow: View {
    let set: PreviousExerciseSet

    var body: some View {
        HStack(spacing: Theme.Spacing.space1) {
            Text("\(set.setNumber)")
                .font(Theme.Font.caption)
                .fontWeight(.medium)
                .monospacedDigit()
                .frame(width: Theme.Dimensions.setNumberWidth)
                .frame(minHeight: Theme.Dimensions.inputHeight)

            Text(set.comparisonText)
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: Theme.Dimensions.previousWidth)
                .accessibilityLabel("Set \(set.setNumber) previous: \(set.comparisonText)")

            Text("—")
                .frame(maxWidth: .infinity, minHeight: Theme.Dimensions.inputHeight)
                .accessibilityLabel("No current weight for set \(set.setNumber)")
            Text("—")
                .frame(maxWidth: .infinity, minHeight: Theme.Dimensions.inputHeight)
                .accessibilityLabel("No current reps for set \(set.setNumber)")
            Spacer()
                .frame(width: Theme.Dimensions.actionWidth)
        }
        .foregroundColor(Theme.textTertiary)
    }
}

struct PreviousExerciseSessionSheet: View {
    let exercise: WorkoutExercise
    let currentWorkoutId: String
    let state: PreviousSessionReferenceState
    let onRetry: () -> Void

    @Environment(\.dismiss) private var dismiss

    private var session: PreviousExerciseSession? {
        guard let session = state.session,
              session.exerciseId == exercise.exerciseId,
              session.workoutId != currentWorkoutId else { return nil }
        return session
    }

    private var setNumbers: [Int] {
        guard let session else { return exercise.sets.map(\.setNumber).sorted() }
        return session.alignedSetNumbers(with: exercise.sets.map(\.setNumber))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
                    if let session {
                        Text(session.sessionDate.formatted(date: .long, time: .omitted))
                            .font(Theme.Font.subheadline)
                            .foregroundColor(Theme.textSecondary)
                            .accessibilityIdentifier("previous-session-date")

                        if state.isUnavailable {
                            Text("Refresh failed. Showing the saved comparison from this session.")
                                .font(Theme.Font.subheadline)
                                .foregroundColor(Theme.textSecondary)
                        }

                        ForEach(setNumbers, id: \.self) { number in
                            comparisonRow(number: number, session: session)
                        }
                    } else if state.isLoading {
                        ProgressView("Loading last logged sets…")
                            .frame(maxWidth: .infinity, minHeight: 120)
                    } else if state.isUnavailable {
                        ContentUnavailableView(
                            "Comparison unavailable",
                            systemImage: "arrow.clockwise.circle",
                            description: Text("Previous sets could not be loaded.")
                        )
                        Button("Try again", action: onRetry)
                            .buttonStyle(SecondaryButtonStyle())
                            .frame(minHeight: Theme.Dimensions.tapMin)
                    } else {
                        ContentUnavailableView(
                            "No previous logged sets",
                            systemImage: "figure.strengthtraining.traditional",
                            description: Text("No working sets have been logged for this exercise in a prior workout.")
                        )
                    }
                }
                .padding(Theme.Spacing.space4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Theme.Background.base)
            .navigationTitle("Last logged sets")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .frame(minWidth: Theme.Dimensions.tapMin, minHeight: Theme.Dimensions.tapMin)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .accessibilityIdentifier("previous-session-sheet")
    }

    private func comparisonRow(number: Int, session: PreviousExerciseSession) -> some View {
        let previous = session.set(forNumber: number)?.comparisonText ?? "—"
        let current = exercise.sets.first { $0.setNumber == number }

        return VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            Text("Set \(number)")
                .font(Theme.Font.headline)
                .foregroundColor(Theme.textPrimary)
            HStack(alignment: .top, spacing: Theme.Spacing.space4) {
                valueColumn(title: "Previous (lbs × reps)", value: previous)
                valueColumn(title: "Today", value: todayValue(current))
            }
        }
        .padding(Theme.Spacing.space3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Background.surface)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.md, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private func valueColumn(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
            Text(title)
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)
            Text(value)
                .font(Theme.Font.body)
                .foregroundColor(Theme.textPrimary)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func todayValue(_ set: WorkoutSet?) -> String {
        guard let set else { return "—" }
        switch set.status {
        case .completed:
            guard let weight = set.actualWeight, let reps = set.actualReps else {
                return "Completed; values unavailable"
            }
            return "Actual \(formattedWeight(weight)) lbs × \(reps)"
        case .pending:
            return "Target \(formattedWeight(set.targetWeight)) lbs × \(set.targetReps) · Pending"
        case .skipped:
            return "Skipped"
        }
    }

    private func formattedWeight(_ weight: Double) -> String {
        let value = String(weight)
        return value.hasSuffix(".0") ? String(value.dropLast(2)) : value
    }
}

extension ExerciseCard {
    var previousSessionDisclosure: some View {
        Button {
            if dynamicTypeSize.isAccessibilitySize {
                showingComparisonSheet = true
            } else {
                isComparisonExpanded.toggle()
            }
        } label: {
            HStack(alignment: .top, spacing: Theme.Spacing.space2) {
                Text(disclosureSummary)
                    .font(Theme.Font.caption)
                    .foregroundColor(Theme.textSecondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .monospacedDigit()

                Spacer(minLength: 0)

                Image(systemName: dynamicTypeSize.isAccessibilitySize ? "arrow.up.right.and.arrow.down.left" : (isComparisonExpanded ? "chevron.up" : "chevron.down"))
                    .font(.system(.caption2).weight(.semibold))
                    .foregroundColor(Theme.interactivePrimary)
                    .padding(.top, 2)
            }
            .contentShape(Rectangle())
            .frame(minHeight: Theme.Dimensions.tapMin, alignment: .leading)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("previous-session-disclosure-\(exercise.exerciseId)")
        .accessibilityLabel(disclosureSummary)
        .accessibilityValue(isComparisonExpanded ? "Expanded" : "Collapsed")
        .accessibilityHint(
            dynamicTypeSize.isAccessibilitySize
                ? "Opens the comparison in a sheet."
                : "Shows the last logged sets beside today's sets."
        )
    }

    @ViewBuilder
    func setTable(showsPreviousColumn: Bool) -> some View {
        VStack(spacing: Theme.Spacing.space2) {
            if showsPreviousColumn {
                previousSessionStatus
            }

            HStack(spacing: showsPreviousColumn ? Theme.Spacing.space1 : Theme.Spacing.space2) {
                Text("Set")
                    .frame(width: Theme.Dimensions.setNumberWidth)
                if showsPreviousColumn {
                    Text("Previous\n(lbs × reps)")
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: Theme.Dimensions.previousWidth)
                }
                Text("Weight")
                    .frame(maxWidth: .infinity, minHeight: 32)
                Text("Reps")
                    .frame(maxWidth: .infinity, minHeight: 32)
                Text("")
                    .frame(width: Theme.Dimensions.actionWidth)
            }
            .font(Theme.Font.caption)
            .foregroundColor(Theme.textSecondary)

            if !exercise.warmupSets.isEmpty {
                ForEach(exercise.warmupSets) { warmup in
                    WarmupSetRow(warmupSet: warmup, showsPreviousColumn: showsPreviousColumn)
                }

                Divider()
                    .background(Theme.divider)
                    .padding(.vertical, 2)
            }

            ForEach(alignedExerciseSetComparisonRows(
                currentSets: exercise.sets,
                previousSession: validPreviousSession,
                showsPreviousColumn: showsPreviousColumn
            )) { row in
                switch row {
                case .currentSet(let workoutSet):
                    SetRow(
                        workoutSet: workoutSet,
                        isEditable: isEditable,
                        canCorrectCompletedSet: isCompletedWorkout,
                        canLog: canLogSet(workoutSet),
                        localEdit: localEdits[workoutSet.id],
                        showsPreviousColumn: showsPreviousColumn,
                        previousSet: validPreviousSession?.set(forNumber: workoutSet.setNumber),
                        onEdited: { weight, reps, editedField in
                            onSetEdited(workoutSet.id, weight, reps, editedField)
                        },
                        onLog: { onLogSet(workoutSet) },
                        onUnlog: { onUnlogSet(workoutSet) },
                        onCorrect: { onCorrectSet(workoutSet) },
                        onSkip: { onSkipSet(workoutSet) }
                    )
                case .previousOnlySet(let previousSet):
                    PreviousOnlySetRow(set: previousSet)
                }
            }
        }
    }

    private var disclosureSummary: String {
        if let session = validPreviousSession {
            guard let previousSet = session.latestRecordedSet,
                  let weight = previousSet.actualWeight,
                  let reps = previousSet.actualReps else {
                return "Last logged: no sets recorded"
            }
            return "Last logged: \(formatWeight(weight)) lbs × \(reps) reps"
        }
        if previousSessionState.isUnavailable {
            if let lastSet {
                return "Last logged: comparison unavailable; last recorded \(formatWeight(lastSet.weight)) lbs × \(lastSet.reps) reps"
            }
            return "Last logged: comparison unavailable"
        }
        if previousSessionState.isLoading {
            return lastSet.map {
                "Last logged: loading; last recorded \(formatWeight($0.weight)) lbs × \($0.reps) reps"
            } ?? "Last logged: loading"
        }
        return "Last logged: no prior logged sets"
    }

    private var validPreviousSession: PreviousExerciseSession? {
        guard let session = previousSessionState.session,
              session.exerciseId == exercise.exerciseId,
              session.workoutId != currentWorkoutID else { return nil }
        return session
    }

    @ViewBuilder
    private var previousSessionStatus: some View {
        if let session = validPreviousSession {
            VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                Text("Previous session · \(session.sessionDate.formatted(date: .abbreviated, time: .omitted))")
                    .font(Theme.Font.headline)
                    .foregroundColor(Theme.textPrimary)
                    .accessibilityIdentifier("previous-session-date")
                if previousSessionState.isUnavailable {
                    Text("Refresh failed; showing the saved comparison from this session.")
                        .font(Theme.Font.caption)
                        .foregroundColor(Theme.textSecondary)
                } else if previousSessionState.isLoading {
                    Text("Refreshing saved comparison…")
                        .font(Theme.Font.caption)
                        .foregroundColor(Theme.textSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if previousSessionState.isLoading {
            Text("Loading last logged sets…")
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if previousSessionState.isUnavailable {
            VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                Text("Comparison unavailable.")
                    .font(Theme.Font.caption)
                    .foregroundColor(Theme.textSecondary)
                Button("Try again", action: onRetryPreviousSession)
                    .font(Theme.Font.badge)
                    .foregroundColor(Theme.interactivePrimary)
                    .frame(minHeight: Theme.Dimensions.tapMin)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text("No prior logged sets for this exercise.")
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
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
