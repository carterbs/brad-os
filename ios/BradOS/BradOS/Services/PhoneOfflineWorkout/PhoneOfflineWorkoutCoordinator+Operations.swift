import Foundation
import BradOSCore

extension PhoneOfflineWorkoutCoordinator {
    func startWorkout(
        workoutId: String,
        allowStalePackage: Bool = false,
        confirmedVacationRevision: Int? = nil
    ) async throws -> OfflineWorkoutAttemptSnapshot {
        if let existing = try? await store.activeAttempt(forWorkoutId: workoutId) {
            await refreshFromStore()
            return existing
        }
        guard let scope = await store.currentScope(), activeScope == nil || activeScope == scope else {
            throw PhoneOfflineWorkoutCoordinatorError.scopeUnavailable
        }
        let cached = try await store.cachedPackage(forWorkoutId: workoutId)
        let hasRawPackage = cached.map { package in
            serverPackagesByPackageId[package.package.packageId] != nil
                || (try? preparedPackageStore.package(
                    packageId: package.package.packageId,
                    workoutId: workoutId,
                    scope: scope
                )) != nil
        } ?? false
        if !hasRawPackage {
            _ = try await prepareAndCache(
                workoutId: workoutId,
                timeZone: TimeZone.current.identifier,
                scope: scope
            )
        }
        let result = try await store.startAttempt(
            workoutId: workoutId,
            allowStalePackage: allowStalePackage,
            confirmedVacationRevision: confirmedVacationRevision
        )
        do {
            try recordHealthEffectStart(snapshot: result.snapshot, scope: scope)
        } catch {
            recordError(error)
        }
        await refreshFromStore()
        sendPackageToWatchIfAvailable(workoutId: workoutId)
        if let start = result.snapshot.operations.first { sendOperationToWatch(start) }
        publishWatchContext(workoutId: workoutId)
        scheduleReplayIfNeeded()
        return result.snapshot
    }

    func logSet(
        workoutId: String,
        setId: String,
        exerciseId: String,
        reps: Int,
        weight: Double
    ) async throws -> OfflineWorkoutAttemptSnapshot {
        try await recordOperation(
            workoutId: workoutId,
            kind: .logSet,
            payload: .init(
                exerciseId: exerciseId,
                setId: setId,
                actualReps: reps,
                actualWeight: weight,
                status: .completed
            )
        )
    }

    func skipSet(
        workoutId: String,
        setId: String,
        exerciseId: String
    ) async throws -> OfflineWorkoutAttemptSnapshot {
        try await recordOperation(
            workoutId: workoutId,
            kind: .skipSet,
            payload: .init(exerciseId: exerciseId, setId: setId, status: .skipped)
        )
    }

    func unlogSet(
        workoutId: String,
        setId: String,
        exerciseId: String
    ) async throws -> OfflineWorkoutAttemptSnapshot {
        try await recordOperation(
            workoutId: workoutId,
            kind: .unlogSet,
            payload: .init(exerciseId: exerciseId, setId: setId)
        )
    }

    func correctSet(
        workoutId: String,
        setId: String,
        exerciseId: String,
        reps: Int,
        weight: Double
    ) async throws -> OfflineWorkoutAttemptSnapshot {
        try await recordOperation(
            workoutId: workoutId,
            kind: .correctSet,
            payload: .init(
                exerciseId: exerciseId,
                setId: setId,
                actualReps: reps,
                actualWeight: weight
            )
        )
    }

