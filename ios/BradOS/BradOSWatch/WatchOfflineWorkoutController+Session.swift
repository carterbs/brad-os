import Foundation

extension WatchOfflineWorkoutController {
    func startAttempt(workoutId: String, allowStalePackage: Bool = false) async -> Bool {
        guard !isStartingAttempt else { return false }
        if let active = state.attempts.first(where: { $0.attempt.status == .active }) {
            state.errorMessage = active.attempt.workoutId == workoutId
                ? "Workout already active"
                : "Finish current workout first"
            publishState()
            return false
        }
        isStartingAttempt = true
        state.isSaving = true
        defer { isStartingAttempt = false }
        do {
            let result = try await store.startAttempt(
                workoutId: workoutId,
                allowStalePackage: allowStalePackage
            )
            state.isSaving = false
            state.errorMessage = nil
            state.saveError = nil
            state.failedDraft = nil
            lastCompletedAttemptId = nil
            await beginHealthEffectIfNeeded(for: result.snapshot, ownsHealth: true)
            await refresh()
            await syncPendingOperations()
            return true
        } catch {
            state.isSaving = false
            state.errorMessage = Self.safeMessage(for: error)
            publishState()
            return false
        }
    }

    func logSet(
        attemptId: String,
        exerciseId: String,
        setId: String,
        reps: Int,
        weight: Double,
        operationId: String? = nil,
        timestamp: Date? = nil
    ) async -> WatchLogSetOutcome {
        guard reps >= 0, weight.isFinite, weight >= 0 else {
            let message = "Enter valid weight and reps"
            state.saveError = message
            publishState()
            return .failed(message)
        }
        guard let snapshot = attemptSnapshot(for: attemptId), snapshot.attempt.status == .active else {
            let message = "Workout finished"
            state.saveError = message
            publishState()
            return .failed(message)
        }
        guard !inFlightSetIds.contains(setId) else {
            return .failed("Saving set")
        }
        inFlightSetIds.insert(setId)
        defer { inFlightSetIds.remove(setId) }
        let attemptedDraft = WatchSetDraft(
            attemptId: attemptId,
            exerciseId: exerciseId,
            setId: setId,
            weight: weight,
            reps: reps,
            operationId: operationId ?? UUID().uuidString.lowercased(),
            timestamp: timestamp ?? now()
        )
        let payload = OfflineWorkoutOperationPayload(
            exerciseId: exerciseId,
            setId: setId,
            actualReps: reps,
            actualWeight: weight,
            status: .completed
        )
        if state.activeAttemptId == attemptId, state.activeIsLocalWriter {
            return await saveLocalLogSet(
                attemptId: attemptId,
                draft: attemptedDraft,
                payload: payload
            )
        }
        if state.activeAttemptId == attemptId, state.activeIsForwardingToOwner {
            return await forwardLogSet(
                snapshot: snapshot,
                draft: attemptedDraft,
                payload: payload
            )
        }
        let message = "Read only · Continue on iPhone"
        state.saveError = message
        publishState()
        return .failed(message)
    }

    func correctSet(
        attemptId: String,
        exerciseId: String,
        setId: String,
        reps: Int,
        weight: Double
    ) async -> Bool {
        guard reps >= 0, weight.isFinite, weight >= 0 else {
            state.saveError = "Enter valid weight and reps"
            publishState()
            return false
        }
        let payload = OfflineWorkoutOperationPayload(
            exerciseId: exerciseId,
            setId: setId,
            actualReps: reps,
            actualWeight: weight
        )
        return await performSetOperation(
            attemptId: attemptId,
            kind: .correctSet,
            payload: payload,
            saveErrorMessage: "Correction not saved — retry"
        )
    }

    func skipSet(attemptId: String, exerciseId: String, setId: String) async -> Bool {
        let payload = OfflineWorkoutOperationPayload(
            exerciseId: exerciseId,
            setId: setId,
            status: .skipped
        )
        return await performSetOperation(
            attemptId: attemptId,
            kind: .skipSet,
            payload: payload,
            saveErrorMessage: "Skip not saved — retry"
        )
    }

    func undoSkipSet(attemptId: String, exerciseId: String, setId: String) async -> Bool {
        let payload = OfflineWorkoutOperationPayload(exerciseId: exerciseId, setId: setId)
        return await performSetOperation(
            attemptId: attemptId,
            kind: .undoSkipSet,
            payload: payload,
            saveErrorMessage: "Set not saved — retry"
        )
    }

    func unlogSet(attemptId: String, exerciseId: String, setId: String) async -> Bool {
        let payload = OfflineWorkoutOperationPayload(exerciseId: exerciseId, setId: setId)
        return await performSetOperation(
            attemptId: attemptId,
            kind: .unlogSet,
            payload: payload,
            saveErrorMessage: "Set not saved — retry"
        )
    }

