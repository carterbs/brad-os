import Foundation
import BradOSCore

private struct WatchOfflineOperationsEnvelope: Decodable {
    let scope: OfflineWorkoutScope?
    let senderDeviceId: String?
    let package: OfflineWorkoutPackage?
    let snapshot: OfflineWorkoutAttemptSnapshot?
    let operations: [OfflineWorkoutOperation]
    let requestsPackageSync: Bool
    let attemptId: String?
    let dismissedRestOperationId: String?

    init(
        scope: OfflineWorkoutScope?,
        senderDeviceId: String?,
        package: OfflineWorkoutPackage?,
        snapshot: OfflineWorkoutAttemptSnapshot?,
        operations: [OfflineWorkoutOperation],
        requestsPackageSync: Bool
    ) {
        self.scope = scope
        self.senderDeviceId = senderDeviceId
        self.package = package
        self.snapshot = snapshot
        self.operations = operations
        self.requestsPackageSync = requestsPackageSync
        self.attemptId = nil
        self.dismissedRestOperationId = nil
    }

    private enum CodingKeys: String, CodingKey {
        case scope
        case senderDeviceId
        case package
        case snapshot
        case operations
        case requestsPackageSync
        case attemptId
        case dismissedRestOperationId
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        scope = try values.decodeIfPresent(OfflineWorkoutScope.self, forKey: .scope)
        senderDeviceId = try values.decodeIfPresent(String.self, forKey: .senderDeviceId)
        package = try values.decodeIfPresent(OfflineWorkoutPackage.self, forKey: .package)
        snapshot = try values.decodeIfPresent(OfflineWorkoutAttemptSnapshot.self, forKey: .snapshot)
        operations = try values.decodeIfPresent([OfflineWorkoutOperation].self, forKey: .operations) ?? []
        requestsPackageSync = try values.decodeIfPresent(Bool.self, forKey: .requestsPackageSync) ?? false
        attemptId = try values.decodeIfPresent(String.self, forKey: .attemptId)
        dismissedRestOperationId = try values.decodeIfPresent(String.self, forKey: .dismissedRestOperationId)
    }
}

private struct WatchOfflineReceiptsEnvelope: Decodable {
    let scope: OfflineWorkoutScope?
    let receipts: [OfflineWorkoutReceipt]
}

private struct WatchOfflinePackageEnvelope: Decodable {
    let packages: [OfflineWorkoutPackage]
}

private struct WatchOfflineCustodyEnvelope: Decodable {
    let scope: OfflineWorkoutScope?
    let peerAcknowledgement: OfflineWorkoutPeerAcknowledgement?
    let handoffAcknowledgement: OfflineWorkoutCustodyAcknowledgement?
    let errorMessage: String?
}

private struct PhoneWatchPackageEnvelope: Encodable {
    let schemaVersion = 1
    let senderDeviceId: String
    let verifiedAt: Date?
    let packages: [OfflineWorkoutPackage]
}

private struct PhoneWatchOperationsEnvelope: Encodable {
    let schemaVersion = 1
    let scope: OfflineWorkoutScope
    let senderDeviceId: String
    let workoutId: String
    let attemptId: String
    let package: OfflineWorkoutPackage?
    let snapshot: OfflineWorkoutAttemptSnapshot?
    let operations: [OfflineWorkoutOperation]
    let requestsPackageSync = false
}

private struct PhoneWatchReceiptsEnvelope: Encodable {
    let schemaVersion = 1
    let scope: OfflineWorkoutScope?
    let receipts: [OfflineWorkoutReceipt]
}

extension PhoneOfflineWorkoutCoordinator {
    func handleOfflineWatchMessage(_ message: [String: Any]) async -> [String: Any] {
        if let data = message[WCMessageKey.offlineOperations] as? Data {
            return await handleWatchOperations(data)
        }
        if let data = message[WCMessageKey.offlineReceipts] as? Data {
            return await handleWatchReceipts(data)
        }
        if let data = message[WCMessageKey.offlineHandoff] as? Data {
            return await handleWatchHandoff(data)
        }
        if let data = message[WCMessageKey.offlineCustody] as? Data {
            return await handleWatchCustodyAcknowledgement(data)
        }
        if let data = message[WCMessageKey.offlinePackage] as? Data {
            return await handleWatchPackage(data)
        }
        return ["received": false]
    }

    func handleWatchReachable() async {
        await refreshFromStore()
        resendPackagesToWatch()
        if let transfer = pendingHandoffTransfer {
            await resendPendingHandoff(transfer)
        }
        await replayPending()
        await processPendingHealthEffects()
    }

