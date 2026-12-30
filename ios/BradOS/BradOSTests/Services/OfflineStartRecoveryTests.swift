import Foundation
import Testing
import BradOSCore
@testable import Brad_OS

@MainActor
@Suite("Watch start recovery")
struct OfflineStartRecoveryTests {
    @Test("A refresh before handoff retains the exact plan the Watch started")
    func refreshedBeforeHandoff() async throws {
        let harness = try await CoordinatorHarness.make()
        let original = try await harness.seedPackage()
        let next = try OfflineWorkoutTestFixtures.makePrepared(
            scope: harness.scope, now: harness.now.addingTimeInterval(86_400), packageId: "new-package"
        )
        harness.api.setScheduleResult(.success([OfflineWorkoutTestFixtures.makeScheduleWorkout(now: harness.now)]))
        harness.api.setPrepareResult(.success(next))
        await harness.coordinator.prefetchUpcomingWorkouts(now: next.package.generatedAt)
        #expect(harness.coordinator.packagesByWorkoutId["workout-a"]?.package == next.package)
        let id = try await receiveHandoff(original, harness: harness)
        harness.configureAcceptingServer()
        await harness.coordinator.replayPending()
        let call = try #require(harness.api.recordedSubmitCalls().first)
        #expect(call.preparedPackage == original.serverPackage)
        #expect(call.operations.first?.writerDeviceId == "watch")
        #expect(try await harness.store.attemptSnapshot(attemptId: id).pendingServerOperationIds.isEmpty)
    }

    @Test("Retry recovers a legacy blocked start and replays the original actions once")
    func retryMissingPackage() async throws {
        let harness = try await CoordinatorHarness.make()
        let (original, local) = try await blockedWorkout(harness)
        let next = try OfflineWorkoutTestFixtures.makePrepared(
            scope: harness.scope, now: harness.now.addingTimeInterval(60), packageId: "new-package"
        )
        harness.api.setPrepareResult(.success(next))
        harness.configureAcceptingServer()
        await harness.coordinator.retryPending()
        await harness.coordinator.retryPending()
        let calls = harness.api.recordedSubmitCalls()
        #expect(calls.first?.preparedPackage == original.serverPackage)
        #expect(calls.flatMap(\.operations) == local.operations)
        #expect(calls.map(\.expectedRevision) == [0, 1, 2])
        let synced = try await harness.store.attemptSnapshot(attemptId: local.attempt.attemptId)
        #expect(synced.isFullySynced)
        #expect(synced.localSummary == local.localSummary)
    }

