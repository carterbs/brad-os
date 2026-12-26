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

struct PreviousOnlySetRow: View {
    let set: PreviousExerciseSet

    var body: some View {
        HStack(spacing: Theme.Spacing.space1) {
            Text("\(set.setNumber)")
                .font(.caption)
                .fontWeight(.medium)
                .monospacedDigit()
                .frame(width: 40)
                .frame(minHeight: Theme.Dimensions.inputHeight)

            Text(set.comparisonText)
                .font(.caption)
                .foregroundColor(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 84)
                .accessibilityLabel("Set \(set.setNumber) previous: \(set.comparisonText)")

            Text("—")
                .frame(maxWidth: .infinity, minHeight: Theme.Dimensions.inputHeight)
                .accessibilityLabel("No current weight for set \(set.setNumber)")
            Text("—")
                .frame(maxWidth: .infinity, minHeight: Theme.Dimensions.inputHeight)
                .accessibilityLabel("No current reps for set \(set.setNumber)")
            Spacer()
                .frame(width: 44)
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
                        Text("Completed \(session.sessionDate.formatted(date: .long, time: .omitted))")
                            .font(.subheadline)
                            .foregroundColor(Theme.textSecondary)
                            .accessibilityIdentifier("previous-session-date")

                        if state.isUnavailable {
                            Text("Refresh failed. Showing the saved comparison from this session.")
                                .font(.subheadline)
                                .foregroundColor(Theme.textSecondary)
                        }

                        ForEach(setNumbers, id: \.self) { number in
                            comparisonRow(number: number, session: session)
                        }
                    } else if state.isLoading {
                        ProgressView("Loading previous session…")
                            .frame(maxWidth: .infinity, minHeight: 120)
                    } else if state.isUnavailable {
                        ContentUnavailableView(
                            "Comparison unavailable",
                            systemImage: "arrow.clockwise.circle",
                            description: Text("Previous-session history could not be loaded.")
                        )
                        Button("Try again", action: onRetry)
                            .buttonStyle(SecondaryButtonStyle())
                            .frame(minHeight: 44)
                    } else {
                        ContentUnavailableView(
                            "No previous session",
                            systemImage: "figure.strengthtraining.traditional",
                            description: Text("There is no completed session for this exercise yet.")
                        )
                    }
                }
                .padding(Theme.Spacing.space4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Theme.Background.base)
            .navigationTitle("Previous session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .frame(minWidth: 44, minHeight: 44)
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
                .font(.headline)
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
                .font(.caption)
                .foregroundColor(Theme.textSecondary)
            Text(value)
                .font(.body)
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