    func addSet(
        workoutId: String,
        exerciseId: String
    ) async throws -> OfflineWorkoutAttemptSnapshot {
        guard let snapshot = activeAttempt(forWorkoutId: workoutId) else {
            throw PhoneOfflineWorkoutCoordinatorError.noActiveAttempt(workoutId)
        }
        guard let exercise = snapshot.projection.exercise(withId: exerciseId) else {
            throw PhoneOfflineWorkoutCoordinatorError.exerciseNotFound(exerciseId)
        }
        let activeSets = exercise.activeSets.sorted { $0.setNumber < $1.setNumber }
        guard let lastSet = activeSets.last else {
            throw PhoneOfflineWorkoutCoordinatorError.exerciseNotFound(exerciseId)
        }
        let newSetNumber = (activeSets.map(\.setNumber).max() ?? 0) + 1
        let newSetId = UUID().uuidString.lowercased()
        return try await recordOperation(
            workoutId: workoutId,
            kind: .addSet,
            payload: .init(
                exerciseId: exerciseId,
                newSetId: newSetId,
                newSetNumber: newSetNumber,
                targetReps: lastSet.targetReps,
                targetWeight: lastSet.targetWeight,
                sourceSetId: lastSet.id
            )
        )
    }

    func removeSet(
        workoutId: String,
        exerciseId: String
    ) async throws -> OfflineWorkoutAttemptSnapshot {
        guard let snapshot = activeAttempt(forWorkoutId: workoutId) else {
            throw PhoneOfflineWorkoutCoordinatorError.noActiveAttempt(workoutId)
        }
        guard let exercise = snapshot.projection.exercise(withId: exerciseId) else {
            throw PhoneOfflineWorkoutCoordinatorError.exerciseNotFound(exerciseId)
        }
        guard let pendingSet = exercise.activeSets
            .filter({ $0.status == .pending })
            .sorted(by: { $0.setNumber > $1.setNumber })
            .first else {
            throw PhoneOfflineWorkoutCoordinatorError.noPendingSet(exerciseId)
        }
        return try await recordOperation(
            workoutId: workoutId,
            kind: .removeSet,
            payload: .init(exerciseId: exerciseId, setId: pendingSet.id)
        )
    }

    func reorderExercises(
        workoutId: String,
        exerciseIds: [String]
    ) async throws -> OfflineWorkoutAttemptSnapshot {
        guard let snapshot = activeAttempt(forWorkoutId: workoutId) else {
            throw PhoneOfflineWorkoutCoordinatorError.noActiveAttempt(workoutId)
        }
        let currentIds = snapshot.projection.exercises.map(\.exerciseId)
        guard exerciseIds.count == currentIds.count,
              Set(exerciseIds) == Set(currentIds),
              Set(exerciseIds).count == exerciseIds.count else {
            throw OfflineWorkoutStoreError.invalidOperation("exerciseOrder")
        }
        return try await recordOperation(
            workoutId: workoutId,
            kind: .reorderExercises,
            payload: .init(exerciseOrder: exerciseIds)
        )
    }

    func completeWorkout(
        workoutId: String,
        confirmedRemainingSets: Bool
    ) async throws -> OfflineWorkoutAttemptSnapshot {
        guard let snapshot = activeAttempt(forWorkoutId: workoutId) else {
            throw PhoneOfflineWorkoutCoordinatorError.noActiveAttempt(workoutId)
        }
        if snapshot.projection.pendingSetCount > 0, !confirmedRemainingSets {
            throw OfflineWorkoutStoreError.remainingSetsUnconfirmed
        }
        let completedAt = nowProvider()
        let completed = try await recordOperation(
            workoutId: workoutId,
            kind: .complete,
            payload: .init(
                confirmedRemainingSets: confirmedRemainingSets,
                completedAt: completedAt
            )
        )
        updateHealthEffectEnded(snapshot: completed, endedAt: completedAt)
        publishWatchElapsedEnded(workoutId: workoutId)
        await processPendingHealthEffects()
        scheduleReplayIfNeeded()
        return completed
    }

    func setCurrentExercise(
        workoutId: String,
        exerciseId: String
    ) async throws -> OfflineWorkoutAttemptSnapshot {
        guard let snapshot = activeAttempt(forWorkoutId: workoutId) else {
            throw PhoneOfflineWorkoutCoordinatorError.noActiveAttempt(workoutId)
        }
        let updated = try await store.setCurrentExercise(
            attemptId: snapshot.attempt.attemptId,
            exerciseId: exerciseId
        )
        await refreshFromStore()
        publishWatchContext(workoutId: workoutId)
        return updated
    }

