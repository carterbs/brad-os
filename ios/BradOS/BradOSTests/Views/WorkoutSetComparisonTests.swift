import Combine
import Foundation
import Testing
import UIKit
import BradOSCore
@testable import Brad_OS

@Suite("Workout set comparison state")
struct WorkoutSetComparisonTests {
    @Test("places prior-only set positions between current rows by ordinal")
    func alignsRowsInOrdinalOrderAndKeepsCurrentSetIDs() {
        let currentSets = [
            WorkoutSet(
                id: "current-set-3",
                workoutId: "current-workout",
                exerciseId: "bench",
                setNumber: 3,
                targetReps: 8,
                targetWeight: 100,
                status: .pending
            ),
            WorkoutSet(
                id: "current-set-1",
                workoutId: "current-workout",
                exerciseId: "bench",
                setNumber: 1,
                targetReps: 8,
                targetWeight: 100,
                status: .pending
            ),
        ]
        let previousSession = PreviousExerciseSession(
            exerciseId: "bench",
            workoutId: "previous-workout",
            completedAt: Date(timeIntervalSince1970: 1_800_000_000),
            scheduledDate: Date(timeIntervalSince1970: 1_799_900_000),
            sets: [
                PreviousExerciseSet(setNumber: 4, status: .skipped, actualWeight: nil, actualReps: nil),
                PreviousExerciseSet(setNumber: 2, status: .completed, actualWeight: 112.5, actualReps: 8),
                PreviousExerciseSet(setNumber: 1, status: .completed, actualWeight: 110, actualReps: 8),
            ]
        )

        let rows = alignedExerciseSetComparisonRows(
            currentSets: currentSets,
            previousSession: previousSession,
            showsPreviousColumn: true
        )

        #expect(rows.map(\.setNumber) == [1, 2, 3, 4])
        #expect(rows.map(\.id) == [
            .currentSet("current-set-1"),
            .previousOnlySet(2),
            .currentSet("current-set-3"),
            .previousOnlySet(4),
        ])
    }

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

    @MainActor
    @Test("one batch publishes all distinct lifts together with explicit no-history results")
    func batchPublishesOnce() async {
        let request = WorkoutHistoryRequest(workoutID: "active", exerciseIDs: ["row", "bench", "row"])
        let client = MockAPIClient()
        let bench = makeSession(exerciseId: "bench", workoutId: "prior")
        client.mockPreviousExerciseSessions = ["bench": bench]
        let history = WorkoutHistoryReferences()
        var updates = 0
        let subscription = history.objectWillChange.sink { updates += 1 }
        defer { subscription.cancel() }

        await history.load(request, fetch: client.getPreviousExerciseSessions)

        #expect(client.capturedPreviousExerciseSessionRequests.count == 1)
        #expect(client.capturedPreviousExerciseSessionRequests.first?.ids == ["bench", "row"])
        #expect(client.capturedPreviousExerciseSessionRequests.first?.excludingWorkoutId == "active")
        #expect(updates == 1)
        #expect(history.state(for: "bench", in: "active").session == bench)
        let row = history.state(for: "row", in: "active")
        #expect(row.session == nil && !row.isLoading && !row.isUnavailable)
        #expect(history.state(for: "bench", in: "different").session == nil)
    }

    @MainActor
    @Test("missing, duplicated and mismatched results fail per exercise without losing saved history")
    func partialBatchKeepsPriorComparisons() async {
        let request = WorkoutHistoryRequest(workoutID: "active", exerciseIDs: ["row", "bench", "curl", "press", "dip"])
        let bench = makeSession(exerciseId: "bench", workoutId: "prior")
        let history = WorkoutHistoryReferences()
        await history.load(request) { _, _ in
            [PreviousExerciseSessionResult(exerciseId: "bench", session: bench)]
        }

        await history.load(request) { _, _ in
            #expect(history.state(for: "bench", in: "active").session == bench)
            return [
                PreviousExerciseSessionResult(exerciseId: "row", session: bench),
                PreviousExerciseSessionResult(exerciseId: "curl", session: makeSession(exerciseId: "curl", workoutId: "active")),
                PreviousExerciseSessionResult(exerciseId: "press", session: nil),
                PreviousExerciseSessionResult(exerciseId: "press", session: nil),
                PreviousExerciseSessionResult(exerciseId: "dip", session: nil)
            ]
        }

        for exerciseID in ["bench", "row", "curl", "press"] {
            #expect(history.state(for: exerciseID, in: "active").isUnavailable)
        }
        #expect(history.state(for: "bench", in: "active").session == bench)
        #expect(!history.state(for: "dip", in: "active").isUnavailable)
    }

    @MainActor
    @Test("a retry takes priority for one exercise while the rest of an older batch still loads")
    func retrySupersedesOneExercise() async {
        let request = WorkoutHistoryRequest(workoutID: "active", exerciseIDs: ["row", "bench"])
        let bench = makeSession(exerciseId: "bench", workoutId: "prior")
        let history = WorkoutHistoryReferences()
        await history.load(request) { _, _ in
            await history.retry(exerciseID: "bench", workoutID: "active") { exerciseID, workoutID in
                #expect(exerciseID == "bench")
                #expect(workoutID == "active")
                return bench
            }
            return [
                PreviousExerciseSessionResult(exerciseId: "bench", session: nil),
                PreviousExerciseSessionResult(exerciseId: "row", session: nil)
            ]
        }
        #expect(history.state(for: "bench", in: "active").session == bench)
        #expect(!history.state(for: "row", in: "active").isLoading)
    }

    @MainActor
    @Test("superseded or cancelled batches cannot erase fresh results, and failure retains the snapshot")
    func staleBatchCannotReplaceLatest() async {
        let request = WorkoutHistoryRequest(workoutID: "active", exerciseIDs: ["bench"])
        let bench = makeSession(exerciseId: "bench", workoutId: "prior")
        let history = WorkoutHistoryReferences()
        await history.load(request) { _, _ in
            await history.load(request) { _, _ in
                [PreviousExerciseSessionResult(exerciseId: "bench", session: bench)]
            }
            return [PreviousExerciseSessionResult(exerciseId: "bench", session: nil)]
        }
        await Task { @MainActor in
            await history.load(request) { _, _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return [PreviousExerciseSessionResult(exerciseId: "bench", session: nil)]
            }
        }.value
        #expect(history.state(for: "bench", in: "active").session == bench)
        #expect(!history.state(for: "bench", in: "active").isUnavailable)

        await history.load(request) { _, _ in throw URLError(.notConnectedToInternet) }
        #expect(history.state(for: "bench", in: "active").session == bench)
        #expect(history.state(for: "bench", in: "active").isUnavailable)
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

@Suite("Stereo design tokens")
struct StereoDesignTokensTests {
    @Test("Avenir Next faces and component geometry match the Stereo reference")
    func typefacesAndGeometryMatchDesign() {
        #expect(UIFont(name: "AvenirNext-Medium", size: 68) != nil)
        #expect(UIFont(name: "AvenirNext-Bold", size: 34) != nil)
        #expect(UIFont(name: "AvenirNext-DemiBold", size: 24) != nil)

        #expect(Theme.Dimensions.pageInset == 20)
        #expect(Theme.Dimensions.tapMin == 44)
        #expect(Theme.Dimensions.buttonHeight == 48)
        #expect(Theme.Dimensions.inputHeight == 52)
        #expect(Theme.Dimensions.listRowMinHeight == 56)
        #expect(Theme.Dimensions.tabBarHeight == 64)
        #expect(Theme.Dimensions.selectionDot == 6)
        #expect(Theme.CornerRadius.lg == 15)
        #expect(Theme.CornerRadius.md == 12)
    }

    @Test("rest tuner keeps the specified interval and marker geometry")
    func restTunerGeometryMatchesDesign() {
        #expect(Theme.Tuner.intervals == 50)
        #expect(Theme.Tuner.majorEvery == 5)
        #expect(Theme.Tuner.majorHeight == 22)
        #expect(Theme.Tuner.minorHeight == 11)
        #expect(Theme.Tuner.stroke == 1.5)
        #expect(Theme.Tuner.markerWidth == 4)
        #expect(Theme.Tuner.markerHeight == 28)
        #expect(Theme.Tuner.compactIntervals == 20)
        #expect(Theme.Tuner.compactHeight == 12)
        #expect(Theme.Tuner.compactMarkerWidth == 3)
    }
}
