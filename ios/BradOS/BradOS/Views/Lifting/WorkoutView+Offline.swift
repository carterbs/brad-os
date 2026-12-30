import SwiftUI
import BradOSCore

extension WorkoutView {
    @ViewBuilder
    var exerciseOrderEditorSheet: some View {
        if let workout, let exercises = workout.exercises {
            WorkoutExerciseOrderEditor(exercises: exercises) { exerciseIds in
                guard stateManager.updateExerciseOrder(
                    exerciseIds,
                    forWorkoutId: workoutId
                ) else {
                    return false
                }
                self.workout = workout.applyingExerciseOrder(exerciseIds)
                if let offlineCoordinator,
                   offlineCoordinator.activeAttempt(forWorkoutId: workoutId) != nil {
                    Task {
                        do {
                            _ = try await offlineCoordinator.reorderExercises(
                                workoutId: workoutId,
                                exerciseIds: exerciseIds
                            )
                            self.workout = offlineCoordinator.workoutForDisplay(
                                workoutId: workoutId
                            )
                        } catch {
                            self.workout = workout
                            offlineActionError = error.localizedDescription
                        }
                    }
                } else {
                    Task { await refreshVerifiedWorkoutState() }
                }
                return true
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
    }

    @ViewBuilder
    var offlineStatusSection: some View {
        if let offlineCoordinator {
            WorkoutOfflineStatusSection(
                coordinator: offlineCoordinator,
                workoutId: workoutId,
                isPaused: isVacationPaused,
                isFuturePause: isFutureVacationWorkout,
                onStartSaved: { await startOfflineWorkout(offlineCoordinator, allowStalePackage: true) },
                onWorkoutChanged: {
                    workout = offlineCoordinator.workoutForDisplay(workoutId: workoutId)
                }
            )
        }
    }

    var isOfflineReadOnly: Bool {
        guard let offlineCoordinator,
              let snapshot = offlineCoordinator.activeAttempt(forWorkoutId: workoutId) else { return false }
        return snapshot.custody.state != .active
            || snapshot.custody.ownerDeviceId != offlineCoordinator.localDeviceId
            || !snapshot.unresolvedConflicts.isEmpty
    }

    var workoutHasPendingSets: Bool {
        workout?.exercises?.contains { exercise in
            exercise.sets.contains { $0.status == .pending }
        } ?? false
    }

    func loadOfflineWorkout(
        _ coordinator: OfflineWorkoutService,
        allowDuringMutation: Bool
    ) async {
        restTimer.reconcile(forWorkoutId: workoutId)
        await coordinator.refreshFromStore()
        if let localWorkout = coordinator.workoutForDisplay(workoutId: workoutId) {
            applyOfflineWorkout(localWorkout, coordinator: coordinator)
            return
        }
        await loadServerWorkoutForOfflineFallback()
    }

    func refreshOfflineWorkoutSnapshot(
        _ coordinator: OfflineWorkoutService,
        allowDuringMutation: Bool,
        reconcileLiveActivity: Bool
    ) async -> WorkoutRefreshResult {
        let presentation = ensureWorkoutPresentation()
        let readCoordinator = watchWorkoutController.workoutReadCoordinator
        guard let read = readCoordinator.issueRead(for: workoutId, presentation: presentation) else {
            return .superseded
        }
        await coordinator.refreshFromStore()
        guard let localWorkout = coordinator.workoutForDisplay(workoutId: workoutId) else {
            return .failed
        }
        let verifiedAt = Date()
        displayOfflineWorkout(localWorkout)
        isLoading = false
        error = nil
        if reconcileLiveActivity {
            scheduleLiveActivityReconciliation(
                for: localWorkout,
                restTimerSnapshot: restTimer.latestSnapshot,
                verifiedAt: verifiedAt
            )
        }
        if localWorkout.status == .inProgress {
            watchWorkoutController.sendWorkoutContext(from: localWorkout)
        } else {
            watchWorkoutController.sendWorkoutElapsedState(from: localWorkout)
        }
        return .accepted(VerifiedWorkoutSnapshot(
            ticket: read,
            workout: localWorkout,
            verifiedAt: verifiedAt
        ))
    }

    func startOfflineWorkout(
        _ coordinator: OfflineWorkoutService,
        allowStalePackage: Bool
    ) async {
        guard !isStarting, !isFutureVacationWorkout else { return }
        isStarting = true
        defer { isStarting = false }
        do {
            let snapshot = try await coordinator.startWorkout(
                workoutId: workoutId,
                allowStalePackage: allowStalePackage,
                confirmedVacationRevision: isVacationPaused ? vacationPauseRevision : nil
            )
            stateManager.initializeForWorkout(workoutId: workoutId)
            if let exerciseId = snapshot.projection.currentExerciseId {
                stateManager.updateCurrentExercise(exerciseId: exerciseId)
            }
            applyOfflineWorkout(
                coordinator.workoutForDisplay(workoutId: workoutId),
                coordinator: coordinator
            )
            recordWorkoutOutcome(.start, outcome: .success)
        } catch {
            if coordinator.packagesByWorkoutId[workoutId] == nil {
                offlineActionError = "Not downloaded for offline use. Connect and refresh before starting."
            } else {
                offlineActionError = error.localizedDescription
            }
            recordWorkoutOutcome(.start, outcome: .error, error: error)
        }
    }

    func logOfflineSet(
        _ set: WorkoutSet,
        exercise: WorkoutExercise,
        coordinator: OfflineWorkoutService
    ) async {
        guard !offlineSetActionInFlight else { return }
        offlineSetActionInFlight = true
        defer { offlineSetActionInFlight = false }
        let edit = localSetEdits[set.id]
        let weight = edit?.weight ?? set.targetWeight
        let reps = Int(edit?.reps ?? Double(set.targetReps))
        do {
            _ = try await coordinator.logSet(
                workoutId: workoutId,
                setId: set.id,
                exerciseId: set.exerciseId,
                reps: reps,
                weight: weight
            )
            localSetEdits.removeValue(forKey: set.id)
            stateManager.removePendingEdit(setId: set.id)
            stateManager.updateSet(
                setId: set.id,
                reps: reps,
                weight: weight,
                status: .completed
            )
            stateManager.updateCurrentExercise(exerciseId: set.exerciseId)
            applyOfflineWorkout(
                coordinator.workoutForDisplay(workoutId: workoutId),
                coordinator: coordinator
            )
            if workout?.hasFinishedSets == true {
                dismissRestTimer()
            } else {
                startRestTimer(
                    targetSeconds: exercise.restSeconds,
                    exerciseId: set.exerciseId,
                    setNumber: set.setNumber
                )
            }
            recordWorkoutOutcome(.write, outcome: .success)
        } catch {
            offlineActionError = error.localizedDescription
            recordWorkoutOutcome(.write, outcome: .error, error: error)
        }
    }

    func skipOfflineSet(
        _ set: WorkoutSet,
        coordinator: OfflineWorkoutService
    ) async {
        guard !offlineSetActionInFlight else { return }
        offlineSetActionInFlight = true
        defer { offlineSetActionInFlight = false }
        do {
            _ = try await coordinator.skipSet(
                workoutId: workoutId,
                setId: set.id,
                exerciseId: set.exerciseId
            )
            stateManager.updateCurrentExercise(exerciseId: set.exerciseId)
            stateManager.updateSet(
                setId: set.id,
                reps: set.targetReps,
                weight: set.targetWeight,
                status: .skipped
            )
            applyOfflineWorkout(
                coordinator.workoutForDisplay(workoutId: workoutId),
                coordinator: coordinator
            )
            if workout?.hasFinishedSets == true {
                dismissRestTimer()
            }
            recordWorkoutOutcome(.write, outcome: .success)
        } catch {
            offlineActionError = error.localizedDescription
            recordWorkoutOutcome(.write, outcome: .error, error: error)
        }
    }

    func unlogOfflineSet(
        _ set: WorkoutSet,
        coordinator: OfflineWorkoutService
    ) async {
        guard !offlineSetActionInFlight else { return }
        offlineSetActionInFlight = true
        defer { offlineSetActionInFlight = false }
        do {
            _ = try await coordinator.unlogSet(
                workoutId: workoutId,
                setId: set.id,
                exerciseId: set.exerciseId
            )
            stateManager.updateSet(
                setId: set.id,
                reps: set.targetReps,
                weight: set.targetWeight,
                status: .pending
            )
            applyOfflineWorkout(
                coordinator.workoutForDisplay(workoutId: workoutId),
                coordinator: coordinator
            )
            if restTimer.activeState?.workoutId == workoutId,
               restTimer.activeState?.exerciseId == set.exerciseId,
               restTimer.activeState?.setNumber == set.setNumber {
                dismissRestTimer()
            }
            recordWorkoutOutcome(.write, outcome: .success)
        } catch {
            offlineActionError = error.localizedDescription
            recordWorkoutOutcome(.write, outcome: .error, error: error)
        }
    }

    func correctOfflineSet(
        _ set: WorkoutSet,
        actualReps: Int,
        actualWeight: Double,
        coordinator: OfflineWorkoutService
    ) async throws {
        _ = try await coordinator.correctSet(
            workoutId: workoutId,
            setId: set.id,
            exerciseId: set.exerciseId,
            reps: actualReps,
            weight: actualWeight
        )
        applyOfflineWorkout(
            coordinator.workoutForDisplay(workoutId: workoutId),
            coordinator: coordinator
        )
    }

    func addOfflineSet(
        exerciseId: String,
        coordinator: OfflineWorkoutService
    ) async {
        guard !offlineSetActionInFlight else { return }
        offlineSetActionInFlight = true
        defer { offlineSetActionInFlight = false }
        do {
            _ = try await coordinator.addSet(
                workoutId: workoutId,
                exerciseId: exerciseId
            )
            applyOfflineWorkout(
                coordinator.workoutForDisplay(workoutId: workoutId),
                coordinator: coordinator
            )
            recordWorkoutOutcome(.write, outcome: .success)
        } catch {
            offlineActionError = error.localizedDescription
            recordWorkoutOutcome(.write, outcome: .error, error: error)
        }
    }

    func removeOfflineSet(
        exerciseId: String,
        coordinator: OfflineWorkoutService
    ) async {
        guard !offlineSetActionInFlight else { return }
        offlineSetActionInFlight = true
        defer { offlineSetActionInFlight = false }
        do {
            _ = try await coordinator.removeSet(
                workoutId: workoutId,
                exerciseId: exerciseId
            )
            applyOfflineWorkout(
                coordinator.workoutForDisplay(workoutId: workoutId),
                coordinator: coordinator
            )
            recordWorkoutOutcome(.write, outcome: .success)
        } catch {
            offlineActionError = error.localizedDescription
            recordWorkoutOutcome(.write, outcome: .error, error: error)
        }
    }

    func completeOfflineWorkout(
        confirmedRemainingSets: Bool,
        coordinator: OfflineWorkoutService
    ) async {
        isCompleting = true
        defer { isCompleting = false }
        do {
            _ = try await coordinator.completeWorkout(
                workoutId: workoutId,
                confirmedRemainingSets: confirmedRemainingSets
            )
            applyOfflineWorkout(
                coordinator.workoutForDisplay(workoutId: workoutId),
                coordinator: coordinator
            )
            showingTimerOverlay = false
            showingStretchPrompt = true
            dismissRestTimer()
            stateManager.clearState(for: workoutId)
            recordWorkoutOutcome(.end, outcome: .success)
        } catch {
            offlineActionError = error.localizedDescription
            recordWorkoutOutcome(.end, outcome: .error, error: error)
        }
    }

    func displayOfflineWorkout(_ updated: Workout) {
        guard updated.id == workoutId else { return }
        workout = updated

        // A Watch handoff can arrive without this screen ever calling startOfflineWorkout.
        // Select the phone draft before set edits or the rest timer write to it.
        guard updated.status == .inProgress, stateManager.currentState?.workoutId != workoutId else { return }
        if let stored = stateManager.loadState(for: workoutId) {
            restoreLocalState(from: stored)
        } else {
            stateManager.initializeForWorkout(workoutId: workoutId)
        }
        restTimer.reconcile(forWorkoutId: workoutId)
    }

    func applyOfflineWorkout(
        _ workout: Workout?,
        coordinator: OfflineWorkoutService
    ) {
        guard let workout else { return }
        var displayed = workout
        if coordinator.latestAttempt(forWorkoutId: workoutId) == nil,
           let draft = coordinator.legacyDraft(forWorkoutId: workoutId) {
            displayed = coordinator.applyingLegacyDraft(draft, to: displayed)
            restoreLegacyPendingEdits(
                coordinator.legacyPendingEdits(forWorkoutId: workoutId),
                in: displayed
            )
        }
        displayOfflineWorkout(displayed)
        isLoading = false
        error = nil
        syncStateWithServer()
        scheduleLiveActivityReconciliation(
            for: displayed,
            restTimerSnapshot: restTimer.latestSnapshot,
            verifiedAt: Date()
        )
        if displayed.status == .inProgress {
            watchWorkoutController.sendWorkoutContext(from: displayed)
        } else if displayed.status == .completed || displayed.status == .skipped {
            watchWorkoutController.sendWorkoutElapsedState(from: displayed)
        }
    }

    private func restoreLegacyPendingEdits(
        _ edits: [String: PendingEdit],
        in workout: Workout
    ) {
        guard let exercises = workout.exercises else { return }
        let setsById = Dictionary(
            uniqueKeysWithValues: exercises.flatMap(\.sets).map { ($0.id, $0) }
        )
        for (setId, edit) in edits {
            guard let set = setsById[setId], set.status == .pending else { continue }
            localSetEdits[setId] = SetEditState(
                weight: edit.weight ?? set.targetWeight,
                reps: Double(edit.reps ?? set.targetReps)
            )
        }
    }

    private func loadServerWorkoutForOfflineFallback() async {
        let presentation = ensureWorkoutPresentation()
        let coordinator = watchWorkoutController.workoutReadCoordinator
        guard let read = coordinator.issueRead(for: workoutId, presentation: presentation) else { return }
        isLoading = workout == nil
        error = nil
        do {
            let verifiedWorkout = try await apiClient.getWorkout(id: workoutId)
            guard coordinator.isCurrent(read), verifiedWorkout.id == workoutId else { return }
            workout = verifiedWorkout
            isLoading = false
            if verifiedWorkout.status == .inProgress {
                let storedState = stateManager.loadState(for: workoutId)
                if let storedState {
                    restoreLocalState(from: storedState)
                    syncStateWithServer()
                } else {
                    stateManager.initializeForWorkout(workoutId: workoutId)
                }
                watchWorkoutController.sendWorkoutContext(from: verifiedWorkout)
            } else if verifiedWorkout.status == .completed || verifiedWorkout.status == .skipped {
                stateManager.clearState(for: workoutId)
                watchWorkoutController.sendWorkoutElapsedState(from: verifiedWorkout)
            }
            scheduleLiveActivityReconciliation(
                for: verifiedWorkout,
                restTimerSnapshot: restTimer.latestSnapshot,
                verifiedAt: Date()
            )
        } catch {
            guard coordinator.isCurrent(read) else { return }
            self.error = error
            isLoading = false
        }
    }
}
