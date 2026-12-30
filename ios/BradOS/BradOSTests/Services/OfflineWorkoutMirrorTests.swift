import Foundation
import Testing
import BradOSCore
@testable import Brad_OS

@MainActor
@Suite("Offline workout paired transfer")
struct OfflineWorkoutMirrorTests {
    private struct PhoneMessage: Decodable {
        let scope: OfflineWorkoutScope
        let senderDeviceId: String
        let package: OfflineWorkoutPackage
        let snapshot: OfflineWorkoutAttemptSnapshot
        let operations: [OfflineWorkoutOperation]
    }

    private struct WatchMessage: Encodable {
        let scope: OfflineWorkoutScope
        let senderDeviceId: String
        let operations: [OfflineWorkoutOperation]
    }

    @Test("A phone start seeds the other device, forwards actuals once, and preserves the pause confirmation")
    func mirrorStartAndForward() async throws {
        let session = CoordinatorTestWatchSession()
        session.activationState = .activated
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let controller = WatchWorkoutController(defaults: defaults, session: session)
        let harness = try await CoordinatorHarness.make(watchController: controller)
        _ = try await harness.seedPackage()
        let started = try await harness.coordinator.startWorkout(
            workoutId: "workout-a", confirmedVacationRevision: 8
        )
        for _ in 0..<10 where session.queuedMessages.allSatisfy({ $0[WCMessageKey.offlineOperations] == nil }) {
            await Task.yield()
        }
        let data = try #require(session.queuedMessages.compactMap { $0[WCMessageKey.offlineOperations] as? Data }.first)
        let start = try OfflineWorkoutWireCoding.decode(PhoneMessage.self, from: data)
        #expect(start.scope == harness.scope)
        #expect(start.senderDeviceId == "phone")
        #expect(start.snapshot.attempt.attemptId == started.attempt.attemptId)
        #expect(start.operations.first?.payload.confirmedVacationRevision == 8)
        let peer = OfflineWorkoutStore(
            scope: harness.scope, localDeviceId: "watch", storage: OfflineWorkoutMemoryStorage()
        )
        _ = try await peer.storePackage(start.package)
        _ = try await peer.mergePeerAttempt(start.snapshot)
        let log = OfflineWorkoutOperation(
            operationId: "watch-log", workoutId: "workout-a", attemptId: started.attempt.attemptId,
            writerDeviceId: start.senderDeviceId, writerGeneration: 1, localSequence: 2, kind: .logSet,
            payload: .init(exerciseId: "bench", setId: "bench-1", actualReps: 7, actualWeight: 92.5, status: .completed),
            clientTimestamp: harness.now, originDeviceId: "watch"
        )
        let request = try OfflineWorkoutWireCoding.encode(
            WatchMessage(scope: harness.scope, senderDeviceId: "watch", operations: [log])
        )
        for _ in 0..<2 {
            let reply = await harness.coordinator.handleOfflineWatchMessage([WCMessageKey.offlineOperations: request])
            #expect(reply["received"] as? Bool == true)
        }
        let updated = try await harness.store.attemptSnapshot(attemptId: started.attempt.attemptId)
        #expect(updated.operations.count == 2)
        #expect(updated.projection.set(withId: "bench-1")?.actualReps == 7)
        #expect(updated.projection.set(withId: "bench-1")?.actualWeight == 92.5)
        #expect(!updated.isFullySynced)
        #expect(harness.coordinator.connectedWatchId == "watch")
    }
}
