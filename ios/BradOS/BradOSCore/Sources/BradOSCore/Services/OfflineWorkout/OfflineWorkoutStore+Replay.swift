import Foundation

extension OfflineWorkoutStore {
    @discardableResult
    public func acceptPeerOperations(
        _ operations: [OfflineWorkoutOperation],
        fromDeviceId: String
    ) async throws -> OfflineWorkoutPeerAcknowledgement {
        let (scope, initial) = try activeState()
        var state = initial
        guard let first = operations.first else {
            throw OfflineWorkoutStoreError.invalidOperation("emptyOperations")
        }
        guard !fromDeviceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OfflineWorkoutStoreError.invalidOperation("fromDeviceId")
        }
        guard var snapshot = state.attempts[first.attemptId] else {
            throw OfflineWorkoutStoreError.attemptNotFound(first.attemptId)
        }
        let sorted = operations.sorted { $0.localSequence < $1.localSequence }
        var pendingOperations: [OfflineWorkoutOperation] = []
        var availableIds = Set(snapshot.operations.map(\.operationId))
        var expectedSequence = acceptedSequence(in: snapshot) + 1
        for operation in sorted {
            let isDuplicate = try validatePeerOperation(
                operation,
                snapshot: snapshot,
                availableIds: availableIds,
                expectedSequence: expectedSequence
            )
            if !isDuplicate {
                pendingOperations.append(operation)
                availableIds.insert(operation.operationId)
                expectedSequence += 1
            }
        }
        let now = nowProvider()
        let package = try requirePackage(packageId: snapshot.attempt.packageId, in: state)
        for operation in pendingOperations {
            try appendAcceptedOperation(operation, to: &snapshot, package: package, now: now)
        }
        let acknowledgement = try makePeerAcknowledgement(
            scope: scope,
            snapshot: snapshot,
            operations: sorted,
            now: now
        )
        applyPeerAcknowledgement(
            acknowledgement,
            to: &snapshot,
            operations: operations,
            now: now
        )
        state.attempts[snapshot.attempt.attemptId] = snapshot
        try commitState(state, scope: scope)
        return acknowledgement
    }

    @discardableResult
    public func recordTransportFailure(
        operationId: String,
        attemptId: String,
        failure: OfflineWorkoutTransportFailure,
        retryAfter: Date? = nil
    ) async throws -> OfflineWorkoutAttemptSnapshot {
        let (scope, initial) = try activeState()
        var state = initial
        guard var snapshot = state.attempts[attemptId] else {
            throw OfflineWorkoutStoreError.attemptNotFound(attemptId)
        }
        var delivery = snapshot.deliveries[operationId]
            ?? OfflineWorkoutDeliveryRecord(operationId: operationId)
        guard delivery.state != .serverAccepted,
              delivery.state != .serverAcceptedEffectsPending,
              delivery.state != .rejected,
              delivery.state != .conflict else {
            return snapshot
        }
        let now = nowProvider()
        delivery.attempts += 1
        delivery.lastAttemptAt = now
        delivery.lastFailure = failure
        if failure.requiresManualRetry {
            delivery.state = .blocked
            delivery.requiresManualRetry = true
            delivery.nextRetryAt = nil
        } else if replayPolicy.canRetry(attemptCount: delivery.attempts) {
            delivery.state = delivery.peerAcknowledgement == nil ? .pendingTransport : .peerCustodyAccepted
            delivery.requiresManualRetry = false
            let delay = replayPolicy.delay(
                forAttempt: delivery.attempts,
                jitterValue: jitterProvider(delivery.attempts)
            )
            delivery.nextRetryAt = retryAfter ?? now.addingTimeInterval(delay)
        } else {
            delivery.state = .blocked
            delivery.requiresManualRetry = true
            delivery.nextRetryAt = nil
        }
        snapshot.deliveries[operationId] = delivery
        state.attempts[attemptId] = snapshot
        try commitState(state, scope: scope)
        return snapshot
    }

    @discardableResult
    public func resetRetry(
        operationId: String,
        attemptId: String
    ) async throws -> OfflineWorkoutAttemptSnapshot {
        let (scope, initial) = try activeState()
        var state = initial
        guard var snapshot = state.attempts[attemptId] else {
            throw OfflineWorkoutStoreError.attemptNotFound(attemptId)
        }
        guard var delivery = snapshot.deliveries[operationId] else {
            return snapshot
        }
        guard
            delivery.state != .serverAccepted,
            delivery.state != .serverAcceptedEffectsPending,
            delivery.state != .rejected,
            delivery.state != .conflict,
            delivery.lastFailure?.isTransient != false
        else {
            return snapshot
        }
        delivery.state = delivery.peerAcknowledgement == nil ? .pendingTransport : .peerCustodyAccepted
        delivery.requiresManualRetry = false
        delivery.nextRetryAt = nil
        delivery.lastFailure = nil
        snapshot.deliveries[operationId] = delivery
        state.attempts[attemptId] = snapshot
        try commitState(state, scope: scope)
        return snapshot
    }

    public func beginReplay(
        attemptId: String,
        at instant: Date? = nil,
        leaseDuration: TimeInterval = 60,
        missingStartPackageId: String? = nil
    ) async throws -> OfflineWorkoutReplayBatch? {
        let (scope, initial) = try activeState()
        var state = initial
        guard let snapshot = state.attempts[attemptId] else {
            throw OfflineWorkoutStoreError.attemptNotFound(attemptId)
        }
        let now = instant ?? nowProvider()
        try clearExpiredLease(for: attemptId, at: now)
        if replayLeaseByAttempt[attemptId] != nil {
            throw OfflineWorkoutStoreError.replayLeaseUnavailable
        }
        guard snapshot.attempt.status != .needsReview, snapshot.attempt.status != .superseded else { return nil }

        guard let operation = nextReplayCandidate(in: snapshot, missingStartPackageId: missingStartPackageId) else {
            return nil
        }
        if operation.kind == .undoSkipSet {
            try blockForUnsupportedOperation(
                operation,
                snapshot: snapshot,
                state: &state,
                scope: scope,
                now: now
            )
            return nil
        }
        if let expectedRevision = operation.expectedRevision {
            let actual = snapshot.attempt.serverRevision ?? 0
            guard expectedRevision == actual else {
                try blockForStaleRevision(
                    operation,
                    snapshot: snapshot,
                    state: &state,
                    scope: scope,
                    now: now
                )
                return nil
            }
        }
        let leaseId = UUID().uuidString.lowercased()
        let expiresAt = now.addingTimeInterval(max(1, leaseDuration))
        replayLeases[leaseId] = OfflineWorkoutReplayLease(
            leaseId: leaseId,
            attemptId: attemptId,
            expiresAt: expiresAt
        )
        replayLeaseByAttempt[attemptId] = leaseId
        return OfflineWorkoutReplayBatch(
            leaseId: leaseId,
            scope: scope,
            workoutId: snapshot.attempt.workoutId,
            attemptId: attemptId,
            operations: [operation],
            issuedAt: now,
            expiresAt: expiresAt
        )
    }

    public func recordStartPackageConflict(_ batch: OfflineWorkoutReplayBatch) throws {
        let (scope, initial) = try activeState()
        var state = initial
        guard scope == batch.scope, replayLeaseByAttempt[batch.attemptId] == batch.leaseId,
              var snapshot = state.attempts[batch.attemptId],
              let start = batch.operations.first, start.kind == .start,
              snapshot.receipt(for: start.operationId) == nil else {
            throw OfflineWorkoutStoreError.invalidReplayLease
        }
        let conflict = OfflineWorkoutConflict(
            code: .invalidPackage,
            message: "The plan has changed since this workout started. Your logged sets are saved on this device.",
            workoutId: batch.workoutId,
            attemptId: batch.attemptId,
            operationId: start.operationId,
            detectedAt: nowProvider()
        )
        appendConflict(conflict, to: &snapshot)
        snapshot.attempt.status = .needsReview
        state.attempts[batch.attemptId] = snapshot
        try commitState(state, scope: scope)
    }

    public func endReplay(leaseId: String) async throws {
        guard let lease = replayLeases.removeValue(forKey: leaseId) else {
            throw OfflineWorkoutStoreError.invalidReplayLease
        }
        if replayLeaseByAttempt[lease.attemptId] == leaseId {
            replayLeaseByAttempt.removeValue(forKey: lease.attemptId)
        }
    }

    // MARK: - Peer operation helpers

    private func validatePeerOperation(
        _ operation: OfflineWorkoutOperation,
        snapshot: OfflineWorkoutAttemptSnapshot,
        availableIds: Set<String>,
        expectedSequence: Int
    ) throws -> Bool {
        try validate(operation)
        guard
            operation.workoutId == snapshot.attempt.workoutId,
            operation.attemptId == snapshot.attempt.attemptId
        else {
            throw OfflineWorkoutStoreError.invalidOperation("identity")
        }
        if let existing = snapshot.operations.first(where: { $0.operationId == operation.operationId }) {
            let existingFingerprint = try existing.computeFingerprint()
            let incomingFingerprint = try operation.computeFingerprint()
            guard existingFingerprint == incomingFingerprint else {
                throw OfflineWorkoutStoreError.operationConflict(operation.operationId)
            }
            return true
        }
        guard
            snapshot.custody.state == .active ||
                (snapshot.custody.state == .transferred && snapshot.custody.ownerDeviceId != localDeviceId),
            snapshot.custody.ownerDeviceId == operation.writerDeviceId,
            snapshot.custody.writerGeneration == operation.writerGeneration
        else {
            throw OfflineWorkoutStoreError.notWriter
        }
        guard snapshot.attempt.status == .active else {
            throw OfflineWorkoutStoreError.attemptCompleted
        }
        guard operation.localSequence == expectedSequence else {
            throw OfflineWorkoutStoreError.nonMonotonicSequence(operation.localSequence)
        }
        try validateCausalContext(for: operation, snapshot: snapshot, availableIds: availableIds)
        return false
    }

    private func makePeerAcknowledgement(
        scope: OfflineWorkoutScope,
        snapshot: OfflineWorkoutAttemptSnapshot,
        operations: [OfflineWorkoutOperation],
        now: Date
    ) throws -> OfflineWorkoutPeerAcknowledgement {
        OfflineWorkoutPeerAcknowledgement(
            acknowledgementId: UUID().uuidString.lowercased(),
            scope: scope,
            workoutId: snapshot.attempt.workoutId,
            attemptId: snapshot.attempt.attemptId,
            writerDeviceId: snapshot.custody.ownerDeviceId,
            writerGeneration: snapshot.custody.writerGeneration,
            highWaterSequence: acceptedSequence(in: snapshot),
            acceptedAt: now,
            payloadDigest: try OfflineWorkoutDigest.sha256Hex(
                OfflineWorkoutDigest.canonicalJSONData(operations)
            )
        )
    }

    private func applyPeerAcknowledgement(
        _ acknowledgement: OfflineWorkoutPeerAcknowledgement,
        to snapshot: inout OfflineWorkoutAttemptSnapshot,
        operations: [OfflineWorkoutOperation],
        now: Date
    ) {
        for operation in operations {
            var delivery = snapshot.deliveries[operation.operationId]
                ?? OfflineWorkoutDeliveryRecord(operationId: operation.operationId)
            let serverResolved = delivery.state == .serverAccepted
                || delivery.state == .serverAcceptedEffectsPending
                || delivery.state == .rejected
                || delivery.state == .conflict
                || delivery.state == .blocked
            if !serverResolved {
                delivery.state = .peerCustodyAccepted
                delivery.requiresManualRetry = false
                delivery.nextRetryAt = nil
                delivery.lastAttemptAt = now
            }
            if delivery.peerAcknowledgement == nil {
                delivery.peerAcknowledgement = acknowledgement
            }
            snapshot.deliveries[operation.operationId] = delivery
        }
    }

    private func nextReplayCandidate(
        in snapshot: OfflineWorkoutAttemptSnapshot,
        missingStartPackageId: String?
    ) -> OfflineWorkoutOperation? {
        for operation in snapshot.operations {
            let delivery = snapshot.deliveries[operation.operationId]
                ?? OfflineWorkoutDeliveryRecord(operationId: operation.operationId)
            if delivery.isServerConfirmed {
                continue
            }
            // Earlier iPhone builds marked a missing Watch plan as permanent
            // before making a request. Only this unreceipted start can be recovered.
            let recoverStart = missingStartPackageId == snapshot.attempt.packageId
                && operation.kind == .start && operation.localSequence == 1
                && snapshot.receipts.isEmpty && snapshot.unresolvedConflicts.isEmpty
                && delivery.state == .blocked && delivery.lastFailure == .permanentValidation
            if delivery.state == .rejected || delivery.state == .conflict { return nil }
            if (delivery.state == .blocked || delivery.requiresManualRetry) && !recoverStart { return nil }
            guard prerequisitesAreServerConfirmed(operation, in: snapshot) else {
                return nil
            }
            return operation
        }
        return nil
    }

    private func prerequisitesAreServerConfirmed(
        _ operation: OfflineWorkoutOperation,
        in snapshot: OfflineWorkoutAttemptSnapshot
    ) -> Bool {
        for prerequisite in operation.prerequisites {
            guard snapshot.deliveries[prerequisite]?.isServerConfirmed == true else { return false }
        }
        if let parent = operation.causalParentId {
            guard snapshot.deliveries[parent]?.isServerConfirmed == true else { return false }
        }
        return true
    }

    private func validateCausalContext(
        for operation: OfflineWorkoutOperation,
        snapshot: OfflineWorkoutAttemptSnapshot,
        availableIds: Set<String>
    ) throws {
        if let expectedRevision = operation.expectedRevision {
            let actual = snapshot.attempt.serverRevision ?? 0
            guard expectedRevision == actual else {
                throw OfflineWorkoutStoreError.expectedRevisionMismatch(
                    expected: expectedRevision,
                    actual: actual
                )
            }
        }
        for prerequisite in operation.prerequisites where !availableIds.contains(prerequisite) {
            throw OfflineWorkoutStoreError.missingPrerequisite(prerequisite)
        }
        if let parent = operation.causalParentId, !availableIds.contains(parent) {
            throw OfflineWorkoutStoreError.missingPrerequisite(parent)
        }
    }

    private func clearExpiredLease(for attemptId: String, at instant: Date) throws {
        guard let leaseId = replayLeaseByAttempt[attemptId] else { return }
        guard let lease = replayLeases[leaseId] else {
            replayLeaseByAttempt.removeValue(forKey: attemptId)
            return
        }
        if lease.expiresAt <= instant {
            replayLeases.removeValue(forKey: leaseId)
            replayLeaseByAttempt.removeValue(forKey: attemptId)
        }
    }

    private func blockForStaleRevision(
        _ operation: OfflineWorkoutOperation,
        snapshot: OfflineWorkoutAttemptSnapshot,
        state: inout OfflineWorkoutScopeState,
        scope: OfflineWorkoutScope,
        now: Date
    ) throws {
        var updated = snapshot
        var delivery = updated.deliveries[operation.operationId]
            ?? OfflineWorkoutDeliveryRecord(operationId: operation.operationId)
        delivery.state = .blocked
        delivery.requiresManualRetry = true
        delivery.lastFailure = .conflict
        delivery.lastAttemptAt = now
        delivery.nextRetryAt = nil
        updated.deliveries[operation.operationId] = delivery
        let conflict = OfflineWorkoutConflict(
            code: .staleRevision,
            message: "Operation expected an older server revision",
            workoutId: updated.attempt.workoutId,
            attemptId: updated.attempt.attemptId,
            operationId: operation.operationId,
            serverRevision: updated.attempt.serverRevision,
            localRevision: acceptedSequence(in: updated),
            detectedAt: now,
            evidenceOperationIds: [operation.operationId]
        )
        if !updated.conflicts.contains(where: { $0.conflictId == conflict.conflictId }) {
            updated.conflicts.append(conflict)
        }
        state.attempts[updated.attempt.attemptId] = updated
        try commitState(state, scope: scope)
    }

    private func blockForUnsupportedOperation(
        _ operation: OfflineWorkoutOperation,
        snapshot: OfflineWorkoutAttemptSnapshot,
        state: inout OfflineWorkoutScopeState,
        scope: OfflineWorkoutScope,
        now: Date
    ) throws {
        var updated = snapshot
        var delivery = updated.deliveries[operation.operationId]
            ?? OfflineWorkoutDeliveryRecord(operationId: operation.operationId)
        delivery.state = .blocked
        delivery.requiresManualRetry = true
        delivery.lastFailure = .permanentValidation
        delivery.lastAttemptAt = now
        delivery.nextRetryAt = nil
        updated.deliveries[operation.operationId] = delivery
        let conflict = OfflineWorkoutConflict(
            code: .invalidOperation,
            message: "Operation kind is not supported by the server protocol",
            workoutId: updated.attempt.workoutId,
            attemptId: updated.attempt.attemptId,
            operationId: operation.operationId,
            serverRevision: updated.attempt.serverRevision,
            localRevision: acceptedSequence(in: updated),
            detectedAt: now,
            evidenceOperationIds: [operation.operationId]
        )
        if !updated.conflicts.contains(where: { $0.conflictId == conflict.conflictId }) {
            updated.conflicts.append(conflict)
        }
        state.attempts[updated.attempt.attemptId] = updated
        try commitState(state, scope: scope)
    }
}
