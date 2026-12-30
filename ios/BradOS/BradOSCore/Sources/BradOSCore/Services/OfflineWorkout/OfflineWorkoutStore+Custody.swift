import Foundation

extension OfflineWorkoutStore {
    public func custody(attemptId: String) async throws -> OfflineWorkoutCustody? {
        let (_, state) = try activeState()
        return state.attempts[attemptId]?.custody ?? state.peerCustodies[attemptId]
    }

    @discardableResult
    public func beginHandoff(
        attemptId: String,
        toDeviceId: String
    ) async throws -> OfflineWorkoutHandoff {
        let targetDeviceId = toDeviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetDeviceId.isEmpty, targetDeviceId != localDeviceId else {
            throw OfflineWorkoutStoreError.invalidHandoff
        }
        let (scope, initial) = try activeState()
        var state = initial
        guard var snapshot = state.attempts[attemptId] else {
            throw OfflineWorkoutStoreError.attemptNotFound(attemptId)
        }
        guard
            snapshot.custody.state == .active,
            snapshot.custody.ownerDeviceId == localDeviceId
        else {
            throw OfflineWorkoutStoreError.notWriter
        }
        guard snapshot.attempt.status == .active || snapshot.attempt.status == .completedLocally else {
            throw OfflineWorkoutStoreError.invalidHandoff
        }
        if let pending = snapshot.handoffs.last(where: {
            $0.stage == .sourceFrozen || $0.stage == .snapshotSent || $0.stage == .acknowledged
        }) {
            guard pending.toDeviceId == targetDeviceId else {
                throw OfflineWorkoutStoreError.handoffConflict
            }
            return pending
        }

        let now = nowProvider()
        let highWater = acceptedSequence(in: snapshot)
        let handoff = OfflineWorkoutHandoff(
            scope: scope,
            workoutId: snapshot.attempt.workoutId,
            attemptId: attemptId,
            fromDeviceId: localDeviceId,
            toDeviceId: targetDeviceId,
            fromGeneration: snapshot.custody.writerGeneration,
            toGeneration: snapshot.custody.writerGeneration + 1,
            stage: .sourceFrozen,
            highWaterSequence: highWater,
            createdAt: now,
            updatedAt: now
        )
        snapshot.handoffs.append(handoff)
        snapshot.custody = OfflineWorkoutCustody(
            schemaVersion: snapshot.custody.schemaVersion,
            scope: scope,
            workoutId: snapshot.attempt.workoutId,
            attemptId: attemptId,
            ownerDeviceId: snapshot.custody.ownerDeviceId,
            writerGeneration: snapshot.custody.writerGeneration,
            state: .frozen,
            lastAcceptedSequence: highWater,
            handoffId: handoff.handoffId,
            updatedAt: now
        )
        snapshot.attempt.updatedAt = now
        state.attempts[attemptId] = snapshot
        try commitState(state, scope: scope)
        return handoff
    }

    @discardableResult
    public func handoffTransfer(
        handoffId: String,
        attemptId: String
    ) async throws -> OfflineWorkoutHandoffTransfer {
        let (scope, initial) = try activeState()
        var state = initial
        guard var snapshot = state.attempts[attemptId] else {
            throw OfflineWorkoutStoreError.attemptNotFound(attemptId)
        }
        guard let index = snapshot.handoffs.firstIndex(where: { $0.handoffId == handoffId }) else {
            throw OfflineWorkoutStoreError.handoffNotFound(handoffId)
        }
        guard
            snapshot.custody.handoffId == handoffId,
            snapshot.custody.state == .frozen
        else {
            throw OfflineWorkoutStoreError.invalidHandoff
        }
        var handoff = snapshot.handoffs[index]
        guard handoff.stage == .sourceFrozen || handoff.stage == .snapshotSent else {
            throw OfflineWorkoutStoreError.invalidHandoff
        }
        let package = try requirePackage(packageId: snapshot.attempt.packageId, in: state)
        let initialTransfer = OfflineWorkoutHandoffTransfer(
            handoff: handoff,
            snapshot: snapshot,
            package: package
        )
        let digest = try initialTransfer.computeSnapshotDigest()
        if let existingDigest = handoff.snapshotDigest, existingDigest != digest {
            throw OfflineWorkoutStoreError.handoffConflict
        }
        handoff.snapshotDigest = digest
        handoff.stage = .snapshotSent
        handoff.updatedAt = nowProvider()
        snapshot.handoffs[index] = handoff
        state.attempts[attemptId] = snapshot
        try commitState(state, scope: scope)
        return OfflineWorkoutHandoffTransfer(handoff: handoff, snapshot: snapshot, package: package)
    }

