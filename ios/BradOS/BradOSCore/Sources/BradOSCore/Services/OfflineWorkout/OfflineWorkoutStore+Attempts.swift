import Foundation

extension OfflineWorkoutStore {
    @discardableResult
    public func startAttempt(
        workoutId: String,
        allowStalePackage: Bool = false,
        confirmedVacationRevision: Int? = nil
    ) async throws -> OfflineWorkoutAttemptStartResult {
        let (scope, initial) = try activeState()
        var state = initial
        try validateStartRequest(workoutId: workoutId, state: state)
        guard let cached = state.cachedPackage(forWorkoutId: workoutId) else {
            throw OfflineWorkoutStoreError.packageUnavailable
        }
        try validate(cached.package, for: scope)
        let now = nowProvider()
        let freshness = cached.freshness(at: now)
        guard freshness == .fresh || allowStalePackage else {
            throw OfflineWorkoutStoreError.stalePackageConfirmationRequired
        }
        let snapshot = try makeStartedSnapshot(
            scope: scope,
            workoutId: workoutId,
            cached: cached,
            confirmedVacationRevision: confirmedVacationRevision,
            now: now
        )
        state.attempts[snapshot.attempt.attemptId] = snapshot
        try commitState(state, scope: scope)
        return OfflineWorkoutAttemptStartResult(snapshot: snapshot, packageFreshness: freshness)
    }

    private func makeStartedSnapshot(
        scope: OfflineWorkoutScope,
        workoutId: String,
        cached: OfflineWorkoutCachedPackage,
        confirmedVacationRevision: Int?,
        now: Date
    ) throws -> OfflineWorkoutAttemptSnapshot {
        let initial = try makeInitialAttempt(
            scope: scope,
            workoutId: workoutId,
            cached: cached,
            confirmedVacationRevision: confirmedVacationRevision,
            now: now
        )
        let projection = try OfflineWorkoutProjectionBuilder.build(
            package: cached.package,
            attempt: initial.attempt,
            operations: [initial.operation],
            receipts: []
        )
        return OfflineWorkoutAttemptSnapshot(
            attempt: initial.attempt,
            custody: initial.custody,
            operations: [initial.operation],
            receipts: [],
            deliveries: [
                initial.operation.operationId: OfflineWorkoutDeliveryRecord(
                    operationId: initial.operation.operationId
                )
            ],
            conflicts: [],
            projection: projection,
            localSummary: nil,
            handoffs: []
        )
    }

    private func makeInitialAttempt(
        scope: OfflineWorkoutScope,
        workoutId: String,
        cached: OfflineWorkoutCachedPackage,
        confirmedVacationRevision: Int?,
        now: Date
    ) throws -> OfflineWorkoutInitialAttempt {
        let attemptId = UUID().uuidString.lowercased()
        let operationId = UUID().uuidString.lowercased()
        let attempt = OfflineWorkoutAttempt(
            attemptId: attemptId,
            workoutId: workoutId,
            packageId: cached.package.packageId,
            packageHash: cached.contentDigest,
            planRevision: cached.package.planRevision,
            scope: scope,
            startedByDeviceId: localDeviceId,
            startedAt: now,
            status: .active,
            writerGeneration: 1,
            lastAcceptedSequence: 1,
            createdAt: now,
            updatedAt: now
        )
        let custody = OfflineWorkoutCustody(
            scope: scope,
            workoutId: workoutId,
            attemptId: attemptId,
            ownerDeviceId: localDeviceId,
            writerGeneration: 1,
            state: .active,
            lastAcceptedSequence: 1,
            updatedAt: now
        )
        let startOperation = OfflineWorkoutOperation(
            operationId: operationId,
            workoutId: workoutId,
            attemptId: attemptId,
            writerDeviceId: localDeviceId,
            writerGeneration: 1,
            localSequence: 1,
            kind: .start,
            payload: OfflineWorkoutOperationPayload(confirmedVacationRevision: confirmedVacationRevision, startedAt: now),
            clientTimestamp: now
        )
        try startOperation.validate()
        return OfflineWorkoutInitialAttempt(
            attempt: attempt,
            custody: custody,
            operation: startOperation
        )
    }

