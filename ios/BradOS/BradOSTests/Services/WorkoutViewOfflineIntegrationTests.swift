import Foundation
import Testing
import BradOSCore
@testable import Brad_OS

@MainActor
@Suite("WorkoutView offline integration")
struct WorkoutViewOfflineIntegrationTests {
    private func makeView(harness: CoordinatorHarness) throws -> WorkoutView {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let stateManager = WorkoutStateManager(userDefaults: defaults)
        let restTimer = RestTimerManager(
            stateManager: stateManager,
            userDefaults: defaults,
            clock: { harness.now },
            notificationScheduler: NoopOfflineRestScheduler(),
            completionCuePlayer: NoopOfflineRestCuePlayer()
        )
        let watchController = WatchWorkoutController(
            defaults: defaults,
            session: CoordinatorTestWatchSession()
        )
        let publisher = OfflineTestLiveActivityPublisher()
        harness.coordinator.restTimer = restTimer
        harness.coordinator.liveActivityPublisher = publisher
        let viewState = WorkoutViewState()
        return WorkoutView(
            workoutId: "workout-a",
            dependencies: WorkoutViewDependencies(
                appState: nil,
                apiClient: MockAPIClient(),
                watchWorkoutController: watchController,
                stateManager: stateManager,
                restTimer: restTimer,
                liveActivityPublisher: publisher,
                viewState: viewState,
                offlineCoordinator: harness.coordinator
            )
        )
    }

    @Test("A set logged on iPhone starts rest after Watch handoff", arguments: [false, true])
    func startsRestAfterHandoff(screenAlreadyOpen: Bool) async throws {
        let harness = try await CoordinatorHarness.make()
        let prepared = try await harness.seedPackage()
        let view = try makeView(harness: harness)
        if screenAlreadyOpen {
            view.stateManager.initializeForWorkout(workoutId: "workout-b")
            view.stateManager.updatePendingEdit(setId: "other", weight: 75, reps: 5)
            await view.loadWorkout()
            #expect(view.workout?.status == .pending)
        }

        let transfer = try await harness.makeWatchHandoff(package: prepared.package)
        let reply = await harness.coordinator.handleOfflineWatchMessage([
            WCMessageKey.offlineHandoff: try OfflineWorkoutWireCoding.encode(transfer)
        ])
        try #require(reply["received"] as? Bool == true)
        _ = try await harness.coordinator.addSet(workoutId: "workout-a", exerciseId: "bench")
        if screenAlreadyOpen {
            await view.refreshVerifiedWorkoutState()
        } else {
            await view.loadWorkout()
        }
        #expect(view.workout?.status == .inProgress)
        #expect(!view.isOfflineReadOnly)
        #expect(view.stateManager.currentState?.workoutId == "workout-a")
        let exercise = try #require(view.workout?.exercises?.first)
        let set = try #require(exercise.sets.first)
        await view.logSet(set, exercise: exercise)

        #expect(view.workout?.exercises?.first?.sets.first?.status == .completed)
        #expect(view.workout?.hasFinishedSets == false)
        #expect(view.restTimer.isActive(forWorkoutId: "workout-a"))
        #expect(view.restTimer.remainingSeconds == 120)
        let timer = try #require(view.stateManager.getTimerState(forWorkoutId: "workout-a"))
        #expect(timer.setNumber == 1)
        await view.refreshVerifiedWorkoutState()
        #expect(view.restTimer.activeState?.id == timer.id)
        if screenAlreadyOpen {
            let other = try #require(view.stateManager.loadState(for: "workout-b"))
            #expect(other.pendingEdits["other"]?.weight == 75)
            #expect(other.sets.isEmpty)
            #expect(other.activeTimer == nil)
        }
    }

    @Test("A delayed Watch set drives all displays before the iPhone workout is opened")
    func watchRestWithoutWorkoutView() async throws {
        let harness = try await CoordinatorHarness.make()
        let prepared = try await harness.seedPackage()
        let view = try makeView(harness: harness)
        let publisher = try #require(harness.coordinator.liveActivityPublisher as? OfflineTestLiveActivityPublisher)
        let watch = OfflineWorkoutStore(
            scope: harness.scope, localDeviceId: "watch", storage: OfflineWorkoutMemoryStorage(),
            nowProvider: { harness.now }
        )
        _ = try await watch.storePackage(prepared.package)
        let started = try await watch.startAttempt(workoutId: "workout-a")
        let attemptId = started.snapshot.attempt.attemptId
        _ = try await watch.recordLocalOperation(attemptId: attemptId, draft: .init(
            kind: .addSet,
            payload: .init(
                exerciseId: "bench", newSetId: "bench-2", newSetNumber: 2,
                targetReps: 8, targetWeight: 100, sourceSetId: "bench-1"
            )
        ))
        let logged = try await watch.recordLocalOperation(attemptId: attemptId, draft: .init(
            kind: .logSet,
            payload: .init(exerciseId: "bench", setId: "bench-1", actualReps: 8, actualWeight: 100, status: .completed),
            clientTimestamp: harness.now.addingTimeInterval(-35)
        ))
        let batch = WatchTestBatch(scope: harness.scope, snapshot: logged.snapshot, operations: logged.snapshot.operations)
        let message = [WCMessageKey.offlineOperations: try OfflineWorkoutWireCoding.encode(batch)]
        let reply = await harness.coordinator.handleOfflineWatchMessage(message)
        let data = try #require(reply[WCMessageKey.restTimerEvent] as? Data)
        let confirmed = try JSONDecoder().decode(RestTimerSnapshot.self, from: data)
        let timer = try #require(view.restTimer.activeState)
        #expect(timer.deadline == harness.now.addingTimeInterval(85))
        #expect(confirmed.sourceOperationId == logged.operation.operationId)
        #expect(confirmed.timer == timer)
        #expect(publisher.lastSnapshot == confirmed)
        #expect(publisher.lastWorkout?.exercises?.first?.sets.first?.status == .completed)
        _ = await harness.coordinator.handleOfflineWatchMessage(message)
        #expect(view.restTimer.latestSnapshot == confirmed)
        let handoff = try await watch.beginHandoff(attemptId: attemptId, toDeviceId: "phone")
        let transfer = try await watch.handoffTransfer(handoffId: handoff.handoffId, attemptId: attemptId)
        let handoffReply = await harness.coordinator.handleOfflineWatchMessage([
            WCMessageKey.offlineHandoff: try OfflineWorkoutWireCoding.encode(transfer)
        ])
        #expect(handoffReply["received"] as? Bool == true)
        #expect(view.restTimer.latestSnapshot == confirmed)
        view.restTimer.dismiss()
        await harness.coordinator.refreshFromStore()
        #expect(!view.restTimer.isActive)
        #expect(view.restTimer.latestSnapshot.sourceOperationId == logged.operation.operationId)
    }