    @discardableResult
    public func acceptHandoff(
        _ transfer: OfflineWorkoutHandoffTransfer
    ) async throws -> OfflineWorkoutCustodyAcknowledgement {
        let (scope, initial) = try activeState()
        var state = initial
        let handoff = transfer.handoff
        try validateHandoffTransfer(transfer, scope: scope)
        let digest = try transfer.computeSnapshotDigest()
        if let expected = handoff.snapshotDigest, expected != digest {
            throw OfflineWorkoutStoreError.invalidHandoff
        }
        if let existing = state.attempts[handoff.attemptId], existing.custody.ownerDeviceId == localDeviceId {
            return try duplicateHandoffAcknowledgement(
                existing: existing,
                handoff: handoff,
                digest: digest,
                now: nowProvider()
            )
        }
        try ensureNoCompetingAttempt(for: handoff, in: state)
        let now = nowProvider()
        try storeHandoffPackageIfNeeded(
            transfer.package,
            expectedPackageId: transfer.snapshot.attempt.packageId,
            scope: scope,
            state: &state,
            now: now
        )
        guard let package = state.packages[transfer.snapshot.attempt.packageId]?.package else {
            throw OfflineWorkoutStoreError.packageUnavailable
        }
        let context = OfflineWorkoutHandoffAcceptance(
            transfer: transfer,
            handoff: handoff,
            digest: digest,
            scope: scope,
            package: package,
            now: now
        )
        var snapshot = try makeAcceptedHandoffSnapshot(context)
        if let mirror = state.attempts[handoff.attemptId] {
            try adoptMirror(mirror, into: &snapshot, context: context)
        }
        state.attempts[handoff.attemptId] = snapshot
        state.peerCustodies.removeValue(forKey: handoff.attemptId)
        try commitState(state, scope: scope)
        return handoffAcknowledgement(
            handoff: handoff,
            scope: scope,
            digest: digest,
            acceptedAt: now
        )
    }

    @discardableResult
    public func acknowledgeHandoff(
        _ acknowledgement: OfflineWorkoutCustodyAcknowledgement
    ) async throws -> OfflineWorkoutAttemptSnapshot {
        guard acknowledgement.schemaVersion == 1 else {
            throw OfflineWorkoutStoreError.unsupportedSchemaVersion(acknowledgement.schemaVersion)
        }
        let (scope, initial) = try activeState()
        var state = initial
        guard
            acknowledgement.scope == scope,
            acknowledgement.ownerDeviceId != localDeviceId
        else {
            throw OfflineWorkoutStoreError.invalidHandoff
        }
        guard var snapshot = state.attempts[acknowledgement.attemptId] else {
            throw OfflineWorkoutStoreError.attemptNotFound(acknowledgement.attemptId)
        }
        guard let index = snapshot.handoffs.firstIndex(where: {
            $0.handoffId == acknowledgement.handoffId
        }) else {
            throw OfflineWorkoutStoreError.handoffNotFound(acknowledgement.handoffId)
        }
        let handoff = snapshot.handoffs[index]
        try validateHandoffAcknowledgement(acknowledgement, handoff: handoff)
        if handoff.stage == .completed,
           snapshot.custody.state == .transferred,
           snapshot.custody.ownerDeviceId == acknowledgement.ownerDeviceId,
           snapshot.custody.writerGeneration == acknowledgement.writerGeneration {
            return snapshot
        }
        guard
            handoff.stage == .sourceFrozen
                || handoff.stage == .snapshotSent
                || handoff.stage == .acknowledged
        else {
            throw OfflineWorkoutStoreError.invalidHandoff
        }
        let now = nowProvider()
        snapshot.handoffs[index] = completedHandoff(handoff, acknowledgement: acknowledgement, now: now)
        snapshot.custody = transferredCustody(
            snapshot.custody,
            acknowledgement: acknowledgement,
            scope: scope,
            now: now
        )
        snapshot.attempt.writerGeneration = acknowledgement.writerGeneration
        snapshot.attempt.updatedAt = now
        state.attempts[snapshot.attempt.attemptId] = snapshot
        try commitState(state, scope: scope)
        return snapshot
    }

