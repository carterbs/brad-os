import SwiftUI
import BradOSCore

struct WorkoutExerciseOrderEditor: View {
    let exercises: [WorkoutExercise]
    let onSave: ([String]) -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var exerciseIds: [String]
    @State private var saveError: String?

    init(exercises: [WorkoutExercise], onSave: @escaping ([String]) -> Bool) {
        self.exercises = exercises
        self.onSave = onSave
        _exerciseIds = State(initialValue: exercises.map(\.exerciseId))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Changes only this workout. Your program and future workouts keep their order.")
                        .font(.subheadline)
                        .foregroundColor(Theme.textSecondary)
                }

                Section("Session Exercise Order") {
                    ForEach(exerciseIds, id: \.self) { exerciseId in
                        orderRow(exerciseId)
                    }
                }

                if let saveError {
                    Section {
                        Text(saveError)
                            .font(.subheadline)
                            .foregroundColor(Theme.destructive)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(AuroraBackground().ignoresSafeArea())
            .navigationTitle("Session Order")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("workout-order-cancel")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Save Session Order") {
                        if onSave(exerciseIds) {
                            dismiss()
                        } else {
                            saveError = "Order wasn't saved. Your draft is still here; try again."
                        }
                    }
                    .fontWeight(.semibold)
                    .disabled(exerciseIds.count < 2 || exerciseIds == exercises.map(\.exerciseId))
                    .accessibilityIdentifier("workout-order-save")
                }
            }
        }
    }

    private func orderRow(_ exerciseId: String) -> some View {
        let index = exerciseIds.firstIndex(of: exerciseId) ?? 0
        let name = exercises.first(where: { $0.exerciseId == exerciseId })?.exerciseName ?? "Exercise"

        return HStack(spacing: Theme.Spacing.space3) {
            Text(name)
                .font(.body)
                .foregroundColor(Theme.textPrimary)
                .accessibilityIdentifier("workout-order-row-\(exerciseId)")

            Spacer()

            Button {
                move(exerciseId, by: -1)
            } label: {
                Image(systemName: "arrow.up")
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(index == 0)
            .accessibilityLabel("Move \(name) up")
            .accessibilityIdentifier("workout-order-up-\(exerciseId)")

            Button {
                move(exerciseId, by: 1)
            } label: {
                Image(systemName: "arrow.down")
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(index == exerciseIds.count - 1)
            .accessibilityLabel("Move \(name) down")
            .accessibilityIdentifier("workout-order-down-\(exerciseId)")
        }
        .foregroundColor(Theme.interactivePrimary)
    }

    private func move(_ exerciseId: String, by offset: Int) {
        guard let index = exerciseIds.firstIndex(of: exerciseId) else { return }
        let destination = index + offset
        guard exerciseIds.indices.contains(destination) else { return }
        exerciseIds.swapAt(index, destination)
        saveError = nil
    }
}

struct PlanDayExerciseOrderEditor: View {
    let planId: String
    let day: PlanDay
    let onSaved: () -> Void

    @Environment(\.apiClient) private var apiClient
    @Environment(\.dismiss) private var dismiss
    @State private var exerciseIds: [String]
    @State private var isSaving = false
    @State private var saveError: String?

    private let initialOrder: [String]

    init(planId: String, day: PlanDay, onSaved: @escaping () -> Void) {
        self.planId = planId
        self.day = day
        self.onSaved = onSaved
        let ids = (day.exercises ?? [])
            .sorted { $0.sortOrder < $1.sortOrder }
            .map(\.exerciseId)
        initialOrder = ids
        _exerciseIds = State(initialValue: ids)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("This changes the program order for future workouts. Started and completed workouts keep their order and set records.")
                        .font(.subheadline)
                        .foregroundColor(Theme.textSecondary)
                }

                Section("Program Exercise Order") {
                    ForEach(exerciseIds, id: \.self) { exerciseId in
                        orderRow(exerciseId)
                    }
                }

                if let saveError {
                    Section {
                        Text(saveError)
                            .font(.subheadline)
                            .foregroundColor(Theme.destructive)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(AuroraBackground().ignoresSafeArea())
            .navigationTitle("Program Order")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSaving)
                        .accessibilityIdentifier("program-order-cancel")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Save Program Order") {
                        Task { await saveOrder() }
                    }
                    .fontWeight(.semibold)
                    .disabled(isSaving || exerciseIds.count < 2 || exerciseIds == initialOrder)
                    .accessibilityIdentifier("program-order-save")
                }
            }
        }
    }

    private func orderRow(_ exerciseId: String) -> some View {
        let index = exerciseIds.firstIndex(of: exerciseId) ?? 0
        let exercise = day.exercises?.first(where: { $0.exerciseId == exerciseId })
        let name = exercise?.exerciseName ?? "Exercise"

        return HStack(spacing: Theme.Spacing.space3) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.body)
                    .foregroundColor(Theme.textPrimary)
                    .accessibilityIdentifier("program-order-row-\(exerciseId)")
                if let exercise {
                    Text("\(exercise.sets) sets · \(exercise.reps) reps")
                        .font(.caption)
                        .foregroundColor(Theme.textSecondary)
                }
            }

            Spacer()

            Button {
                move(exerciseId, by: -1)
            } label: {
                Image(systemName: "arrow.up")
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(index == 0 || isSaving)
            .accessibilityLabel("Move \(name) up")
            .accessibilityIdentifier("program-order-up-\(exerciseId)")

            Button {
                move(exerciseId, by: 1)
            } label: {
                Image(systemName: "arrow.down")
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(index == exerciseIds.count - 1 || isSaving)
            .accessibilityLabel("Move \(name) down")
            .accessibilityIdentifier("program-order-down-\(exerciseId)")
        }
        .foregroundColor(Theme.interactivePrimary)
    }

    private func move(_ exerciseId: String, by offset: Int) {
        guard let index = exerciseIds.firstIndex(of: exerciseId) else { return }
        let destination = index + offset
        guard exerciseIds.indices.contains(destination) else { return }
        exerciseIds.swapAt(index, destination)
        saveError = nil
    }

    private func saveOrder() async {
        isSaving = true
        saveError = nil
        do {
            _ = try await apiClient.updatePlanDayExerciseOrder(
                planId: planId,
                dayId: day.id,
                exerciseIds: exerciseIds
            )
            onSaved()
            dismiss()
        } catch {
            saveError = "Couldn't save program order. Your draft is still here; try again."
            isSaving = false
        }
    }
}