    func reorderExercises(attemptId: String, order: [String]) async -> Bool {
        let payload = OfflineWorkoutOperationPayload(exerciseOrder: order)
        return await performSetOperation(
            attemptId: attemptId,
            kind: .reorderExercises,
            payload: payload,
            saveErrorMessage: "Order not saved — retry"
        )
    }

    func moveExercise(
        attemptId: String,
        exerciseId: String,
        direction: WatchExerciseMoveDirection
    ) async -> Bool {
        guard let current = attemptSnapshot(for: attemptId),
              let order = current.projection.exerciseOrder.firstIndex(of: exerciseId) else {
            return false
        }
        let target = direction == .up ? order - 1 : order + 1
        var updatedOrder = current.projection.exerciseOrder
        guard updatedOrder.indices.contains(target) else { return false }
        updatedOrder.swapAt(order, target)
        return await reorderExercises(attemptId: attemptId, order: updatedOrder)
    }

    func addSet(
        attemptId: String,
        exerciseId: String,
        targetReps: Int? = nil,
        targetWeight: Double? = nil
    ) async -> OfflineWorkoutProjectedSet? {
        guard let snapshot = attemptSnapshot(for: attemptId),
              let exercise = snapshot.projection.exercise(withId: exerciseId) else {
            return nil
        }
        let activeSets = exercise.activeSets
        let nextNumber = (activeSets.map(\.setNumber).max() ?? 0) + 1
        let lastSet = activeSets.last
        let reps = targetReps ?? lastSet?.targetReps ?? 8
        let weight = targetWeight ?? lastSet?.targetWeight ?? 0
        let newSetId = "watch-extra-\(UUID().uuidString.lowercased())"
        let payload = OfflineWorkoutOperationPayload(
            exerciseId: exerciseId,
            newSetId: newSetId,
            newSetNumber: nextNumber,
            targetReps: reps,
            targetWeight: weight,
            weightUnit: exercise.weightUnit
        )
        let saved = await performSetOperation(
            attemptId: attemptId,
            kind: .addSet,
            payload: payload,
            saveErrorMessage: "Set not added — retry"
        )
        return saved ? state.activeSnapshot?.projection.set(withId: newSetId) : nil
    }

    func removeSet(attemptId: String, exerciseId: String, setId: String) async -> Bool {
        guard let snapshot = attemptSnapshot(for: attemptId),
              let set = snapshot.projection.set(withId: setId),
              set.status == .pending else {
            state.saveError = "Only unused pending sets can be removed"
            publishState()
            return false
        }
        let payload = OfflineWorkoutOperationPayload(exerciseId: exerciseId, setId: setId)
        return await performSetOperation(
            attemptId: attemptId,
            kind: .removeSet,
            payload: payload,
            saveErrorMessage: "Set not removed — retry"
        )
    }

    func completeAttempt(attemptId: String, confirmRemainingSets: Bool) async -> Bool {
        guard !state.isSaving,
              let snapshot = attemptSnapshot(for: attemptId),
              snapshot.attempt.status == .active else {
            state.saveError = "Workout finished"
            publishState()
            return false
        }
        guard state.activeAttemptId == attemptId, state.activeIsLocalWriter else {
            state.saveError = "Finish on iPhone"
            publishState()
            return false
        }
        if snapshot.projection.pendingSetCount > 0, !confirmRemainingSets {
            state.saveError = "Confirm remaining sets to finish"
            publishState()
            return false
        }
        state.isSaving = true
        let draft = OfflineWorkoutOperationDraft(
            kind: .complete,
            payload: OfflineWorkoutOperationPayload(
                confirmedRemainingSets: confirmRemainingSets,
                completedAt: now()
            ),
            clientTimestamp: now()
        )
        do {
            let acceptance = try await store.recordLocalOperation(attemptId: attemptId, draft: draft)
            state.isSaving = false
            state.saveError = nil
            state.failedDraft = nil
            state.errorMessage = nil
            lastCompletedAttemptId = attemptId
            await finishHealthEffectIfNeeded(for: acceptance.snapshot)
            await refresh()
            await syncPendingOperations()
            return true
        } catch {
            state.isSaving = false
            state.saveError = "Workout not saved — retry"
            state.errorMessage = Self.safeMessage(for: error)
            publishState()
            return false
        }
    }

    func selectExercise(attemptId: String, exerciseId: String) async {
        do {
            _ = try await store.setCurrentExercise(attemptId: attemptId, exerciseId: exerciseId)
            state.errorMessage = nil
            await refresh()
        } catch {
            state.errorMessage = Self.safeMessage(for: error)
            publishState()
        }
    }