    public func applyPeerCustody(
        _ incoming: OfflineWorkoutCustody
    ) async throws -> OfflineWorkoutCustodyUpdateResult {
        let (scope, initial) = try activeState()
        var state = initial
        guard incoming.scope == scope else {
            throw OfflineWorkoutStoreError.scopeMismatch
        }
        guard var snapshot = state.attempts[incoming.attemptId] else {
            state.peerCustodies[incoming.attemptId] = incoming
            try commitState(state, scope: scope)
            return .recordedRemoteCustody
        }
        let current = snapshot.custody
        guard
            incoming.workoutId == snapshot.attempt.workoutId,
            incoming.attemptId == snapshot.attempt.attemptId
        else {
            let conflict = try recordCustodyConflict(
                code: .custodyConflict,
                message: "Peer custody references another attempt",
                snapshot: &snapshot,
                state: &state
            )
            return .conflict(conflict)
        }
        if incoming.ownerDeviceId == current.ownerDeviceId,
           incoming.writerGeneration == current.writerGeneration {
            snapshot.custody = OfflineWorkoutCustody(
                schemaVersion: current.schemaVersion,
                scope: scope,
                workoutId: current.workoutId,
                attemptId: current.attemptId,
                ownerDeviceId: current.ownerDeviceId,
                writerGeneration: current.writerGeneration,
                state: current.state,
                lastAcceptedSequence: max(current.lastAcceptedSequence, incoming.lastAcceptedSequence),
                handoffId: current.handoffId ?? incoming.handoffId,
                updatedAt: max(current.updatedAt, incoming.updatedAt)
            )
            state.attempts[snapshot.attempt.attemptId] = snapshot
            try commitState(state, scope: scope)
            return .updated
        }
        let conflict = try recordCustodyConflict(
            code: incoming.writerGeneration > current.writerGeneration
                ? .unexpectedCustodyTakeover
                : .custodyConflict,
            message: "Peer custody conflicts with the active writer",
            snapshot: &snapshot,
            state: &state
        )
        return .conflict(conflict)
    }

    // MARK: - Handoff helpers

    private func validateHandoffTransfer(
        _ transfer: OfflineWorkoutHandoffTransfer,
        scope: OfflineWorkoutScope
    ) throws {
        guard transfer.schemaVersion == 1 else {
            throw OfflineWorkoutStoreError.unsupportedSchemaVersion(transfer.schemaVersion)
        }
        let handoff = transfer.handoff
        guard
            handoff.isValidTransition,
            handoff.scope == scope,
            handoff.toDeviceId == localDeviceId,
            handoff.fromDeviceId != localDeviceId,
            handoff.stage == .sourceFrozen
                || handoff.stage == .snapshotSent
                || handoff.stage == .acknowledged
        else {
            throw OfflineWorkoutStoreError.invalidHandoff
        }
        try validateHandoffSnapshot(transfer.snapshot, handoff: handoff, scope: scope)
    }

    private func storeHandoffPackageIfNeeded(
        _ package: OfflineWorkoutPackage?,
        expectedPackageId: String,
        scope: OfflineWorkoutScope,
        state: inout OfflineWorkoutScopeState,
        now: Date
    ) throws {
        guard let package else { return }
        try validate(package, for: scope)
        guard package.packageId == expectedPackageId else {
            throw OfflineWorkoutStoreError.invalidHandoff
        }
        state.packages[package.packageId] = try OfflineWorkoutCachedPackage(
            package: package,
            verifiedAt: now,
            storedAt: now
        )
    }

    private func makeAcceptedHandoffSnapshot(
        _ context: OfflineWorkoutHandoffAcceptance
    ) throws -> OfflineWorkoutAttemptSnapshot {
        var snapshot = context.transfer.snapshot
        snapshot.attempt.writerGeneration = context.handoff.toGeneration
        snapshot.attempt.lastAcceptedSequence = max(
            snapshot.attempt.lastAcceptedSequence,
            context.handoff.highWaterSequence
        )
        snapshot.attempt.updatedAt = context.now
        snapshot.custody = OfflineWorkoutCustody(
            schemaVersion: snapshot.custody.schemaVersion,
            scope: context.scope,
            workoutId: snapshot.attempt.workoutId,
            attemptId: snapshot.attempt.attemptId,
            ownerDeviceId: localDeviceId,
            writerGeneration: context.handoff.toGeneration,
            state: .active,
            lastAcceptedSequence: context.handoff.highWaterSequence,
            handoffId: context.handoff.handoffId,
            updatedAt: context.now
        )
        ensureDeliveries(for: &snapshot)
        var acceptedHandoff = context.handoff
        acceptedHandoff.stage = .acknowledged
        acceptedHandoff.snapshotDigest = context.digest
        acceptedHandoff.updatedAt = context.now
        snapshot.handoffs.removeAll { $0.handoffId == context.handoff.handoffId }
        snapshot.handoffs.append(acceptedHandoff)
        snapshot.projection = try buildProjection(snapshot: snapshot, package: context.package)
        return snapshot
    }

