import SwiftUI
import BradOSCore

// MARK: - Data Loading & Workout Actions

extension WorkoutView {

    func loadWorkout() async {
        restTimer.reconcile(forWorkoutId: workoutId)
        isLoading = true
        error = nil

        do {
            let loadedWorkout = try await apiClient.getWorkout(id: workoutId)
            let storedState = stateManager.loadState(for: workoutId)
            workout = loadedWorkout.applyingExerciseOrder(storedState?.exerciseOrder)

            // Handle state based on workout status
            if let workout = workout {
                if workout.status == .inProgress {
                    if let storedState {
                        restoreLocalState(from: storedState)
                        // Sync with server - remove edits for already-completed sets
                        syncStateWithServer()
                    } else {
                        // No local state but workout is in progress - initialize fresh
                        stateManager.initializeForWorkout(workoutId: workoutId)
                    }
                } else if workout.status == .completed || workout.status == .skipped {
                    // Workout is finished - clear any stale local state
                    watchWorkoutController.sendWorkoutElapsedState(from: workout)
                    dismissRestTimer()
                    stateManager.clearState(for: workoutId)
                }
            }
        } catch {
            self.error = error
            DebugLogger.error("Failed to load workout: \(error)", attributes: ["source": "WorkoutView"])
        }

        isLoading = false
    }

    func restoreLocalState(from state: StoredWorkoutState) {
        guard let exercises = workout?.exercises else { return }
        let pendingSets = Dictionary(
            uniqueKeysWithValues: exercises.flatMap { $0.sets }
                .filter { $0.status == .pending }
                .map { ($0.id, $0) }
        )

        // Restore edits only for sets that still exist and are pending on the server.
        for (setId, edit) in state.pendingEdits where pendingSets[setId] != nil {
            guard let set = pendingSets[setId] else { continue }
            localSetEdits[setId] = SetEditState(
                weight: edit.weight ?? set.targetWeight,
                reps: Double(edit.reps ?? set.targetReps)
            )
        }
    }

    /// Sync local state with server - server is source of truth for completed sets
    func syncStateWithServer() {
        guard let workout = workout,
              let exercises = workout.exercises else { return }

        let pendingSetIds = Set(
            exercises.flatMap { $0.sets }
                .filter { $0.status == .pending }
                .map(\.id)
        )

        // The server is authoritative; discard local edits for completed, skipped, or removed sets.
        for setId in Array(localSetEdits.keys) where !pendingSetIds.contains(setId) {
            localSetEdits.removeValue(forKey: setId)
        }
        if let storedState = stateManager.currentState {
            for setId in Array(storedState.pendingEdits.keys) where !pendingSetIds.contains(setId) {
                stateManager.removePendingEdit(setId: setId)
            }
        }
    }

    // MARK: - Workout Actions

    func startWorkout() async {
        isStarting = true

        do {
            // Start the workout - this returns minimal workout data without exercises
            _ = try await apiClient.startWorkout(id: workoutId)
            stateManager.initializeForWorkout(workoutId: workoutId)
            // Reload the full workout to get exercises
            await loadWorkout()
        } catch {
            DebugLogger.error("Failed to start workout: \(error)", attributes: ["source": "WorkoutView"])
        }

        isStarting = false
    }

    func completeWorkout() async {
        guard !isCompleting, !isSkipping, !watchWorkoutController.isWritingSets(for: workoutId),
              let currentWorkout = workout,
              currentWorkout.id == workoutId,
              currentWorkout.status == .inProgress else { return }

        isCompleting = true
        defer { isCompleting = false }

        do {
            let completed = try await watchWorkoutController.completeWorkout(id: workoutId, apiClient: apiClient)
            showCompletedWorkout(completed)
            try? await watchWorkoutController.endWorkout()
        } catch {
            DebugLogger.error("Failed to complete workout: \(error)", attributes: ["source": "WorkoutView"])
        }
    }

    func showCompletedWorkout(_ completed: Workout) {
        guard completed.id == workoutId, workout?.status == .inProgress else { return }
        var completedWorkout = completed
        completedWorkout.planDayName = completed.planDayName ?? workout?.planDayName
        workout = completedWorkout
        showingTimerOverlay = false
        showingStretchPrompt = true
    }

    func skipWorkout() async {
        guard !isSkipping, !isCompleting else { return }
        isSkipping = true

        do {
            // Preserve planDayName since the skip API doesn't return it
            let existingPlanDayName = workout?.planDayName
            var skippedWorkout = try await watchWorkoutController.skipWorkout(id: workoutId, apiClient: apiClient)
            skippedWorkout.planDayName = existingPlanDayName
            workout = skippedWorkout
            watchWorkoutController.sendWorkoutElapsedState(from: skippedWorkout)

            // Cancel Watch workout
            watchWorkoutController.cancelWorkout()

            dismissRestTimer()
            stateManager.clearState(for: workoutId)
        } catch {
            DebugLogger.error("Failed to skip workout: \(error)", attributes: ["source": "WorkoutView"])
        }

        isSkipping = false
    }

    // MARK: - Set Actions