    func handleWatchPairingChanged() async {
        guard let currentScope = activeScope,
              let rotatedEpoch = OfflineWorkoutPairingEpochStore.shared.rotateEpoch(),
              let newScope = OfflineWorkoutScope(
                  installationId: currentScope.installationId,
                  environment: currentScope.environment,
                  pairingEpoch: rotatedEpoch,
                  accountId: currentScope.accountId
              ) else {
            return
        }
        await activate(scope: newScope)
    }

    func restorePendingHandoffIfNeeded() async {
        for snapshots in attemptsByWorkoutId.values {
            for snapshot in snapshots {
                guard let handoff = snapshot.handoffs.last(where: { handoff in
                    handoff.fromDeviceId == localDeviceId
                        && handoff.stage != .completed
                        && handoff.stage != .aborted
                        && handoff.stage != .conflict
                }) else {
                    continue
                }
                if let transfer = try? await store.handoffTransfer(
                    handoffId: handoff.handoffId,
                    attemptId: snapshot.attempt.attemptId
                ) {
                    pendingHandoffTransfer = transfer
                }
            }
        }
    }

    func sendPackageToWatch(_ package: OfflineWorkoutPackage, verifiedAt: Date? = nil) {
        let envelope = PhoneWatchPackageEnvelope(
            senderDeviceId: localDeviceId,
            verifiedAt: verifiedAt ?? nowProvider(),
            packages: [package]
        )
        guard let data = try? OfflineWorkoutWireCoding.encode(envelope) else { return }
        watchController?.sendOfflinePackage(data)
    }

    func sendPackageToWatchIfAvailable(workoutId: String) {
        let package = latestAttempt(forWorkoutId: workoutId)
            .flatMap { packagesByPackageId[$0.attempt.packageId]?.package }
            ?? packagesByWorkoutId[workoutId]?.package
        guard let package else { return }
        let cached = packagesByPackageId[package.packageId]
        sendPackageToWatch(package, verifiedAt: cached?.verifiedAt)
    }

    func resendPackagesToWatch() {
        var sentPackageIds = Set<String>()
        for snapshots in attemptsByWorkoutId.values {
            for snapshot in snapshots {
                if snapshot.attempt.status == .active || snapshot.attempt.status.isCompleted,
                   let last = snapshot.operations.last {
                    sendOperationToWatch(last)
                }
                guard let cached = packagesByPackageId[snapshot.attempt.packageId],
                      sentPackageIds.insert(cached.package.packageId).inserted else { continue }
                sendPackageToWatch(cached.package, verifiedAt: cached.verifiedAt)
            }
        }
        for cached in packagesByWorkoutId.values
        where attemptsByWorkoutId[cached.package.workoutId] == nil {
            guard sentPackageIds.insert(cached.package.packageId).inserted else { continue }
            sendPackageToWatch(cached.package, verifiedAt: cached.verifiedAt)
        }
    }

    func sendOperationToWatch(_ operation: OfflineWorkoutOperation) {
        guard let scope = activeScope else { return }
        let snapshot = attemptsByWorkoutId[operation.workoutId]?.first {
            $0.attempt.attemptId == operation.attemptId && $0.custody.ownerDeviceId == localDeviceId
        }
        guard let snapshot else { return }
        let envelope = PhoneWatchOperationsEnvelope(
            scope: scope,
            senderDeviceId: localDeviceId,
            workoutId: operation.workoutId,
            attemptId: operation.attemptId,
            package: packagesByPackageId[snapshot.attempt.packageId]?.package,
            snapshot: snapshot,
            operations: [operation]
        )
        guard let data = try? OfflineWorkoutWireCoding.encode(envelope) else { return }
        Task { @MainActor [weak self] in
            _ = try? await self?.watchController?.sendOfflineOperations(data)
        }
    }

    func sendReceiptsToWatch(_ receipts: [OfflineWorkoutReceipt]) {
        guard !receipts.isEmpty else { return }
        let envelope = PhoneWatchReceiptsEnvelope(scope: activeScope, receipts: receipts)
        guard let data = try? OfflineWorkoutWireCoding.encode(envelope) else { return }
        watchController?.sendOfflineReceipts(data)
    }

    func publishWatchContext(workoutId: String) {
        guard let workout = workoutForDisplay(workoutId: workoutId),
              workout.status == .inProgress else { return }
        watchController?.sendWorkoutContext(from: workout)
    }

    func publishWatchElapsedEnded(workoutId: String) {
        guard let workout = workoutForDisplay(workoutId: workoutId) else { return }
        watchController?.sendWorkoutElapsedState(from: workout)
        watchController?.cancelWorkout()
    }