    // A receiver may already hold a prefix of the source journal. Only the same
    // writer and generation can transfer it, and no accepted local work may vanish.
    private func adoptMirror(
        _ mirror: OfflineWorkoutAttemptSnapshot,
        into snapshot: inout OfflineWorkoutAttemptSnapshot,
        context: OfflineWorkoutHandoffAcceptance
    ) throws {
        guard mirror.attempt.status == .active,
              mirror.attempt.packageHash == snapshot.attempt.packageHash,
              mirror.custody.ownerDeviceId == context.handoff.fromDeviceId,
              mirror.custody.writerGeneration == context.handoff.fromGeneration,
              mirror.unresolvedConflicts.isEmpty,
              try Set(mirror.operations.map { try $0.computeFingerprint() })
                  .isSubset(of: Set(snapshot.operations.map { try $0.computeFingerprint() })) else {
            throw OfflineWorkoutStoreError.handoffConflict
        }
        for receipt in mirror.receipts where !snapshot.receipts.contains(receipt) {
            guard !snapshot.receipts.contains(where: { $0.operationId == receipt.operationId }) else {
                throw OfflineWorkoutStoreError.handoffConflict
            }
            snapshot.receipts.append(receipt)
        }
        // The receiver may have synced a set while the sender was freezing its journal.
        // Keep the accepted revision with those receipts so the next write uses the right base.
        if let revision = mirror.attempt.serverRevision {
            snapshot.attempt.serverRevision = max(snapshot.attempt.serverRevision ?? 0, revision)
        }
        // A mirror may dismiss rest after the sender froze the handoff.
        if let dismissed = mirror.attempt.restDismissedOperationId,
           snapshot.projection.restState?.sourceOperationId == dismissed {
            snapshot.attempt.restDismissedOperationId = dismissed
        }
        for (id, delivery) in mirror.deliveries where delivery.isServerConfirmed {
            snapshot.deliveries[id] = delivery
        }
        snapshot.projection = try buildProjection(snapshot: snapshot, package: context.package)
    }

    private func handoffAcknowledgement(
        handoff: OfflineWorkoutHandoff,
        scope: OfflineWorkoutScope,
        digest: String,
        acceptedAt: Date
    ) -> OfflineWorkoutCustodyAcknowledgement {
        OfflineWorkoutCustodyAcknowledgement(
            acknowledgementId: "ack-\(handoff.handoffId)",
            handoffId: handoff.handoffId,
            scope: scope,
            workoutId: handoff.workoutId,
            attemptId: handoff.attemptId,
            ownerDeviceId: localDeviceId,
            writerGeneration: handoff.toGeneration,
            highWaterSequence: handoff.highWaterSequence,
            acceptedAt: acceptedAt,
            snapshotDigest: digest
        )
    }

    private func validateHandoffAcknowledgement(
        _ acknowledgement: OfflineWorkoutCustodyAcknowledgement,
        handoff: OfflineWorkoutHandoff
    ) throws {
        guard
            handoff.fromDeviceId == localDeviceId,
            handoff.toDeviceId == acknowledgement.ownerDeviceId,
            handoff.toGeneration == acknowledgement.writerGeneration,
            handoff.highWaterSequence == acknowledgement.highWaterSequence,
            handoff.workoutId == acknowledgement.workoutId
        else {
            throw OfflineWorkoutStoreError.handoffConflict
        }
        if let digest = handoff.snapshotDigest, digest != acknowledgement.snapshotDigest {
            throw OfflineWorkoutStoreError.handoffConflict
        }
    }

    private func completedHandoff(
        _ handoff: OfflineWorkoutHandoff,
        acknowledgement: OfflineWorkoutCustodyAcknowledgement,
        now: Date
    ) -> OfflineWorkoutHandoff {
        var completed = handoff
        completed.stage = .completed
        completed.snapshotDigest = acknowledgement.snapshotDigest
        completed.updatedAt = now
        return completed
    }

    private func transferredCustody(
        _ custody: OfflineWorkoutCustody,
        acknowledgement: OfflineWorkoutCustodyAcknowledgement,
        scope: OfflineWorkoutScope,
        now: Date
    ) -> OfflineWorkoutCustody {
        OfflineWorkoutCustody(
            schemaVersion: custody.schemaVersion,
            scope: scope,
            workoutId: custody.workoutId,
            attemptId: custody.attemptId,
            ownerDeviceId: acknowledgement.ownerDeviceId,
            writerGeneration: acknowledgement.writerGeneration,
            state: .transferred,
            lastAcceptedSequence: max(
                custody.lastAcceptedSequence,
                acknowledgement.highWaterSequence
            ),
            handoffId: acknowledgement.handoffId,
            updatedAt: now
        )
    }