    private func validateStartRequest(
        workoutId: String,
        state: OfflineWorkoutScopeState
    ) throws {
        guard !localDeviceId.isEmpty else {
            throw OfflineWorkoutStoreError.invalidState("deviceId")
        }
        if let existing = state.attempts.values.first(where: {
            $0.attempt.workoutId == workoutId && $0.attempt.status != .superseded
        }) {
            throw OfflineWorkoutStoreError.activeAttemptExists(existing.attempt.attemptId)
        }
    }

    public func attemptSnapshot(attemptId: String) async throws -> OfflineWorkoutAttemptSnapshot {
        let (_, state) = try activeState()
        guard let snapshot = state.attempts[attemptId] else {
            throw OfflineWorkoutStoreError.attemptNotFound(attemptId)
        }
        return snapshot
    }

    public func attempts(forWorkoutId workoutId: String? = nil) async throws -> [OfflineWorkoutAttemptSnapshot] {
        let (_, state) = try activeState()
        return state.attempts.values
            .filter { workoutId == nil || $0.attempt.workoutId == workoutId }
            .sorted { lhs, rhs in
                if lhs.attempt.startedAt != rhs.attempt.startedAt {
                    return lhs.attempt.startedAt < rhs.attempt.startedAt
                }
                return lhs.attempt.attemptId < rhs.attempt.attemptId
            }
    }

    public func activeAttempt(forWorkoutId workoutId: String) async throws -> OfflineWorkoutAttemptSnapshot? {
        let (_, state) = try activeState()
        return state.attempts.values
            .filter { $0.attempt.workoutId == workoutId && $0.attempt.status == .active }
            .sorted { $0.attempt.startedAt > $1.attempt.startedAt }
            .first
    }

    public func operations(attemptId: String) async throws -> [OfflineWorkoutOperation] {
        try await attemptSnapshot(attemptId: attemptId).operations
    }

    public func historyOverlay(includeSynced: Bool = false) async throws -> [OfflineWorkoutHistoryOverlayEntry] {
        let (_, state) = try activeState()
        return state.attempts.values
            .filter { snapshot in
                snapshot.attempt.status != .superseded
                    && (includeSynced || !snapshot.isFullySynced)
            }
            .sorted { $0.attempt.startedAt > $1.attempt.startedAt }
            .map { snapshot in
                OfflineWorkoutHistoryOverlayEntry(
                    workoutId: snapshot.attempt.workoutId,
                    attemptId: snapshot.attempt.attemptId,
                    status: snapshot.attempt.status,
                    isConfirmedSynced: snapshot.isFullySynced,
                    startedAt: snapshot.attempt.startedAt,
                    endedAt: snapshot.attempt.endedAt,
                    localSummary: snapshot.localSummary,
                    serverRevision: snapshot.attempt.serverRevision,
                    hasUnresolvedConflict: !snapshot.unresolvedConflicts.isEmpty
                )
            }
    }

