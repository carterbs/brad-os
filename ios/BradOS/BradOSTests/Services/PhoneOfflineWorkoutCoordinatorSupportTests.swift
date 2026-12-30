import Foundation
import Testing
import BradOSCore
@testable import Brad_OS

@MainActor
@Suite("Phone offline workout support flows")
struct PhoneOfflineWorkoutCoordinatorSupportTests {
    @Test("Watch operations receive durable peer custody, not server confirmation")
    func acceptsWatchOperationsAsPeerCustodyOnly() async throws {
        let harness = try await CoordinatorHarness.make()
        let prepared = try await harness.seedPackage()
        let remoteAttemptId = "watch-attempt"
        let start = OfflineWorkoutOperation(
            operationId: "watch-start",
            workoutId: "workout-a",
            attemptId: remoteAttemptId,
            writerDeviceId: "watch",
            writerGeneration: 1,
            localSequence: 1,
            kind: .start,
            payload: .init(startedAt: harness.now),
            clientTimestamp: harness.now
        )
        let attempt = OfflineWorkoutAttempt(
            attemptId: remoteAttemptId,
            workoutId: "workout-a",
            packageId: prepared.package.packageId,
            packageHash: try prepared.package.computeContentDigest(),
            planRevision: prepared.package.planRevision,
            scope: harness.scope,
            startedByDeviceId: "watch",
            startedAt: harness.now,
            lastAcceptedSequence: 1
        )
        let custody = OfflineWorkoutCustody(
            scope: harness.scope,
            workoutId: "workout-a",
            attemptId: remoteAttemptId,
            ownerDeviceId: "watch",
            writerGeneration: 1,
            lastAcceptedSequence: 1,
            updatedAt: harness.now
        )
        let projection = OfflineWorkoutAttemptProjection(
            attemptId: remoteAttemptId,
            workoutId: "workout-a",
            status: .active,
            exerciseOrder: ["bench"],
            exercises: [],
            startedAt: harness.now,
            lastOperationSequence: 1,
            updatedAt: harness.now
        )
        let remote = OfflineWorkoutAttemptSnapshot(
            attempt: attempt,
            custody: custody,
            operations: [start],
            deliveries: [start.operationId: OfflineWorkoutDeliveryRecord(operationId: start.operationId)],
            projection: projection
        )
        _ = try await harness.store.mergePeerAttempt(remote)

        let log = OfflineWorkoutOperation(
            operationId: "watch-log",
            workoutId: "workout-a",
            attemptId: remoteAttemptId,
            writerDeviceId: "watch",
            writerGeneration: 1,
            localSequence: 2,
            causalParentId: start.operationId,
            kind: .logSet,
            payload: .init(
                exerciseId: "bench",
                setId: "bench-1",
                actualReps: 8,
                actualWeight: 100,
                status: .completed
            ),
            clientTimestamp: harness.now.addingTimeInterval(60)
        )
        let encoded = try OfflineWorkoutWireCoding.encode([log])

        let reply = await harness.coordinator.handleOfflineWatchMessage([
            WCMessageKey.offlineOperations: encoded
        ])

        #expect(reply["received"] as? Bool == true)
        let custodyData = try #require(reply[WCMessageKey.offlineCustody] as? Data)
        let acknowledgement = try OfflineWorkoutWireCoding.decode(
            OfflineWorkoutPeerAcknowledgement.self,
            from: custodyData
        )
        #expect(acknowledgement.highWaterSequence == 2)
        #expect(acknowledgement.writerDeviceId == "watch")
        let snapshot = try await harness.store.attemptSnapshot(attemptId: remoteAttemptId)
        #expect(snapshot.operations.contains { $0.operationId == "watch-log" })
        #expect(snapshot.deliveries["watch-log"]?.state == .peerCustodyAccepted)
        #expect(snapshot.isFullySynced == false)
        #expect(harness.coordinator.syncStatus(for: snapshot) == .syncPending)
    }

