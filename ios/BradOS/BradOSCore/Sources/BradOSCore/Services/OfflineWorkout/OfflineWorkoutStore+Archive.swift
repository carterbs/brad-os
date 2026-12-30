import Foundation

extension OfflineWorkoutStore {
    @discardableResult
    public func exportArchive(
        scope: OfflineWorkoutScope? = nil,
        includeQuarantined: Bool = false
    ) async throws -> OfflineWorkoutArchive {
        try requireLoaded()
        let activeScope = try requireActiveScope()
        let targetScope = scope ?? activeScope
        if targetScope != activeScope {
            guard includeQuarantined else {
                throw OfflineWorkoutStoreError.scopeMismatch
            }
        }
        let state: OfflineWorkoutScopeState
        if let existing = document.scopes[targetScope.identifier] {
            state = existing
        } else if targetScope == activeScope {
            state = .empty(scope: targetScope)
        } else {
            throw OfflineWorkoutStoreError.scopeMismatch
        }
        if state.quarantined, targetScope != activeScope, !includeQuarantined {
            throw OfflineWorkoutStoreError.scopeMismatch
        }
        return try OfflineWorkoutArchive(
            exportedAt: nowProvider(),
            scope: targetScope,
            wasQuarantined: state.quarantined,
            packages: state.packages.values.sorted { $0.package.packageId < $1.package.packageId },
            attempts: state.attempts.values.sorted { $0.attempt.attemptId < $1.attempt.attemptId },
            legacyDrafts: state.legacyDrafts.values.sorted { $0.workoutId < $1.workoutId },
            peerCustodies: state.peerCustodies.values.sorted { $0.attemptId < $1.attemptId }
        )
    }

    @discardableResult
    public func restoreArchive(
        _ archive: OfflineWorkoutArchive
    ) async throws -> OfflineWorkoutRestoreResult {
        try requireLoaded()
        do {
            try archive.validateIntegrity()
        } catch OfflineWorkoutStoreError.unsupportedSchemaVersion(let version) {
            throw OfflineWorkoutStoreError.archiveVersionUnsupported(version)
        }
        let scope = try requireActiveScope()
        guard archive.scope == scope else {
            throw OfflineWorkoutStoreError.archiveScopeMismatch
        }
        var state = document.scopeState(for: scope)
        state.quarantined = false
        let now = nowProvider()
        var restoredPackages = 0
        try restorePackages(archive.packages, into: &state, scope: scope, count: &restoredPackages)
        try restoreLegacyDrafts(archive.legacyDrafts, into: &state, now: now)
        try restorePeerCustodies(archive.peerCustodies, into: &state, scope: scope)

        var restoredAttempts = 0
        var mergedOperations = 0
        var conflictCount = 0
        for remote in archive.attempts {
            try validateRestoredAttempt(remote, scope: scope)
            if let local = state.attempts[remote.attempt.attemptId] {
                let result = try mergeRestoredAttempt(
                    local: local,
                    remote: remote,
                    state: &state,
                    scope: scope,
                    now: now
                )
                state.attempts[remote.attempt.attemptId] = result.snapshot
                mergedOperations += result.mergedOperations
                conflictCount += result.conflictCount
            } else {
                conflictCount += try restoreNewAttempt(remote, state: &state, scope: scope, now: now)
                restoredAttempts += 1
            }
        }
        try commitState(state, scope: scope)
        return OfflineWorkoutRestoreResult(
            scope: scope,
            restoredPackageCount: restoredPackages,
            restoredAttemptCount: restoredAttempts,
            mergedOperationCount: mergedOperations,
            conflictCount: conflictCount
        )
    }

    @discardableResult
    public func migrateLegacyDraft(
        _ draft: OfflineWorkoutLegacyDraft
    ) async throws -> OfflineWorkoutLegacyDraft {
        try validateLegacyDraft(draft)
        let (scope, initial) = try activeState()
        var state = initial
        if let existing = state.legacyDrafts[draft.workoutId] {
            return existing
        }
        var migrated = draft
        migrated.migratedAt = nowProvider()
        migrated.resolvedAt = nil
        state.legacyDrafts[draft.workoutId] = migrated
        try commitState(state, scope: scope)
        return migrated
    }

    public func legacyDrafts() async throws -> [OfflineWorkoutLegacyDraft] {
        let (_, state) = try activeState()
        return state.legacyDrafts.values.sorted { $0.workoutId < $1.workoutId }
    }

