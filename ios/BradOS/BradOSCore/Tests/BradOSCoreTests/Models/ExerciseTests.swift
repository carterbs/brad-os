import Testing
import Foundation
@testable import BradOSCore

@Suite("Exercise")
struct ExerciseTests {

    @Test("decodes from server JSON")
    func decodesFromServerJSON() throws {
        let json = """
        {
            "id": "exercise-abc123",
            "name": "Bench Press",
            "weight_increment": 5.0,
            "is_custom": true,
            "created_at": "2026-01-01T00:00:00Z",
            "updated_at": "2026-01-15T00:00:00Z"
        }
        """.data(using: .utf8)!

        let exercise = try makeDecoder().decode(Exercise.self, from: json)

        #expect(exercise.id == "exercise-abc123")
        #expect(exercise.name == "Bench Press")
        #expect(exercise.weightIncrement == 5.0)
        #expect(exercise.isCustom == true)
    }

    @Test("mockExercises contains expected data")
    func mockExercisesHasData() {
        let exercises = Exercise.mockExercises
        #expect(!exercises.isEmpty)
        #expect(exercises.contains { $0.name == "Bench Press" })
    }

    @Test("encodes and decodes roundtrip")
    func encodesDecodesRoundtrip() throws {
        let original = Exercise(
            id: "exercise-99",
            name: "Test Exercise",
            weightIncrement: 2.5,
            isCustom: true,
            createdAt: Date(),
            updatedAt: Date()
        )

        let data = try makeEncoder().encode(original)
        let decoded = try makeDecoder().decode(Exercise.self, from: data)

        #expect(decoded.id == original.id)
        #expect(decoded.name == original.name)
        #expect(decoded.weightIncrement == original.weightIncrement)
    }

    @Test("decodes exercise with optional weight_increment")
    func decodesWithDefaultWeightIncrement() throws {
        let json = """
        {
            "id": "exercise-squat-1",
            "name": "Squat",
            "weight_increment": 10.0,
            "is_custom": false,
            "created_at": "2026-01-01T00:00:00Z",
            "updated_at": "2026-01-15T00:00:00Z"
        }
        """.data(using: .utf8)!

        let exercise = try makeDecoder().decode(Exercise.self, from: json)
        #expect(exercise.weightIncrement == 10.0)
    }

    @Test("history selects the highest-numbered set from the latest workout with sets")
    func mostRecentSetUsesWorkoutDateAndSetNumber() {
        let olderWorkout = ExerciseHistoryEntry(
            workoutId: "older-workout",
            date: Date(timeIntervalSince1970: 100),
            weekNumber: 1,
            mesocycleId: "mesocycle-1",
            sets: [
                HistorySet(setNumber: 1, weight: 200, reps: 5),
                HistorySet(setNumber: 2, weight: 180, reps: 8)
            ],
            bestWeight: 200,
            bestSetReps: 5
        )
        let latestWorkout = ExerciseHistoryEntry(
            workoutId: "latest-workout",
            date: Date(timeIntervalSince1970: 300),
            weekNumber: 3,
            mesocycleId: "mesocycle-1",
            sets: [
                HistorySet(setNumber: 3, weight: 82.5, reps: 7),
                HistorySet(setNumber: 1, weight: 145, reps: 4),
                HistorySet(setNumber: 2, weight: 120, reps: 8)
            ],
            bestWeight: 145,
            bestSetReps: 4
        )
        let newerWorkoutWithoutSets = ExerciseHistoryEntry(
            workoutId: "empty-workout",
            date: Date(timeIntervalSince1970: 400),
            weekNumber: 4,
            mesocycleId: "mesocycle-1",
            sets: [],
            bestWeight: 0,
            bestSetReps: 0
        )
        let history = ExerciseHistory(
            exerciseId: "exercise-1",
            exerciseName: "Bench Press",
            entries: [newerWorkoutWithoutSets, olderWorkout, latestWorkout],
            personalRecord: nil
        )

        #expect(history.mostRecentSet?.setNumber == 3)
        #expect(history.mostRecentSet?.weight == 82.5)
        #expect(history.mostRecentSet?.reps == 7)
    }

    @Test("history keeps a zero-weight completed set")
    func mostRecentSetCanHaveZeroWeight() {
        let entry = ExerciseHistoryEntry(
            workoutId: "bodyweight-workout",
            date: Date(timeIntervalSince1970: 100),
            weekNumber: 1,
            mesocycleId: "mesocycle-1",
            sets: [
                HistorySet(setNumber: 1, weight: 40, reps: 8),
                HistorySet(setNumber: 2, weight: 0, reps: 12)
            ],
            bestWeight: 40,
            bestSetReps: 8
        )
        let history = ExerciseHistory(
            exerciseId: "exercise-1",
            exerciseName: "Pull-up",
            entries: [entry],
            personalRecord: nil
        )

        #expect(history.mostRecentSet?.weight == 0)
        #expect(history.mostRecentSet?.reps == 12)
    }

    @Test("history preserves a precise fractional weight")
    func mostRecentSetPreservesFractionalWeight() {
        let entry = ExerciseHistoryEntry(
            workoutId: "fractional-weight-workout",
            date: Date(timeIntervalSince1970: 100),
            weekNumber: 1,
            mesocycleId: "mesocycle-1",
            sets: [HistorySet(setNumber: 3, weight: 82.25, reps: 7)],
            bestWeight: 82.25,
            bestSetReps: 7
        )
        let history = ExerciseHistory(
            exerciseId: "exercise-1",
            exerciseName: "Bench Press",
            entries: [entry],
            personalRecord: nil
        )

        #expect(history.mostRecentSet?.weight == 82.25)
        #expect(history.mostRecentSet?.reps == 7)
    }

    @Test("history without completed sets has no most recent set")
    func mostRecentSetIsNilWhenHistoryIsEmpty() {
        let history = ExerciseHistory(
            exerciseId: "exercise-1",
            exerciseName: "New Exercise",
            entries: [],
            personalRecord: nil
        )

        #expect(history.mostRecentSet == nil)
    }
}