    func logSet(_ set: WorkoutSet, exercise: WorkoutExercise) async {
        guard !isCompleting, !isSkipping, workout?.status == .inProgress,
              watchWorkoutController.beginSetWrite(workoutId: workoutId, itemId: set.id) else { return }
        defer { watchWorkoutController.endSetWrite(workoutId: workoutId, itemId: set.id) }

        let editState = localSetEdits[set.id]
        let weight = editState?.weight ?? set.targetWeight
        let reps = Int(editState?.reps ?? Double(set.targetReps))

        // Optimistic update
        updateSetInWorkout(setId: set.id, status: .completed, actualWeight: weight, actualReps: reps)

        // Persist to state manager
        stateManager.updateCurrentExercise(exerciseId: exercise.exerciseId)
        stateManager.updateSet(setId: set.id, reps: reps, weight: weight, status: .completed)

        do {
            _ = try await apiClient.logSet(id: set.id, actualReps: reps, actualWeight: weight)
            if workout?.hasFinishedSets == true {
                dismissRestTimer()
            } else {
                startRestTimer(targetSeconds: exercise.restSeconds, exerciseId: set.exerciseId, setNumber: set.setNumber)
            }
            // Remove from local edits after successful log
            localSetEdits.removeValue(forKey: set.id)
            stateManager.removePendingEdit(setId: set.id)
        } catch {
            // Rollback on failure
            updateSetInWorkout(setId: set.id, status: .pending, actualWeight: nil, actualReps: nil)
            DebugLogger.error("Failed to log set: \(error)", attributes: ["source": "WorkoutView"])
        }
    }

    func correctCompletedSet(
        _ set: WorkoutSet,
        actualReps: Int,
        actualWeight: Double
    ) async throws {
        guard let correctionClient = apiClient as? CompletedWorkoutSetCorrectionClient else {
            throw APIError.internalError("Completed set correction is unavailable")
        }

        let correctedSet = try await correctionClient.correctCompletedSet(
            id: set.id,
            actualReps: actualReps,
            actualWeight: actualWeight
        )
        updateSetInWorkout(
            setId: correctedSet.id,
            status: correctedSet.status,
            actualWeight: correctedSet.actualWeight,
            actualReps: correctedSet.actualReps
        )
    }

    func unlogSet(_ set: WorkoutSet) async {
        guard !isCompleting, !isSkipping, watchWorkoutController.beginSetWrite(workoutId: workoutId, itemId: set.id) else { return }
        defer { watchWorkoutController.endSetWrite(workoutId: workoutId, itemId: set.id) }

        // Optimistic update
        updateSetInWorkout(setId: set.id, status: .pending, actualWeight: nil, actualReps: nil)

        do {
            _ = try await apiClient.unlogSet(id: set.id)
        } catch {
            // Rollback
            updateSetInWorkout(
                setId: set.id,
                status: .completed,
                actualWeight: set.actualWeight,
                actualReps: set.actualReps
            )
            DebugLogger.error("Failed to unlog set: \(error)", attributes: ["source": "WorkoutView"])
        }
    }

    func skipSet(_ set: WorkoutSet) async {
        guard !isCompleting, !isSkipping, watchWorkoutController.beginSetWrite(workoutId: workoutId, itemId: set.id) else { return }
        defer { watchWorkoutController.endSetWrite(workoutId: workoutId, itemId: set.id) }

        stateManager.updateCurrentExercise(exerciseId: set.exerciseId)
        // Optimistic update
        updateSetInWorkout(setId: set.id, status: .skipped, actualWeight: nil, actualReps: nil)

        do {
            _ = try await apiClient.skipSet(id: set.id)
            if workout?.hasFinishedSets == true {
                dismissRestTimer()
            }
        } catch {
            // Rollback
            updateSetInWorkout(setId: set.id, status: .pending, actualWeight: nil, actualReps: nil)
            DebugLogger.error("Failed to skip set: \(error)", attributes: ["source": "WorkoutView"])
        }
    }

    func addSet(exerciseId: String) async {
        guard watchWorkoutController.beginSetWrite(workoutId: workoutId, itemId: exerciseId) else { return }
        defer { watchWorkoutController.endSetWrite(workoutId: workoutId, itemId: exerciseId) }

        do {
            let result = try await apiClient.addSet(workoutId: workoutId, exerciseId: exerciseId)
            if let newSet = result.currentWorkoutSet {
                appendSetToExercise(exerciseId: exerciseId, set: newSet)
            }
        } catch {
            DebugLogger.error("Failed to add set: \(error)", attributes: ["source": "WorkoutView"])
        }
    }

    func removeSet(exerciseId: String) async {
        guard watchWorkoutController.beginSetWrite(workoutId: workoutId, itemId: exerciseId) else { return }
        defer { watchWorkoutController.endSetWrite(workoutId: workoutId, itemId: exerciseId) }

        do {
            _ = try await apiClient.removeSet(workoutId: workoutId, exerciseId: exerciseId)
            removeLastPendingSetFromExercise(exerciseId: exerciseId)
        } catch {
            DebugLogger.error("Failed to remove set: \(error)", attributes: ["source": "WorkoutView"])
        }
    }
}