    @discardableResult
    public func recordLocalOperation(
        attemptId: String,
        draft: OfflineWorkoutOperationDraft
    ) async throws -> OfflineWorkoutOperationAcceptance {
        let (scope, initial) = try activeState()
        var state = initial
        guard let snapshot = state.attempts[attemptId] else {
            throw OfflineWorkoutStoreError.attemptNotFound(attemptId)
        }
        if let existing = snapshot.operations.first(where: { $0.operationId == draft.operationId }) {
            guard matches(existing, draft: draft) else {
                throw OfflineWorkoutStoreError.operationConflict(draft.operationId)
            }
            return OfflineWorkoutOperationAcceptance(
                operation: existing,
                wasDuplicate: true,
                snapshot: snapshot
            )
        }
        try requireLocalWriter(for: snapshot)
        guard snapshot.attempt.status == .active else {
            throw OfflineWorkoutStoreError.attemptCompleted
        }
        guard draft.kind != .start else {
            throw OfflineWorkoutStoreError.invalidOperation("start")
        }
        let now = nowProvider()
        let nextSequence = acceptedSequence(in: snapshot) + 1
        let operation = OfflineWorkoutOperation(
            operationId: draft.operationId,
            workoutId: snapshot.attempt.workoutId,
            attemptId: attemptId,
            writerDeviceId: snapshot.custody.ownerDeviceId,
            writerGeneration: snapshot.custody.writerGeneration,
            localSequence: nextSequence,
            causalParentId: draft.causalParentId,
            expectedRevision: draft.expectedRevision,
            kind: draft.kind,
            payload: draft.payload,
            clientTimestamp: draft.clientTimestamp ?? now,
            prerequisites: draft.prerequisites,
            originDeviceId: draft.originDeviceId
        )
        try validate(operation)
        try validateCausalContext(for: operation, snapshot: snapshot)
        let package = try requirePackage(packageId: snapshot.attempt.packageId, in: state)
        var updated = snapshot
        try appendAcceptedOperation(operation, to: &updated, package: package, now: now)
        state.attempts[attemptId] = updated
        try commitState(state, scope: scope)
        return OfflineWorkoutOperationAcceptance(
            operation: operation,
            wasDuplicate: false,
            snapshot: updated
        )
    }

    @discardableResult
    public func recordLocalOperation(
        _ operation: OfflineWorkoutOperation
    ) async throws -> OfflineWorkoutOperationAcceptance {
        try validate(operation)
        let (scope, initial) = try activeState()
        var state = initial
        guard let snapshot = state.attempts[operation.attemptId] else {
            throw OfflineWorkoutStoreError.attemptNotFound(operation.attemptId)
        }
        if let existing = snapshot.operations.first(where: { $0.operationId == operation.operationId }) {
            let existingFingerprint = try existing.computeFingerprint()
            let incomingFingerprint = try operation.computeFingerprint()
            guard existingFingerprint == incomingFingerprint else {
                throw OfflineWorkoutStoreError.operationConflict(operation.operationId)
            }
            return OfflineWorkoutOperationAcceptance(
                operation: existing,
                wasDuplicate: true,
                snapshot: snapshot
            )
        }
        try requireLocalWriter(for: snapshot, operation: operation)
        guard snapshot.attempt.status == .active else {
            throw OfflineWorkoutStoreError.attemptCompleted
        }
        guard operation.kind != .start else {
            throw OfflineWorkoutStoreError.invalidOperation("start")
        }
        let nextSequence = acceptedSequence(in: snapshot) + 1
        guard operation.localSequence == nextSequence else {
            throw OfflineWorkoutStoreError.nonMonotonicSequence(operation.localSequence)
        }
        try validateCausalContext(for: operation, snapshot: snapshot)
        let now = nowProvider()
        let package = try requirePackage(packageId: snapshot.attempt.packageId, in: state)
        var updated = snapshot
        try appendAcceptedOperation(operation, to: &updated, package: package, now: now)
        state.attempts[operation.attemptId] = updated
        try commitState(state, scope: scope)
        return OfflineWorkoutOperationAcceptance(
            operation: operation,
            wasDuplicate: false,
            snapshot: updated
        )
    }

    @discardableResult
    public func setCurrentExercise(
        attemptId: String,
        exerciseId: String
    ) async throws -> OfflineWorkoutAttemptSnapshot {
        let (scope, initial) = try activeState()
        var state = initial
        guard var snapshot = state.attempts[attemptId] else {
            throw OfflineWorkoutStoreError.attemptNotFound(attemptId)
        }
        guard snapshot.attempt.status == .active else {
            throw OfflineWorkoutStoreError.attemptCompleted
        }
        guard snapshot.projection.exercise(withId: exerciseId) != nil else {
            throw OfflineWorkoutStoreError.unknownExercise(exerciseId)
        }
        snapshot.attempt.currentExerciseId = exerciseId
        snapshot.attempt.updatedAt = nowProvider()
        let package = try requirePackage(packageId: snapshot.attempt.packageId, in: state)
        snapshot.projection = try buildProjection(snapshot: snapshot, package: package)
        state.attempts[attemptId] = snapshot
        try commitState(state, scope: scope)
        return snapshot
    }

