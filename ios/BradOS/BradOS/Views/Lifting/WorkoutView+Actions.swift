import SwiftUI
import BradOSCore

// MARK: - Data Loading & Workout Actions

extension WorkoutView {
    private func scheduleLiveActivityReconciliation(
        for workout: Workout,
        restTimerSnapshot: RestTimerSnapshot,
        verifiedAt: Date
    ) {
        let coordinator = liftingLiveActivityCoordinator
        Task { @MainActor in
            await coordinator.reconcile(
                workout: workout,
                restTimerSnapshot: restTimerSnapshot,
                verifiedAt: verifiedAt
            )
        }
    }

    private func scheduleLiveActivityUnavailable(requestedAt: Date) {
        let coordinator = liftingLiveActivityCoordinator
        Task { @MainActor in
            await coordinator.markUnavailable(forWorkoutId: workoutId, requestedAt: requestedAt)
        }
    }

    func loadWorkout() async {
        guard !isWorkoutMutationInProgress else { return }
        restTimer.reconcile(forWorkoutId: workoutId)
        isLoading = true
        error = nil

        let requestStartedAt = Date()
        do {
            let verifiedWorkout = try await apiClient.getWorkout(id: workoutId)
            guard verifiedWorkout.id == workoutId else {
                scheduleLiveActivityUnavailable(requestedAt: requestStartedAt)
                isLoading = false
                return
            }
            let storedState = stateManager.loadState(for: workoutId)
            workout = verifiedWorkout.applyingExerciseOrder(storedState?.exerciseOrder)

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

                    isLoading = false
                    scheduleLiveActivityReconciliation(
                        for: workout,
                        restTimerSnapshot: restTimer.latestSnapshot,
                        verifiedAt: requestStartedAt
                    )
                    watchWorkoutController.sendWorkoutContext(from: workout)
                } else if workout.status == .completed || workout.status == .skipped {
                    // Workout is finished - clear any stale local state
                    isLoading = false
                    scheduleLiveActivityReconciliation(
                        for: workout,
                        restTimerSnapshot: restTimer.latestSnapshot,
                        verifiedAt: requestStartedAt
                    )
                    watchWorkoutController.sendWorkoutElapsedState(from: workout)
                    dismissRestTimer()
                    stateManager.clearState(for: workoutId)
                } else {
                    isLoading = false
                    scheduleLiveActivityReconciliation(
                        for: workout,
                        restTimerSnapshot: restTimer.latestSnapshot,
                        verifiedAt: requestStartedAt
                    )
                }
            }
        } catch {
            self.error = error
            scheduleLiveActivityUnavailable(requestedAt: requestStartedAt)
            recordWorkoutOutcome(.read, outcome: .error, error: error)
        }

        isLoading = false
    }

    @discardableResult
    func refreshVerifiedWorkoutState(
        allowDuringMutation: Bool = false,
        reconcileLiveActivity: Bool = true
    ) async -> Workout? {
        guard allowDuringMutation || !isWorkoutMutationInProgress else { return nil }
        let requestStartedAt = Date()
        do {
            let verifiedWorkout = try await apiClient.getWorkout(id: workoutId)
            guard verifiedWorkout.id == workoutId else {
                scheduleLiveActivityUnavailable(requestedAt: requestStartedAt)
                return nil
            }
            let displayedWorkout = verifiedWorkout.applyingExerciseOrder(
                stateManager.loadState(for: workoutId)?.exerciseOrder
            )
            workout = displayedWorkout
            syncStateWithServer()
            if reconcileLiveActivity {
                scheduleLiveActivityReconciliation(
                    for: displayedWorkout,
                    restTimerSnapshot: restTimer.latestSnapshot,
                    verifiedAt: requestStartedAt
                )
            }
            if verifiedWorkout.status == .inProgress {
                watchWorkoutController.sendWorkoutContext(from: displayedWorkout)
            } else {
                watchWorkoutController.sendWorkoutElapsedState(from: verifiedWorkout)
            }
            return displayedWorkout
        } catch {
            scheduleLiveActivityUnavailable(requestedAt: requestStartedAt)
            return nil
        }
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
            recordWorkoutOutcome(.start, outcome: .success)
        } catch {
            recordWorkoutOutcome(.start, outcome: .error, error: error)
        }

        isStarting = false
    }

    func completeWorkout() async {
        guard !isWorkoutMutationInProgress,
              let currentWorkout = workout,
              currentWorkout.id == workoutId,
              currentWorkout.status == .inProgress else { return }

        isCompleting = true
        defer { isCompleting = false }

        do {
            let completed = try await watchWorkoutController.completeWorkout(id: workoutId, apiClient: apiClient)
            showCompletedWorkout(completed)
            watchWorkoutController.cancelWorkout()
            recordWorkoutOutcome(.end, outcome: .success)
        } catch {
            await refreshVerifiedWorkoutState(allowDuringMutation: true)
            recordWorkoutOutcome(.end, outcome: .error, error: error)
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
        guard !isWorkoutMutationInProgress else { return }
        isSkipping = true
        defer { isSkipping = false }

        do {
            // Preserve planDayName since the skip API doesn't return it
            let existingPlanDayName = workout?.planDayName
            let requestStartedAt = Date()
            var skippedWorkout = try await watchWorkoutController.skipWorkout(id: workoutId, apiClient: apiClient)
            skippedWorkout.planDayName = existingPlanDayName
            workout = skippedWorkout
            scheduleLiveActivityReconciliation(
                for: skippedWorkout,
                restTimerSnapshot: restTimer.latestSnapshot,
                verifiedAt: requestStartedAt
            )
            watchWorkoutController.sendWorkoutElapsedState(from: skippedWorkout)

            // Cancel Watch workout
            watchWorkoutController.cancelWorkout()

            dismissRestTimer()
            stateManager.clearState(for: workoutId)
            recordWorkoutOutcome(.end, outcome: .success)
        } catch {
            await refreshVerifiedWorkoutState(allowDuringMutation: true)
            recordWorkoutOutcome(.end, outcome: .error, error: error)
        }
    }

    // MARK: - Set Actions

    func logSet(_ set: WorkoutSet, exercise: WorkoutExercise) async {
        guard !isWorkoutMutationInProgress,
              workout?.id == workoutId,
              workout?.status == .inProgress,
              workout?.exercises?.contains(where: { exercise in
                  exercise.sets.contains(where: { $0.id == set.id && $0.status == .pending })
              }) == true,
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
            let loggedSet = try await apiClient.logSet(id: set.id, actualReps: reps, actualWeight: weight)
            // Remove from local edits after successful log
            localSetEdits.removeValue(forKey: set.id)
            stateManager.removePendingEdit(setId: set.id)
            await reconcileSuccessfulSetLog(set, exercise: exercise, loggedSet: loggedSet)
            recordWorkoutOutcome(.write, outcome: .success)
        } catch {
            await recoverSetLogFailure(set, error: error)
        }
    }

    private func reconcileSuccessfulSetLog(
        _ set: WorkoutSet,
        exercise: WorkoutExercise,
        loggedSet: WorkoutSet
    ) async {
        guard loggedSet.id == set.id,
              loggedSet.workoutId == workoutId,
              loggedSet.exerciseId == set.exerciseId,
              loggedSet.status == .completed else {
            await refreshVerifiedWorkoutState(allowDuringMutation: true)
            return
        }

        if workout?.hasFinishedSets == true {
            dismissRestTimer()
        } else {
            startRestTimer(
                targetSeconds: exercise.restSeconds,
                exerciseId: loggedSet.exerciseId,
                setNumber: loggedSet.setNumber
            )
        }
        guard let confirmedWorkout = await refreshVerifiedWorkoutState(
            allowDuringMutation: true,
            reconcileLiveActivity: false
        ) else { return }

        let timerSnapshot = restTimer.latestSnapshot
        // Project one confirmed state after the persisted timer starts; publishing the workout
        // response first would briefly report Ready and race the rest deadline into ActivityKit.
        scheduleLiveActivityReconciliation(
            for: confirmedWorkout,
            restTimerSnapshot: timerSnapshot,
            verifiedAt: Date()
        )
    }

    private func recoverSetLogFailure(_ set: WorkoutSet, error: Error) async {
        updateSetInWorkout(setId: set.id, status: .pending, actualWeight: nil, actualReps: nil)
        stateManager.updateSet(
            setId: set.id,
            reps: set.targetReps,
            weight: set.targetWeight,
            status: .pending
        )
        let confirmedWorkout = await refreshVerifiedWorkoutState(
            allowDuringMutation: true,
            reconcileLiveActivity: false
        )
        guard let confirmedWorkout,
              confirmedWorkout.status == .inProgress,
              let confirmedExercise = confirmedWorkout.exercises?.first(where: {
                  $0.exerciseId == set.exerciseId
              }),
              let confirmedSet = confirmedExercise.sets.first(where: {
                  $0.id == set.id && $0.status == .completed
              }) else {
            recordWorkoutOutcome(.write, outcome: .error, error: error)
            return
        }

        stateManager.updateSet(
            setId: confirmedSet.id,
            reps: confirmedSet.actualReps ?? confirmedSet.targetReps,
            weight: confirmedSet.actualWeight ?? confirmedSet.targetWeight,
            status: .completed
        )
        if confirmedWorkout.hasFinishedSets {
            dismissRestTimer()
        } else {
            startRestTimer(
                targetSeconds: confirmedExercise.restSeconds,
                exerciseId: confirmedSet.exerciseId,
                setNumber: confirmedSet.setNumber
            )
        }
        scheduleLiveActivityReconciliation(
            for: confirmedWorkout,
            restTimerSnapshot: restTimer.latestSnapshot,
            verifiedAt: Date()
        )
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
        guard !isWorkoutMutationInProgress,
              workout?.id == workoutId,
              workout?.status == .inProgress,
              workout?.exercises?.contains(where: { exercise in
                  exercise.sets.contains(where: { $0.id == set.id && $0.status == .completed })
              }) == true,
              watchWorkoutController.beginSetWrite(workoutId: workoutId, itemId: set.id) else { return }
        defer { watchWorkoutController.endSetWrite(workoutId: workoutId, itemId: set.id) }

        // Optimistic update
        updateSetInWorkout(setId: set.id, status: .pending, actualWeight: nil, actualReps: nil)

        do {
            _ = try await apiClient.unlogSet(id: set.id)
            if restTimer.activeState?.workoutId == workoutId,
               restTimer.activeState?.exerciseId == set.exerciseId,
               restTimer.activeState?.setNumber == set.setNumber {
                dismissRestTimer()
            }
            await refreshVerifiedWorkoutState(allowDuringMutation: true)
            recordWorkoutOutcome(.write, outcome: .success)
        } catch {
            // Rollback
            updateSetInWorkout(
                setId: set.id,
                status: .completed,
                actualWeight: set.actualWeight,
                actualReps: set.actualReps
            )
            await refreshVerifiedWorkoutState(allowDuringMutation: true)
            recordWorkoutOutcome(.write, outcome: .error, error: error)
        }
    }

    func skipSet(_ set: WorkoutSet) async {
        guard !isWorkoutMutationInProgress,
              workout?.id == workoutId,
              workout?.status == .inProgress,
              workout?.exercises?.contains(where: { exercise in
                  exercise.sets.contains(where: { $0.id == set.id && $0.status == .pending })
              }) == true,
              watchWorkoutController.beginSetWrite(workoutId: workoutId, itemId: set.id) else { return }
        defer { watchWorkoutController.endSetWrite(workoutId: workoutId, itemId: set.id) }

        stateManager.updateCurrentExercise(exerciseId: set.exerciseId)
        // Optimistic update
        updateSetInWorkout(setId: set.id, status: .skipped, actualWeight: nil, actualReps: nil)

        do {
            _ = try await apiClient.skipSet(id: set.id)
            if workout?.hasFinishedSets == true {
                dismissRestTimer()
            }
            await refreshVerifiedWorkoutState(allowDuringMutation: true)
            recordWorkoutOutcome(.write, outcome: .success)
        } catch {
            // Rollback
            updateSetInWorkout(setId: set.id, status: .pending, actualWeight: nil, actualReps: nil)
            await refreshVerifiedWorkoutState(allowDuringMutation: true)
            recordWorkoutOutcome(.write, outcome: .error, error: error)
        }
    }

    func addSet(exerciseId: String) async {
        guard !isWorkoutMutationInProgress,
              watchWorkoutController.beginSetWrite(workoutId: workoutId, itemId: exerciseId) else { return }
        defer { watchWorkoutController.endSetWrite(workoutId: workoutId, itemId: exerciseId) }

        do {
            let result = try await apiClient.addSet(workoutId: workoutId, exerciseId: exerciseId)
            if let newSet = result.currentWorkoutSet {
                appendSetToExercise(exerciseId: exerciseId, set: newSet)
            }
            await refreshVerifiedWorkoutState(allowDuringMutation: true)
            recordWorkoutOutcome(.write, outcome: .success)
        } catch {
            await refreshVerifiedWorkoutState(allowDuringMutation: true)
            recordWorkoutOutcome(.write, outcome: .error, error: error)
        }
    }

    func removeSet(exerciseId: String) async {
        guard !isWorkoutMutationInProgress,
              watchWorkoutController.beginSetWrite(workoutId: workoutId, itemId: exerciseId) else { return }
        defer { watchWorkoutController.endSetWrite(workoutId: workoutId, itemId: exerciseId) }

        do {
            _ = try await apiClient.removeSet(workoutId: workoutId, exerciseId: exerciseId)
            removeLastPendingSetFromExercise(exerciseId: exerciseId)
            await refreshVerifiedWorkoutState(allowDuringMutation: true)
            recordWorkoutOutcome(.write, outcome: .success)
        } catch {
            await refreshVerifiedWorkoutState(allowDuringMutation: true)
            recordWorkoutOutcome(.write, outcome: .error, error: error)
        }
    }

    private func recordWorkoutOutcome(
        _ operation: TelemetryOperation,
        outcome: TelemetryOutcome,
        error: Error? = nil
    ) {
        let errorType: TelemetryErrorCategory? = error.map { caught in
            if let apiError = caught as? APIError {
                return TelemetryErrorCategory.from(apiError: apiError)
            }
            return TelemetryErrorMapping.category(for: caught, fallback: .workout)
        }
        let attributes = TelemetryAttributes(
            operation: operation,
            outcome: outcome,
            errorType: errorType,
            target: .iphone,
            source: .ios
        )
        if outcome == .error || outcome == .cancelled {
            Telemetry.recordEvent(.iosWorkoutFailed, attributes: attributes)
        }
        Telemetry.count(.bradIosWorkouts, attributes: attributes)
    }
}
