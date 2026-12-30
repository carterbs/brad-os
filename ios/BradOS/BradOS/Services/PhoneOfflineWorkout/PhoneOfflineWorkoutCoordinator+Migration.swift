import Foundation
import BradOSCore

extension PhoneOfflineWorkoutCoordinator {
    /// Preserve legacy UserDefaults drafts as unresolved data; never infer server receipts.
    func migrateLegacyStates(_ states: [StoredWorkoutState]) async {
        for state in states {
            // The timer cache also mirrors new journaled attempts. Reimporting it on
            // launch would present a second legacy draft for an active session.
            guard latestAttempt(forWorkoutId: state.workoutId) == nil else { continue }
            let draft = Self.legacyDraft(from: state)
            do {
                _ = try await store.migrateLegacyDraft(draft)
            } catch {
                recordError(error)
            }
        }
        await refreshFromStore()
    }

    func resolveLegacyDraft(workoutId: String) async {
        _ = try? await store.markLegacyDraftResolved(workoutId: workoutId)
        await refreshFromStore()
    }

    func applyingLegacyDraft(
        _ draft: OfflineWorkoutLegacyDraft,
        to workout: Workout
    ) -> Workout {
        guard var exercises = workout.exercises else { return workout }
        for exerciseIndex in exercises.indices {
            for setIndex in exercises[exerciseIndex].sets.indices {
                let setId = exercises[exerciseIndex].sets[setIndex].id
                guard let stored = draft.sets[setId] else { continue }
                exercises[exerciseIndex].sets[setIndex].actualReps = stored.actualReps
                exercises[exerciseIndex].sets[setIndex].actualWeight = stored.actualWeight
                exercises[exerciseIndex].sets[setIndex].status = Self.setStatus(stored.status)
            }
            exercises[exerciseIndex].completedSets = exercises[exerciseIndex].sets
                .filter { $0.status == .completed }
                .count
        }
        var updated = workout
        updated.exercises = exercises
        if let order = draft.exerciseOrder {
            updated = updated.applyingExerciseOrder(order)
        }
        return updated
    }

    func legacyPendingEdits(forWorkoutId workoutId: String) -> [String: PendingEdit] {
        guard let draft = legacyDraftsByWorkoutId[workoutId] else { return [:] }
        return draft.pendingEdits.mapValues { PendingEdit(weight: $0.weight, reps: $0.reps) }
    }

    static func legacyDraft(from state: StoredWorkoutState) -> OfflineWorkoutLegacyDraft {
        let sets = state.sets.mapValues { stored in
            OfflineWorkoutLegacySetState(
                actualReps: stored.actualReps,
                actualWeight: stored.actualWeight,
                status: offlineStatus(stored.status)
            )
        }
        let pendingEdits = state.pendingEdits.mapValues { edit in
            OfflineWorkoutLegacyPendingEdit(weight: edit.weight, reps: edit.reps)
        }
        let timer = state.activeTimer.map { timer in
            OfflineWorkoutLegacyTimer(
                id: timer.id,
                startedAt: timer.startedAt,
                deadline: timer.deadline,
                targetSeconds: timer.targetSeconds,
                exerciseId: timer.exerciseId,
                exerciseName: timer.exerciseName,
                setNumber: timer.setNumber
            )
        }
        return OfflineWorkoutLegacyDraft(
            workoutId: state.workoutId,
            sets: sets,
            pendingEdits: pendingEdits,
            lastUpdated: state.lastUpdated,
            activeTimer: timer,
            currentExerciseId: state.currentExerciseId,
            exerciseOrder: state.exerciseOrder,
            sourceIdentifier: "WorkoutStateManager"
        )
    }

    private static func offlineStatus(_ status: SetStatus) -> OfflineWorkoutSetStatus {
        switch status {
        case .pending: return .pending
        case .completed: return .completed
        case .skipped: return .skipped
        }
    }

    private static func setStatus(_ status: OfflineWorkoutSetStatus) -> SetStatus {
        switch status {
        case .pending: return .pending
        case .completed: return .completed
        case .skipped: return .skipped
        }
    }
}
