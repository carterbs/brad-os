import Foundation

extension WatchOfflineWorkoutController {
    func syncPendingOperations() async {
        guard let transport,
              let scope = await store.currentScope() else { return }
        guard let attempts = try? await store.attempts() else { return }
        for attempt in attempts {
            if attempt.custody.state == .frozen {
                _ = await retryPendingHandoff(attemptId: attempt.attempt.attemptId)
                continue
            }
            if isLocalOwner(attempt) {
                await sendLocalOwnerOperations(attempt, scope: scope, transport: transport)
            } else {
                await sendMirrorOutbox(attempt, scope: scope, transport: transport)
            }
        }
        await refresh()
    }

    func retrySync() async {
        do {
            for attempt in state.attempts {
                for operation in attempt.operations {
                    guard let delivery = attempt.deliveries[operation.operationId],
                          delivery.requiresManualRetry,
                          let failure = delivery.lastFailure,
                          failure.isTransient || failure == .authExpired else { continue }
                    _ = try await store.resetRetry(
                        operationId: operation.operationId,
                        attemptId: attempt.attempt.attemptId
                    )
                }
            }
        } catch {
            state.errorMessage = Self.safeMessage(for: error)
        }
        state.errorMessage = nil
        await syncPendingOperations()
        await refresh()
    }

    func handleOperationsData(_ data: Data) async -> [String: Any] {
        guard let batch = WatchOfflineWireDecoder.operations(from: data) else {
            state.errorMessage = "Invalid offline workout transfer"
            return ["received": false, "error": "invalidOperationTransfer"]
        }
        guard let scope = await resolveIncomingScope(batch.scope) else {
            state.errorMessage = "Offline workout belongs to another environment"
            return ["received": false, "error": "scopeMismatch"]
        }
        recordPeerDeviceIfNeeded(
            batch.senderDeviceId ?? batch.operations.first?.originDeviceId,
            scope: scope
        )
        do {
            if let package = batch.package {
                guard package.sourceScope == scope else {
                    throw OfflineWorkoutStoreError.scopeMismatch
                }
                _ = try await store.storePackage(package, verifiedAt: now())
            }
            if let snapshot = batch.snapshot {
                guard snapshot.attempt.scope == scope, snapshot.custody.scope == scope else {
                    throw OfflineWorkoutStoreError.scopeMismatch
                }
                let result = try await store.mergePeerAttempt(snapshot)
                if case .conflict(let conflict) = result {
                    state.errorMessage = conflict.message
                    return ["received": false]
                }
                if let updated = try? await store.attemptSnapshot(attemptId: snapshot.attempt.attemptId),
                   updated.attempt.status.isCompleted {
                    await finishHealthEffectIfNeeded(for: updated)
                }
                return ["received": true]
            }
            guard !batch.operations.isEmpty else {
                return ["received": batch.requestsPackageSync]
            }
            return try await applyIncomingOperations(
                batch.operations,
                attemptId: batch.attemptId,
                senderDeviceId: batch.senderDeviceId,
                scope: scope
            )
        } catch {
            state.errorMessage = Self.safeMessage(for: error)
            return ["received": false, "error": Self.safeMessage(for: error)]
        }
    }

    func handleCustodyData(_ data: Data) async -> Bool {
        guard let payload = WatchOfflineWireDecoder.custody(from: data) else {
            state.errorMessage = "Invalid custody receipt"
            return false
        }
        if let payloadScope = payload.scope {
            guard let scope = await resolveIncomingScope(payloadScope) else {
                state.errorMessage = "Custody receipt belongs to another environment"
                return false
            }
            recordPeerDeviceIfNeeded(payload.senderDeviceId, scope: scope)
        }
        if let acknowledgement = payload.handoffAcknowledgement {
            return await acknowledgeHandoff(acknowledgement)
        }
        if let custody = payload.custody {
            return await applyPeerCustody(custody)
        }
        if let acknowledgement = payload.peerAcknowledgement {
            return await applyPeerAcknowledgement(acknowledgement)
        }
        if let snapshot = payload.snapshot {
            return await mergePeerSnapshot(snapshot)
        }
        if let conflict = payload.conflict {
            state.errorMessage = "Needs review · \(conflict.message)"
            return true
        }
        if !payload.rejectedOperationIds.isEmpty {
            state.errorMessage = payload.errorMessage ?? "iPhone rejected pending changes"
            return true
        }
        return false
    }