    @discardableResult
    public func dismissRest(
        attemptId: String,
        sourceOperationId: String
    ) async throws -> OfflineWorkoutAttemptSnapshot {
        let (scope, initial) = try activeState()
        var state = initial
        guard var snapshot = state.attempts[attemptId] else {
            throw OfflineWorkoutStoreError.attemptNotFound(attemptId)
        }
        // Check inside the store so a newly logged set cannot race an earlier dismissal.
        guard let restState = snapshot.projection.restState,
              restState.sourceOperationId == sourceOperationId else {
            return snapshot
        }
        snapshot.attempt.restDismissedOperationId = restState.sourceOperationId
        snapshot.attempt.updatedAt = nowProvider()
        let package = try requirePackage(packageId: snapshot.attempt.packageId, in: state)
        snapshot.projection = try buildProjection(snapshot: snapshot, package: package)
        state.attempts[attemptId] = snapshot
        try commitState(state, scope: scope)
        return snapshot
    }

    // MARK: - Shared operation helpers

    func appendAcceptedOperation(
        _ operation: OfflineWorkoutOperation,
        to snapshot: inout OfflineWorkoutAttemptSnapshot,
        package: OfflineWorkoutPackage,
        now: Date
    ) throws {
        if operation.kind == .removeSet,
           let setId = operation.payload.setId,
           let set = snapshot.projection.set(withId: setId),
           set.status != .pending {
            throw OfflineWorkoutStoreError.cannotRemovePerformedSet(setId)
        }
        snapshot.operations.append(operation)
        snapshot.deliveries[operation.operationId] = OfflineWorkoutDeliveryRecord(
            operationId: operation.operationId
        )
        snapshot.attempt.lastAcceptedSequence = max(
            snapshot.attempt.lastAcceptedSequence,
            operation.localSequence
        )
        snapshot.attempt.updatedAt = now
        let custody = snapshot.custody
        snapshot.custody = OfflineWorkoutCustody(
            schemaVersion: custody.schemaVersion,
            scope: custody.scope,
            workoutId: custody.workoutId,
            attemptId: custody.attemptId,
            ownerDeviceId: custody.ownerDeviceId,
            writerGeneration: custody.writerGeneration,
            state: custody.state,
            lastAcceptedSequence: max(custody.lastAcceptedSequence, operation.localSequence),
            handoffId: custody.handoffId,
            updatedAt: now
        )
        if operation.kind == .complete {
            let endedAt = operation.payload.completedAt ?? operation.clientTimestamp
            snapshot.attempt.endedAt = endedAt
            snapshot.attempt.localDurationSeconds = max(0, endedAt.timeIntervalSince(snapshot.attempt.startedAt))
            snapshot.attempt.status = .completedLocally
        }
        let projection = try buildProjection(snapshot: snapshot, package: package)
        snapshot.projection = projection
        if operation.kind == .complete {
            snapshot.localSummary = OfflineWorkoutProjectionBuilder.makeLocalSummary(
                projection: projection,
                confirmedRemainingSets: operation.payload.confirmedRemainingSets
            )
        }
    }

    func acceptedSequence(in snapshot: OfflineWorkoutAttemptSnapshot) -> Int {
        max(
            snapshot.attempt.lastAcceptedSequence,
            snapshot.operations.map(\.localSequence).max() ?? 0
        )
    }

    func normalizeAcceptedSequence(for snapshot: inout OfflineWorkoutAttemptSnapshot) {
        let sequence = acceptedSequence(in: snapshot)
        guard sequence > 0 else { return }
        snapshot.attempt.lastAcceptedSequence = max(
            snapshot.attempt.lastAcceptedSequence,
            sequence
        )
        snapshot.custody = snapshot.custody.updatingLastAcceptedSequence(sequence)
    }

