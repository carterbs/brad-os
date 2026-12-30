import Foundation

extension OfflineWorkoutStore {
    @discardableResult
    public func mergePeerAttempt(
        _ remote: OfflineWorkoutAttemptSnapshot
    ) async throws -> OfflineWorkoutMergeResult {
        let (scope, initial) = try activeState()
        var state = initial
        guard remote.attempt.scope == scope, remote.custody.scope == scope else {
            throw OfflineWorkoutStoreError.scopeMismatch
        }
        guard
            remote.attempt.attemptId == remote.custody.attemptId,
            remote.attempt.workoutId == remote.custody.workoutId
        else {
            throw OfflineWorkoutStoreError.invalidOperation("identity")
        }
        for operation in remote.operations {
            try validate(operation)
            guard
                operation.attemptId == remote.attempt.attemptId,
                operation.workoutId == remote.attempt.workoutId
            else {
                throw OfflineWorkoutStoreError.invalidOperation("identity")
            }
        }
        if let local = state.attempts[remote.attempt.attemptId] {
            return try mergeSameAttempt(local: local, remote: remote, state: &state, scope: scope)
        }

        var snapshot = remote
        ensureDeliveries(for: &snapshot)
        normalizeAcceptedSequence(for: &snapshot)
        let competitors = state.attempts.values
            .filter { candidate in
                candidate.attempt.workoutId == remote.attempt.workoutId
                    && candidate.attempt.attemptId != remote.attempt.attemptId
                    && candidate.attempt.status != .superseded
            }
            .sorted { $0.attempt.startedAt < $1.attempt.startedAt }
        if let local = competitors.first {
            var localSnapshot = local
            normalizeAcceptedSequence(for: &localSnapshot)
            let conflict = makeDivergentConflict(local: localSnapshot, remote: snapshot, now: nowProvider())
            appendConflict(conflict, to: &localSnapshot)
            appendConflict(conflict, to: &snapshot)
            state.attempts[localSnapshot.attempt.attemptId] = localSnapshot
            state.attempts[snapshot.attempt.attemptId] = snapshot
            state.peerCustodies.removeValue(forKey: snapshot.attempt.attemptId)
            try commitState(state, scope: scope)
            return .divergent(conflict)
        }

        if let package = state.packages[snapshot.attempt.packageId]?.package {
            snapshot.projection = try buildProjection(snapshot: snapshot, package: package)
        }
        state.attempts[snapshot.attempt.attemptId] = snapshot
        state.peerCustodies.removeValue(forKey: snapshot.attempt.attemptId)
        try commitState(state, scope: scope)
        return .merged(operationCount: snapshot.operations.count)
    }

    @discardableResult
    public func detectDivergence(forWorkoutId workoutId: String) async throws -> [OfflineWorkoutConflict] {
        let (scope, initial) = try activeState()
        var state = initial
        let matching = state.attempts.values
            .filter { $0.attempt.workoutId == workoutId && $0.attempt.status != .superseded }
            .sorted { lhs, rhs in
                if lhs.attempt.startedAt != rhs.attempt.startedAt {
                    return lhs.attempt.startedAt < rhs.attempt.startedAt
                }
                return lhs.attempt.attemptId < rhs.attempt.attemptId
            }
        guard matching.count > 1 else { return [] }
        let local = matching[0]
        let remote = matching[1]
        if let existing = allConflicts(in: state).first(where: { conflict in
            conflict.code == .divergentAttempts
                && conflict.resolvedAt == nil
                && conflict.attemptId == local.attempt.attemptId
                && conflict.competingAttemptId == remote.attempt.attemptId
        }) {
            return [existing]
        }
        let conflict = makeDivergentConflict(local: local, remote: remote, now: nowProvider())
        var localUpdated = local
        appendConflict(conflict, to: &localUpdated)
        var remoteUpdated = remote
        appendConflict(conflict, to: &remoteUpdated)
        state.attempts[local.attempt.attemptId] = localUpdated
        state.attempts[remote.attempt.attemptId] = remoteUpdated
        try commitState(state, scope: scope)
        return [conflict]
    }