    func requestHandoffToWatch(
        workoutId: String,
        watchDeviceId: String
    ) async throws {
        guard let snapshot = activeAttempt(forWorkoutId: workoutId) else {
            throw PhoneOfflineWorkoutCoordinatorError.noActiveAttempt(workoutId)
        }
        let handoff = try await store.beginHandoff(
            attemptId: snapshot.attempt.attemptId,
            toDeviceId: watchDeviceId
        )
        let transfer = try await store.handoffTransfer(
            handoffId: handoff.handoffId,
            attemptId: snapshot.attempt.attemptId
        )
        pendingHandoffTransfer = transfer
        let data = try OfflineWorkoutWireCoding.encode(transfer)
        await refreshFromStore()
        let reply = try await watchController?.sendOfflineHandoff(data)
        await completePendingHandoff(reply)
    }

    func resendPendingHandoff(_ transfer: OfflineWorkoutHandoffTransfer) async {
        guard let data = try? OfflineWorkoutWireCoding.encode(transfer),
              let reply = try? await watchController?.sendOfflineHandoff(data) else {
            return
        }
        await completePendingHandoff(reply)
    }

    private func completePendingHandoff(_ reply: [String: Any]?) async {
        guard let custodyData = reply?[WCMessageKey.offlineCustody] as? Data,
              let acknowledgement = try? OfflineWorkoutWireCoding.decode(
                  OfflineWorkoutCustodyAcknowledgement.self,
                  from: custodyData
              ) else {
            lastErrorMessage = "Handoff pending. Reconnect Apple Watch to finish."
            return
        }
        do {
            _ = try await store.acknowledgeHandoff(acknowledgement)
            pendingHandoffTransfer = nil
            await refreshFromStore()
        } catch {
            recordError(error)
        }
    }

    private func watchReply(custody: Data? = nil) -> [String: Any] {
        var reply: [String: Any] = ["received": true]
        if let custody { reply[WCMessageKey.offlineCustody] = custody }
        if let restTimer, let data = try? JSONEncoder().encode(restTimer.latestSnapshot) {
            reply[WCMessageKey.restTimerEvent] = data
        }
        return reply
    }

    private func handleWatchOperations(_ data: Data) async -> [String: Any] {
        guard let batch = decodeOperations(data) else {
            return ["received": false]
        }
        if let scope = batch.scope, scope != activeScope {
            return ["received": false]
        }
        if batch.scope == activeScope, let sender = batch.senderDeviceId,
           !sender.isEmpty, sender != localDeviceId {
            connectedWatchId = sender
        }
        guard let first = batch.operations.first else {
            return await handleWatchRestOrSync(batch)
        }
        if batch.requestsPackageSync { resendPackagesToWatch() }
        do {
            if let package = batch.package {
                _ = try await store.storePackage(package)
            }
            if let snapshot = batch.snapshot {
                _ = try await store.mergePeerAttempt(snapshot)
            }
            let acknowledgement = try await store.acceptPeerOperations(
                batch.operations,
                fromDeviceId: batch.senderDeviceId ?? first.writerDeviceId
            )
            // The Watch may have dismissed a standalone rest before its set reached us.
            if let attempt = batch.snapshot?.attempt, let dismissed = attempt.restDismissedOperationId {
                try await store.dismissRest(attemptId: attempt.attemptId, sourceOperationId: dismissed)
            }
            await refreshFromStore()
            if let finished = latestAttempt(forWorkoutId: first.workoutId),
               finished.attempt.status.isCompleted, let endedAt = finished.attempt.endedAt,
               finished.attempt.startedByDeviceId == localDeviceId {
                updateHealthEffectEnded(snapshot: finished, endedAt: endedAt)
                publishWatchElapsedEnded(workoutId: first.workoutId)
                await processPendingHealthEffects()
            }
            scheduleReplayIfNeeded()
            if let updated = activeAttempt(forWorkoutId: first.workoutId),
               updated.custody.ownerDeviceId == localDeviceId, let last = updated.operations.last {
                sendOperationToWatch(last)
                publishWatchContext(workoutId: first.workoutId)
            }
            return try watchReply(custody: OfflineWorkoutWireCoding.encode(acknowledgement))
        } catch {
            recordError(error)
            await refreshFromStore()
            return ["received": false]
        }
    }

    private func handleWatchRestOrSync(_ batch: WatchOfflineOperationsEnvelope) async -> [String: Any] {
        // A delayed dismissal for an unavailable attempt must not block the schedule refresh.
        defer {
            if batch.requestsPackageSync { resendPackagesToWatch() }
        }
        if let dismissed = batch.dismissedRestOperationId {
            guard let scope = batch.scope, scope == activeScope,
                  let attemptId = batch.attemptId,
                  await dismissRest(attemptId: attemptId, sourceOperationId: dismissed) else {
                return ["received": false]
            }
        } else if !batch.requestsPackageSync {
            return ["received": false]
        }
        return watchReply()
    }