    @discardableResult
    public func markLegacyDraftResolved(workoutId: String) async throws -> OfflineWorkoutLegacyDraft {
        let (scope, initial) = try activeState()
        var state = initial
        guard var draft = state.legacyDrafts[workoutId] else {
            throw OfflineWorkoutStoreError.legacyDraftInvalid
        }
        if draft.resolvedAt != nil {
            return draft
        }
        draft.resolvedAt = nowProvider()
        state.legacyDrafts[workoutId] = draft
        try commitState(state, scope: scope)
        return draft
    }

    // MARK: - Restore helpers

    private func restorePackages(
        _ packages: [OfflineWorkoutCachedPackage],
        into state: inout OfflineWorkoutScopeState,
        scope: OfflineWorkoutScope,
        count: inout Int
    ) throws {
        for cached in packages {
            try validate(cached.package, for: scope)
            guard try cached.package.computeContentDigest() == cached.contentDigest else {
                throw OfflineWorkoutStoreError.archiveIntegrityFailed
            }
            if let existing = state.packages[cached.package.packageId] {
                guard existing.contentDigest == cached.contentDigest else {
                    throw OfflineWorkoutStoreError.archiveIntegrityFailed
                }
                if cached.verifiedAt > existing.verifiedAt {
                    state.packages[cached.package.packageId] = cached
                    count += 1
                }
            } else {
                state.packages[cached.package.packageId] = cached
                count += 1
            }
        }
    }

    private func restoreLegacyDrafts(
        _ drafts: [OfflineWorkoutLegacyDraft],
        into state: inout OfflineWorkoutScopeState,
        now: Date
    ) throws {
        for var draft in drafts where state.legacyDrafts[draft.workoutId] == nil {
            try validateLegacyDraft(draft)
            if draft.migratedAt == nil {
                draft.migratedAt = now
            }
            state.legacyDrafts[draft.workoutId] = draft
        }
    }

    private func restorePeerCustodies(
        _ custodies: [OfflineWorkoutCustody],
        into state: inout OfflineWorkoutScopeState,
        scope: OfflineWorkoutScope
    ) throws {
        for custody in custodies {
            guard custody.scope == scope else {
                throw OfflineWorkoutStoreError.archiveScopeMismatch
            }
            if state.peerCustodies[custody.attemptId] == nil {
                state.peerCustodies[custody.attemptId] = custody
            }
        }
    }

    private func validateRestoredAttempt(
        _ snapshot: OfflineWorkoutAttemptSnapshot,
        scope: OfflineWorkoutScope
    ) throws {
        guard
            snapshot.attempt.scope == scope,
            snapshot.custody.scope == scope,
            snapshot.attempt.attemptId == snapshot.custody.attemptId,
            snapshot.attempt.workoutId == snapshot.custody.workoutId
        else {
            throw OfflineWorkoutStoreError.archiveScopeMismatch
        }
        for operation in snapshot.operations {
            try validate(operation)
            guard
                operation.attemptId == snapshot.attempt.attemptId,
                operation.workoutId == snapshot.attempt.workoutId
            else {
                throw OfflineWorkoutStoreError.archiveIntegrityFailed
            }
        }
    }

    private func restoreNewAttempt(
        _ remote: OfflineWorkoutAttemptSnapshot,
        state: inout OfflineWorkoutScopeState,
        scope: OfflineWorkoutScope,
        now: Date
    ) throws -> Int {
        var snapshot = remote
        ensureDeliveries(for: &snapshot)
        normalizeAcceptedSequence(for: &snapshot)
        let competitor = state.attempts.values
            .filter { candidate in
                candidate.attempt.workoutId == remote.attempt.workoutId
                    && candidate.attempt.attemptId != remote.attempt.attemptId
                    && candidate.attempt.status != .superseded
            }
            .sorted { $0.attempt.startedAt < $1.attempt.startedAt }
            .first
        if let competitor {
            var updatedCompetitor = competitor
            let conflict = makeDivergentConflict(
                local: updatedCompetitor,
                remote: snapshot,
                now: now
            )
            appendConflict(conflict, to: &updatedCompetitor)
            appendConflict(conflict, to: &snapshot)
            state.attempts[updatedCompetitor.attempt.attemptId] = updatedCompetitor
            state.attempts[snapshot.attempt.attemptId] = snapshot
            return 1
        }
        if let package = state.packages[snapshot.attempt.packageId]?.package {
            snapshot.projection = try buildProjection(snapshot: snapshot, package: package)
        }
        state.attempts[snapshot.attempt.attemptId] = snapshot
        state.peerCustodies.removeValue(forKey: snapshot.attempt.attemptId)
        return 0
    }

