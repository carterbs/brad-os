import Foundation
import WatchConnectivity

@MainActor
final class WatchConnectivityOfflineTransport: WatchOfflineTransport {
    private weak var workoutManager: WorkoutManager?

    init(workoutManager: WorkoutManager) {
        self.workoutManager = workoutManager
    }

    var isPhoneReachable: Bool {
        guard let session = activeSession else { return false }
        return session.isReachable
    }

    func sendDurable(_ message: [String: Any]) async -> [String: Any]? {
        guard let session = activeSession else { return nil }
        session.transferUserInfo(message)
        guard session.isReachable else { return nil }
        let reply = await sendReachable(session: session, message: message)
        if let data = reply?[WCMessageKey.restTimerEvent] as? Data,
           let snapshot = try? JSONDecoder().decode(RestTimerSnapshot.self, from: data) {
            workoutManager?.handleRestTimerSnapshot(snapshot)
        }
        return reply
    }

    func sendUpdate(_ message: [String: Any]) {
        guard let session = activeSession else { return }
        session.transferUserInfo(message)
        guard session.isReachable else { return }
        session.sendMessage(message, replyHandler: nil, errorHandler: { [weak self] _ in
            Task { @MainActor in
                self?.workoutManager?.recordConnectivityFailure(operation: .delivery)
            }
        })
    }

    private var activeSession: WCSession? {
        guard let session = workoutManager?.wcSession,
              session.activationState == .activated,
              session.isCompanionAppInstalled else {
            return nil
        }
        return session
    }

    private func sendReachable(
        session: WCSession,
        message: [String: Any]
    ) async -> [String: Any]? {
        await withCheckedContinuation { continuation in
            session.sendMessage(
                message,
                replyHandler: { reply in
                    continuation.resume(returning: reply)
                },
                errorHandler: { [weak self] _ in
                    Task { @MainActor in
                        self?.workoutManager?.recordConnectivityFailure(operation: .delivery)
                    }
                    continuation.resume(returning: nil)
                }
            )
        }
    }
}
