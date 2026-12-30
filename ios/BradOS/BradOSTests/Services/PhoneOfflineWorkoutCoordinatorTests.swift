import Foundation
import Testing
import BradOSCore
@testable import Brad_OS

@MainActor
@Suite("Phone offline workout coordinator")
struct PhoneOfflineWorkoutCoordinatorTests {
    @Test("prefetch stores the package and sends it to a reachable Watch")
    func prefetchStoresAndSendsPackage() async throws {
        let watchSession = CoordinatorTestWatchSession()
        watchSession.activationState = .activated
        watchSession.isReachable = true
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let watchController = WatchWorkoutController(defaults: defaults, session: watchSession)
        watchController.watchConnectionDidChange()
        let harness = try await CoordinatorHarness.make(watchController: watchController)
        let workout = OfflineWorkoutTestFixtures.makeScheduleWorkout(now: harness.now)
        let prepared = try OfflineWorkoutTestFixtures.makePrepared(
            scope: harness.scope,
            now: harness.now
        )
        harness.api.setScheduleResult(.success([workout]))
        harness.api.setPrepareResult(.success(prepared))

        await harness.coordinator.prefetchUpcomingWorkouts(now: harness.now)

        let scheduleCall = try #require(harness.api.recordedScheduleCalls().first)
        #expect(scheduleCall.startDate == localDate(harness.now))
        #expect(scheduleCall.endDate == localDate(harness.now.addingTimeInterval(14 * 86_400)))
        #expect(harness.api.recordedPrepareCalls() == ["workout-a"])
        #expect(harness.coordinator.packagesByWorkoutId["workout-a"]?.package.packageId == "package-a-1234")
        let raw = try harness.preparedPackageStore.package(
            packageId: "package-a-1234",
            workoutId: "workout-a",
            scope: harness.scope
        )
        #expect(raw?.planDayName == "Lower A")
        let packageData = try #require(watchSession.messages.compactMap {
            $0[WCMessageKey.offlinePackage] as? Data
        }.last)
        let sentEnvelope = try OfflineWorkoutWireCoding.decode(
            SentPackageEnvelope.self,
            from: packageData
        )
        #expect(sentEnvelope.senderDeviceId == "phone")
        let sentPackage = try #require(sentEnvelope.packages.first)
        #expect(sentPackage.packageId == "package-a-1234")
    }

    @Test("offline start, log and complete replay once in causal revision order")
    func replaysCompleteWorkflowInOrder() async throws {
        let harness = try await CoordinatorHarness.make()
        try await harness.seedPackage()
        harness.configureAcceptingServer()

        let started = try await harness.coordinator.startWorkout(workoutId: "workout-a")
        #expect(started.attempt.status == .active)
        #expect(started.operations.map(\.kind) == [.start])
        #expect(harness.coordinator.syncStatus(for: started) == .syncPending)

        let logged = try await harness.coordinator.logSet(
            workoutId: "workout-a",
            setId: "bench-1",
            exerciseId: "bench",
            reps: 9,
            weight: 105
        )
        let loggedSet = try #require(logged.projection.set(withId: "bench-1"))
        #expect(loggedSet.status == .completed)
        #expect(loggedSet.actualReps == 9)
        #expect(loggedSet.actualWeight == 105)

        let completed = try await harness.coordinator.completeWorkout(
            workoutId: "workout-a",
            confirmedRemainingSets: false
        )
        #expect(completed.attempt.status == .completedLocally)
        #expect(harness.healthRecorder.calls.count == 1)
        #expect(harness.coordinator.healthEffect(forAttemptId: completed.attempt.attemptId)?.state == .completed)
        let operationIds = completed.operations.map(\.operationId)

        await harness.coordinator.replayPending()

        let calls = harness.api.recordedSubmitCalls()
        #expect(calls.count == 3)
        #expect(calls.map(\.expectedRevision) == [0, 1, 2])
        #expect(calls.flatMap { $0.operations.map(\.operationId) } == operationIds)
        #expect(calls.flatMap { $0.operations.map(\.kind) } == [.start, .logSet, .complete])
        let synced = try await harness.store.attemptSnapshot(attemptId: completed.attempt.attemptId)
        #expect(synced.isFullySynced)
        #expect(synced.attempt.status == .completedSynced)
        #expect(harness.coordinator.syncStatus(for: synced) == .synced)
        #expect(harness.coordinator.pendingWorkoutOverlays.isEmpty)
        #expect(harness.coordinator.historyOverlay.isEmpty)
        #expect(harness.healthRecorder.calls.count == 1)

        await harness.coordinator.replayPending()
        #expect(harness.api.recordedSubmitCalls().count == 3)
    }

    @Test("transport failure keeps the accepted set and retries the same operation identity")
    func retainsLocalWorkAfterTransportFailure() async throws {
        let harness = try await CoordinatorHarness.make()
        try await harness.seedPackage()
        harness.api.setSubmitHandler { _, _, _ in
            throw URLError(.notConnectedToInternet)
        }

        _ = try await harness.coordinator.startWorkout(workoutId: "workout-a")
        let logged = try await harness.coordinator.logSet(
            workoutId: "workout-a",
            setId: "bench-1",
            exerciseId: "bench",
            reps: 7,
            weight: 95
        )
        let completed = try await harness.coordinator.completeWorkout(
            workoutId: "workout-a",
            confirmedRemainingSets: false
        )
        await harness.coordinator.replayPending()

        let afterFailure = try await harness.store.attemptSnapshot(
            attemptId: completed.attempt.attemptId
        )
        let set = try #require(afterFailure.projection.set(withId: "bench-1"))
        #expect(set.status == .completed)
        #expect(set.actualReps == 7)
        #expect(set.actualWeight == 95)
        #expect(afterFailure.attempt.status == .completedLocally)
        #expect(!afterFailure.pendingServerOperationIds.isEmpty)
        #expect(harness.coordinator.syncStatus(for: afterFailure) == .syncPending)
        let firstOperationId = try #require(afterFailure.operations.first?.operationId)
        let firstCallOperationId = try #require(
            harness.api.recordedSubmitCalls().first?.operations.first?.operationId
        )
        #expect(firstCallOperationId == firstOperationId)
        #expect(logged.operations.count == 2)

        harness.configureAcceptingServer()
        await harness.coordinator.retryPending()

        let retried = harness.api.recordedSubmitCalls().dropFirst()
        #expect(retried.first?.operations.first?.operationId == firstOperationId)
        let synced = try await harness.store.attemptSnapshot(attemptId: completed.attempt.attemptId)
        #expect(synced.isFullySynced)
        #expect(harness.healthRecorder.calls.count == 1)
    }

    @Test("server conflict preserves local actuals and requires explicit review")
    func preservesLocalWorkOnServerConflict() async throws {
        let harness = try await CoordinatorHarness.make()
        try await harness.seedPackage()
        let accepting = OfflineWorkoutTestFixtures.acceptingSubmitHandler(now: harness.now)
        var callCount = 0
        harness.api.setSubmitHandler { workoutId, operations, expectedRevision in
            callCount += 1
            if callCount == 1 {
                return try accepting(workoutId, operations, expectedRevision)
            }
            let operation = try #require(operations.first)
            let conflict = OfflineWorkoutConflict(
                code: .competingSetValues,
                message: "Another device recorded a different value",
                workoutId: workoutId,
                attemptId: operation.attemptId,
                operationId: operation.operationId,
                detectedAt: harness.now
            )
            let receipt = OfflineWorkoutReceipt(
                operationId: operation.operationId,
                workoutId: workoutId,
                attemptId: operation.attemptId,
                status: .conflict,
                conflict: conflict
            )
            return OfflineWorkoutOperationsResponse(
                workoutId: workoutId,
                attemptId: operation.attemptId,
                serverRevision: expectedRevision,
                results: [
                    OfflineWorkoutOperationResult(
                        operationId: operation.operationId,
                        status: .conflict,
                        receipt: receipt,
                        errorCode: "competing_set_values",
                        errorMessage: conflict.message
                    )
                ]
            )
        }

        _ = try await harness.coordinator.startWorkout(workoutId: "workout-a")
        let logged = try await harness.coordinator.logSet(
            workoutId: "workout-a",
            setId: "bench-1",
            exerciseId: "bench",
            reps: 9,
            weight: 105
        )
        await harness.coordinator.replayPending()

        let snapshot = try await harness.store.attemptSnapshot(attemptId: logged.attempt.attemptId)
        let set = try #require(snapshot.projection.set(withId: "bench-1"))
        #expect(set.actualReps == 9)
        #expect(set.actualWeight == 105)
        #expect(snapshot.attempt.status == .needsReview)
        #expect(snapshot.unresolvedConflicts.count == 1)
        #expect(snapshot.unresolvedConflicts.first?.code == .competingSetValues)
        #expect(harness.coordinator.syncStatus(for: snapshot) == .needsReview)
        #expect(!harness.coordinator.unresolvedConflicts.isEmpty)
    }

    @Test("changing API scope quarantines pending workouts without cross-environment replay")
    func quarantinesPendingWorkAcrossScopes() async throws {
        let harness = try await CoordinatorHarness.make()
        try await harness.seedPackage()
        _ = try await harness.coordinator.startWorkout(workoutId: "workout-a")
        let production = try OfflineWorkoutTestFixtures.makeScope(
            "https://api.example.test/api/prod"
        )

        await harness.coordinator.activate(scope: production)

        #expect(harness.coordinator.scopeNotice != nil)
        #expect(harness.coordinator.attemptsByWorkoutId.isEmpty)
        #expect(harness.coordinator.packagesByWorkoutId.isEmpty)
        let quarantined = try await harness.store.quarantinedScopes()
        #expect(quarantined.contains(harness.scope))
        await harness.coordinator.replayPending()
        #expect(harness.api.recordedSubmitCalls().isEmpty)

        await harness.coordinator.activate(scope: harness.scope)
        #expect(harness.coordinator.attemptsByWorkoutId["workout-a"]?.isEmpty == false)
    }

    @Test("double start and double set log do not create duplicate operations")
    func deduplicatesDoubleTaps() async throws {
        let harness = try await CoordinatorHarness.make()
        try await harness.seedPackage()

        let firstStart = try await harness.coordinator.startWorkout(workoutId: "workout-a")
        let secondStart = try await harness.coordinator.startWorkout(workoutId: "workout-a")
        #expect(firstStart.attempt.attemptId == secondStart.attempt.attemptId)
        let storedAttempts = try await harness.store.attempts()
        #expect(storedAttempts.count == 1)

        _ = try await harness.coordinator.logSet(
            workoutId: "workout-a",
            setId: "bench-1",
            exerciseId: "bench",
            reps: 8,
            weight: 100
        )
        await #expect(throws: Error.self) {
            _ = try await harness.coordinator.logSet(
                workoutId: "workout-a",
                setId: "bench-1",
                exerciseId: "bench",
                reps: 8,
                weight: 100
            )
        }
        let snapshot = try await harness.store.attemptSnapshot(attemptId: firstStart.attempt.attemptId)
        #expect(snapshot.operations.filter { $0.kind == .logSet }.count == 1)
        #expect(snapshot.operations.filter { $0.kind == .start }.count == 1)
    }

    @Test("legacy state migrates as unresolved data without fabricated operations")
    func migratesLegacyStateConservatively() async throws {
        let harness = try await CoordinatorHarness.make()
        let timer = StoredTimerState(
            startedAt: harness.now,
            targetSeconds: 90,
            exerciseId: "bench",
            exerciseName: "Bench Press",
            setNumber: 1
        )
        let state = StoredWorkoutState(
            workoutId: "workout-a",
            sets: [
                "bench-1": StoredSetState(actualReps: 9, actualWeight: 105, status: .completed)
            ],
            pendingEdits: ["bench-2": PendingEdit(weight: 110, reps: 8)],
            lastUpdated: harness.now,
            activeTimer: timer,
            currentExerciseId: "bench",
            exerciseOrder: ["row", "bench"]
        )

        await harness.coordinator.migrateLegacyStates([state])

        let draft = try #require(harness.coordinator.legacyDraft(forWorkoutId: "workout-a"))
        #expect(draft.sets["bench-1"]?.actualReps == 9)
        #expect(draft.sets["bench-1"]?.status == .completed)
        #expect(draft.pendingEdits["bench-2"]?.weight == 110)
        #expect(draft.activeTimer?.targetSeconds == 90)
        #expect(draft.exerciseOrder == ["row", "bench"])
        #expect(harness.coordinator.attemptsByWorkoutId.isEmpty)
        let attempts = try await harness.store.attempts()
        #expect(attempts.isEmpty)

        let baseWorkout = Workout(
            id: "workout-a",
            mesocycleId: "meso-a",
            planDayId: "day-a",
            weekNumber: 2,
            scheduledDate: harness.now,
            status: .inProgress,
            exercises: [
                WorkoutExercise(
                    exerciseId: "bench",
                    exerciseName: "Bench Press",
                    sets: [
                        WorkoutSet(
                            id: "bench-1", workoutId: "workout-a", exerciseId: "bench",
                            setNumber: 1, targetReps: 8, targetWeight: 100, status: .pending
                        )
                    ],
                    totalSets: 1,
                    completedSets: 0,
                    restSeconds: 120
                ),
                WorkoutExercise(
                    exerciseId: "row",
                    exerciseName: "Row",
                    sets: [],
                    totalSets: 0,
                    completedSets: 0,
                    restSeconds: 90
                )
            ]
        )
        let recovered = harness.coordinator.applyingLegacyDraft(draft, to: baseWorkout)
        #expect(recovered.exercises?.map(\.exerciseId) == ["row", "bench"])
        let recoveredSet = try #require(recovered.exercises?.last?.sets.first)
        #expect(recoveredSet.status == .completed)
        #expect(recoveredSet.actualReps == 9)
        #expect(recoveredSet.actualWeight == 105)
    }

    private func localDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = .current
        formatter.timeZone = .current
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}

private struct SentPackageEnvelope: Decodable {
    let senderDeviceId: String?
    let packages: [OfflineWorkoutPackage]
}