    @discardableResult
    public func resolveConflict(
        conflictId: String,
        resolution: OfflineWorkoutConflictResolution
    ) async throws -> OfflineWorkoutAttemptSnapshot? {
        let (scope, initial) = try activeState()
        var state = initial
        guard let containingId = state.attempts.first(where: { _, snapshot in
            snapshot.conflicts.contains(where: { $0.conflictId == conflictId })
        })?.key,
        let containing = state.attempts[containingId],
        let conflict = containing.conflicts.first(where: { $0.conflictId == conflictId })
        else {
            throw OfflineWorkoutStoreError.conflictNotFound(conflictId)
        }
        let selectedId = try selectedAttemptId(
            for: resolution,
            conflict: conflict,
            containingId: containingId,
            state: state
        )
        let context = OfflineWorkoutResolutionContext(
            conflictId: conflictId,
            conflict: conflict,
            resolution: resolution,
            selectedId: selectedId,
            now: nowProvider()
        )
        for attemptId in Array(state.attempts.keys) {
            guard let snapshot = state.attempts[attemptId] else { continue }
            state.attempts[attemptId] = applyingResolution(context, to: snapshot)
        }
        try commitState(state, scope: scope)
        if let selectedId, let selected = state.attempts[selectedId] {
            return selected
        }
        return state.attempts[containingId]
    }

    private func applyingResolution(
        _ context: OfflineWorkoutResolutionContext,
        to snapshot: OfflineWorkoutAttemptSnapshot
    ) -> OfflineWorkoutAttemptSnapshot {
        var updated = snapshot
        if let index = updated.conflicts.firstIndex(where: { $0.conflictId == context.conflictId }) {
            updated.conflicts[index].resolvedAt = context.now
            updated.conflicts[index].resolution = context.resolution
        }
        guard context.resolution.kind == .keepLocal || context.resolution.kind == .useRemote else {
            return updated
        }
        if snapshot.attempt.attemptId == context.selectedId {
            updated.attempt.status = restoredStatus(for: updated)
            updated.attempt.updatedAt = context.now
        } else if context.conflict.code == .divergentAttempts,
                  snapshot.attempt.attemptId == context.conflict.attemptId
                    || snapshot.attempt.attemptId == context.conflict.competingAttemptId {
            updated.attempt.status = .superseded
            updated.attempt.updatedAt = context.now
        }
        return updated
    }

    public func conflicts(forAttemptId attemptId: String? = nil) async throws -> [OfflineWorkoutConflict] {
        let (_, state) = try activeState()
        return allConflicts(in: state)
            .filter { conflict in
                guard let attemptId else { return true }
                return conflict.attemptId == attemptId || conflict.competingAttemptId == attemptId
            }
            .sorted { lhs, rhs in
                if lhs.detectedAt != rhs.detectedAt {
                    return lhs.detectedAt < rhs.detectedAt
                }
                return lhs.conflictId < rhs.conflictId
            }
    }

    // MARK: - Merge helpers

    private func mergeSameAttempt(
        local: OfflineWorkoutAttemptSnapshot,
        remote: OfflineWorkoutAttemptSnapshot,
        state: inout OfflineWorkoutScopeState,
        scope: OfflineWorkoutScope
    ) throws -> OfflineWorkoutMergeResult {
        guard local.attempt.workoutId == remote.attempt.workoutId else {
            return try recordMergeConflict(
                code: .invalidOperation,
                message: "Attempt identity does not match",
                operationId: nil,
                local: local,
                state: &state
            )
        }
        let diff = try diffMergeOperations(local: local, remote: remote)
        if let operationId = diff.conflictOperationId {
            return try recordMergeConflict(
                code: .duplicateOperationMismatch,
                message: "The same operation ID has different content",
                operationId: operationId,
                local: local,
                state: &state
            )
        }
        guard !diff.newOperations.isEmpty else { return .duplicate }
        guard
            remote.custody.ownerDeviceId == local.custody.ownerDeviceId,
            remote.custody.writerGeneration == local.custody.writerGeneration,
            remote.custody.state == .active,
            local.custody.state == .active ||
                (local.custody.state == .transferred && local.custody.ownerDeviceId != localDeviceId)
        else {
            return try recordMergeConflict(
                code: .custodyConflict,
                message: "Peer branch uses different writer custody",
                operationId: diff.newOperations.first?.operationId,
                local: local,
                state: &state
            )
        }
        if let conflict = validateMergeOperations(
            diff.newOperations,
            local: local,
            state: state
        ) {
            return try recordMergeConflict(
                code: conflict.code,
                message: conflict.message,
                operationId: conflict.operationId,
                local: local,
                state: &state
            )
        }
        return try commitMergedOperations(
            diff.newOperations,
            local: local,
            state: &state,
            scope: scope
        )
    }