    func handleReceiptsData(_ data: Data) async -> Bool {
        guard let payload = WatchOfflineWireDecoder.receipts(from: data), !payload.receipts.isEmpty else {
            state.errorMessage = "Invalid sync receipt"
            return false
        }
        let activeScope = await store.currentScope()
        guard let activeScope else {
            state.errorMessage = "No offline workout scope is active"
            return false
        }
        if let scope = payload.scope, scope != activeScope {
            state.errorMessage = "Receipt belongs to another environment"
            return false
        }
        var appliedCount = 0
        var acceptedOperationIds = Set<String>()
        var lastError: String?
        for receipt in payload.receipts {
            do {
                _ = try await store.applyServerReceipt(receipt)
                appliedCount += 1
                if receipt.status == .accepted {
                    acceptedOperationIds.insert(receipt.operationId)
                }
            } catch {
                lastError = Self.safeMessage(for: error)
            }
        }
        if !acceptedOperationIds.isEmpty {
            try? localMetadata.removeMirrorOperations(
                operationIds: acceptedOperationIds,
                scopeId: activeScope.identifier
            )
        }
        if appliedCount > 0 {
            state.errorMessage = nil
        }
        if let lastError, appliedCount < payload.receipts.count {
            state.errorMessage = lastError
            return false
        }
        return appliedCount == payload.receipts.count
    }
}

extension WatchOfflineWorkoutController {
    func isLocalOwner(_ snapshot: OfflineWorkoutAttemptSnapshot) -> Bool {
        snapshot.custody.ownerDeviceId == localDeviceId
            && snapshot.custody.state == .active
            && snapshot.custody.writerGeneration == snapshot.attempt.writerGeneration
    }

    func sendLocalOwnerOperations(
        _ snapshot: OfflineWorkoutAttemptSnapshot,
        scope: OfflineWorkoutScope,
        transport: any WatchOfflineTransport
    ) async {
        let pending = pendingForwardableOperations(in: snapshot)
        guard !pending.isEmpty else { return }
        let package = try? await store.cachedPackages()
            .first { $0.package.packageId == snapshot.attempt.packageId }?
            .package
        let envelope = WatchOfflineOperationsEnvelope(
            scope: scope,
            senderDeviceId: localDeviceId,
            workoutId: snapshot.attempt.workoutId,
            attemptId: snapshot.attempt.attemptId,
            package: package,
            snapshot: snapshot,
            operations: pending
        )
        guard let data = WatchOfflineWireDecoder.encode(envelope) else { return }
        let reply = await transport.sendDurable([WCMessageKey.offlineOperations: data])
        _ = await processReply(reply)
    }

    func pendingForwardableOperations(
        in snapshot: OfflineWorkoutAttemptSnapshot
    ) -> [OfflineWorkoutOperation] {
        snapshot.operations.filter { operation in
            let delivery = snapshot.deliveries[operation.operationId]
            if delivery?.isServerConfirmed == true { return false }
            if let receipt = snapshot.receipt(for: operation.operationId),
               receipt.status == .accepted {
                return false
            }
            if delivery?.state == .rejected || delivery?.state == .conflict {
                return false
            }
            if delivery?.requiresManualRetry == true {
                return false
            }
            return true
        }
    }

    func sendMirrorOutbox(
        _ snapshot: OfflineWorkoutAttemptSnapshot,
        scope: OfflineWorkoutScope,
        transport: any WatchOfflineTransport
    ) async {
        guard let entries = try? localMetadata.mirrorOutbox(
            scopeId: scope.identifier,
            attemptId: snapshot.attempt.attemptId
        ), !entries.isEmpty else { return }
        let operations = entries.compactMap { entry -> OfflineWorkoutOperation? in
            let operation = entry.operation
            if snapshot.deliveries[operation.operationId]?.isServerConfirmed == true { return nil }
            if let receipt = snapshot.receipt(for: operation.operationId),
               receipt.status == .accepted || receipt.status == .conflict || receipt.status == .rejected {
                return nil
            }
            return operation
        }
        guard !operations.isEmpty else { return }
        let envelope = WatchOfflineOperationsEnvelope(
            scope: scope,
            senderDeviceId: localDeviceId,
            workoutId: snapshot.attempt.workoutId,
            attemptId: snapshot.attempt.attemptId,
            operations: operations
        )
        guard let data = WatchOfflineWireDecoder.encode(envelope) else { return }
        let reply = await transport.sendDurable([WCMessageKey.offlineOperations: data])
        _ = await processReply(reply)
    }

