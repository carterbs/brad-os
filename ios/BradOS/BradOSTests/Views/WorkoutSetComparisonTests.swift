import Foundation
import Testing
import BradOSCore
@testable import Brad_OS

@Suite("Workout set comparison state")
struct WorkoutSetComparisonTests {
    @Test("a sheet opened before the history read finishes remains in a loading state")
    func loadingStateIsNotEmptyHistory() {
        let state = PreviousSessionReferenceState()

        #expect(state.session == nil)
        #expect(state.isLoading)
        #expect(!state.isUnavailable)
    }

    @Test("a refresh failure keeps the matching dated session available as cached data")
    func cachedSessionSurvivesRefreshFailure() {
        let session = makeSession(exerciseId: "bench", workoutId: "previous-workout")
        var state = PreviousSessionReferenceState()
        state.receive(session, for: "bench", excluding: "current-workout")
        state.beginLoading()
        state.markUnavailable()

        #expect(state.session == session)
        #expect(state.session?.sessionDate == session.sessionDate)
        #expect(state.isUnavailable)
        #expect(!state.isLoading)
    }

    @Test("a failed request without a cache is unavailable rather than empty history")
    func failureWithoutCacheIsNotEmptyHistory() {
        var state = PreviousSessionReferenceState()
        state.markUnavailable()

        #expect(state.session == nil)
        #expect(state.isUnavailable)
        #expect(!state.isLoading)
    }

    @Test("sessions for another exercise or the current workout are rejected")
    func comparisonCacheIsScopedToExerciseAndWorkout() {
        let otherExercise = makeSession(exerciseId: "row", workoutId: "previous-workout")
        let currentWorkout = makeSession(exerciseId: "bench", workoutId: "current-workout")
        var state = PreviousSessionReferenceState()

        state.receive(otherExercise, for: "bench", excluding: "current-workout")
        #expect(state.session == nil)
        state.receive(currentWorkout, for: "bench", excluding: "current-workout")
        #expect(state.session == nil)
    }

    private func makeSession(exerciseId: String, workoutId: String) -> PreviousExerciseSession {
        PreviousExerciseSession(
            exerciseId: exerciseId,
            workoutId: workoutId,
            completedAt: Date(timeIntervalSince1970: 1_800_000_000),
            scheduledDate: Date(timeIntervalSince1970: 1_799_900_000),
            sets: [PreviousExerciseSet(setNumber: 1, status: .completed, actualWeight: 112.5, actualReps: 8)]
        )
    }
}