    func dismissRest(attemptId: String, sourceOperationId: String) async {
        do {
            let snapshot = try await store.dismissRest(attemptId: attemptId, sourceOperationId: sourceOperationId)
            guard snapshot.attempt.restDismissedOperationId == sourceOperationId else { return }
            await refresh()
            await sendRestOrPackageRequest(scope: snapshot.attempt.scope, snapshot: snapshot, requestsPackageSync: false)
        } catch {
            state.errorMessage = Self.safeMessage(for: error)
            publishState()
        }
    }

    func resolveConflict(
        conflictId: String,
        resolution: OfflineWorkoutConflictResolution
    ) async -> Bool {
        do {
            let snapshot = try await store.resolveConflict(
                conflictId: conflictId,
                resolution: resolution
            )
            state.errorMessage = snapshot == nil ? "Conflict not found" : nil
            await refresh()
            return snapshot != nil
        } catch {
            state.errorMessage = Self.safeMessage(for: error)
            publishState()
            return false
        }
    }

    func createRecoveryBranch(workoutId: String) async -> Bool {
        guard let scope = await store.currentScope() else {
            state.errorMessage = "Offline scope unavailable"
            publishState()
            return false
        }
        let hasLocalActive = state.attempts.contains {
            $0.attempt.workoutId == workoutId
                && $0.attempt.status == .active
                && $0.attempt.startedByDeviceId == localDeviceId
        }
        guard !hasLocalActive else {
            state.errorMessage = "Workout already active on this Watch"
            publishState()
            return false
        }
        let hasRemoteActive = state.attempts.contains {
            $0.attempt.workoutId == workoutId
                && $0.attempt.status == .active
                && $0.attempt.startedByDeviceId != localDeviceId
        }
        guard hasRemoteActive else {
            state.errorMessage = "Start this workout normally"
            publishState()
            return false
        }
        do {
            guard let cached = try await store.cachedPackage(forWorkoutId: workoutId) else {
                throw OfflineWorkoutStoreError.packageUnavailable
            }
            let snapshot = try makeRecoveryBranchSnapshot(package: cached.package, scope: scope)
            _ = try await store.mergePeerAttempt(snapshot)
            state.errorMessage = nil
            state.notice = "Independent branch saved on this Watch"
            await refresh()
            await syncPendingOperations()
            return true
        } catch {
            state.errorMessage = Self.safeMessage(for: error)
            publishState()
            return false
        }
    }
}

enum WatchExerciseMoveDirection: Equatable, Sendable {
    case up
    case down
}

private extension WatchOfflineWorkoutController {
    func saveLocalLogSet(
        attemptId: String,
        draft: WatchSetDraft,
        payload: OfflineWorkoutOperationPayload
    ) async -> WatchLogSetOutcome {
        let operationDraft = OfflineWorkoutOperationDraft(
            operationId: draft.operationId,
            kind: .logSet,
            payload: payload,
            clientTimestamp: draft.timestamp
        )
        let saved = await performLocalOperation(
            attemptId: attemptId,
            draft: operationDraft,
            saveErrorMessage: "Set not saved — retry"
        )
        if saved { return .savedLocally }
        state.failedDraft = draft
        publishState()
        return .failed(state.saveError ?? "Set not saved — retry")
    }

    func forwardLogSet(
        snapshot: OfflineWorkoutAttemptSnapshot,
        draft: WatchSetDraft,
        payload: OfflineWorkoutOperationPayload
    ) async -> WatchLogSetOutcome {
        let queued = await enqueueMirrorOperation(
            snapshot: snapshot,
            kind: .logSet,
            payload: payload,
            operationId: draft.operationId,
            timestamp: draft.timestamp
        )
        if queued { return .pendingForward }
        state.failedDraft = draft
        publishState()
        return .failed(state.saveError ?? "Not sent to iPhone")
    }

    func attemptSnapshot(for attemptId: String) -> OfflineWorkoutAttemptSnapshot? {
        state.attempts.first { $0.attempt.attemptId == attemptId }
    }

    func performSetOperation(
        attemptId: String,
        kind: OfflineWorkoutOperationKind,
        payload: OfflineWorkoutOperationPayload,
        saveErrorMessage: String
    ) async -> Bool {
        guard let snapshot = attemptSnapshot(for: attemptId),
              snapshot.attempt.status == .active else {
            state.saveError = "Workout finished"
            publishState()
            return false
        }
        if state.activeAttemptId == attemptId, state.activeIsLocalWriter {
            let draft = OfflineWorkoutOperationDraft(
                kind: kind,
                payload: payload,
                clientTimestamp: now()
            )
            return await performLocalOperation(
                attemptId: attemptId,
                draft: draft,
                saveErrorMessage: saveErrorMessage
            )
        }
        if state.activeAttemptId == attemptId, state.activeIsForwardingToOwner {
            return await enqueueMirrorOperation(snapshot: snapshot, kind: kind, payload: payload)
        }
        state.saveError = "Read only · Continue on iPhone"
        publishState()
        return false
    }