    private func diffMergeOperations(
        local: OfflineWorkoutAttemptSnapshot,
        remote: OfflineWorkoutAttemptSnapshot
    ) throws -> OfflineWorkoutMergedOperationsDiff {
        let localById = Dictionary(uniqueKeysWithValues: local.operations.map { ($0.operationId, $0) })
        var newById: [String: OfflineWorkoutOperation] = [:]
        for operation in remote.operations {
            if let existing = localById[operation.operationId] {
                let localFingerprint = try existing.computeFingerprint()
                let remoteFingerprint = try operation.computeFingerprint()
                guard localFingerprint == remoteFingerprint else {
                    return OfflineWorkoutMergedOperationsDiff(
                        newOperations: [],
                        conflictOperationId: operation.operationId
                    )
                }
            } else {
                newById[operation.operationId] = operation
            }
        }
        return OfflineWorkoutMergedOperationsDiff(
            newOperations: newById.values.sorted { $0.localSequence < $1.localSequence },
            conflictOperationId: nil
        )
    }

    private func commitMergedOperations(
        _ newOperations: [OfflineWorkoutOperation],
        local: OfflineWorkoutAttemptSnapshot,
        state: inout OfflineWorkoutScopeState,
        scope: OfflineWorkoutScope
    ) throws -> OfflineWorkoutMergeResult {
        let package = try requirePackage(packageId: local.attempt.packageId, in: state)
        var merged = local
        do {
            for operation in newOperations {
                try appendAcceptedOperation(
                    operation,
                    to: &merged,
                    package: package,
                    now: nowProvider()
                )
            }
        } catch let error as OfflineWorkoutStoreError {
            return try recordMergeConflict(
                code: .invalidOperation,
                message: error.localizedDescription,
                operationId: newOperations.first?.operationId,
                local: local,
                state: &state
            )
        }
        state.attempts[merged.attempt.attemptId] = merged
        try commitState(state, scope: scope)
        return .merged(operationCount: newOperations.count)
    }

    func validateMergeOperations(
        _ operations: [OfflineWorkoutOperation],
        local: OfflineWorkoutAttemptSnapshot,
        state: OfflineWorkoutScopeState
    ) -> OfflineWorkoutMergeConflict? {
        var validation = OfflineWorkoutMergeValidationState(
            local: local,
            touchedSetIds: Set(local.operations.compactMap { targetSetId($0) })
        )
        for operation in operations {
            if let conflict = mergeIdentityConflict(operation, validation: validation)
                ?? mergeStateConflict(operation, validation: validation)
                ?? mergeDependencyConflict(operation, validation: validation) {
                return conflict
            }
            validation.accept(operation)
            if let setId = targetSetId(operation) {
                validation.touchedSetIds.insert(setId)
            }
        }
        return nil
    }

    private func mergeIdentityConflict(
        _ operation: OfflineWorkoutOperation,
        validation: OfflineWorkoutMergeValidationState
    ) -> OfflineWorkoutMergeConflict? {
        do {
            try validate(operation)
        } catch {
            return OfflineWorkoutMergeConflict(
                code: .invalidOperation,
                message: "Peer operation is invalid",
                operationId: operation.operationId
            )
        }
        let local = validation.local
        guard
            operation.workoutId == local.attempt.workoutId,
            operation.attemptId == local.attempt.attemptId
        else {
            return OfflineWorkoutMergeConflict(
                code: .invalidOperation,
                message: "Peer operation has another identity",
                operationId: operation.operationId
            )
        }
        guard
            operation.writerDeviceId == local.custody.ownerDeviceId,
            operation.writerGeneration == local.custody.writerGeneration
        else {
            return OfflineWorkoutMergeConflict(
                code: .custodyConflict,
                message: "Peer operation uses another writer generation",
                operationId: operation.operationId
            )
        }
        guard operation.localSequence == validation.expectedSequence else {
            return OfflineWorkoutMergeConflict(
                code: .nonMonotonicSequence,
                message: "Peer operation sequence is not monotonic",
                operationId: operation.operationId
            )
        }
        return nil
    }

