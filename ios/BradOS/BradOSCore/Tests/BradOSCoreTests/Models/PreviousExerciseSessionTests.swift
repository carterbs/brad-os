import Foundation
import Testing
import BradOSCore

@Suite("Previous exercise session")
struct PreviousExerciseSessionTests {
    @Test("keeps actual fractional and zero weights and ignores skipped sets for the latest recorded summary")
    func actualValuesAndLatestSet() {
        let session = PreviousExerciseSession(
            exerciseId: "bench",
            workoutId: "workout-1",
            completedAt: Date(timeIntervalSince1970: 1_800_000_000),
            scheduledDate: Date(timeIntervalSince1970: 1_799_900_000),
            sets: [
                PreviousExerciseSet(setNumber: 4, status: .skipped, actualWeight: nil, actualReps: nil),
                PreviousExerciseSet(setNumber: 3, status: .completed, actualWeight: 112.5, actualReps: 6),
                PreviousExerciseSet(setNumber: 1, status: .completed, actualWeight: 0, actualReps: 8),
            ]
        )

        #expect(session.sets.map(\.setNumber) == [1, 3, 4])
        #expect(session.set(forNumber: 1)?.comparisonText == "0 × 8")
        #expect(session.set(forNumber: 3)?.comparisonText == "112.5 × 6")
        #expect(session.set(forNumber: 2) == nil)
        #expect(session.set(forNumber: 4)?.comparisonText == "Skipped")
        #expect(session.latestRecordedSet?.setNumber == 3)
        #expect(session.sessionDate == session.completedAt)
    }

    @Test("distinguishes a pending historical set from a skipped or missing position")
    func statusesAndMissingPositions() {
        let session = PreviousExerciseSession(
            exerciseId: "row",
            workoutId: "workout-2",
            completedAt: nil,
            scheduledDate: Date(timeIntervalSince1970: 1_800_000_000),
            sets: [PreviousExerciseSet(setNumber: 2, status: .pending, actualWeight: nil, actualReps: nil)]
        )

        #expect(session.set(forNumber: 1) == nil)
        #expect(session.set(forNumber: 2)?.comparisonText == "Not logged")
        #expect(session.latestRecordedSet == nil)
        #expect(session.sessionDate == session.scheduledDate)
    }

    @Test("aligns a three-set workout with a four-set previous session")
    func alignsThreeCurrentSetsWithFourPreviousSets() {
        let session = PreviousExerciseSession(
            exerciseId: "bench",
            workoutId: "workout-3-to-4",
            completedAt: Date(timeIntervalSince1970: 1_800_000_000),
            scheduledDate: Date(timeIntervalSince1970: 1_799_900_000),
            sets: (1...4).map {
                PreviousExerciseSet(
                    setNumber: $0,
                    status: $0 == 4 ? .pending : .completed,
                    actualWeight: $0 == 4 ? nil : 100 + Double($0),
                    actualReps: $0 == 4 ? nil : 8
                )
            }
        )

        #expect(session.alignedSetNumbers(with: [1, 2, 3]) == [1, 2, 3, 4])
        #expect(session.set(forNumber: 4)?.comparisonText == "Not logged")
    }

    @Test("aligns a four-set workout with a two-set previous session")
    func alignsFourCurrentSetsWithTwoPreviousSets() {
        let session = PreviousExerciseSession(
            exerciseId: "bench",
            workoutId: "workout-4-to-2",
            completedAt: Date(timeIntervalSince1970: 1_800_000_000),
            scheduledDate: Date(timeIntervalSince1970: 1_799_900_000),
            sets: [
                PreviousExerciseSet(setNumber: 1, status: .completed, actualWeight: 0, actualReps: 8),
                PreviousExerciseSet(setNumber: 2, status: .skipped, actualWeight: nil, actualReps: nil),
            ]
        )

        #expect(session.alignedSetNumbers(with: [1, 2, 3, 4]) == [1, 2, 3, 4])
        #expect(session.set(forNumber: 1)?.comparisonText == "0 × 8")
        #expect(session.set(forNumber: 2)?.comparisonText == "Skipped")
        #expect(session.set(forNumber: 3) == nil)
        #expect(session.set(forNumber: 4) == nil)
    }
}