    func performLocalOperation(
        attemptId: String,
        draft: OfflineWorkoutOperationDraft,
        saveErrorMessage: String
    ) async -> Bool {
        state.isSaving = true
        do {
            // Decide once at log time. A lost reply must never become a standalone timer.
            let standalone = draft.kind == .logSet && transport?.isPhoneReachable != true
            let saved = try await store.recordLocalOperation(attemptId: attemptId, draft: draft)
            if standalone {
                let scopeId = saved.snapshot.attempt.scope.identifier
                try? localMetadata.recordStandaloneRest(operationId: draft.operationId, scopeId: scopeId)
            }
            state.isSaving = false
            state.saveError = nil
            state.failedDraft = nil
            state.errorMessage = nil
            await refresh()
            await syncPendingOperations()
            return true
        } catch {
            state.isSaving = false
            state.saveError = saveErrorMessage
            state.errorMessage = Self.safeMessage(for: error)
            publishState()
            return false
        }
    }

    func enqueueMirrorOperation(
        snapshot: OfflineWorkoutAttemptSnapshot,
        kind: OfflineWorkoutOperationKind,
        payload: OfflineWorkoutOperationPayload,
        operationId: String? = nil,
        timestamp: Date? = nil
    ) async -> Bool {
        guard let scope = state.scope else {
            state.saveError = "Offline scope unavailable"
            publishState()
            return false
        }
        do {
            let entries = try localMetadata.mirrorOutbox(
                scopeId: scope.identifier,
                attemptId: snapshot.attempt.attemptId
            )
            let lastSequence = max(
                snapshot.attempt.lastAcceptedSequence,
                snapshot.custody.lastAcceptedSequence,
                entries.map(\.operation.localSequence).max() ?? 0
            )
            let operation = OfflineWorkoutOperation(
                operationId: operationId ?? UUID().uuidString.lowercased(),
                workoutId: snapshot.attempt.workoutId,
                attemptId: snapshot.attempt.attemptId,
                writerDeviceId: snapshot.custody.ownerDeviceId,
                writerGeneration: snapshot.custody.writerGeneration,
                localSequence: lastSequence + 1,
                kind: kind,
                payload: payload,
                clientTimestamp: timestamp ?? now(),
                originDeviceId: localDeviceId
            )
            try operation.validate()
            try localMetadata.enqueueMirrorOperation(operation, scopeId: scope.identifier)
            state.saveError = nil
            state.errorMessage = nil
            await refresh()
            await syncPendingOperations()
            return true
        } catch {
            state.saveError = "Not saved — retry"
            state.errorMessage = Self.safeMessage(for: error)
            publishState()
            return false
        }
    }

    func makeRecoveryBranchSnapshot(
        package: OfflineWorkoutPackage,
        scope: OfflineWorkoutScope
    ) throws -> OfflineWorkoutAttemptSnapshot {
        try package.validate()
        let startedAt = now()
        let attemptId = UUID().uuidString.lowercased()
        let operationId = UUID().uuidString.lowercased()
        let attempt = OfflineWorkoutAttempt(
            attemptId: attemptId,
            workoutId: package.workoutId,
            packageId: package.packageId,
            packageHash: try package.computeContentDigest(),
            planRevision: package.planRevision,
            scope: scope,
            startedByDeviceId: localDeviceId,
            startedAt: startedAt,
            status: .active,
            writerGeneration: 1,
            lastAcceptedSequence: 1,
            createdAt: startedAt,
            updatedAt: startedAt
        )
        let custody = OfflineWorkoutCustody(
            scope: scope,
            workoutId: package.workoutId,
            attemptId: attemptId,
            ownerDeviceId: localDeviceId,
            writerGeneration: 1,
            state: .active,
            lastAcceptedSequence: 1,
            updatedAt: startedAt
        )
        let startOperation = OfflineWorkoutOperation(
            operationId: operationId,
            workoutId: package.workoutId,
            attemptId: attemptId,
            writerDeviceId: localDeviceId,
            writerGeneration: 1,
            localSequence: 1,
            kind: .start,
            payload: OfflineWorkoutOperationPayload(startedAt: startedAt),
            clientTimestamp: startedAt
        )
        try startOperation.validate()
        let projection = try OfflineWorkoutProjectionBuilder.build(
            package: package,
            attempt: attempt,
            operations: [startOperation],
            receipts: []
        )
        return OfflineWorkoutAttemptSnapshot(
            attempt: attempt,
            custody: custody,
            operations: [startOperation],
            receipts: [],
            deliveries: [operationId: OfflineWorkoutDeliveryRecord(operationId: operationId)],
            conflicts: [],
            projection: projection,
            localSummary: nil,
            handoffs: []
        )
    }
}
