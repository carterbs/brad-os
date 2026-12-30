import Foundation

extension WatchWorkoutController {
    /// Keep a bounded text cue for each exercise without transferring the full setup.
    func updateEquipmentCues(_ cues: [String: String], forWorkoutId workoutId: String) {
        equipmentCuesByWorkoutId[workoutId] = cues
        guard var context = activeWorkoutContext, context.workoutId == workoutId else { return }
        context.exercises = context.exercises.map { exercise in
            var updated = exercise
            updated.equipmentCue = cues[exercise.exerciseId]
            return updated
        }
        activeWorkoutContext = context
        syncActiveWorkout(startIfNeeded: false)
    }
}