    func processReply(_ reply: [String: Any]?) async -> Bool {
        guard let reply else { return false }
        var handled = false
        if let custodyData = reply[WCMessageKey.offlineCustody] as? Data {
            handled = await handleCustodyData(custodyData) || handled
        }
        if let receiptData = reply[WCMessageKey.offlineReceipts] as? Data {
            handled = await handleReceiptsData(receiptData) || handled
        }
        if let operationsData = reply[WCMessageKey.offlineOperations] as? Data {
            let replyDict = await handleOperationsData(operationsData)
            handled = (replyDict["received"] as? Bool == true) || handled
        }
        return handled
    }

    func resolveIncomingScope(_ incoming: OfflineWorkoutScope?) async -> OfflineWorkoutScope? {
        let current = await store.currentScope()
        if let incoming {
            if let current, current != incoming { return nil }
            if current == nil {
                return (try? await store.activate(scope: incoming).activeScope) ?? incoming
            }
            return current
        }
        return current
    }

    func recordPeerDeviceIfNeeded(
        _ deviceId: String?,
        scope: OfflineWorkoutScope
    ) {
        guard let deviceId,
              !deviceId.isEmpty,
              deviceId != localDeviceId else { return }
        try? localMetadata.recordPeerDeviceId(deviceId, scopeId: scope.identifier)
    }

    func applyIncomingOperations(
        _ operations: [OfflineWorkoutOperation],
        attemptId: String?,
        senderDeviceId: String?,
        scope: OfflineWorkoutScope
    ) async throws -> [String: Any] {
        let targetAttemptId = attemptId ?? operations.first?.attemptId
        guard let targetAttemptId else {
            return ["received": false, "error": "missingAttempt"]
        }
        let attempts = try await store.attempts()
        guard let snapshot = attempts.first(where: { $0.attempt.attemptId == targetAttemptId }) else {
            state.errorMessage = "Waiting for workout details from iPhone"
            return ["received": false, "error": "attemptNotFound"]
        }
        if isLocalOwner(snapshot) {
            return try await acceptPeerOperationsOnOwnedAttempt(
                operations,
                snapshot: snapshot,
                senderDeviceId: senderDeviceId,
                scope: scope
            )
        }
        return try await mergeIncomingOperationsIntoMirror(operations, snapshot: snapshot)
    }

    func acceptPeerOperationsOnOwnedAttempt(
        _ operations: [OfflineWorkoutOperation],
        snapshot: OfflineWorkoutAttemptSnapshot,
        senderDeviceId: String?,
        scope: OfflineWorkoutScope
    ) async throws -> [String: Any] {
        do {
            let acknowledgement = try await store.acceptPeerOperations(
                operations,
                fromDeviceId: senderDeviceId ?? "phone"
            )
            let updated = try? await store.attemptSnapshot(attemptId: snapshot.attempt.attemptId)
            if let updated, updated.attempt.status.isCompleted {
                await finishHealthEffectIfNeeded(for: updated)
            }
            let envelope = WatchOfflineCustodyEnvelope(
                scope: scope,
                senderDeviceId: localDeviceId,
                custody: updated?.custody,
                peerAcknowledgement: acknowledgement
            )
            guard let ackData = WatchOfflineWireDecoder.encode(envelope) else {
                return ["received": true]
            }
            return [
                "received": true,
                WCMessageKey.offlineCustody: ackData
            ]
        } catch {
            let rejection = WatchOfflineCustodyEnvelope(
                scope: scope,
                senderDeviceId: localDeviceId,
                rejectedOperationIds: operations.map(\.operationId),
                errorMessage: Self.safeMessage(for: error)
            )
            state.errorMessage = Self.safeMessage(for: error)
            var reply: [String: Any] = [
                "received": false,
                "error": Self.safeMessage(for: error)
            ]
            if let data = WatchOfflineWireDecoder.encode(rejection) {
                reply[WCMessageKey.offlineCustody] = data
            }
            return reply
        }
    }

