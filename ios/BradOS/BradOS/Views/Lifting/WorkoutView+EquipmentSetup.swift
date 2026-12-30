import Foundation
import SwiftUI
import BradOSCore

extension WorkoutView {
    func equipmentSetupEditorSheet(_ target: EquipmentSetupEditorTarget) -> some View {
        EquipmentSetupEditorView(
            exerciseId: target.exerciseId,
            exerciseName: target.exerciseName,
            savedSetup: target.setup,
            apiClient: apiClient,
            cache: equipmentSetupCache
        ) { updatedExercise in
            applyConfirmedEquipmentSetupChange(updatedExercise)
        }
    }

    var equipmentSetupEditorBinding: Binding<EquipmentSetupEditorTarget?> {
        Binding(
            get: { selectedEquipmentSetupExercise },
            set: { selectedEquipmentSetupExercise = $0 }
        )
    }

    func equipmentSetupPresentation(
        for exerciseId: String,
        status: WorkoutStatus
    ) -> EquipmentSetupPresentation? {
        guard status == .pending || status == .inProgress else { return nil }
        return equipmentSetupPresentations[exerciseId]
    }

    /// Show cached text immediately, then refresh the authorized setup projection.
    func loadEquipmentSetups(for exercises: [WorkoutExercise]) async {
        applyCachedEquipmentSetups(for: exercises)
        await refreshEquipmentSetupsFromAPI(for: exercises)
    }

    func applyCachedEquipmentSetups(for exercises: [WorkoutExercise]) {
        var next = equipmentSetupPresentations
        for exercise in exercises {
            if let record = equipmentSetupCache.cachedRecord(for: exercise.exerciseId),
               let setup = record.setup,
               setup.hasVisibleContent {
                next[exercise.exerciseId] = EquipmentSetupPresentation(
                    setup: setup,
                    freshness: .saved(record.verifiedAt)
                )
            } else {
                next.removeValue(forKey: exercise.exerciseId)
            }
        }
        equipmentSetupPresentations = next
        syncEquipmentCuesToWatch(for: exercises)
    }

    func refreshEquipmentSetupsFromAPI(for exercises: [WorkoutExercise]) async {
        do {
            let allExercises = try await apiClient.getExercises()
            guard !Task.isCancelled, workout?.id == workoutId else { return }
            let verifiedAt = Date()
            equipmentSetupCache.cache(allExercises, verifiedAt: verifiedAt)
            let exercisesById = Dictionary(
                allExercises.map { ($0.id, $0) },
                uniquingKeysWith: { _, latest in latest }
            )
            var next = equipmentSetupPresentations
            for exercise in exercises {
                if let setup = exercisesById[exercise.exerciseId]?.equipmentSetup,
                   setup.hasVisibleContent {
                    next[exercise.exerciseId] = EquipmentSetupPresentation(
                        setup: setup,
                        freshness: .current
                    )
                } else {
                    next.removeValue(forKey: exercise.exerciseId)
                }
            }
            equipmentSetupPresentations = next
            syncEquipmentCuesToWatch(for: exercises)
        } catch {
            // Missing or unreachable data never blocks set logging; cached cues may remain.
        }
    }

    /// Apply only authoritative server state after a save, clear, or conflict reload.
    func applyConfirmedEquipmentSetupChange(_ exercise: Exercise) {
        equipmentSetupCache.cache(exercise, verifiedAt: Date())
        guard let exercises = workout?.exercises,
              exercises.contains(where: { $0.exerciseId == exercise.id }) else {
            return
        }
        if let setup = exercise.equipmentSetup, setup.hasVisibleContent {
            equipmentSetupPresentations[exercise.id] = EquipmentSetupPresentation(
                setup: setup,
                freshness: .current
            )
        } else {
            equipmentSetupPresentations.removeValue(forKey: exercise.id)
        }
        syncEquipmentCuesToWatch(for: exercises)
    }

    private func syncEquipmentCuesToWatch(for exercises: [WorkoutExercise]) {
        guard let workout else { return }
        guard workout.status == .pending || workout.status == .inProgress else {
            watchWorkoutController.updateEquipmentCues([:], forWorkoutId: workoutId)
            return
        }
        let cues = exercises.reduce(into: [String: String]()) { result, exercise in
            if let cue = equipmentSetupPresentations[exercise.exerciseId]?.setup.oneLineCue {
                result[exercise.exerciseId] = cue
            }
        }
        watchWorkoutController.updateEquipmentCues(cues, forWorkoutId: workoutId)
        if workout.status == .inProgress {
            watchWorkoutController.sendWorkoutContext(from: workout)
        }
    }
}
