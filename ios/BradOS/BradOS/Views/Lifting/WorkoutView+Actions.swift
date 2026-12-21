import SwiftUI
import BradOSCore

// MARK: - Data Loading & Workout Actions

extension WorkoutView {

    func loadWorkout() async {
        isLoading = true
        error = nil

        do {
            workout = try await apiClient.getWorkout(id: workoutId)
            let storedState = stateManager.loadState(for: workoutId)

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

                    // Resync Watch with in-progress workout context
                    if watchWorkoutController.canSendToWatch {
                        if !watchWorkoutController.isWorkoutActive {
                            try? await watchWorkoutController.startMirroredWorkout()
                        }
                        watchWorkoutController.sendWorkoutContext(from: workout)
                    }
                } else if workout.status == .completed || workout.status == .skipped {
                    // Workout is finished - clear any stale local state
                    if storedState != nil {
                        stateManager.clearState(for: workoutId)
                        restTimer.dismiss()
                    }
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

        // Restore timer if still valid
        if let timerState = state.activeTimer {
            let elapsed = Int(Date().timeIntervalSince(timerState.startedAt))
            // Only restore if within 5 minutes of target
            if elapsed < timerState.targetSeconds + 300 {
                restTimer.restore(
                    startedAt: timerState.startedAt,
                    targetSeconds: timerState.targetSeconds
                )
            }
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

            // Start Watch workout and send context
            if watchWorkoutController.canSendToWatch {
                try? await watchWorkoutController.startMirroredWorkout()
                if let workout = workout {
                    watchWorkoutController.sendWorkoutContext(from: workout)
                }
            }
        } catch {
            DebugLogger.error("Failed to start workout: \(error)", attributes: ["source": "WorkoutView"])
        }

        isStarting = false
    }

    func completeWorkout() async {
        guard !isCompleting, !isSkipping,
              let currentWorkout = workout,
              currentWorkout.id == workoutId,
              currentWorkout.status == .inProgress else { return }

        isCompleting = true

        do {
            // Preserve planDayName since the complete API doesn't return it
            let existingPlanDayName = currentWorkout.planDayName
            var completedWorkout = try await apiClient.completeWorkout(id: workoutId)
            completedWorkout.planDayName = existingPlanDayName
            workout = completedWorkout

            // End Watch workout
            if watchWorkoutController.isWorkoutActive {
                try? await watchWorkoutController.endWorkout()
            }

            stateManager.clearState(for: workoutId)
            dismissRestTimer()
            showingStretchPrompt = true
        } catch {
            DebugLogger.error("Failed to complete workout: \(error)", attributes: ["source": "WorkoutView"])
        }

        isCompleting = false
    }

    func skipWorkout() async {
        guard !isSkipping, !isCompleting else { return }
        isSkipping = true

        do {
            // Preserve planDayName since the skip API doesn't return it
            let existingPlanDayName = workout?.planDayName
            var skippedWorkout = try await apiClient.skipWorkout(id: workoutId)
            skippedWorkout.planDayName = existingPlanDayName
            workout = skippedWorkout

            // Cancel Watch workout
            watchWorkoutController.cancelWorkout()

            stateManager.clearState(for: workoutId)
            dismissRestTimer()
        } catch {
            DebugLogger.error("Failed to skip workout: \(error)", attributes: ["source": "WorkoutView"])
        }

        isSkipping = false
    }

    // MARK: - Set Actions

    func logSet(_ set: WorkoutSet, exercise: WorkoutExercise) async {
        let editState = localSetEdits[set.id]
        let weight = editState?.weight ?? set.targetWeight
        let reps = Int(editState?.reps ?? Double(set.targetReps))

        // Optimistic update
        updateSetInWorkout(setId: set.id, status: .completed, actualWeight: weight, actualReps: reps)

        // Persist to state manager
        stateManager.updateCurrentExercise(exerciseId: exercise.exerciseId)
        stateManager.updateSet(setId: set.id, reps: reps, weight: weight, status: .completed)

        // Start rest timer
        startRestTimer(targetSeconds: exercise.restSeconds, exerciseId: set.exerciseId, setNumber: set.setNumber)

        do {
            _ = try await apiClient.logSet(id: set.id, actualReps: reps, actualWeight: weight)
            // Remove from local edits after successful log
            localSetEdits.removeValue(forKey: set.id)
            stateManager.removePendingEdit(setId: set.id)

            // Send update to Watch
            watchWorkoutController.sendExerciseUpdate(WatchExerciseUpdate())
        } catch {
            // Rollback on failure
            updateSetInWorkout(setId: set.id, status: .pending, actualWeight: nil, actualReps: nil)
            DebugLogger.error("Failed to log set: \(error)", attributes: ["source": "WorkoutView"])
        }
    }

    func unlogSet(_ set: WorkoutSet) async {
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
        stateManager.updateCurrentExercise(exerciseId: set.exerciseId)
        // Optimistic update
        updateSetInWorkout(setId: set.id, status: .skipped, actualWeight: nil, actualReps: nil)

        do {
            _ = try await apiClient.skipSet(id: set.id)
        } catch {
            // Rollback
            updateSetInWorkout(setId: set.id, status: .pending, actualWeight: nil, actualReps: nil)
            DebugLogger.error("Failed to skip set: \(error)", attributes: ["source": "WorkoutView"])
        }
    }

    func addSet(exerciseId: String) async {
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
        do {
            _ = try await apiClient.removeSet(workoutId: workoutId, exerciseId: exerciseId)
            removeLastPendingSetFromExercise(exerciseId: exerciseId)
        } catch {
            DebugLogger.error("Failed to remove set: \(error)", attributes: ["source": "WorkoutView"])
        }
    }
}