    private func mergeStateConflict(
        _ operation: OfflineWorkoutOperation,
        validation: OfflineWorkoutMergeValidationState
    ) -> OfflineWorkoutMergeConflict? {
        let local = validation.local
        if local.attempt.status.isCompleted {
            return OfflineWorkoutMergeConflict(
                code: .completionAfterLog,
                message: "A completed attempt cannot accept later operations",
                operationId: operation.operationId
            )
        }
        if operation.kind == .complete,
           local.operations.contains(where: { $0.kind == .complete }) {
            return OfflineWorkoutMergeConflict(
                code: .completionAfterLog,
                message: "Attempt already has a completion operation",
                operationId: operation.operationId
            )
        }
        // Edits from the established owner follow a consecutive, validated journal.
        // The same set can be corrected, undone and logged again on that stream.
        if local.custody.ownerDeviceId == localDeviceId,
           let setId = targetSetId(operation), validation.touchedSetIds.contains(setId) {
            return OfflineWorkoutMergeConflict(
                code: .competingSetValues,
                message: "Peer operation competes for a locally modified set",
                operationId: operation.operationId
            )
        }
        return nil
    }

    private func mergeDependencyConflict(
        _ operation: OfflineWorkoutOperation,
        validation: OfflineWorkoutMergeValidationState
    ) -> OfflineWorkoutMergeConflict? {
        for prerequisite in operation.prerequisites where !validation.acceptedIds.contains(prerequisite) {
            return OfflineWorkoutMergeConflict(
                code: .missingPrerequisite,
                message: "Peer operation prerequisite is missing",
                operationId: operation.operationId
            )
        }
        if let parent = operation.causalParentId, !validation.acceptedIds.contains(parent) {
            return OfflineWorkoutMergeConflict(
                code: .missingPrerequisite,
                message: "Peer operation causal parent is missing",
                operationId: operation.operationId
            )
        }
        if let expected = operation.expectedRevision,
           expected != (validation.local.attempt.serverRevision ?? 0) {
            return OfflineWorkoutMergeConflict(
                code: .staleRevision,
                message: "Peer operation expected another server revision",
                operationId: operation.operationId
            )
        }
        return nil
    }

    func targetSetId(_ operation: OfflineWorkoutOperation) -> String? {
        switch operation.kind {
        case .logSet, .skipSet, .correctSet, .unlogSet, .undoSkipSet, .removeSet:
            return operation.payload.setId
        case .addSet:
            return operation.payload.newSetId
        case .start, .reorderExercises, .complete:
            return nil
        }
    }

    private func recordMergeConflict(
        code: OfflineWorkoutConflictCode,
        message: String,
        operationId: String?,
        local: OfflineWorkoutAttemptSnapshot,
        state: inout OfflineWorkoutScopeState
    ) throws -> OfflineWorkoutMergeResult {
        var updated = local
        let conflict = OfflineWorkoutConflict(
            code: code,
            message: message,
            workoutId: local.attempt.workoutId,
            attemptId: local.attempt.attemptId,
            operationId: operationId,
            serverRevision: local.attempt.serverRevision,
            localRevision: acceptedSequence(in: local),
            detectedAt: nowProvider(),
            evidenceOperationIds: operationId.map { [$0] } ?? []
        )
        appendConflict(conflict, to: &updated)
        updated.attempt.updatedAt = nowProvider()
        state.attempts[updated.attempt.attemptId] = updated
        let scope = state.scope
        try commitState(state, scope: scope)
        return .conflict(conflict)
    }

    func makeDivergentConflict(
        local: OfflineWorkoutAttemptSnapshot,
        remote: OfflineWorkoutAttemptSnapshot,
        now: Date
    ) -> OfflineWorkoutConflict {
        OfflineWorkoutConflict(
            code: .divergentAttempts,
            message: "Two local attempts exist for the same scheduled workout",
            workoutId: local.attempt.workoutId,
            attemptId: local.attempt.attemptId,
            competingAttemptId: remote.attempt.attemptId,
            detectedAt: now,
            evidenceOperationIds: local.operations.map(\.operationId)
                + remote.operations.map(\.operationId)
        )
    }