    func mergeIncomingOperationsIntoMirror(
        _ operations: [OfflineWorkoutOperation],
        snapshot: OfflineWorkoutAttemptSnapshot
    ) async throws -> [String: Any] {
        let existingIds = Set(snapshot.operations.map(\.operationId))
        let newOperations = operations.filter { !existingIds.contains($0.operationId) }
        guard !newOperations.isEmpty else { return ["received": true] }
        var updated = snapshot
        updated.operations.append(contentsOf: newOperations)
        for operation in newOperations where updated.deliveries[operation.operationId] == nil {
            updated.deliveries[operation.operationId] = OfflineWorkoutDeliveryRecord(
                operationId: operation.operationId
            )
        }
        let result = try await store.mergePeerAttempt(updated)
        switch result {
        case .merged, .duplicate:
            return ["received": true]
        case .divergent(let conflict), .conflict(let conflict):
            state.errorMessage = "Needs review · \(conflict.message)"
            return ["received": true, "conflict": true]
        }
    }

    func applyPeerCustody(_ custody: OfflineWorkoutCustody) async -> Bool {
        do {
            let result = try await store.applyPeerCustody(custody)
            if case .conflict(let conflict) = result {
                state.errorMessage = "Custody conflict · \(conflict.message)"
            } else if result == .recordedRemoteCustody {
                state.notice = "Workout is active on iPhone"
            }
            return true
        } catch {
            state.errorMessage = Self.safeMessage(for: error)
            return false
        }
    }

    func mergePeerSnapshot(_ snapshot: OfflineWorkoutAttemptSnapshot) async -> Bool {
        do {
            let result = try await store.mergePeerAttempt(snapshot)
            if case .divergent(let conflict) = result {
                state.errorMessage = "Needs review · \(conflict.message)"
            } else if case .conflict(let conflict) = result {
                state.errorMessage = "Needs review · \(conflict.message)"
            }
            return true
        } catch {
            state.errorMessage = Self.safeMessage(for: error)
            return false
        }
    }

    func applyPeerAcknowledgement(
        _ acknowledgement: OfflineWorkoutPeerAcknowledgement
    ) async -> Bool {
        guard let scope = await store.currentScope(), scope == acknowledgement.scope else {
            state.errorMessage = "Custody receipt belongs to another environment"
            return false
        }
        recordPeerDeviceIfNeeded(acknowledgement.writerDeviceId, scope: scope)
        do {
            let entries = try localMetadata.mirrorOutbox(
                scopeId: scope.identifier,
                attemptId: acknowledgement.attemptId
            )
            let acceptedOperations = entries
                .map(\.operation)
                .filter {
                    $0.localSequence <= acknowledgement.highWaterSequence
                        && $0.writerGeneration == acknowledgement.writerGeneration
                }
            for entry in entries where entry.operation.localSequence <= acknowledgement.highWaterSequence {
                _ = try localMetadata.markMirrorOperationAccepted(
                    operationId: entry.operation.operationId,
                    scopeId: scope.identifier,
                    attemptId: acknowledgement.attemptId,
                    acceptedAt: acknowledgement.acceptedAt
                )
            }
            if !acceptedOperations.isEmpty {
                try await mergeAcknowledgedMirrorOperations(
                    acceptedOperations,
                    attemptId: acknowledgement.attemptId
                )
            }
            return true
        } catch {
            state.errorMessage = Self.safeMessage(for: error)
            return false
        }
    }

    func mergeAcknowledgedMirrorOperations(
        _ operations: [OfflineWorkoutOperation],
        attemptId: String
    ) async throws {
        let attempts = try await store.attempts()
        guard var snapshot = attempts.first(where: { $0.attempt.attemptId == attemptId }),
              !isLocalOwner(snapshot) else { return }
        let existingIds = Set(snapshot.operations.map(\.operationId))
        let newOperations = operations.filter { !existingIds.contains($0.operationId) }
        guard !newOperations.isEmpty else { return }
        snapshot.operations.append(contentsOf: newOperations)
        for operation in newOperations where snapshot.deliveries[operation.operationId] == nil {
            snapshot.deliveries[operation.operationId] = OfflineWorkoutDeliveryRecord(
                operationId: operation.operationId
            )
        }
        let result = try await store.mergePeerAttempt(snapshot)
        if case .conflict(let conflict) = result {
            state.errorMessage = "Needs review · \(conflict.message)"
        }
    }
}