    @discardableResult
    func dismissRest(attemptId: String, sourceOperationId: String) async -> Bool {
        do {
            try await store.dismissRest(attemptId: attemptId, sourceOperationId: sourceOperationId)
            await refreshFromStore()
            return true
        } catch {
            recordError(error)
            return false
        }
    }

    func retryPending() async {
        let snapshots = Array(attemptsByWorkoutId.values.joined())
        for snapshot in snapshots {
            for (operationId, delivery) in snapshot.deliveries {
                let failure = delivery.lastFailure
                guard failure == nil || failure?.isTransient == true || failure == .authExpired else {
                    continue
                }
                _ = try? await store.resetRetry(
                    operationId: operationId,
                    attemptId: snapshot.attempt.attemptId
                )
            }
        }
        await replayPending()
    }

    func resolveConflict(
        conflictId: String,
        resolution: OfflineWorkoutConflictResolution
    ) async throws {
        _ = try await store.resolveConflict(conflictId: conflictId, resolution: resolution)
        await refreshFromStore()
        scheduleReplayIfNeeded()
    }

    private func recordOperation(
        workoutId: String,
        kind: OfflineWorkoutOperationKind,
        payload: OfflineWorkoutOperationPayload
    ) async throws -> OfflineWorkoutAttemptSnapshot {
        guard let snapshot = activeAttempt(forWorkoutId: workoutId) else {
            throw PhoneOfflineWorkoutCoordinatorError.noActiveAttempt(workoutId)
        }
        let draft = OfflineWorkoutOperationDraft(
            kind: kind,
            payload: payload,
            causalParentId: snapshot.operations.last?.operationId,
            clientTimestamp: nowProvider()
        )
        let acceptance = try await store.recordLocalOperation(
            attemptId: snapshot.attempt.attemptId,
            draft: draft
        )
        await refreshFromStore()
        publishWatchContext(workoutId: workoutId)
        sendOperationToWatch(acceptance.operation)
        scheduleReplayIfNeeded()
        return acceptance.snapshot
    }

    private func recordHealthEffectStart(
        snapshot: OfflineWorkoutAttemptSnapshot,
        scope: OfflineWorkoutScope
    ) throws {
        if (try? healthEffectStore.effect(
            attemptId: snapshot.attempt.attemptId,
            scopeId: scope.identifier
        )) != nil {
            return
        }
        let delegated = watchController?.isWatchReachable == true
        let effect = PhoneWorkoutHealthEffect(
            effectId: "healthKit:\(snapshot.attempt.attemptId)",
            scopeId: scope.identifier,
            workoutId: snapshot.attempt.workoutId,
            attemptId: snapshot.attempt.attemptId,
            startedAt: snapshot.attempt.startedAt,
            endedAt: nil,
            state: delegated ? .delegatedToWatch : .pending,
            errorCategory: nil,
            updatedAt: nowProvider()
        )
        try healthEffectStore.save(effect)
    }

    func updateHealthEffectEnded(
        snapshot: OfflineWorkoutAttemptSnapshot,
        endedAt: Date
    ) {
        let scopeId = snapshot.attempt.scope.identifier
        var effect = (try? healthEffectStore.effect(
            attemptId: snapshot.attempt.attemptId,
            scopeId: scopeId
        )) ?? PhoneWorkoutHealthEffect(
            effectId: "healthKit:\(snapshot.attempt.attemptId)",
            scopeId: scopeId,
            workoutId: snapshot.attempt.workoutId,
            attemptId: snapshot.attempt.attemptId,
            startedAt: snapshot.attempt.startedAt,
            endedAt: nil,
            state: snapshot.attempt.startedByDeviceId != localDeviceId || watchController?.isWorkoutActive == true
                ? .delegatedToWatch : .pending,
            errorCategory: nil,
            updatedAt: nowProvider()
        )
        effect.endedAt = endedAt
        effect.updatedAt = nowProvider()
        try? healthEffectStore.save(effect)
    }
}
