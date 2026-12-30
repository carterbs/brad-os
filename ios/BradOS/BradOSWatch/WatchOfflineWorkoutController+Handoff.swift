import Foundation

extension WatchOfflineWorkoutController {
    func offerHandoffToPhone(attemptId: String) async -> Bool {
        guard let transport, transport.isPhoneReachable else {
            state.errorMessage = "Bring iPhone nearby to hand off"
            publishState()
            return false
        }
        guard let phoneDeviceId = state.phoneDeviceId else {
            state.errorMessage = "Update iPhone to enable handoff"
            publishState()
            return false
        }
        guard let snapshot = state.attempts.first(where: { $0.attempt.attemptId == attemptId }),
              snapshot.attempt.status == .active,
              state.activeIsLocalWriter else {
            state.errorMessage = "Workout is not owned by this Watch"
            publishState()
            return false
        }
        do {
            let handoff = try await store.beginHandoff(attemptId: attemptId, toDeviceId: phoneDeviceId)
            let transfer = try await store.handoffTransfer(
                handoffId: handoff.handoffId,
                attemptId: attemptId
            )
            guard let transferData = WatchOfflineWireDecoder.encode(transfer) else { return false }
            let reply = await transport.sendDurable([WCMessageKey.offlineHandoff: transferData])
            let acknowledged = await processReply(reply)
            await refresh()
            let updated = try await store.attemptSnapshot(attemptId: attemptId)
            return acknowledged && updated.custody.state == .transferred
        } catch {
            state.errorMessage = Self.safeMessage(for: error)
            publishState()
            return false
        }
    }

    func retryPendingHandoff(attemptId: String) async -> Bool {
        guard let snapshot = state.attempts.first(where: { $0.attempt.attemptId == attemptId }),
              snapshot.custody.state == .frozen,
              let handoff = snapshot.handoffs.last(where: {
                  $0.stage == .sourceFrozen || $0.stage == .snapshotSent || $0.stage == .acknowledged
              }) else {
            return false
        }
        guard let transport, transport.isPhoneReachable else { return false }
        do {
            let transfer = try await store.handoffTransfer(
                handoffId: handoff.handoffId,
                attemptId: attemptId
            )
            guard let data = WatchOfflineWireDecoder.encode(transfer) else { return false }
            let reply = await transport.sendDurable([WCMessageKey.offlineHandoff: data])
            let acknowledged = await processReply(reply)
            await refresh()
            let updated = try await store.attemptSnapshot(attemptId: attemptId)
            return acknowledged && updated.custody.state == .transferred
        } catch {
            state.errorMessage = Self.safeMessage(for: error)
            publishState()
            return false
        }
    }

    func handleHandoffData(_ data: Data) async -> [String: Any] {
        guard let payload = WatchOfflineWireDecoder.handoff(from: data) else {
            state.errorMessage = "Invalid handoff payload"
            return ["received": false, "error": "invalidHandoff"]
        }
        if let transfer = payload.transfer {
            return await acceptIncomingHandoffTransfer(transfer)
        }
        if let acknowledgement = payload.acknowledgement {
            let handled = await acknowledgeHandoff(acknowledgement)
            return ["received": handled]
        }
        if let handoff = payload.handoff {
            return await handleIncomingHandoffRequest(handoff)
        }
        return ["received": false, "error": "invalidHandoff"]
    }
}

extension WatchOfflineWorkoutController {
    func acknowledgeHandoff(_ acknowledgement: OfflineWorkoutCustodyAcknowledgement) async -> Bool {
        do {
            _ = try await store.acknowledgeHandoff(acknowledgement)
            state.errorMessage = nil
            state.notice = "Handed off to iPhone"
            // Handoff changes the journal writer only. The initiating device
            // finishes its Health session when it receives a terminal operation.
            return true
        } catch {
            state.errorMessage = Self.safeMessage(for: error)
            return false
        }
    }

    func acceptIncomingHandoffTransfer(
        _ transfer: OfflineWorkoutHandoffTransfer
    ) async -> [String: Any] {
        let handoff = transfer.handoff
        guard let scope = await resolveIncomingScope(handoff.scope) else {
            state.errorMessage = "Handoff belongs to another environment"
            return ["received": false, "error": "scopeMismatch"]
        }
        recordPeerDeviceIfNeeded(handoff.fromDeviceId, scope: scope)
        guard handoff.toDeviceId == localDeviceId else {
            state.errorMessage = "Handoff is addressed to another device"
            return ["received": false, "error": "invalidHandoffTarget"]
        }
        do {
            let acknowledgement = try await store.acceptHandoff(transfer)
            guard let ackData = WatchOfflineWireDecoder.encode(acknowledgement) else {
                return ["received": true]
            }
            _ = await transport?.sendDurable([WCMessageKey.offlineCustody: ackData])
            state.errorMessage = nil
            state.notice = "Continued on this Watch"
            return [
                "received": true,
                WCMessageKey.offlineCustody: ackData
            ]
        } catch {
            state.errorMessage = Self.safeMessage(for: error)
            return ["received": false, "error": Self.safeMessage(for: error)]
        }
    }

    func handleIncomingHandoffRequest(_ handoff: OfflineWorkoutHandoff) async -> [String: Any] {
        guard handoff.fromDeviceId == localDeviceId else {
            state.errorMessage = "Handoff snapshot required"
            return ["received": false, "error": "handoffSnapshotRequired"]
        }
        guard let scope = await resolveIncomingScope(handoff.scope) else {
            state.errorMessage = "Handoff belongs to another environment"
            return ["received": false, "error": "scopeMismatch"]
        }
        recordPeerDeviceIfNeeded(handoff.toDeviceId, scope: scope)
        do {
            let localHandoff = try await store.beginHandoff(
                attemptId: handoff.attemptId,
                toDeviceId: handoff.toDeviceId
            )
            let transfer = try await store.handoffTransfer(
                handoffId: localHandoff.handoffId,
                attemptId: handoff.attemptId
            )
            guard let data = WatchOfflineWireDecoder.encode(transfer) else {
                return ["received": false]
            }
            transport?.sendUpdate([WCMessageKey.offlineHandoff: data])
            state.errorMessage = nil
            return [
                "received": true,
                WCMessageKey.offlineHandoff: data
            ]
        } catch {
            state.errorMessage = Self.safeMessage(for: error)
            return ["received": false, "error": Self.safeMessage(for: error)]
        }
    }
}
