import Foundation
import BradOSCore

private enum PhoneOfflineReplayOutcome {
    case complete
    case stopped
    case transientFailure
}

extension PhoneOfflineWorkoutCoordinator {
    func replayPending(workoutId: String? = nil) async {
        guard !isReplayInFlight else { return }
        guard let scope = await store.currentScope(), activeScope == nil || activeScope == scope else { return }
        activeScope = scope
        isReplayInFlight = true
        isSyncing = true
        defer {
            isReplayInFlight = false
            isSyncing = false
        }

        await refreshFromStore()
        let snapshots = replaySnapshots(workoutId: workoutId)
        var hadTransientFailure = false
        for snapshot in snapshots {
            let outcome = await replayAttempt(attemptId: snapshot.attempt.attemptId)
            if outcome == .transientFailure {
                hadTransientFailure = true
            }
        }
        await refreshFromStore()
        await processPendingHealthEffects()
        if hadTransientFailure {
            scheduleReplayIfNeeded()
        } else {
            lastErrorMessage = nil
        }
    }

    func scheduleReplayIfNeeded() {
        guard automaticallyRetries, replayRetryTask == nil else { return }
        let snapshots = Array(attemptsByWorkoutId.values.joined())
        let retryableSnapshots = snapshots.filter { snapshot in
            snapshot.unresolvedConflicts.isEmpty
                && snapshot.pendingServerOperationIds.contains { operationId in
                    guard let delivery = snapshot.deliveries[operationId] else { return true }
                    return !delivery.requiresManualRetry
                        && delivery.state != .rejected
                        && delivery.state != .conflict
                }
        }
        let retryDates = retryableSnapshots.flatMap { snapshot in
            snapshot.deliveries.values.compactMap(\.nextRetryAt)
        }
        let hasHealthRetry = pendingHealthEffectRetryExists()
        guard !retryableSnapshots.isEmpty || hasHealthRetry else { return }
        let delay: TimeInterval
        if let earliest = retryDates.min() {
            delay = max(0.25, earliest.timeIntervalSince(nowProvider()))
        } else {
            delay = hasHealthRetry ? 5 : 0.25
        }
        replayRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.replayRetryTask = nil
            await self.replayPending()
            await self.processPendingHealthEffects()
        }
    }

    func processPendingHealthEffects() async {
        guard let scope = activeScope else { return }
        guard let effects = try? healthEffectStore.allEffects() else { return }
        for var effect in effects
        where effect.scopeId == scope.identifier && effect.state == .pending && effect.endedAt != nil {
            let outcome = await recordHealthEffect(effect)
            effect.state = outcome.state
            effect.errorCategory = outcome.errorCategory
            effect.updatedAt = nowProvider()
            try? healthEffectStore.save(effect)
        }
        healthEffectsByAttemptId = loadHealthEffects(scopeId: scope.identifier)
    }

    func rawServerPackage(
        for snapshot: OfflineWorkoutAttemptSnapshot
    ) -> ServerOfflineWorkoutPackage? {
        serverPackagesByPackageId[snapshot.attempt.packageId]
    }

    private func replaySnapshots(workoutId: String?) -> [OfflineWorkoutAttemptSnapshot] {
        if let workoutId {
            return attemptsByWorkoutId[workoutId] ?? []
        }
        return Array(attemptsByWorkoutId.values.joined())
    }

    private func replayAttempt(attemptId: String) async -> PhoneOfflineReplayOutcome {
        for _ in 0..<100 {
            if Task.isCancelled { return .stopped }
            do {
                guard let batch = try await store.beginReplay(attemptId: attemptId) else {
                    return .complete
                }
                let snapshot = try await store.attemptSnapshot(attemptId: attemptId)
                let response: OfflineWorkoutOperationsResponse
                do {
                    response = try await apiClient.submitOfflineOperations(
                        workoutId: batch.workoutId,
                        operations: batch.operations,
                        scope: batch.scope,
                        preparedPackage: rawServerPackage(for: snapshot),
                        expectedRevision: snapshot.attempt.serverRevision ?? 0
                    )
                    try await store.endReplay(leaseId: batch.leaseId)
                } catch {
                    try? await store.endReplay(leaseId: batch.leaseId)
                    await recordTransportFailure(error, batch: batch)
                    return .transientFailure
                }
                let shouldContinue = try await applyOperationResponse(response, batch: batch)
                if !shouldContinue { return .stopped }
            } catch {
                recordError(error)
                return .stopped
            }
        }
        return .stopped
    }

    private func applyOperationResponse(
        _ response: OfflineWorkoutOperationsResponse,
        batch: OfflineWorkoutReplayBatch
    ) async throws -> Bool {
        guard !response.results.isEmpty else { return false }
        var shouldContinue = true
        var receipts: [OfflineWorkoutReceipt] = []
        for result in response.results {
            if let receipt = result.receipt {
                _ = try await store.applyServerReceipt(receipt)
                receipts.append(receipt)
            }
            switch result.status {
            case .accepted, .replayed:
                continue
            case .conflict, .rejected:
                shouldContinue = false
            case .pendingDependency:
                await recordPendingDependency(result, batch: batch)
                shouldContinue = false
            }
        }
        sendReceiptsToWatch(receipts)
        return shouldContinue
    }

    private func recordPendingDependency(
        _ result: OfflineWorkoutOperationResult,
        batch: OfflineWorkoutReplayBatch
    ) async {
        _ = try? await store.recordTransportFailure(
            operationId: result.operationId,
            attemptId: batch.attemptId,
            failure: .unknown,
            retryAfter: nowProvider().addingTimeInterval(2)
        )
        lastErrorMessage = result.errorMessage ?? "Waiting for an earlier workout operation."
    }

    private func recordTransportFailure(
        _ error: Error,
        batch: OfflineWorkoutReplayBatch
    ) async {
        let failure = mapTransportFailure(error)
        for operation in batch.operations {
            _ = try? await store.recordTransportFailure(
                operationId: operation.operationId,
                attemptId: batch.attemptId,
                failure: failure
            )
        }
        recordError(error)
    }

    private func mapTransportFailure(_ error: Error) -> OfflineWorkoutTransportFailure {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut: return .timeout
            case .notConnectedToInternet, .networkConnectionLost: return .network
            case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed: return .serverUnavailable
            default: return .network
            }
        }
        if let apiError = error as? APIError {
            return mapAPIFailure(apiError)
        }
        if let protocolError = error as? OfflineWorkoutAPIError {
            switch protocolError {
            case .missingReceipt:
                return .unknown
            default:
                return .permanentValidation
            }
        }
        if let storeError = error as? OfflineWorkoutStoreError {
            switch storeError {
            case .storageFailure: return .storage
            case .scopeMismatch: return .permanentValidation
            default: return .unknown
            }
        }
        return .unknown
    }

    private func mapAPIFailure(_ apiError: APIError) -> OfflineWorkoutTransportFailure {
        if let status = apiError.statusCode {
            if status == 401 || status == 403 { return .authExpired }
            if status == 429 { return .rateLimited }
            if (500...599).contains(status) { return .serverUnavailable }
        }
        switch apiError.code {
        case .networkError: return .network
        case .conflict: return .conflict
        case .validationError: return .permanentValidation
        case .forbidden: return .authExpired
        default: return .unknown
        }
    }

    private func recordHealthEffect(
        _ effect: PhoneWorkoutHealthEffect
    ) async -> (state: PhoneWorkoutHealthEffect.State, errorCategory: String?) {
        guard let endedAt = effect.endedAt else {
            return (effect.state, effect.errorCategory)
        }
        if watchController?.isWorkoutActive == true {
            return (.delegatedToWatch, nil)
        }
        do {
            try await healthRecorder.recordWorkout(
                workoutId: effect.workoutId,
                startedAt: effect.startedAt,
                endedAt: endedAt
            )
            return (.completed, nil)
        } catch let error as PhoneWorkoutHealthRecorderError {
            switch error {
            case .saveFailed, .authorizationRequestFailed:
                return (.pending, errorCategory(for: error))
            default:
                return (.failed, errorCategory(for: error))
            }
        } catch {
            return (.pending, "unknown")
        }
    }

    private func errorCategory(for error: PhoneWorkoutHealthRecorderError) -> String {
        switch error {
        case .unavailable: return "unavailable"
        case .authorizationDenied: return "authorizationDenied"
        case .authorizationRequestFailed: return "authorizationRequestFailed"
        case .invalidInterval: return "invalidInterval"
        case .saveFailed: return "saveFailed"
        }
    }

    private func pendingHealthEffectRetryExists() -> Bool {
        guard let scope = activeScope,
              let effects = try? healthEffectStore.allEffects() else {
            return false
        }
        return effects.contains {
            $0.scopeId == scope.identifier && $0.state == .pending && $0.endedAt != nil
        }
    }
}