    private func handleWatchReceipts(_ data: Data) async -> [String: Any] {
        guard let payload = decodeReceipts(data) else { return ["received": false] }
        if let scope = payload.scope, scope != activeScope {
            return ["received": false]
        }
        do {
            _ = try await store.applyServerReceipts(payload.receipts)
            await refreshFromStore()
            return ["received": true]
        } catch {
            recordError(error)
            await refreshFromStore()
            return ["received": false]
        }
    }

    private func handleWatchHandoff(_ data: Data) async -> [String: Any] {
        do {
            let transfer = try OfflineWorkoutWireCoding.decode(
                OfflineWorkoutHandoffTransfer.self,
                from: data
            )
            let acknowledgement = try await store.acceptHandoff(transfer)
            await refreshFromStore()
            scheduleReplayIfNeeded()
            return try watchReply(custody: OfflineWorkoutWireCoding.encode(acknowledgement))
        } catch {
            recordError(error)
            await refreshFromStore()
            return ["received": false]
        }
    }

    private func handleWatchCustodyAcknowledgement(_ data: Data) async -> [String: Any] {
        if let acknowledgement = try? OfflineWorkoutWireCoding.decode(
            OfflineWorkoutCustodyAcknowledgement.self,
            from: data
        ) {
            guard acknowledgement.scope == activeScope else { return ["received": false] }
            return await applyCustodyAcknowledgement(acknowledgement)
        }
        if let peerAcknowledgement = try? OfflineWorkoutWireCoding.decode(
            OfflineWorkoutPeerAcknowledgement.self,
            from: data
        ) {
            guard peerAcknowledgement.scope == activeScope else { return ["received": false] }
            return ["received": true]
        }
        guard let envelope = try? OfflineWorkoutWireCoding.decode(
            WatchOfflineCustodyEnvelope.self,
            from: data
        ) else {
            return ["received": false]
        }
        if let scope = envelope.scope, scope != activeScope {
            return ["received": false]
        }
        if let acknowledgement = envelope.handoffAcknowledgement {
            return await applyCustodyAcknowledgement(acknowledgement)
        }
        if envelope.peerAcknowledgement != nil {
            return ["received": true]
        }
        return ["received": false]
    }

    private func applyCustodyAcknowledgement(
        _ acknowledgement: OfflineWorkoutCustodyAcknowledgement
    ) async -> [String: Any] {
        do {
            _ = try await store.acknowledgeHandoff(acknowledgement)
            pendingHandoffTransfer = nil
            await refreshFromStore()
            return ["received": true]
        } catch {
            recordError(error)
            await refreshFromStore()
            return ["received": false]
        }
    }

    private func handleWatchPackage(_ data: Data) async -> [String: Any] {
        do {
            let packages: [OfflineWorkoutPackage]
            if let package = try? OfflineWorkoutWireCoding.decode(
                OfflineWorkoutPackage.self,
                from: data
            ) {
                packages = [package]
            } else if let envelope = try? OfflineWorkoutWireCoding.decode(
                WatchOfflinePackageEnvelope.self,
                from: data
            ) {
                packages = envelope.packages
            } else {
                return ["received": false]
            }
            for package in packages {
                _ = try await store.storePackage(package)
            }
            await refreshFromStore()
            return ["received": true]
        } catch {
            recordError(error)
            await refreshFromStore()
            return ["received": false]
        }
    }

    private func decodeOperations(_ data: Data) -> WatchOfflineOperationsEnvelope? {
        if let operations = try? OfflineWorkoutWireCoding.decode(
            [OfflineWorkoutOperation].self,
            from: data
        ) {
            return WatchOfflineOperationsEnvelope(
                scope: nil,
                senderDeviceId: nil,
                package: nil,
                snapshot: nil,
                operations: operations,
                requestsPackageSync: false
            )
        }
        if let operation = try? OfflineWorkoutWireCoding.decode(
            OfflineWorkoutOperation.self,
            from: data
        ) {
            return WatchOfflineOperationsEnvelope(
                scope: nil,
                senderDeviceId: nil,
                package: nil,
                snapshot: nil,
                operations: [operation],
                requestsPackageSync: false
            )
        }
        return try? OfflineWorkoutWireCoding.decode(
            WatchOfflineOperationsEnvelope.self,
            from: data
        )
    }

    private func decodeReceipts(_ data: Data) -> WatchOfflineReceiptsEnvelope? {
        if let receipts = try? OfflineWorkoutWireCoding.decode(
            [OfflineWorkoutReceipt].self,
            from: data
        ) {
            return WatchOfflineReceiptsEnvelope(scope: nil, receipts: receipts)
        }
        if let receipt = try? OfflineWorkoutWireCoding.decode(
            OfflineWorkoutReceipt.self,
            from: data
        ) {
            return WatchOfflineReceiptsEnvelope(scope: nil, receipts: [receipt])
        }
        return try? OfflineWorkoutWireCoding.decode(
            WatchOfflineReceiptsEnvelope.self,
            from: data
        )
    }
}
