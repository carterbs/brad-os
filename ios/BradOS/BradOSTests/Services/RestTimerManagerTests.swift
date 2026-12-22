import Foundation
import XCTest
import Testing
@testable import Brad_OS
import BradOSCore

private final class RecordingRestTimerNotificationScheduler: RestTimerNotificationScheduling {
    private(set) var scheduledDeadlines: [Date] = []
    private(set) var cancelCount = 0
    private(set) var pendingDeadline: Date?
    var allowsNotifications = true

    func schedule(deadline: Date, now: Date) {
        scheduledDeadlines.append(deadline)
        pendingDeadline = allowsNotifications ? deadline : nil
    }

    func cancel() {
        cancelCount += 1
        pendingDeadline = nil
    }
}

@Suite("RestTimerManager")
@MainActor
struct RestTimerManagerTests {
    @Test("replacement replaces the notification and dismissal cancels timer state")
    func replacementAndCancellation() {
        let defaults = MockUserDefaults()
        let stateManager = WorkoutStateManager(userDefaults: defaults)
        stateManager.initializeForWorkout(workoutId: "workout-1")
        let scheduler = RecordingRestTimerNotificationScheduler()
        let now = Date(timeIntervalSince1970: 10_000)
        let manager = RestTimerManager(
            stateManager: stateManager,
            userDefaults: defaults,
            clock: { now },
            notificationScheduler: scheduler
        )

        #expect(manager.start(
            workoutId: "workout-1",
            targetSeconds: 90,
            exerciseId: "exercise-1",
            exerciseName: "Squat",
            setNumber: 1
        ))
        let firstId = manager.activeState?.id

        #expect(manager.start(
            workoutId: "workout-1",
            targetSeconds: 60,
            exerciseId: "exercise-1",
            exerciseName: "Squat",
            setNumber: 2
        ))

        #expect(manager.activeState?.id != firstId)
        #expect(scheduler.scheduledDeadlines == [now.addingTimeInterval(90), now.addingTimeInterval(60)])
        #expect(scheduler.pendingDeadline == now.addingTimeInterval(60))
        #expect(stateManager.getTimerState()?.id == manager.activeState?.id)

        manager.dismiss()

        #expect(manager.isActive == false)
        #expect(stateManager.getTimerState() == nil)
        #expect(scheduler.pendingDeadline == nil)
        #expect(manager.latestSnapshot.timer == nil)
        #expect(manager.latestSnapshot.revision == 3)
    }

    @Test("relaunch before expiry restores the same deadline and replaces notification")
    func relaunchBeforeExpiry() {
        let defaults = MockUserDefaults()
        let stateManager = WorkoutStateManager(userDefaults: defaults)
        stateManager.initializeForWorkout(workoutId: "workout-2")
        let start = Date(timeIntervalSince1970: 20_000)
        let firstScheduler = RecordingRestTimerNotificationScheduler()
        let firstManager = RestTimerManager(
            stateManager: stateManager,
            userDefaults: defaults,
            clock: { start },
            notificationScheduler: firstScheduler
        )
        #expect(firstManager.start(
            workoutId: "workout-2",
            targetSeconds: 100,
            exerciseId: "exercise-2",
            exerciseName: nil,
            setNumber: 1
        ))
        let timerId = firstManager.activeState?.id

        var relaunchedAt = start.addingTimeInterval(35)
        let relaunchedScheduler = RecordingRestTimerNotificationScheduler()
        let relaunchedManager = RestTimerManager(
            stateManager: WorkoutStateManager(userDefaults: defaults),
            userDefaults: defaults,
            clock: { relaunchedAt },
            notificationScheduler: relaunchedScheduler
        )

        #expect(relaunchedManager.activeState?.id == timerId)
        #expect(relaunchedManager.remainingSeconds == 65)
        #expect(relaunchedScheduler.pendingDeadline == start.addingTimeInterval(100))
        #expect(relaunchedScheduler.scheduledDeadlines == [start.addingTimeInterval(100)])

        relaunchedAt = start.addingTimeInterval(101)
        relaunchedManager.handleForeground()
        #expect(relaunchedManager.isComplete)
        #expect(relaunchedManager.remainingSeconds == 0)
        #expect(relaunchedManager.elapsedSeconds == 101)
    }

    @Test("relaunch after expiry shows completion without scheduling a second alert")
    func relaunchAfterExpiry() {
        let defaults = MockUserDefaults()
        let stateManager = WorkoutStateManager(userDefaults: defaults)
        stateManager.initializeForWorkout(workoutId: "workout-3")
        let start = Date(timeIntervalSince1970: 30_000)
        let firstManager = RestTimerManager(
            stateManager: stateManager,
            userDefaults: defaults,
            clock: { start },
            notificationScheduler: RecordingRestTimerNotificationScheduler()
        )
        #expect(firstManager.start(
            workoutId: "workout-3",
            targetSeconds: 40,
            exerciseId: "exercise-3",
            exerciseName: "Press",
            setNumber: 2
        ))
        let revision = firstManager.latestSnapshot.revision
        let relaunchTime = start.addingTimeInterval(45)
        let scheduler = RecordingRestTimerNotificationScheduler()
        let relaunched = RestTimerManager(
            stateManager: WorkoutStateManager(userDefaults: defaults),
            userDefaults: defaults,
            clock: { relaunchTime },
            notificationScheduler: scheduler
        )

        #expect(relaunched.isActive)
        #expect(relaunched.isComplete)
        #expect(relaunched.elapsedSeconds == 45)
        #expect(scheduler.scheduledDeadlines.isEmpty)
        #expect(relaunched.latestSnapshot.revision == revision)
    }

    @Test("countdown remains active when notifications are denied")
    func deniedNotificationsDoNotDisableCountdown() {
        let defaults = MockUserDefaults()
        let stateManager = WorkoutStateManager(userDefaults: defaults)
        stateManager.initializeForWorkout(workoutId: "workout-4")
        let scheduler = RecordingRestTimerNotificationScheduler()
        scheduler.allowsNotifications = false
        let now = Date(timeIntervalSince1970: 40_000)
        let manager = RestTimerManager(
            stateManager: stateManager,
            userDefaults: defaults,
            clock: { now },
            notificationScheduler: scheduler
        )

        #expect(manager.start(
            workoutId: "workout-4",
            targetSeconds: 30,
            exerciseId: "exercise-4",
            exerciseName: nil,
            setNumber: 1
        ))

        #expect(manager.isActive)
        #expect(manager.remainingSeconds == 30)
        #expect(scheduler.pendingDeadline == nil)
        #expect(manager.latestSnapshot.timer?.workoutId == "workout-4")
    }

    @Test("a timer for another workout is cleared before that workout is shown")
    func staleWorkoutTimerIsRejected() {
        let defaults = MockUserDefaults()
        let stateManager = WorkoutStateManager(userDefaults: defaults)
        stateManager.initializeForWorkout(workoutId: "workout-old")
        let scheduler = RecordingRestTimerNotificationScheduler()
        let now = Date(timeIntervalSince1970: 50_000)
        let manager = RestTimerManager(
            stateManager: stateManager,
            userDefaults: defaults,
            clock: { now },
            notificationScheduler: scheduler
        )
        #expect(manager.start(
            workoutId: "workout-old",
            targetSeconds: 30,
            exerciseId: "exercise-5",
            exerciseName: nil,
            setNumber: 1
        ))

        manager.reconcile(forWorkoutId: "workout-new")

        #expect(manager.isActive == false)
        #expect(stateManager.getTimerState() == nil)
        #expect(manager.latestSnapshot.timer == nil)
        #expect(scheduler.pendingDeadline == nil)
    }
}

final class RestTimerSnapshotHostedRegressionTests: XCTestCase {
    func testDelayedActiveSnapshotCannotOverrideClearTombstone() {
        let start = Date(timeIntervalSince1970: 60_000)
        let active = RestTimerSnapshot(
            revision: 1,
            timer: RestTimerState(
                workoutId: "workout-1",
                startedAt: start,
                targetSeconds: 60,
                exerciseId: "exercise-1",
                setNumber: 1
            )
        )
        let cleared = RestTimerSnapshot(revision: 2, timer: nil)

        XCTAssertEqual(RestTimerSnapshotReducer.apply(active, to: cleared), cleared)
    }
}