    @Test("loads, starts, logs a set, starts rest and completes locally")
    func drivesOfflineWorkoutFromView() async throws {
        let harness = try await CoordinatorHarness.make()
        try await harness.seedPackage()
        let view = try makeView(harness: harness)
        let stateManager = view.stateManager
        let restTimer = view.restTimer
        await view.loadWorkout()
        #expect(view.workout?.id == "workout-a")
        #expect(view.workout?.status == .pending)
        #expect(view.workout?.exercises?.first?.sets.first?.targetWeight == 100)

        await view.startWorkout()
        #expect(view.workout?.status == .inProgress)
        let started = try await harness.store.activeAttempt(forWorkoutId: "workout-a")
        let startedAttempt = try #require(started)
        #expect(startedAttempt.attempt.status == .active)
        #expect(stateManager.currentState?.workoutId == "workout-a")

        let exercise = try #require(view.workout?.exercises?.first)
        let set = try #require(exercise.sets.first)
        // The last set dismisses rest. Add another so both transitions are exercised.
        _ = try await harness.coordinator.addSet(workoutId: "workout-a", exerciseId: exercise.exerciseId)
        await view.logSet(set, exercise: exercise)

        let loggedSet = try #require(view.workout?.exercises?.first?.sets.first)
        #expect(loggedSet.status == .completed)
        #expect(loggedSet.actualReps == 8)
        #expect(loggedSet.actualWeight == 100)
        #expect(restTimer.isActive(forWorkoutId: "workout-a"))
        let afterLog = try await harness.store.attemptSnapshot(
            attemptId: startedAttempt.attempt.attemptId
        )
        #expect(afterLog.operations.contains { $0.kind == .logSet })
        #expect(afterLog.attempt.status == .active)

        let updated = try #require(view.workout?.exercises?.first)
        let remaining = try #require(updated.sets.last)
        #expect(remaining.id != set.id)
        await view.logSet(remaining, exercise: updated)
        #expect(!restTimer.isActive(forWorkoutId: "workout-a"))
        await view.completeWorkout(confirmedRemainingSets: false)
        #expect(view.workout?.status == .completed)
        #expect(view.error == nil)
        let completed = try await harness.store.attemptSnapshot(
            attemptId: startedAttempt.attempt.attemptId
        )
        #expect(completed.attempt.status == .completedLocally)
        #expect(completed.operations.last?.kind == .complete)
        #expect(harness.healthRecorder.calls.count == 1)
        #expect(!restTimer.isActive(forWorkoutId: "workout-a"))
    }
}

@MainActor
private final class NoopOfflineRestScheduler: RestTimerNotificationScheduling {
    func schedule(deadline: Date, now: Date, timerID: UUID) {}
    func cancel() {}
    func canMakeSound(completion: @escaping @MainActor (Bool) -> Void) { completion(false) }
}

@MainActor
private final class NoopOfflineRestCuePlayer: RestTimerCompletionCuePlaying {
    func playCompletionCue() {}
}

private struct WatchTestBatch: Encodable {
    let scope: OfflineWorkoutScope
    let senderDeviceId = "watch"
    let snapshot: OfflineWorkoutAttemptSnapshot
    let operations: [OfflineWorkoutOperation]
}

@MainActor
private final class OfflineTestLiveActivityPublisher: WorkoutLiveActivityPublishing {
    var lastSnapshot: RestTimerSnapshot?
    var lastWorkout: Workout?

    func scheduleReconciliation(
        workout: Workout,
        restTimerSnapshot: RestTimerSnapshot,
        verifiedAt: Date
    ) {
        lastWorkout = workout
        lastSnapshot = restTimerSnapshot
    }

    func scheduleUnavailable(forWorkoutId workoutId: String, requestedAt: Date) {}
}
