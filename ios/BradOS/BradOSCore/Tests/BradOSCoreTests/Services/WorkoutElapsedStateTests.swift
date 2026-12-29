import Foundation
import Testing
@testable import BradOSCore

@Suite("WorkoutElapsedState")
struct WorkoutElapsedStateTests {
    @Test("A late Watch connection keeps the original lift duration")
    func healthKitStartDateForLateConnection() {
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let watchConnectedAt = startedAt.addingTimeInterval(52 * 60 - 30)
        let completedAt = startedAt.addingTimeInterval(52 * 60)
        let state = WorkoutElapsedState(
            workoutId: "workout-1",
            startedAt: startedAt,
            status: .active,
            revision: 1
        )

        let healthKitStart = state.healthKitStartDate(at: watchConnectedAt)
        #expect(healthKitStart == startedAt)
        #expect(completedAt.timeIntervalSince(healthKitStart) == 52 * 60)
        #expect(state.healthKitStartDate(at: startedAt.addingTimeInterval(-1))
                == startedAt.addingTimeInterval(-1))
    }

    @Test("elapsed time uses the original start and continues through rest expiry")
    func elapsedTimeDuringRest() {
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let restStart = startedAt.addingTimeInterval(125)
        let restTimer = RestTimerState(
            workoutId: "workout-1",
            startedAt: restStart,
            targetSeconds: 5,
            exerciseId: "exercise-1",
            setNumber: 1
        )
        let state = WorkoutElapsedState(
            workoutId: "workout-1",
            startedAt: startedAt,
            status: .active,
            revision: 1
        )

        #expect(state.elapsedSeconds(at: startedAt) == 0)
        #expect(state.formattedElapsedTime(at: restStart.addingTimeInterval(4)) == "02:09")
        #expect(restTimer.isComplete(at: restStart.addingTimeInterval(4)) == false)
        #expect(restTimer.isComplete(at: restStart.addingTimeInterval(5)))
        #expect(state.formattedElapsedTime(at: restStart.addingTimeInterval(5)) == "02:10")
    }

    @Test("missing start and ended workout withhold numeric value")
    func missingStartAndEndedWorkout() {
        let missingStart = WorkoutElapsedState(
            workoutId: "workout-1",
            startedAt: nil,
            status: .active,
            revision: 1
        )
        let ended = WorkoutElapsedState(
            workoutId: "workout-1",
            startedAt: Date(timeIntervalSince1970: 1_800_000_000),
            status: .ended,
            revision: 2
        )
        let now = Date(timeIntervalSince1970: 1_800_000_120)

        #expect(missingStart.elapsedSeconds(at: now) == nil)
        #expect(missingStart.formattedElapsedTime(at: now) == nil)
        #expect(ended.formattedElapsedTime(at: now) == nil)
    }

    @Test("Codable recovery keeps workout identity and original start")
    func codableRecovery() throws {
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let original = WorkoutElapsedState(
            workoutId: "workout-1",
            startedAt: startedAt,
            status: .active,
            revision: 42
        )

        let recovered = try JSONDecoder().decode(
            WorkoutElapsedState.self,
            from: JSONEncoder().encode(original)
        )

        #expect(recovered == original)
        #expect(recovered.formattedElapsedTime(at: startedAt.addingTimeInterval(65)) == "01:05")
    }

    @Test("delayed active state cannot revive an ended workout")
    func delayedActiveCannotReviveEndedWorkout() {
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let ended = WorkoutElapsedState(
            workoutId: "workout-1",
            startedAt: startedAt,
            status: .ended,
            revision: 10
        )
        let delayedActive = WorkoutElapsedState(
            workoutId: "workout-1",
            startedAt: startedAt,
            status: .active,
            revision: 9
        )

        #expect(WorkoutElapsedStateReducer.apply(delayedActive, to: ended) == ended)
    }

    @Test("out-of-order active update cannot move the same workout back")
    func outOfOrderActiveUpdate() {
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let current = WorkoutElapsedState(
            workoutId: "workout-1",
            startedAt: startedAt,
            status: .active,
            revision: 10
        )
        let delayed = WorkoutElapsedState(
            workoutId: "workout-1",
            startedAt: startedAt,
            status: .active,
            revision: 9
        )

        #expect(WorkoutElapsedStateReducer.apply(delayed, to: current) == current)
    }

    @Test("stale update cannot replace a newer workout identity")
    func staleUpdateCannotReplaceNewerWorkout() {
        let firstStart = Date(timeIntervalSince1970: 1_800_000_000)
        let secondStart = firstStart.addingTimeInterval(3_600)
        let current = WorkoutElapsedState(
            workoutId: "workout-2",
            startedAt: secondStart,
            status: .active,
            revision: 20
        )
        let delayedOldEnd = WorkoutElapsedState(
            workoutId: "workout-1",
            startedAt: firstStart,
            status: .ended,
            revision: 21
        )

        #expect(WorkoutElapsedStateReducer.apply(delayedOldEnd, to: current) == current)
    }

    @Test("new workout replaces ended workout and starts from its own timestamp")
    func replacementWorkoutStartsFresh() {
        let firstStart = Date(timeIntervalSince1970: 1_800_000_000)
        let secondStart = firstStart.addingTimeInterval(3_600)
        let ended = WorkoutElapsedState(
            workoutId: "workout-1",
            startedAt: firstStart,
            status: .ended,
            revision: 5
        )
        let replacement = WorkoutElapsedState(
            workoutId: "workout-2",
            startedAt: secondStart,
            status: .active,
            revision: 6
        )

        let current = WorkoutElapsedStateReducer.apply(replacement, to: ended)

        #expect(current == replacement)
        #expect(current.formattedElapsedTime(at: secondStart.addingTimeInterval(7)) == "00:07")
    }

    @Test("application context updates preserve rest and workout state")
    func applicationContextPreservesBothStates() throws {
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let restTimer = RestTimerState(
            id: UUID(),
            workoutId: "workout-1",
            startedAt: startedAt,
            targetSeconds: 60,
            exerciseId: "exercise-1",
            setNumber: 1
        )
        let restSnapshot = RestTimerSnapshot(revision: 1, timer: restTimer)
        let elapsedState = WorkoutElapsedState(
            workoutId: "workout-1",
            startedAt: startedAt,
            status: .active,
            revision: 2
        )

        let withRest = WorkoutApplicationContext.empty.applying(restTimerSnapshot: restSnapshot)
        let withBoth = withRest.applying(workoutElapsedState: elapsedState)
        let recovered = try JSONDecoder().decode(
            WorkoutApplicationContext.self,
            from: JSONEncoder().encode(withBoth)
        )
        let withNewerRest = withBoth.applying(restTimerSnapshot: .init(revision: 2, timer: nil))
        let withNewerWorkout = withNewerRest.applying(
            workoutElapsedState: .init(
                workoutId: "workout-2",
                startedAt: startedAt.addingTimeInterval(3_600),
                status: .active,
                revision: 3
            )
        )

        #expect(withBoth.restTimerSnapshot == restSnapshot)
        #expect(recovered == withBoth)
        #expect(withNewerRest.restTimerSnapshot == .init(revision: 2, timer: nil))
        #expect(withNewerRest.workoutElapsedState == elapsedState)
        #expect(withNewerWorkout.restTimerSnapshot == .init(revision: 2, timer: nil))
        #expect(withNewerWorkout.workoutElapsedState?.workoutId == "workout-2")
    }

    @Test("revision advances within the same millisecond")
    func revisionAdvancesWithinSameMillisecond() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let current = WorkoutElapsedState.nextRevision(at: now, after: 8)

        #expect(WorkoutElapsedState.nextRevision(at: now, after: current) == current + 1)
    }
}
