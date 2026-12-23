import Foundation
import Testing
@testable import BradOSCore

@Suite("RestTimerState")
struct RestTimerStateTests {
    @Test("remaining time and expiry come from the absolute deadline")
    func deadlineMath() {
        let start = Date(timeIntervalSince1970: 1_000)
        let timer = RestTimerState(
            workoutId: "workout-1",
            startedAt: start,
            targetSeconds: 90,
            exerciseId: "exercise-1",
            setNumber: 2
        )

        #expect(timer.remainingSeconds(at: start.addingTimeInterval(0.1)) == 90)
        #expect(timer.remainingSeconds(at: start.addingTimeInterval(1.01)) == 89)
        #expect(timer.elapsedSeconds(at: start.addingTimeInterval(1.01)) == 1)
        #expect(timer.isComplete(at: start.addingTimeInterval(89.99)) == false)
        #expect(timer.remainingSeconds(at: start.addingTimeInterval(90)) == 0)
        #expect(timer.isComplete(at: start.addingTimeInterval(90)) == true)
        #expect(timer.elapsedSeconds(at: start.addingTimeInterval(92.2)) == 92)
    }

    @Test("snapshot reducer accepts newer active and cleared snapshots only")
    func orderedSnapshots() {
        let start = Date(timeIntervalSince1970: 2_000)
        let firstTimer = RestTimerState(
            workoutId: "workout-1",
            startedAt: start,
            targetSeconds: 60,
            exerciseId: "exercise-1",
            setNumber: 1
        )
        let secondTimer = RestTimerState(
            workoutId: "workout-1",
            startedAt: start.addingTimeInterval(1),
            targetSeconds: 45,
            exerciseId: "exercise-1",
            setNumber: 2
        )
        let first = RestTimerSnapshot(revision: 1, timer: firstTimer)
        let replacement = RestTimerSnapshot(revision: 2, timer: secondTimer)
        let cleared = RestTimerSnapshot(revision: 3, timer: nil)

        #expect(RestTimerSnapshotReducer.apply(first, to: nil) == first)
        #expect(RestTimerSnapshotReducer.apply(replacement, to: first) == replacement)
        #expect(RestTimerSnapshotReducer.apply(first, to: replacement) == replacement)
        #expect(RestTimerSnapshotReducer.apply(replacement, to: replacement) == replacement)
        #expect(RestTimerSnapshotReducer.apply(cleared, to: replacement) == cleared)
        #expect(RestTimerSnapshotReducer.apply(first, to: cleared) == cleared)
    }
}
