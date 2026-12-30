import SwiftUI
import BradOSCore

// MARK: - Data Loading & Workout Actions

extension WorkoutView {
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
        if let storedState = stateManager.currentState, storedState.workoutId == workoutId {
            for setId in Array(storedState.pendingEdits.keys) where !pendingSetIds.contains(setId) {
                stateManager.removePendingEdit(setId: setId)
            }
        }
    }

    // MARK: - Workout Actions

    func startWorkout() async {
        if let offlineCoordinator {
            await startOfflineWorkout(offlineCoordinator, allowStalePackage: false)
            return
        }
        isStarting = true
        defer { isStarting = false }
        let coordinator = watchWorkoutController.workoutReadCoordinator
        let presentation = ensureWorkoutPresentation()
        let mutation = coordinator.invalidateReads(for: workoutId)

        do {
            // Start the workout - this returns minimal workout data without exercises
            if isVacationPaused {
                _ = try await apiClient.startWorkout(
                    id: workoutId,
                    allowPaused: true,
                    expectedVacationRevision: vacationPauseRevision
                )
            } else {
                _ = try await apiClient.startWorkout(id: workoutId)
            }
            guard coordinator.isCurrent(mutation) else { return }
            stateManager.initializeForWorkout(workoutId: workoutId)
            // Reload the full workout to get exercises
            await loadWorkout(allowDuringMutation: true)
            guard coordinator.isPresentationCurrent(presentation) else { return }
            recordWorkoutOutcome(.start, outcome: .success)
        } catch {
            guard coordinator.isCurrent(mutation) else { return }
            startErrorMessage = error.localizedDescription
            recordWorkoutOutcome(.start, outcome: .error, error: error)
        }
    }

    func completeWorkout(confirmedRemainingSets: Bool = false) async {
        if let offlineCoordinator,
           offlineCoordinator.activeAttempt(forWorkoutId: workoutId) != nil {
            await completeOfflineWorkout(
                confirmedRemainingSets: confirmedRemainingSets,
                coordinator: offlineCoordinator
            )
            return
        }
        guard !isWorkoutMutationInProgress,
              let currentWorkout = workout,
              currentWorkout.id == workoutId,
              currentWorkout.status == .inProgress else { return }

        isCompleting = true
        defer { isCompleting = false }
        let presentation = ensureWorkoutPresentation()
        let coordinator = watchWorkoutController.workoutReadCoordinator

        do {
            let completed = try await watchWorkoutController.completeWorkout(id: workoutId, apiClient: apiClient)
            guard coordinator.isPresentationCurrent(presentation) else { return }
            showCompletedWorkout(completed)
            watchWorkoutController.cancelWorkout()
            recordWorkoutOutcome(.end, outcome: .success)
        } catch {
            guard coordinator.isPresentationCurrent(presentation) else { return }
            _ = await refreshVerifiedWorkoutSnapshot(allowDuringMutation: true)
            guard coordinator.isPresentationCurrent(presentation) else { return }
            recordWorkoutOutcome(.end, outcome: .error, error: error)
            if offlineCoordinator != nil {
                offlineActionError = error.localizedDescription
            }
        }
    }

    func showCompletedWorkout(_ completed: Workout) {
        guard completed.id == workoutId,
              completed.status == .completed,
              workout?.status == .inProgress || (workout == nil && isLoading) else { return }
        isLoading = false
        error = nil
        var completedWorkout = completed
        completedWorkout.planDayName = completed.planDayName ?? workout?.planDayName
        workout = completedWorkout
        showingTimerOverlay = false
        showingStretchPrompt = true
    }

    func skipWorkout() async {
        if let offlineCoordinator,
           offlineCoordinator.activeAttempt(forWorkoutId: workoutId) != nil {
            offlineActionError = "Finish or resolve this saved workout before skipping it."
            return
        }
        guard !isWorkoutMutationInProgress else { return }
        isSkipping = true
        defer { isSkipping = false }
        let presentation = ensureWorkoutPresentation()
        let coordinator = watchWorkoutController.workoutReadCoordinator

        do {
            // Preserve planDayName since the skip API doesn't return it
            let existingPlanDayName = workout?.planDayName
            let requestStartedAt = Date()
            var skippedWorkout = try await watchWorkoutController.skipWorkout(id: workoutId, apiClient: apiClient)
            guard coordinator.isPresentationCurrent(presentation) else { return }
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
            guard coordinator.isPresentationCurrent(presentation) else { return }
            _ = await refreshVerifiedWorkoutSnapshot(allowDuringMutation: true)
            guard coordinator.isPresentationCurrent(presentation) else { return }
            recordWorkoutOutcome(.end, outcome: .error, error: error)
            if offlineCoordinator != nil {
                offlineActionError = error.localizedDescription
            }
        }
    }

    // MARK: - Set Actions

    func logSet(_ set: WorkoutSet, exercise: WorkoutExercise) async {
        if let offlineCoordinator,
           offlineCoordinator.activeAttempt(forWorkoutId: workoutId) != nil {
            await logOfflineSet(set, exercise: exercise, coordinator: offlineCoordinator)
            return
        }
        guard !isWorkoutMutationInProgress,
              workout?.id == workoutId,
              workout?.status == .inProgress,
              workout?.exercises?.contains(where: { exercise in
                  exercise.sets.contains(where: { $0.id == set.id && $0.status == .pending })
              }) == true,
              watchWorkoutController.beginSetWrite(workoutId: workoutId, itemId: set.id) else { return }
        defer { watchWorkoutController.endSetWrite(workoutId: workoutId, itemId: set.id) }
        let coordinator = watchWorkoutController.workoutReadCoordinator
        let mutation = coordinator.currentMutation(for: workoutId)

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
            guard coordinator.isCurrent(mutation) else { return }
            // Remove from local edits after successful log
            localSetEdits.removeValue(forKey: set.id)
            stateManager.removePendingEdit(setId: set.id)
            await reconcileSuccessfulSetLog(set, exercise: exercise, loggedSet: loggedSet)
        } catch {
            guard coordinator.isCurrent(mutation) else { return }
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
            let result = await refreshVerifiedWorkoutSnapshot(allowDuringMutation: true)
            guard !isSuperseded(result) else { return }
            recordWorkoutOutcome(.write, outcome: .success)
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
        let result = await refreshVerifiedWorkoutSnapshot(
            allowDuringMutation: true,
            reconcileLiveActivity: false
        )
        switch result {
        case .accepted(let snapshot):
            guard isCurrentVerifiedSnapshot(snapshot) else { return }
            let timerSnapshot = pairedRestTimerSnapshot(
                for: snapshot.workout,
                sourceSet: set,
                startIfNeeded: false
            )
            // Project one confirmed state after the persisted timer starts; publishing the workout
            // response first would briefly report Ready and race the rest deadline into ActivityKit.
            scheduleLiveActivityReconciliation(
                for: snapshot.workout,
                restTimerSnapshot: timerSnapshot,
                verifiedAt: snapshot.verifiedAt
            )
            recordWorkoutOutcome(.write, outcome: .success)
        case .failed:
            recordWorkoutOutcome(.write, outcome: .success)
        case .superseded:
            return
        }
    }

    private func recoverSetLogFailure(_ set: WorkoutSet, error: Error) async {
        updateSetInWorkout(setId: set.id, status: .pending, actualWeight: nil, actualReps: nil)
        stateManager.updateSet(
            setId: set.id,
            reps: set.targetReps,
            weight: set.targetWeight,
            status: .pending
        )
        let restRevision = restTimer.latestSnapshot.revision
        let result = await refreshVerifiedWorkoutSnapshot(
            allowDuringMutation: true,
            reconcileLiveActivity: false
        )
        switch result {
        case .superseded:
            return
        case .failed:
            recordWorkoutOutcome(.write, outcome: .error, error: error)
        case .accepted(let snapshot):
            guard isCurrentVerifiedSnapshot(snapshot) else { return }
            let confirmedSet = snapshot.workout.exercises?
                .first(where: { $0.exerciseId == set.exerciseId })?
                .sets.first(where: { $0.id == set.id && $0.status == .completed })
            if let confirmedSet {
                stateManager.updateSet(
                    setId: confirmedSet.id,
                    reps: confirmedSet.actualReps ?? confirmedSet.targetReps,
                    weight: confirmedSet.actualWeight ?? confirmedSet.targetWeight,
                    status: .completed
                )
            }
            if snapshot.workout.hasFinishedSets {
                dismissRestTimer()
            }
            let timerSnapshot = pairedRestTimerSnapshot(
                for: snapshot.workout,
                sourceSet: set,
                startIfNeeded: restTimer.latestSnapshot.revision == restRevision
            )
            scheduleLiveActivityReconciliation(
                for: snapshot.workout,
                restTimerSnapshot: timerSnapshot,
                verifiedAt: snapshot.verifiedAt
            )
            recordWorkoutOutcome(.write, outcome: .error, error: error)
        }
    }

    private func pairedRestTimerSnapshot(
        for workout: Workout,
        sourceSet: WorkoutSet,
        startIfNeeded: Bool
    ) -> RestTimerSnapshot {
        let confirmedExercise = workout.exercises?.first(where: {
            $0.exerciseId == sourceSet.exerciseId
        })
        let confirmedSet = confirmedExercise?.sets.first(where: { $0.id == sourceSet.id })
        guard let confirmedExercise,
              let confirmedSet,
              confirmedSet.status == .completed else {
            dismissRestTimerIfMatching(
                exerciseId: sourceSet.exerciseId,
                setNumber: sourceSet.setNumber
            )
            return restTimer.latestSnapshot
        }
        if workout.hasFinishedSets {
            dismissRestTimer()
            return restTimer.latestSnapshot
        }

        let timer = restTimer.latestSnapshot.timer
        let timerMatches = timer?.workoutId == workout.id
            && timer?.exerciseId == confirmedSet.exerciseId
            && timer?.setNumber == confirmedSet.setNumber
            && timer?.targetSeconds == confirmedExercise.restSeconds
        if startIfNeeded && !timerMatches {
            startRestTimer(
                targetSeconds: confirmedExercise.restSeconds,
                exerciseId: confirmedSet.exerciseId,
                setNumber: confirmedSet.setNumber
            )
        }
        return restTimer.latestSnapshot
    }

    private func dismissRestTimerIfMatching(exerciseId: String, setNumber: Int) {
        guard restTimer.activeState?.workoutId == workoutId,
              restTimer.activeState?.exerciseId == exerciseId,
              restTimer.activeState?.setNumber == setNumber else { return }
        dismissRestTimer()
    }

    private func isSuperseded(_ result: WorkoutRefreshResult) -> Bool {
        switch result {
        case .accepted(let snapshot):
            return !isCurrentVerifiedSnapshot(snapshot)
        case .superseded:
            return true
        case .failed:
            return false
        }
    }

    func correctCompletedSet(
        _ set: WorkoutSet,
        actualReps: Int,
        actualWeight: Double
    ) async throws {
        if let offlineCoordinator,
           let snapshot = offlineCoordinator.latestAttempt(forWorkoutId: workoutId) {
            if snapshot.attempt.status == .active {
                try await correctOfflineSet(
                    set,
                    actualReps: actualReps,
                    actualWeight: actualWeight,
                    coordinator: offlineCoordinator
                )
                return
            }
            guard snapshot.attempt.status == .completedSynced else {
                throw APIError.validation(
                    "Corrections are unavailable until this saved workout syncs."
                )
            }
        }
        guard let correctionClient = apiClient as? CompletedWorkoutSetCorrectionClient else {
            throw APIError.internalError("Completed set correction is unavailable")
        }
        guard workout?.id == workoutId,
              watchWorkoutController.beginSetWrite(workoutId: workoutId, itemId: set.id) else { return }
        defer { watchWorkoutController.endSetWrite(workoutId: workoutId, itemId: set.id) }
        let coordinator = watchWorkoutController.workoutReadCoordinator
        let mutation = coordinator.currentMutation(for: workoutId)

        do {
            let correctedSet = try await correctionClient.correctCompletedSet(
                id: set.id,
                actualReps: actualReps,
                actualWeight: actualWeight
            )
            guard coordinator.isCurrent(mutation), correctedSet.id == set.id else { return }
            updateSetInWorkout(
                setId: correctedSet.id,
                status: correctedSet.status,
                actualWeight: correctedSet.actualWeight,
                actualReps: correctedSet.actualReps
            )
        } catch {
            guard coordinator.isCurrent(mutation) else { return }
            throw error
        }
    }

    func unlogSet(_ set: WorkoutSet) async {
        if let offlineCoordinator,
           offlineCoordinator.activeAttempt(forWorkoutId: workoutId) != nil {
            await unlogOfflineSet(set, coordinator: offlineCoordinator)
            return
        }
        guard !isWorkoutMutationInProgress,
              workout?.id == workoutId,
              workout?.status == .inProgress,
              workout?.exercises?.contains(where: { exercise in
                  exercise.sets.contains(where: { $0.id == set.id && $0.status == .completed })
              }) == true,
              watchWorkoutController.beginSetWrite(workoutId: workoutId, itemId: set.id) else { return }
        defer { watchWorkoutController.endSetWrite(workoutId: workoutId, itemId: set.id) }
        let coordinator = watchWorkoutController.workoutReadCoordinator
        let mutation = coordinator.currentMutation(for: workoutId)

        // Optimistic update
        updateSetInWorkout(setId: set.id, status: .pending, actualWeight: nil, actualReps: nil)

        do {
            _ = try await apiClient.unlogSet(id: set.id)
            guard coordinator.isCurrent(mutation) else { return }
            if restTimer.activeState?.workoutId == workoutId,
               restTimer.activeState?.exerciseId == set.exerciseId,
               restTimer.activeState?.setNumber == set.setNumber {
                dismissRestTimer()
            }
            let result = await refreshVerifiedWorkoutSnapshot(allowDuringMutation: true)
            guard !isSuperseded(result) else { return }
            recordWorkoutOutcome(.write, outcome: .success)
        } catch {
            guard coordinator.isCurrent(mutation) else { return }
            // Rollback
            updateSetInWorkout(
                setId: set.id,
                status: .completed,
                actualWeight: set.actualWeight,
                actualReps: set.actualReps
            )
            let result = await refreshVerifiedWorkoutSnapshot(allowDuringMutation: true)
            guard !isSuperseded(result) else { return }
            recordWorkoutOutcome(.write, outcome: .error, error: error)
        }
    }

    func skipSet(_ set: WorkoutSet) async {
        if let offlineCoordinator,
           offlineCoordinator.activeAttempt(forWorkoutId: workoutId) != nil {
            await skipOfflineSet(set, coordinator: offlineCoordinator)
            return
        }
        guard !isWorkoutMutationInProgress,
              workout?.id == workoutId,
              workout?.status == .inProgress,
              workout?.exercises?.contains(where: { exercise in
                  exercise.sets.contains(where: { $0.id == set.id && $0.status == .pending })
              }) == true,
              watchWorkoutController.beginSetWrite(workoutId: workoutId, itemId: set.id) else { return }
        defer { watchWorkoutController.endSetWrite(workoutId: workoutId, itemId: set.id) }
        let coordinator = watchWorkoutController.workoutReadCoordinator
        let mutation = coordinator.currentMutation(for: workoutId)

        stateManager.updateCurrentExercise(exerciseId: set.exerciseId)
        // Optimistic update
        updateSetInWorkout(setId: set.id, status: .skipped, actualWeight: nil, actualReps: nil)

        do {
            _ = try await apiClient.skipSet(id: set.id)
            guard coordinator.isCurrent(mutation) else { return }
            if workout?.hasFinishedSets == true {
                dismissRestTimer()
            }
            let result = await refreshVerifiedWorkoutSnapshot(allowDuringMutation: true)
            guard !isSuperseded(result) else { return }
            recordWorkoutOutcome(.write, outcome: .success)
        } catch {
            guard coordinator.isCurrent(mutation) else { return }
            // Rollback
            updateSetInWorkout(setId: set.id, status: .pending, actualWeight: nil, actualReps: nil)
            let result = await refreshVerifiedWorkoutSnapshot(allowDuringMutation: true)
            guard !isSuperseded(result) else { return }
            recordWorkoutOutcome(.write, outcome: .error, error: error)
        }
    }

    func addSet(exerciseId: String) async {
        if let offlineCoordinator,
           offlineCoordinator.activeAttempt(forWorkoutId: workoutId) != nil {
            await addOfflineSet(exerciseId: exerciseId, coordinator: offlineCoordinator)
            return
        }
        guard !isWorkoutMutationInProgress,
              watchWorkoutController.beginSetWrite(workoutId: workoutId, itemId: exerciseId) else { return }
        defer { watchWorkoutController.endSetWrite(workoutId: workoutId, itemId: exerciseId) }
        let coordinator = watchWorkoutController.workoutReadCoordinator
        let mutation = coordinator.currentMutation(for: workoutId)

        do {
            let result = try await apiClient.addSet(workoutId: workoutId, exerciseId: exerciseId)
            guard coordinator.isCurrent(mutation) else { return }
            if let newSet = result.currentWorkoutSet {
                appendSetToExercise(exerciseId: exerciseId, set: newSet)
            }
            let refreshResult = await refreshVerifiedWorkoutSnapshot(allowDuringMutation: true)
            guard !isSuperseded(refreshResult) else { return }
            recordWorkoutOutcome(.write, outcome: .success)
        } catch {
            guard coordinator.isCurrent(mutation) else { return }
            let refreshResult = await refreshVerifiedWorkoutSnapshot(allowDuringMutation: true)
            guard !isSuperseded(refreshResult) else { return }
            recordWorkoutOutcome(.write, outcome: .error, error: error)
        }
    }

    func removeSet(exerciseId: String) async {
        if let offlineCoordinator,
           offlineCoordinator.activeAttempt(forWorkoutId: workoutId) != nil {
            await removeOfflineSet(exerciseId: exerciseId, coordinator: offlineCoordinator)
            return
        }
        guard !isWorkoutMutationInProgress,
              watchWorkoutController.beginSetWrite(workoutId: workoutId, itemId: exerciseId) else { return }
        defer { watchWorkoutController.endSetWrite(workoutId: workoutId, itemId: exerciseId) }
        let coordinator = watchWorkoutController.workoutReadCoordinator
        let mutation = coordinator.currentMutation(for: workoutId)

        do {
            _ = try await apiClient.removeSet(workoutId: workoutId, exerciseId: exerciseId)
            guard coordinator.isCurrent(mutation) else { return }
            removeLastPendingSetFromExercise(exerciseId: exerciseId)
            let refreshResult = await refreshVerifiedWorkoutSnapshot(allowDuringMutation: true)
            guard !isSuperseded(refreshResult) else { return }
            recordWorkoutOutcome(.write, outcome: .success)
        } catch {
            guard coordinator.isCurrent(mutation) else { return }
            let refreshResult = await refreshVerifiedWorkoutSnapshot(allowDuringMutation: true)
            guard !isSuperseded(refreshResult) else { return }
            recordWorkoutOutcome(.write, outcome: .error, error: error)
        }
    }

    func recordWorkoutOutcome(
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