    func appendConflict(
        _ conflict: OfflineWorkoutConflict,
        to snapshot: inout OfflineWorkoutAttemptSnapshot
    ) {
        guard !snapshot.conflicts.contains(where: { $0.conflictId == conflict.conflictId }) else {
            return
        }
        snapshot.conflicts.append(conflict)
    }

    private func allConflicts(in state: OfflineWorkoutScopeState) -> [OfflineWorkoutConflict] {
        var byId: [String: OfflineWorkoutConflict] = [:]
        for snapshot in state.attempts.values {
            for conflict in snapshot.conflicts {
                if let existing = byId[conflict.conflictId],
                   existing.resolvedAt != nil, conflict.resolvedAt == nil {
                    continue
                }
                byId[conflict.conflictId] = conflict
            }
        }
        return Array(byId.values)
    }

    private func selectedAttemptId(
        for resolution: OfflineWorkoutConflictResolution,
        conflict: OfflineWorkoutConflict,
        containingId: String,
        state: OfflineWorkoutScopeState
    ) throws -> String? {
        switch resolution.kind {
        case .keepLocal:
            let expected = conflict.attemptId ?? containingId
            let selected = resolution.selectedAttemptId ?? expected
            guard selected == expected else {
                throw OfflineWorkoutStoreError.invalidResolution
            }
            guard state.attempts[selected] != nil else {
                throw OfflineWorkoutStoreError.invalidResolution
            }
            return selected
        case .useRemote:
            guard let expected = conflict.competingAttemptId else {
                throw OfflineWorkoutStoreError.invalidResolution
            }
            let selected = resolution.selectedAttemptId ?? expected
            guard selected == expected, state.attempts[selected] != nil else {
                throw OfflineWorkoutStoreError.invalidResolution
            }
            return selected
        case .merge:
            guard conflict.code != .divergentAttempts else {
                throw OfflineWorkoutStoreError.invalidResolution
            }
            let expected = conflict.attemptId ?? containingId
            let selected = resolution.selectedAttemptId ?? expected
            guard selected == expected, state.attempts[selected] != nil else {
                throw OfflineWorkoutStoreError.invalidResolution
            }
            return selected
        case .markReviewed:
            let expected = conflict.attemptId ?? containingId
            let selected = resolution.selectedAttemptId ?? expected
            guard selected == expected, state.attempts[selected] != nil else {
                throw OfflineWorkoutStoreError.invalidResolution
            }
            return selected
        }
    }

    private func restoredStatus(for snapshot: OfflineWorkoutAttemptSnapshot) -> OfflineWorkoutAttemptStatus {
        if snapshot.isFullySynced {
            return .completedSynced
        }
        if snapshot.operations.contains(where: { $0.kind == .complete }) {
            return .completedLocally
        }
        return .active
    }
}

struct OfflineWorkoutMergeConflict {
    let code: OfflineWorkoutConflictCode
    let message: String
    let operationId: String?
}

private struct OfflineWorkoutMergedOperationsDiff {
    let newOperations: [OfflineWorkoutOperation]
    let conflictOperationId: String?
}

private struct OfflineWorkoutResolutionContext {
    let conflictId: String
    let conflict: OfflineWorkoutConflict
    let resolution: OfflineWorkoutConflictResolution
    let selectedId: String?
    let now: Date
}

private struct OfflineWorkoutMergeValidationState {
    let local: OfflineWorkoutAttemptSnapshot
    var expectedSequence: Int
    var acceptedIds: Set<String>
    var touchedSetIds: Set<String>

    init(local: OfflineWorkoutAttemptSnapshot, touchedSetIds: Set<String>) {
        self.local = local
        self.expectedSequence = max(
            local.attempt.lastAcceptedSequence,
            local.operations.map(\.localSequence).max() ?? 0
        ) + 1
        self.acceptedIds = Set(local.operations.map(\.operationId))
        self.touchedSetIds = touchedSetIds
    }

    mutating func accept(_ operation: OfflineWorkoutOperation) {
        acceptedIds.insert(operation.operationId)
        expectedSequence = operation.localSequence + 1
    }
}