    func buildProjection(
        snapshot: OfflineWorkoutAttemptSnapshot,
        package: OfflineWorkoutPackage
    ) throws -> OfflineWorkoutAttemptProjection {
        do {
            return try OfflineWorkoutProjectionBuilder.build(
                package: package,
                attempt: snapshot.attempt,
                operations: snapshot.operations,
                receipts: snapshot.receipts
            )
        } catch let error as OfflineWorkoutProjectionError {
            throw mapProjectionError(error)
        }
    }

    func validate(_ operation: OfflineWorkoutOperation) throws {
        do {
            try operation.validate()
        } catch let error as OfflineWorkoutOperationValidationError {
            throw OfflineWorkoutStoreError.invalidOperation(error.localizedDescription)
        }
    }

    private func validateCausalContext(
        for operation: OfflineWorkoutOperation,
        snapshot: OfflineWorkoutAttemptSnapshot
    ) throws {
        guard operation.workoutId == snapshot.attempt.workoutId else {
            throw OfflineWorkoutStoreError.invalidOperation("workoutId")
        }
        if let expectedRevision = operation.expectedRevision {
            let currentRevision = snapshot.attempt.serverRevision ?? 0
            guard expectedRevision == currentRevision else {
                throw OfflineWorkoutStoreError.expectedRevisionMismatch(
                    expected: expectedRevision,
                    actual: currentRevision
                )
            }
        }
        let acceptedIds = Set(snapshot.operations.map(\.operationId))
        for prerequisite in operation.prerequisites where !acceptedIds.contains(prerequisite) {
            throw OfflineWorkoutStoreError.missingPrerequisite(prerequisite)
        }
        if let parent = operation.causalParentId, !acceptedIds.contains(parent) {
            throw OfflineWorkoutStoreError.missingPrerequisite(parent)
        }
    }

    private func requireLocalWriter(for snapshot: OfflineWorkoutAttemptSnapshot) throws {
        guard
            !localDeviceId.isEmpty,
            snapshot.custody.state == .active,
            snapshot.custody.ownerDeviceId == localDeviceId
        else {
            throw OfflineWorkoutStoreError.notWriter
        }
    }

    private func requireLocalWriter(
        for snapshot: OfflineWorkoutAttemptSnapshot,
        operation: OfflineWorkoutOperation
    ) throws {
        try requireLocalWriter(for: snapshot)
        guard
            operation.writerDeviceId == localDeviceId,
            operation.writerGeneration == snapshot.custody.writerGeneration
        else {
            throw OfflineWorkoutStoreError.notWriter
        }
    }

    private func matches(
        _ operation: OfflineWorkoutOperation,
        draft: OfflineWorkoutOperationDraft
    ) -> Bool {
        guard
            operation.kind == draft.kind,
            operation.payload == draft.payload,
            operation.causalParentId == draft.causalParentId,
            operation.expectedRevision == draft.expectedRevision,
            operation.prerequisites == draft.prerequisites
        else {
            return false
        }
        if let timestamp = draft.clientTimestamp, operation.clientTimestamp != timestamp {
            return false
        }
        return true
    }

    private func mapProjectionError(_ error: OfflineWorkoutProjectionError) -> OfflineWorkoutStoreError {
        switch error {
        case .duplicateOperation(let id): return .operationConflict(id)
        case .nonMonotonicSequence(let sequence): return .nonMonotonicSequence(sequence)
        case .invalidOperationSequence: return .invalidOperation("sequence")
        case .duplicateStart: return .invalidOperation("start")
        case .attemptAlreadyCompleted: return .attemptCompleted
        case .unknownExercise(let id): return .unknownExercise(id)
        case .unknownSet(let id): return .unknownSet(id)
        case .invalidSetState(let id): return .invalidSetState(id)
        case .duplicateSet(let id): return .duplicateSet(id)
        case .invalidExerciseOrder: return .invalidOperation("exerciseOrder")
        case .remainingSetsUnconfirmed: return .remainingSetsUnconfirmed
        case .invalidOperation(let detail): return .invalidOperation(detail)
        }
    }
}

private struct OfflineWorkoutInitialAttempt {
    let attempt: OfflineWorkoutAttempt
    let custody: OfflineWorkoutCustody
    let operation: OfflineWorkoutOperation
}