    @Test("A scoped server receipt unblocks an already recovered workout without resubmitting its start")
    func existingReceipt() async throws {
        let harness = try await CoordinatorHarness.make()
        let (_, local) = try await blockedWorkout(harness)
        let first = try #require(local.operations.first)
        let response = try OfflineWorkoutTestFixtures.acceptingSubmitHandler(now: harness.now)(
            first.workoutId, [first], 0
        )
        harness.api.setReceiptResult(.success(try #require(response.results.first?.receipt)))
        harness.configureAcceptingServer()
        await harness.coordinator.replayPending()
        #expect(harness.api.recordedSubmitCalls().map(\.expectedRevision) == [1, 2])
        #expect(try await harness.store.attemptSnapshot(attemptId: first.attemptId).isFullySynced)
    }

    @Test("A different plan cannot silently replace a missing Watch plan")
    func rejectMismatchedPlan() async throws {
        let harness = try await CoordinatorHarness.make()
        let (_, local) = try await blockedWorkout(harness)
        let changed = OfflineWorkoutTestFixtures.makeServerPackage(
            now: harness.now, packageId: "different", targetReps: 10
        )
        let other = try ServerOfflineWorkoutMapper.prepare(.init(package: changed), scope: harness.scope)
        harness.api.setPrepareResult(.success(other))
        harness.configureAcceptingServer()
        await harness.coordinator.retryPending()
        #expect(harness.api.recordedSubmitCalls().isEmpty)
        let pending = try await harness.store.attemptSnapshot(attemptId: local.attempt.attemptId)
        #expect(pending.localSummary == local.localSummary)
        #expect(!pending.isFullySynced)
        #expect(!pending.unresolvedConflicts.isEmpty)
    }

    @Test("Frequent refreshes reuse the same plan when the server revision is unchanged")
    func reuseUnchangedPlan() async throws {
        let harness = try await CoordinatorHarness.make()
        let original = try await harness.seedPackage()
        let fresh = try OfflineWorkoutTestFixtures.makePrepared(
            scope: harness.scope, now: harness.now.addingTimeInterval(60), packageId: "updated-timestamp"
        )
        harness.api.setPrepareResult(.success(fresh))
        let cached = try await harness.coordinator.prepareAndCache(
            workoutId: "workout-a", timeZone: "America/New_York", scope: harness.scope
        )
        #expect(cached.serverPackage == original.serverPackage)
    }

    @Test("Permanent validation errors stay blocked when the original server package exists")
    func unrelatedBlock() async throws {
        let harness = try await CoordinatorHarness.make()
        let (original, local) = try await blockedWorkout(harness)
        try harness.preparedPackageStore.save(original.serverPackage, scope: harness.scope)
        harness.configureAcceptingServer()
        await harness.coordinator.retryPending()
        #expect(harness.api.recordedSubmitCalls().isEmpty)
        let pending = try await harness.store.attemptSnapshot(attemptId: local.attempt.attemptId)
        #expect(pending.pendingServerOperationIds == local.pendingServerOperationIds)
    }

    @Test("A receipt from another attempt cannot skip the start")
    func mismatchedReceipt() async throws {
        let harness = try await CoordinatorHarness.make()
        let (_, local) = try await blockedWorkout(harness)
        let first = try #require(local.operations.first)
        harness.api.setReceiptResult(.success(OfflineWorkoutReceipt(
            operationId: first.operationId, workoutId: first.workoutId, attemptId: "different",
            status: .accepted, serverRevision: 1, acceptedAt: harness.now, effects: [], isTerminal: false
        )))
        harness.configureAcceptingServer()
        await harness.coordinator.retryPending()
        #expect(harness.api.recordedSubmitCalls().isEmpty)
        #expect(harness.api.recordedPrepareCalls().isEmpty)
        let pending = try await harness.store.attemptSnapshot(attemptId: first.attemptId)
        #expect(pending.receipts.isEmpty)
        #expect(pending.localSummary == local.localSummary)
    }

    private func blockedWorkout(
        _ harness: CoordinatorHarness
    ) async throws -> (PreparedOfflineWorkout, OfflineWorkoutAttemptSnapshot) {
        let original = try OfflineWorkoutTestFixtures.makePrepared(scope: harness.scope, now: harness.now)
        let id = try await receiveHandoff(original, harness: harness)
        _ = try await harness.coordinator.logSet(
            workoutId: "workout-a", setId: "bench-1", exerciseId: "bench", reps: 8, weight: 105
        )
        let local = try await harness.coordinator.completeWorkout(
            workoutId: "workout-a", confirmedRemainingSets: false
        )
        let first = try #require(local.operations.first)
        try await harness.store.recordTransportFailure(
            operationId: first.operationId, attemptId: id, failure: .permanentValidation
        )
        await harness.coordinator.refreshFromStore()
        return (original, local)
    }

    private func receiveHandoff(_ plan: PreparedOfflineWorkout, harness: CoordinatorHarness) async throws -> String {
        let now = harness.now
        let watch = OfflineWorkoutStore(
            scope: harness.scope, localDeviceId: "watch", storage: OfflineWorkoutMemoryStorage(), nowProvider: { now }
        )
        try await watch.storePackage(plan.package)
        let start = try await watch.startAttempt(workoutId: plan.package.workoutId)
        let id = start.snapshot.attempt.attemptId
        let handoff = try await watch.beginHandoff(attemptId: id, toDeviceId: "phone")
        let transfer = try await watch.handoffTransfer(handoffId: handoff.handoffId, attemptId: id)
        let reply = await harness.coordinator.handleOfflineWatchMessage([
            WCMessageKey.offlineHandoff: try OfflineWorkoutWireCoding.encode(transfer)
        ])
        try #require(reply["received"] as? Bool == true)
        return id
    }
}