    private func mergeRestoredAttempt(
        local: OfflineWorkoutAttemptSnapshot,
        remote: OfflineWorkoutAttemptSnapshot,
        state: inout OfflineWorkoutScopeState,
        scope: OfflineWorkoutScope,
        now: Date
    ) throws -> OfflineWorkoutRestoreMerge {
        var snapshot = local
        guard local.attempt.workoutId == remote.attempt.workoutId else {
            appendRestoreConflict(
                .invalidOperation,
                message: "Restored attempt has another workout identity",
                operationId: nil,
                to: &snapshot
            )
            return conflictResult(snapshot)
        }
        let diff = try diffRestoredOperations(local: local, remote: remote)
        if let operationId = diff.conflictOperationId {
            appendRestoreConflict(
                .duplicateOperationMismatch,
                message: "Restored operation ID has different content",
                operationId: operationId,
                to: &snapshot
            )
            return conflictResult(snapshot)
        }
        if diff.newOperations.isEmpty {
            if mergeRestoredReceipts(remote.receipts, into: &snapshot, now: now) {
                try rebuildRestoredProjection(&snapshot, state: state)
            }
            return OfflineWorkoutRestoreMerge(snapshot: snapshot, mergedOperations: 0, conflictCount: 0)
        }
        if let conflict = restoredOperationConflict(
            diff.newOperations,
            local: local,
            remote: remote,
            state: state
        ) {
            appendRestoreConflict(
                conflict.code,
                message: conflict.message,
                operationId: conflict.operationId,
                to: &snapshot
            )
            return conflictResult(snapshot)
        }
        guard let package = state.packages[local.attempt.packageId]?.package else {
            appendRestoreConflict(
                .packageUnavailable,
                message: "Prepared package is missing for restored operations",
                operationId: diff.newOperations.first?.operationId,
                to: &snapshot
            )
            return conflictResult(snapshot)
        }
        for operation in diff.newOperations {
            try appendAcceptedOperation(operation, to: &snapshot, package: package, now: now)
        }
        _ = mergeRestoredReceipts(remote.receipts, into: &snapshot, now: now)
        try rebuildRestoredProjection(&snapshot, state: state)
        return OfflineWorkoutRestoreMerge(
            snapshot: snapshot,
            mergedOperations: diff.newOperations.count,
            conflictCount: 0
        )
    }

    private func diffRestoredOperations(
        local: OfflineWorkoutAttemptSnapshot,
        remote: OfflineWorkoutAttemptSnapshot
    ) throws -> OfflineWorkoutRestoredDiff {
        let localById = Dictionary(uniqueKeysWithValues: local.operations.map { ($0.operationId, $0) })
        var newById: [String: OfflineWorkoutOperation] = [:]
        for operation in remote.operations {
            if let existing = localById[operation.operationId] {
                guard try existing.computeFingerprint() == operation.computeFingerprint() else {
                    return OfflineWorkoutRestoredDiff(
                        newOperations: [],
                        conflictOperationId: operation.operationId
                    )
                }
            } else {
                newById[operation.operationId] = operation
            }
        }
        return OfflineWorkoutRestoredDiff(
            newOperations: newById.values.sorted { $0.localSequence < $1.localSequence },
            conflictOperationId: nil
        )
    }

    private func restoredOperationConflict(
        _ operations: [OfflineWorkoutOperation],
        local: OfflineWorkoutAttemptSnapshot,
        remote: OfflineWorkoutAttemptSnapshot,
        state: OfflineWorkoutScopeState
    ) -> OfflineWorkoutMergeConflict? {
        guard
            remote.custody.ownerDeviceId == local.custody.ownerDeviceId,
            remote.custody.writerGeneration == local.custody.writerGeneration,
            local.custody.state == .active
        else {
            return OfflineWorkoutMergeConflict(
                code: .custodyConflict,
                message: "Restored attempt uses another writer generation",
                operationId: operations.first?.operationId
            )
        }
        return validateMergeOperations(operations, local: local, state: state)
    }

    private func conflictResult(
        _ snapshot: OfflineWorkoutAttemptSnapshot
    ) -> OfflineWorkoutRestoreMerge {
        OfflineWorkoutRestoreMerge(snapshot: snapshot, mergedOperations: 0, conflictCount: 1)
    }