    private func validateHandoffSnapshot(
        _ snapshot: OfflineWorkoutAttemptSnapshot,
        handoff: OfflineWorkoutHandoff,
        scope: OfflineWorkoutScope
    ) throws {
        guard
            snapshot.attempt.scope == scope,
            snapshot.attempt.attemptId == handoff.attemptId,
            snapshot.attempt.workoutId == handoff.workoutId,
            snapshot.custody.scope == scope,
            snapshot.custody.attemptId == handoff.attemptId,
            snapshot.custody.workoutId == handoff.workoutId,
            snapshot.custody.ownerDeviceId == handoff.fromDeviceId,
            snapshot.custody.writerGeneration == handoff.fromGeneration
        else {
            throw OfflineWorkoutStoreError.invalidHandoff
        }
        let maximumSequence = snapshot.operations.map(\.localSequence).max() ?? 0
        guard maximumSequence <= handoff.highWaterSequence else {
            throw OfflineWorkoutStoreError.invalidHandoff
        }
    }

    private func duplicateHandoffAcknowledgement(
        existing: OfflineWorkoutAttemptSnapshot,
        handoff: OfflineWorkoutHandoff,
        digest: String,
        now: Date
    ) throws -> OfflineWorkoutCustodyAcknowledgement {
        guard
            existing.custody.ownerDeviceId == localDeviceId,
            existing.custody.writerGeneration == handoff.toGeneration,
            existing.custody.handoffId == handoff.handoffId
        else {
            throw OfflineWorkoutStoreError.handoffConflict
        }
        let existingHandoff = existing.handoffs.first { $0.handoffId == handoff.handoffId }
        if let storedDigest = existingHandoff?.snapshotDigest, storedDigest != digest {
            throw OfflineWorkoutStoreError.handoffConflict
        }
        return OfflineWorkoutCustodyAcknowledgement(
            acknowledgementId: "ack-\(handoff.handoffId)",
            handoffId: handoff.handoffId,
            scope: handoff.scope,
            workoutId: handoff.workoutId,
            attemptId: handoff.attemptId,
            ownerDeviceId: localDeviceId,
            writerGeneration: handoff.toGeneration,
            highWaterSequence: handoff.highWaterSequence,
            acceptedAt: existingHandoff?.updatedAt ?? now,
            snapshotDigest: digest
        )
    }

    private func ensureNoCompetingAttempt(
        for handoff: OfflineWorkoutHandoff,
        in state: OfflineWorkoutScopeState
    ) throws {
        let competing = state.attempts.values.contains { snapshot in
            snapshot.attempt.workoutId == handoff.workoutId
                && snapshot.attempt.attemptId != handoff.attemptId
                && snapshot.attempt.status != .superseded
        }
        guard !competing else {
            throw OfflineWorkoutStoreError.handoffConflict
        }
    }

    func ensureDeliveries(for snapshot: inout OfflineWorkoutAttemptSnapshot) {
        for operation in snapshot.operations where snapshot.deliveries[operation.operationId] == nil {
            snapshot.deliveries[operation.operationId] = OfflineWorkoutDeliveryRecord(
                operationId: operation.operationId
            )
        }
    }

    private func recordCustodyConflict(
        code: OfflineWorkoutConflictCode,
        message: String,
        snapshot: inout OfflineWorkoutAttemptSnapshot,
        state: inout OfflineWorkoutScopeState
    ) throws -> OfflineWorkoutConflict {
        let conflict = OfflineWorkoutConflict(
            code: code,
            message: message,
            workoutId: snapshot.attempt.workoutId,
            attemptId: snapshot.attempt.attemptId,
            serverRevision: snapshot.attempt.serverRevision,
            localRevision: acceptedSequence(in: snapshot),
            detectedAt: nowProvider(),
            evidenceOperationIds: []
        )
        if !snapshot.conflicts.contains(where: { $0.conflictId == conflict.conflictId }) {
            snapshot.conflicts.append(conflict)
        }
        state.attempts[snapshot.attempt.attemptId] = snapshot
        let scope = state.scope
        try commitState(state, scope: scope)
        return conflict
    }
}

private struct OfflineWorkoutHandoffAcceptance {
    let transfer: OfflineWorkoutHandoffTransfer
    let handoff: OfflineWorkoutHandoff
    let digest: String
    let scope: OfflineWorkoutScope
    let package: OfflineWorkoutPackage
    let now: Date
}
