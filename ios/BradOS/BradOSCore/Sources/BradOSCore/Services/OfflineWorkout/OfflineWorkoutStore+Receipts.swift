import Foundation

extension OfflineWorkoutStore {
    @discardableResult
    public func applyServerReceipt(
        _ receipt: OfflineWorkoutReceipt
    ) async throws -> OfflineWorkoutAttemptSnapshot {
        let (scope, initial) = try activeState()
        var state = initial
        let snapshot = try applyReceipt(receipt, to: &state, scope: scope)
        try commitState(state, scope: scope)
        return snapshot
    }

    @discardableResult
    public func applyServerReceipts(
        _ receipts: [OfflineWorkoutReceipt]
    ) async throws -> [OfflineWorkoutAttemptSnapshot] {
        let (scope, initial) = try activeState()
        var state = initial
        var snapshots: [OfflineWorkoutAttemptSnapshot] = []
        for receipt in receipts {
            snapshots.append(try applyReceipt(receipt, to: &state, scope: scope))
        }
        try commitState(state, scope: scope)
        return snapshots
    }

    private func applyReceipt(
        _ receipt: OfflineWorkoutReceipt,
        to state: inout OfflineWorkoutScopeState,
        scope: OfflineWorkoutScope
    ) throws -> OfflineWorkoutAttemptSnapshot {
        guard receipt.schemaVersion == 1 else {
            throw OfflineWorkoutStoreError.unsupportedSchemaVersion(receipt.schemaVersion)
        }
        let attemptId = try resolveAttemptId(for: receipt, in: state)
        guard let snapshot = state.attempts[attemptId] else {
            throw OfflineWorkoutStoreError.attemptNotFound(attemptId)
        }
        guard snapshot.operations.contains(where: { $0.operationId == receipt.operationId }) else {
            throw OfflineWorkoutStoreError.receiptOperationNotFound(receipt.operationId)
        }
        try validate(receipt, for: snapshot)
        if let existing = snapshot.receipt(for: receipt.operationId) {
            return try applyExistingReceipt(
                receipt,
                existing: existing,
                snapshot: snapshot,
                state: &state,
                scope: scope
            )
        }
        return try applyNewReceipt(
            receipt,
            snapshot: snapshot,
            state: &state,
            scope: scope
        )
    }

    private func resolveAttemptId(
        for receipt: OfflineWorkoutReceipt,
        in state: OfflineWorkoutScopeState
    ) throws -> String {
        if let attemptId = receipt.attemptId, state.attempts[attemptId] != nil {
            return attemptId
        }
        if let match = state.attempts.first(where: { _, snapshot in
            snapshot.operations.contains(where: { $0.operationId == receipt.operationId })
        }) {
            return match.key
        }
        throw OfflineWorkoutStoreError.receiptOperationNotFound(receipt.operationId)
    }

    private func validate(
        _ receipt: OfflineWorkoutReceipt,
        for snapshot: OfflineWorkoutAttemptSnapshot
    ) throws {
        if let workoutId = receipt.workoutId, workoutId != snapshot.attempt.workoutId {
            throw OfflineWorkoutStoreError.receiptMismatch(receipt.operationId)
        }
        if let attemptId = receipt.attemptId, attemptId != snapshot.attempt.attemptId {
            throw OfflineWorkoutStoreError.receiptMismatch(receipt.operationId)
        }
    }

    private func applyExistingReceipt(
        _ receipt: OfflineWorkoutReceipt,
        existing: OfflineWorkoutReceipt,
        snapshot: OfflineWorkoutAttemptSnapshot,
        state: inout OfflineWorkoutScopeState,
        scope: OfflineWorkoutScope
    ) throws -> OfflineWorkoutAttemptSnapshot {
        guard existing.status == receipt.status, existing.stableReceiptId == receipt.stableReceiptId else {
            throw OfflineWorkoutStoreError.receiptMismatch(receipt.operationId)
        }
        if receipt.status != .accepted {
            return snapshot
        }
        guard
            existing.serverRevision == receipt.serverRevision,
            existing.setMappings == receipt.setMappings
        else {
            throw OfflineWorkoutStoreError.receiptMismatch(receipt.operationId)
        }
        let merged = OfflineWorkoutReceipt(
            schemaVersion: receipt.schemaVersion,
            receiptId: receipt.receiptId,
            operationId: receipt.operationId,
            workoutId: receipt.workoutId,
            attemptId: receipt.attemptId,
            status: receipt.status,
            serverRevision: receipt.serverRevision,
            acceptedAt: receipt.acceptedAt,
            setMappings: receipt.setMappings,
            conflict: receipt.conflict,
            effects: mergeEffects(existing.effects, receipt.effects),
            isTerminal: receipt.isTerminal,
            safeErrorCategory: receipt.safeErrorCategory
        )
        var updated = snapshot
        upsertReceipt(merged, in: &updated)
        updateDeliveryForAcceptedReceipt(merged, in: &updated, at: nowProvider())
        if let revision = merged.serverRevision {
            updated.attempt.serverRevision = max(updated.attempt.serverRevision ?? 0, revision)
        }
        try updateProjectionAndSyncStatus(&updated, state: state)
        state.attempts[updated.attempt.attemptId] = updated
        state.lastSuccessfulSyncAt = nowProvider()
        return updated
    }