    private func mergeRestoredReceipts(
        _ receipts: [OfflineWorkoutReceipt],
        into snapshot: inout OfflineWorkoutAttemptSnapshot,
        now: Date
    ) -> Bool {
        var changed = false
        for receipt in receipts where snapshot.receipt(for: receipt.operationId) == nil {
            snapshot.receipts.append(receipt)
            var delivery = snapshot.deliveries[receipt.operationId]
                ?? OfflineWorkoutDeliveryRecord(operationId: receipt.operationId)
            if receipt.status == .accepted {
                delivery.state = receipt.hasCompletedMandatoryEffects
                    ? .serverAccepted
                    : .serverAcceptedEffectsPending
                delivery.serverReceiptId = receipt.stableReceiptId
                delivery.lastAttemptAt = now
                delivery.requiresManualRetry = false
                delivery.nextRetryAt = nil
                delivery.lastFailure = nil
                if let revision = receipt.serverRevision {
                    snapshot.attempt.serverRevision = max(snapshot.attempt.serverRevision ?? 0, revision)
                }
            } else {
                delivery.state = receipt.status == .conflict ? .conflict : .rejected
                delivery.serverReceiptId = receipt.stableReceiptId
                delivery.lastAttemptAt = now
                delivery.requiresManualRetry = true
                delivery.nextRetryAt = nil
                delivery.lastFailure = receipt.status == .conflict ? .conflict : .permanentValidation
                if let conflict = receipt.conflict {
                    appendConflict(conflict, to: &snapshot)
                }
            }
            snapshot.deliveries[receipt.operationId] = delivery
            changed = true
        }
        return changed
    }

    private func rebuildRestoredProjection(
        _ snapshot: inout OfflineWorkoutAttemptSnapshot,
        state: OfflineWorkoutScopeState
    ) throws {
        guard let package = state.packages[snapshot.attempt.packageId]?.package else { return }
        snapshot.projection = try buildProjection(snapshot: snapshot, package: package)
        if snapshot.isFullySynced {
            snapshot.attempt.status = .completedSynced
        }
    }

    private func appendRestoreConflict(
        _ code: OfflineWorkoutConflictCode,
        message: String,
        operationId: String?,
        to snapshot: inout OfflineWorkoutAttemptSnapshot
    ) {
        let conflict = OfflineWorkoutConflict(
            code: code,
            message: message,
            workoutId: snapshot.attempt.workoutId,
            attemptId: snapshot.attempt.attemptId,
            operationId: operationId,
            serverRevision: snapshot.attempt.serverRevision,
            localRevision: acceptedSequence(in: snapshot),
            detectedAt: nowProvider(),
            evidenceOperationIds: operationId.map { [$0] } ?? []
        )
        appendConflict(conflict, to: &snapshot)
    }

    private func validateLegacyDraft(_ draft: OfflineWorkoutLegacyDraft) throws {
        guard !draft.workoutId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OfflineWorkoutStoreError.legacyDraftInvalid
        }
        for (setId, state) in draft.sets {
            guard
                !setId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                state.actualReps >= 0,
                state.actualWeight.isFinite,
                state.actualWeight >= 0
            else {
                throw OfflineWorkoutStoreError.legacyDraftInvalid
            }
        }
        for (setId, edit) in draft.pendingEdits {
            guard !setId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw OfflineWorkoutStoreError.legacyDraftInvalid
            }
            if let weight = edit.weight, !weight.isFinite || weight < 0 {
                throw OfflineWorkoutStoreError.legacyDraftInvalid
            }
            if let reps = edit.reps, reps < 0 {
                throw OfflineWorkoutStoreError.legacyDraftInvalid
            }
        }
        if let timer = draft.activeTimer {
            guard
                timer.targetSeconds >= 0,
                !timer.exerciseId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                timer.setNumber >= 1
            else {
                throw OfflineWorkoutStoreError.legacyDraftInvalid
            }
        }
        if let order = draft.exerciseOrder {
            guard !order.isEmpty, Set(order).count == order.count else {
                throw OfflineWorkoutStoreError.legacyDraftInvalid
            }
        }
    }
}

private struct OfflineWorkoutRestoreMerge {
    let snapshot: OfflineWorkoutAttemptSnapshot
    let mergedOperations: Int
    let conflictCount: Int
}

private struct OfflineWorkoutRestoredDiff {
    let newOperations: [OfflineWorkoutOperation]
    let conflictOperationId: String?
}
