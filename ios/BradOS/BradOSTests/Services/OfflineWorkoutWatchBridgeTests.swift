import Foundation
import Testing
import WatchConnectivity
import BradOSCore
@testable import Brad_OS

@MainActor
@Suite("Offline workout Watch bridge")
struct OfflineWorkoutWatchBridgeTests {
    @Test("incoming offline operations reach the phone handler")
    func forwardsOfflineOperationsToHandler() async throws {
        let session = BridgeTestWatchSession()
        let controller = WatchWorkoutController(defaults: try makeDefaults(), session: session)
        let handler = RecordingOfflineWatchHandler()
        let payload = Data("watch-operations".utf8)
        handler.reply = [
            "received": true,
            WCMessageKey.offlineCustody: Data("custody".utf8)
        ]
        controller.offlineWorkoutMessageHandler = handler

        let reply = await controller.handleIncomingOfflineMessage([
            WCMessageKey.offlineOperations: payload
        ])

        #expect(reply?["received"] as? Bool == true)
        #expect(reply?[WCMessageKey.offlineCustody] as? Data == Data("custody".utf8))
        #expect(handler.messages.count == 1)
        #expect(handler.messages.first?[WCMessageKey.offlineOperations] as? Data == payload)
    }

    @Test("offline messages without a handler are not acknowledged")
    func rejectsOfflineMessageWithoutHandler() async throws {
        let controller = WatchWorkoutController(
            defaults: try makeDefaults(),
            session: BridgeTestWatchSession()
        )

        let reply = await controller.handleIncomingOfflineMessage([
            WCMessageKey.offlineOperations: Data("watch-operations".utf8)
        ])

        #expect(reply?["received"] as? Bool == false)
    }

    @Test("non-offline messages are left to legacy handling")
    func ignoresLegacyMessages() async throws {
        let controller = WatchWorkoutController(
            defaults: try makeDefaults(),
            session: BridgeTestWatchSession()
        )

        let reply = await controller.handleIncomingOfflineMessage(["heartRate": 142.0])

        #expect(reply == nil)
    }

    @Test("outbound operations are queued before a reachable send")
    func queuesOperationsBeforeSend() async throws {
        let session = BridgeTestWatchSession()
        session.activationState = .activated
        session.isReachable = true
        let controller = WatchWorkoutController(defaults: try makeDefaults(), session: session)
        let payload = Data("phone-operations".utf8)

        let reply = try await controller.sendOfflineOperations(payload)

        #expect(reply?["success"] as? Bool == true)
        #expect(session.queuedMessages.count == 1)
        #expect(session.queuedMessages.first?[WCMessageKey.offlineOperations] as? Data == payload)
        #expect(session.messages.last?[WCMessageKey.offlineOperations] as? Data == payload)
    }

    @Test("unreachable outbound operations remain queued without claiming a reply")
    func queuesOperationsWhenUnreachable() async throws {
        let session = BridgeTestWatchSession()
        session.activationState = .activated
        session.isReachable = false
        let controller = WatchWorkoutController(defaults: try makeDefaults(), session: session)
        let payload = Data("phone-operations".utf8)

        let reply = try await controller.sendOfflineOperations(payload)

        #expect(reply == nil)
        #expect(session.queuedMessages.count == 1)
        #expect(session.queuedMessages.first?[WCMessageKey.offlineOperations] as? Data == payload)
        #expect(session.messages.isEmpty)
    }

    @Test("handoff and receipts use their dedicated durable keys")
    func sendsHandoffAndReceiptsWithDedicatedKeys() async throws {
        let session = BridgeTestWatchSession()
        session.activationState = .activated
        session.isReachable = true
        let controller = WatchWorkoutController(defaults: try makeDefaults(), session: session)
        let handoff = Data("handoff".utf8)
        let receipts = Data("receipts".utf8)

        _ = try await controller.sendOfflineHandoff(handoff)
        controller.sendOfflineReceipts(receipts)

        #expect(session.queuedMessages.contains { $0[WCMessageKey.offlineHandoff] as? Data == handoff })
        #expect(session.messages.contains { $0[WCMessageKey.offlineHandoff] as? Data == handoff })
        #expect(session.queuedMessages.contains { $0[WCMessageKey.offlineReceipts] as? Data == receipts })
        #expect(session.messages.contains { $0[WCMessageKey.offlineReceipts] as? Data == receipts })
    }

    private func makeDefaults() throws -> UserDefaults {
        try #require(UserDefaults(suiteName: UUID().uuidString))
    }
}

@MainActor
private final class RecordingOfflineWatchHandler: WatchOfflineWorkoutMessageHandling {
    var messages: [[String: Any]] = []
    var reply: [String: Any] = ["received": true]

    func handleOfflineWatchMessage(_ message: [String: Any]) async -> [String: Any] {
        messages.append(message)
        return reply
    }
}

@MainActor
private final class BridgeTestWatchSession: WatchWorkoutSession {
    var activationState = WCSessionActivationState.notActivated
    var isReachable = false
    let isPaired = true
    let isWatchAppInstalled = true
    var messages: [[String: Any]] = []
    var queuedMessages: [[String: Any]] = []
    var applicationContext: [String: Any] = [:]

    func sendMessage(
        _ message: [String: Any],
        replyHandler: (([String: Any]) -> Void)?,
        errorHandler: ((Error) -> Void)?
    ) {
        messages.append(message)
        replyHandler?(["success": true])
    }

    func updateApplicationContext(_ applicationContext: [String: Any]) throws {
        self.applicationContext = applicationContext
    }

    func queueWorkoutCommand(_ message: [String: Any]) {
        queuedMessages.append(message)
    }
}