    private func applyNewReceipt(
        _ receipt: OfflineWorkoutReceipt,
        snapshot: OfflineWorkoutAttemptSnapshot,
        state: inout OfflineWorkoutScopeState,
        scope: OfflineWorkoutScope
    ) throws -> OfflineWorkoutAttemptSnapshot {
        var updated = snapshot
        let now = nowProvider()
        upsertReceipt(receipt, in: &updated)
        if receipt.status == .accepted {
            updateDeliveryForAcceptedReceipt(receipt, in: &updated, at: now)
            if let revision = receipt.serverRevision {
                updated.attempt.serverRevision = max(updated.attempt.serverRevision ?? 0, revision)
            }
            try updateProjectionAndSyncStatus(&updated, state: state)
            state.lastSuccessfulSyncAt = now
        } else {
            applyRejectedReceipt(receipt, to: &updated, at: now)
        }
        state.attempts[updated.attempt.attemptId] = updated
        return updated
    }

    private func updateDeliveryForAcceptedReceipt(
        _ receipt: OfflineWorkoutReceipt,
        in snapshot: inout OfflineWorkoutAttemptSnapshot,
        at now: Date
    ) {
        var delivery = snapshot.deliveries[receipt.operationId]
            ?? OfflineWorkoutDeliveryRecord(operationId: receipt.operationId)
        delivery.state = receipt.hasCompletedMandatoryEffects ? .serverAccepted : .serverAcceptedEffectsPending
        delivery.serverReceiptId = receipt.stableReceiptId
        delivery.lastAttemptAt = now
        delivery.nextRetryAt = nil
        delivery.requiresManualRetry = false
        delivery.lastFailure = nil
        snapshot.deliveries[receipt.operationId] = delivery
    }

    private func applyRejectedReceipt(
        _ receipt: OfflineWorkoutReceipt,
        to snapshot: inout OfflineWorkoutAttemptSnapshot,
        at now: Date
    ) {
        var delivery = snapshot.deliveries[receipt.operationId]
            ?? OfflineWorkoutDeliveryRecord(operationId: receipt.operationId)
        delivery.state = receipt.status == .conflict ? .conflict : .rejected
        delivery.serverReceiptId = receipt.stableReceiptId
        delivery.lastAttemptAt = now
        delivery.nextRetryAt = nil
        delivery.requiresManualRetry = true
        delivery.lastFailure = receipt.status == .conflict ? .conflict : .permanentValidation
        snapshot.deliveries[receipt.operationId] = delivery

        let conflict = receipt.conflict ?? OfflineWorkoutConflict(
            code: receipt.status == .conflict ? .other : .permanentValidation,
            message: receipt.status == .conflict ? "Server conflict" : "Server rejected operation",
            workoutId: snapshot.attempt.workoutId,
            attemptId: snapshot.attempt.attemptId,
            operationId: receipt.operationId,
            serverRevision: receipt.serverRevision,
            localRevision: acceptedSequence(in: snapshot),
            detectedAt: now,
            evidenceOperationIds: [receipt.operationId]
        )
        if !snapshot.conflicts.contains(where: { $0.conflictId == conflict.conflictId }) {
            snapshot.conflicts.append(conflict)
        }
        if snapshot.attempt.status != .superseded {
            snapshot.attempt.status = .needsReview
        }
        snapshot.attempt.updatedAt = now
    }

    private func updateProjectionAndSyncStatus(
        _ snapshot: inout OfflineWorkoutAttemptSnapshot,
        state: OfflineWorkoutScopeState
    ) throws {
        let package = try requirePackage(packageId: snapshot.attempt.packageId, in: state)
        if snapshot.attempt.status != .superseded {
            if snapshot.isFullySynced {
                snapshot.attempt.status = .completedSynced
            } else if snapshot.attempt.status == .completedSynced {
                snapshot.attempt.status = .completedLocally
            }
        }
        snapshot.attempt.updatedAt = nowProvider()
        snapshot.projection = try buildProjection(snapshot: snapshot, package: package)
    }

    private func upsertReceipt(
        _ receipt: OfflineWorkoutReceipt,
        in snapshot: inout OfflineWorkoutAttemptSnapshot
    ) {
        snapshot.receipts.removeAll { $0.operationId == receipt.operationId }
        snapshot.receipts.append(receipt)
    }

    private func mergeEffects(
        _ existing: [OfflineWorkoutEffectReceipt],
        _ incoming: [OfflineWorkoutEffectReceipt]
    ) -> [OfflineWorkoutEffectReceipt] {
        var byId = Dictionary(uniqueKeysWithValues: existing.map { ($0.effectId, $0) })
        for effect in incoming {
            if let prior = byId[effect.effectId], prior.status == .completed {
                continue
            }
            byId[effect.effectId] = effect
        }
        return byId.values.sorted { $0.effectId < $1.effectId }
    }
}
