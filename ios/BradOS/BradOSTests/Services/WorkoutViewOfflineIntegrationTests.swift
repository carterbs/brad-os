import Foundation
import Testing
import BradOSCore
@testable import Brad_OS

@MainActor
@Suite("WorkoutView offline integration")
struct WorkoutViewOfflineIntegrationTests {
    @Test("loads, starts, logs a set, starts rest and completes locally")
    func drivesOfflineWorkoutFromView() async throws {
        let harness = try await CoordinatorHarness.make()
        try await harness.seedPackage()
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
        let viewState = WorkoutViewState()
        let view = WorkoutView(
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

        await view.loadWorkout()
        #expect(viewState.workout?.id == "workout-a")
        #expect(viewState.workout?.status == .pending)
        #expect(viewState.workout?.exercises?.first?.sets.first?.targetWeight == 100)

        await view.startWorkout()
        #expect(viewState.workout?.status == .inProgress)
        let started = try await harness.store.activeAttempt(forWorkoutId: "workout-a")
        let startedAttempt = try #require(started)
        #expect(startedAttempt.attempt.status == .active)
        #expect(stateManager.currentState?.workoutId == "workout-a")

        let exercise = try #require(viewState.workout?.exercises?.first)
        let set = try #require(exercise.sets.first)
        // The last set dismisses rest. Add another so both transitions are exercised.
        _ = try await harness.coordinator.addSet(workoutId: "workout-a", exerciseId: exercise.exerciseId)
        await view.logSet(set, exercise: exercise)

        let loggedSet = try #require(viewState.workout?.exercises?.first?.sets.first)
        #expect(loggedSet.status == .completed)
        #expect(loggedSet.actualReps == 8)
        #expect(loggedSet.actualWeight == 100)
        #expect(restTimer.isActive(forWorkoutId: "workout-a"))
        let afterLog = try await harness.store.attemptSnapshot(
            attemptId: startedAttempt.attempt.attemptId
        )
        #expect(afterLog.operations.contains { $0.kind == .logSet })
        #expect(afterLog.attempt.status == .active)

        let updated = try #require(viewState.workout?.exercises?.first)
        let remaining = try #require(updated.sets.last)
        #expect(remaining.id != set.id)
        await view.logSet(remaining, exercise: updated)
        #expect(!restTimer.isActive(forWorkoutId: "workout-a"))
        await view.completeWorkout(confirmedRemainingSets: false)
        #expect(viewState.workout?.status == .completed)
        #expect(viewState.error == nil)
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

@MainActor
private final class OfflineTestLiveActivityPublisher: WorkoutLiveActivityPublishing {
    func scheduleReconciliation(
        workout: Workout,
        restTimerSnapshot: RestTimerSnapshot,
        verifiedAt: Date
    ) {}

    func scheduleUnavailable(forWorkoutId workoutId: String, requestedAt: Date) {}
}
