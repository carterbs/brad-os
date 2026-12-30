import Foundation

extension WatchWorkoutController {
    // MARK: - Offline Workout Transfer

    /// Send a replaceable prepared package for local Watch execution.
    func sendOfflinePackage(_ data: Data) {
        sendOfflineUpdate([WCMessageKey.offlinePackage: data])
    }

    /// Queue operations before attempting an acknowledged delivery.
    func sendOfflineOperations(_ data: Data) async throws -> [String: Any]? {
        try await sendDurableOfflineRequest([WCMessageKey.offlineOperations: data])
    }

    /// Send durable custody acknowledgement for a handoff or operation batch.
    func sendOfflineCustody(_ data: Data) async throws -> [String: Any]? {
        try await sendDurableOfflineRequest([WCMessageKey.offlineCustody: data])
    }

    /// Deliver server or peer receipts without making them authoritative server acknowledgements.
    func sendOfflineReceipts(_ data: Data) {
        sendOfflineUpdate([WCMessageKey.offlineReceipts: data])
    }

    /// Request an explicit writer handoff with a durable acknowledgement path.
    func sendOfflineHandoff(_ data: Data) async throws -> [String: Any]? {
        try await sendDurableOfflineRequest([WCMessageKey.offlineHandoff: data])
    }

    /// Route any incoming offline payload to the phone coordinator.
    func handleIncomingOfflineMessage(_ message: [String: Any]) async -> [String: Any]? {
        guard WCMessageKey.containsOfflinePayload(message) else { return nil }
        guard let offlineWorkoutMessageHandler else { return ["received": false] }
        return await offlineWorkoutMessageHandler.handleOfflineWatchMessage(message)
    }

    func sendOfflineUpdate(_ message: [String: Any]) {
        guard let session = activeOfflineSession() else { return }
        session.queueWorkoutCommand(message)
        guard session.isReachable else { return }
        session.sendMessage(message, replyHandler: nil, errorHandler: { [weak self] _ in
            Task { @MainActor in
                self?.recordOfflineDeliveryFailure()
            }
        })
    }

    func sendDurableOfflineRequest(_ message: [String: Any]) async throws -> [String: Any]? {
        guard let session = activeOfflineSession() else { return nil }
        session.queueWorkoutCommand(message)
        guard session.isReachable else { return nil }
        do {
            return try await sendMessageAsync(session: session, message: message)
        } catch {
            recordOfflineDeliveryFailure()
            throw error
        }
    }

    private func activeOfflineSession() -> (any WatchWorkoutSession)? {
        guard let session = wcSession, session.activationState == .activated,
              session.isPaired, session.isWatchAppInstalled else { return nil }
        return session
    }

    private func recordOfflineDeliveryFailure() {
        DebugLogger.error(
            "Failed to deliver offline workout payload",
            attributes: ["source": "WatchWorkoutController"]
        )
        recordConnectivityFailure(.delivery)
    }
}