    @Test("Watch handoff transfers writer custody to the phone")
    func acceptsWatchHandoff() async throws {
        let harness = try await CoordinatorHarness.make()
        let prepared = try await harness.seedPackage()
        let watchStore = OfflineWorkoutStore(
            scope: harness.scope,
            localDeviceId: "watch",
            storage: OfflineWorkoutMemoryStorage(),
            nowProvider: { harness.now }
        )
        _ = try await watchStore.storePackage(prepared.package)
        let started = try await watchStore.startAttempt(workoutId: "workout-a")
        let handoff = try await watchStore.beginHandoff(
            attemptId: started.snapshot.attempt.attemptId,
            toDeviceId: "phone"
        )
        let transfer = try await watchStore.handoffTransfer(
            handoffId: handoff.handoffId,
            attemptId: started.snapshot.attempt.attemptId
        )
        let encoded = try OfflineWorkoutWireCoding.encode(transfer)

        let reply = await harness.coordinator.handleOfflineWatchMessage([
            WCMessageKey.offlineHandoff: encoded
        ])

        #expect(reply["received"] as? Bool == true)
        let ackData = try #require(reply[WCMessageKey.offlineCustody] as? Data)
        let acknowledgement = try OfflineWorkoutWireCoding.decode(
            OfflineWorkoutCustodyAcknowledgement.self,
            from: ackData
        )
        #expect(acknowledgement.ownerDeviceId == "phone")
        #expect(acknowledgement.writerGeneration == 2)
        let snapshot = try await harness.store.attemptSnapshot(
            attemptId: started.snapshot.attempt.attemptId
        )
        #expect(snapshot.custody.ownerDeviceId == "phone")
        #expect(snapshot.custody.writerGeneration == 2)
        #expect(snapshot.custody.state == .active)
        #expect(harness.coordinator.activeAttempt(forWorkoutId: "workout-a") != nil)
    }

    @Test("HealthKit denial leaves the completed local workout and retry state intact")
    func healthKitDenialPreservesLocalWorkout() async throws {
        let harness = try await CoordinatorHarness.make(
            healthResult: .failure(PhoneWorkoutHealthRecorderError.authorizationDenied)
        )
        try await harness.seedPackage()
        _ = try await harness.coordinator.startWorkout(workoutId: "workout-a")
        _ = try await harness.coordinator.logSet(
            workoutId: "workout-a",
            setId: "bench-1",
            exerciseId: "bench",
            reps: 8,
            weight: 100
        )
        let completed = try await harness.coordinator.completeWorkout(
            workoutId: "workout-a",
            confirmedRemainingSets: false
        )

        #expect(completed.attempt.status == .completedLocally)
        let effect = try #require(
            harness.coordinator.healthEffect(forAttemptId: completed.attempt.attemptId)
        )
        #expect(effect.state == .failed)
        #expect(effect.errorCategory == "authorizationDenied")
        #expect(harness.coordinator.workoutForDisplay(workoutId: "workout-a")?.status == .completed)
    }

    @Test("missing offline package blocks start without inventing targets")
    func missingPackageBlocksStart() async throws {
        let harness = try await CoordinatorHarness.make()
        harness.api.setPrepareResult(.failure(URLError(.notConnectedToInternet)))

        await #expect(throws: Error.self) {
            _ = try await harness.coordinator.startWorkout(workoutId: "workout-a")
        }
        #expect(harness.coordinator.activeAttempt(forWorkoutId: "workout-a") == nil)
        let attempts = try await harness.store.attempts()
        #expect(attempts.isEmpty)
    }

    @Test("failed refresh keeps previously downloaded package available")
    func failedRefreshRetainsCachedPackage() async throws {
        let harness = try await CoordinatorHarness.make()
        try await harness.seedPackage()
        harness.api.setScheduleResult(.failure(URLError(.notConnectedToInternet)))

        await harness.coordinator.prefetchUpcomingWorkouts(now: harness.now)

        #expect(harness.coordinator.packagesByWorkoutId["workout-a"]?.package.packageId == "package-a-1234")
        #expect(harness.coordinator.lastErrorMessage != nil)
        #expect(harness.coordinator.workoutForDisplay(workoutId: "workout-a")?.status == .pending)
    }

    @Test("failed prepare during refresh keeps the previous package for that workout")
    func failedPrepareRetainsPreviousPackage() async throws {
        let harness = try await CoordinatorHarness.make()
        try await harness.seedPackage()
        let workout = OfflineWorkoutTestFixtures.makeScheduleWorkout(now: harness.now)
        harness.api.setScheduleResult(.success([workout]))
        harness.api.setPrepareResult(.failure(URLError(.timedOut)))

        await harness.coordinator.prefetchUpcomingWorkouts(now: harness.now)

        #expect(harness.coordinator.packagesByWorkoutId["workout-a"]?.package.packageId == "package-a-1234")
        let raw = try harness.preparedPackageStore.package(
            packageId: "package-a-1234",
            workoutId: "workout-a",
            scope: harness.scope
        )
        #expect(raw != nil)
        #expect(harness.coordinator.lastErrorMessage != nil)
    }
}
