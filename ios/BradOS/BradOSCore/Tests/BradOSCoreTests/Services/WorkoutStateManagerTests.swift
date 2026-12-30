import Testing
import Foundation
@testable import BradOSCore

@Suite("WorkoutStateManager")
struct WorkoutStateManagerTests {

    @Test("initializeForWorkout creates empty state")
    func initializeCreatesEmptyState() {
        let defaults = MockUserDefaults()
        let manager = WorkoutStateManager(userDefaults: defaults)

        manager.initializeForWorkout(workoutId: "workout-123")

        #expect(manager.currentState?.workoutId == "workout-123")
        #expect(manager.currentState?.sets.isEmpty == true)
        #expect(manager.currentState?.pendingEdits.isEmpty == true)
    }

    @Test("updateSet persists set state")
    func updateSetPersistsState() {
        let defaults = MockUserDefaults()
        let manager = WorkoutStateManager(userDefaults: defaults)
        manager.initializeForWorkout(workoutId: "workout-1")

        manager.updateSet(setId: "set-10", reps: 8, weight: 135.0, status: .completed)

        let stored = manager.currentState?.sets["set-10"]
        #expect(stored?.actualReps == 8)
        #expect(stored?.actualWeight == 135.0)
        #expect(stored?.status == .completed)
    }

    @Test("updatePendingEdit stores edit")
    func updatePendingEditStoresEdit() {
        let defaults = MockUserDefaults()
        let manager = WorkoutStateManager(userDefaults: defaults)
        manager.initializeForWorkout(workoutId: "workout-1")

        manager.updatePendingEdit(setId: "set-5", weight: 140.0, reps: nil)

        let edit = manager.getPendingEdit(setId: "set-5")
        #expect(edit?.weight == 140.0)
        #expect(edit?.reps == nil)
    }

    @Test("clearState removes all data")
    func clearStateRemovesData() {
        let defaults = MockUserDefaults()
        let manager = WorkoutStateManager(userDefaults: defaults)
        manager.initializeForWorkout(workoutId: "workout-1")
        manager.updateSet(setId: "set-1", reps: 10, weight: 100, status: .completed)

        manager.clearState()

        #expect(manager.currentState == nil)
    }

    @Test("hasStateForWorkout returns true for matching ID")
    func hasStateForWorkoutMatching() {
        let defaults = MockUserDefaults()
        let manager = WorkoutStateManager(userDefaults: defaults)
        manager.initializeForWorkout(workoutId: "workout-42")

        #expect(manager.hasStateForWorkout(workoutId: "workout-42") == true)
        #expect(manager.hasStateForWorkout(workoutId: "workout-99") == false)
    }

    @Test("loadState returns nil for corrupted data")
    func loadStateHandlesCorruptedData() {
        let defaults = MockUserDefaults()
        defaults.set(Data("invalid json".utf8), forKey: "brad_os_workout_state")

        let manager = WorkoutStateManager(userDefaults: defaults)

        #expect(manager.currentState == nil)
    }

    @Test("saveTimerState persists timer")
    func saveTimerStatePersists() {
        let defaults = MockUserDefaults()
        let manager = WorkoutStateManager(userDefaults: defaults)
        manager.initializeForWorkout(workoutId: "workout-1")

        let timer = StoredTimerState(
            startedAt: Date(),
            targetSeconds: 90,
            exerciseId: "exercise-5",
            setNumber: 2
        )
        manager.saveTimerState(timer)

        let stored = manager.getTimerState()
        #expect(stored?.targetSeconds == 90)
        #expect(stored?.exerciseId == "exercise-5")
        #expect(stored?.setNumber == 2)
    }

    @Test("clearTimerState removes timer")
    func clearTimerStateRemoves() {
        let defaults = MockUserDefaults()
        let manager = WorkoutStateManager(userDefaults: defaults)
        manager.initializeForWorkout(workoutId: "workout-1")
        manager.saveTimerState(StoredTimerState(
            startedAt: Date(), targetSeconds: 60, exerciseId: "exercise-1", setNumber: 1
        ))

        manager.clearTimerState()

        #expect(manager.getTimerState() == nil)
    }

    @Test("legacy timer state recovers an absolute deadline and stable identity")
    func legacyTimerStateRecoversDeadline() {
        let defaults = MockUserDefaults()
        let legacy = #"{"workoutId":"workout-legacy","sets":{},"pendingEdits":{},"lastUpdated":"2026-12-19T15:00:00Z","activeTimer":{"startedAt":"2026-12-19T15:00:00Z","targetSeconds":75,"exerciseId":"exercise-legacy","setNumber":3}}"#
        defaults.set(Data(legacy.utf8), forKey: "brad_os_workout_state")

        let manager = WorkoutStateManager(userDefaults: defaults)
        let recovered = manager.getTimerState()
        let reloaded = manager.loadState()?.activeTimer

        #expect(recovered?.deadline == recovered?.startedAt.addingTimeInterval(75))
        #expect(recovered?.id != nil)
        #expect(reloaded?.id == recovered?.id)
        #expect(reloaded?.deadline == recovered?.deadline)
    }

    @Test("mismatched legacy and scoped workouts are not migrated")
    func mismatchedWorkoutStateIsNotMigrated() {
        let defaults = MockUserDefaults()
        let manager = WorkoutStateManager(userDefaults: defaults)
        manager.initializeForWorkout(workoutId: "current-workout")

        let legacy = #"{"workoutId":"workout-a","sets":{},"pendingEdits":{},"lastUpdated":"2026-12-19T15:00:00Z","activeTimer":{"startedAt":"2026-12-19T15:00:00Z","targetSeconds":75,"exerciseId":"exercise-a","setNumber":3}}"#
        defaults.set(Data(legacy.utf8), forKey: "brad_os_workout_state")
        defaults.set(Data(legacy.utf8), forKey: "brad_os_workout_state.workout-b")

        #expect(manager.loadState(for: "workout-b") == nil)
        #expect(defaults.data(forKey: "brad_os_workout_state.workout-b") == nil)
        #expect(defaults.data(forKey: "brad_os_workout_state.workout-a") == nil)
        #expect(defaults.data(forKey: "brad_os_workout_state") != nil)

        let recovered = manager.loadState(for: "workout-a")
        #expect(recovered?.workoutId == "workout-a")
        #expect(recovered?.activeTimer?.deadline == recovered?.activeTimer?.startedAt.addingTimeInterval(75))
        #expect(recovered?.activeTimer?.id != nil)
        #expect(defaults.data(forKey: "brad_os_workout_state.workout-a") != nil)
        #expect(defaults.data(forKey: "brad_os_workout_state.workout-b") == nil)
        #expect(defaults.data(forKey: "brad_os_workout_state") == nil)
    }

    @Test("timer state cannot be read or replaced from a different workout")
    func timerStateIsWorkoutScoped() {
        let manager = WorkoutStateManager(userDefaults: MockUserDefaults())
        manager.initializeForWorkout(workoutId: "workout-1")
        let timer = StoredTimerState(
            startedAt: Date(timeIntervalSince1970: 10),
            targetSeconds: 30,
            exerciseId: "exercise-1",
            setNumber: 1
        )
        manager.saveTimerState(timer)

        let replacement = StoredTimerState(
            startedAt: Date(timeIntervalSince1970: 20),
            targetSeconds: 60,
            exerciseId: "exercise-2",
            setNumber: 2
        )

        #expect(manager.getTimerState(forWorkoutId: "workout-2") == nil)
        #expect(manager.saveTimerState(replacement, forWorkoutId: "workout-2") == false)
        #expect(manager.getTimerState()?.id == timer.id)
    }

    @Test("state persists across manager instances")
    func statePersistsAcrossInstances() {
        let defaults = MockUserDefaults()

        // First manager saves state
        let manager1 = WorkoutStateManager(userDefaults: defaults)
        manager1.initializeForWorkout(workoutId: "workout-999")
        manager1.updateSet(setId: "set-1", reps: 12, weight: 200, status: .completed)

        // Second manager loads same state
        let manager2 = WorkoutStateManager(userDefaults: defaults)

        #expect(manager2.currentState?.workoutId == "workout-999")
        #expect(manager2.currentState?.sets["set-1"]?.actualReps == 12)
    }

    @Test("workout drafts remain scoped across fresh manager instances")
    func workoutDraftsAreScopedAcrossInstances() {
        let defaults = MockUserDefaults()
        let manager = WorkoutStateManager(userDefaults: defaults)
        manager.initializeForWorkout(workoutId: "workout-a")
        manager.updateSet(setId: "set-a", reps: 8, weight: 135, status: .completed)
        manager.updateCurrentExercise(exerciseId: "exercise-a")
        manager.initializeForWorkout(workoutId: "workout-b")

        let resumedA = WorkoutStateManager(userDefaults: defaults).loadState(for: "workout-a")
        let resumedB = WorkoutStateManager(userDefaults: defaults).loadState(for: "workout-b")

        #expect(resumedA?.sets["set-a"]?.actualReps == 8)
        #expect(resumedA?.currentExerciseId == "exercise-a")
        #expect(resumedB?.workoutId == "workout-b")
    }

    @Test("session exercise order survives relaunch and preserves workout recovery state")
    func exerciseOrderSurvivesRelaunchWithoutReplacingRecoveryState() {
        let defaults = MockUserDefaults()
        let manager = WorkoutStateManager(userDefaults: defaults)
        manager.initializeForWorkout(workoutId: "workout-order")
        manager.updateSet(setId: "set-complete", reps: 8, weight: 135, status: .completed)
        manager.updatePendingEdit(setId: "set-pending", weight: 145, reps: 9)
        manager.updateCurrentExercise(exerciseId: "exercise-current")
        let timer = StoredTimerState(
            id: UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE") ?? UUID(),
            startedAt: Date(timeIntervalSince1970: 100.649),
            targetSeconds: 90,
            exerciseId: "exercise-current",
            exerciseName: "Bench Press",
            setNumber: 2
        )
        manager.saveTimerState(timer)

        #expect(manager.updateExerciseOrder(
            ["exercise-next", "exercise-current"],
            forWorkoutId: "workout-order"
        ))

        let restored = WorkoutStateManager(userDefaults: defaults).loadState(for: "workout-order")

        #expect(restored?.exerciseOrder == ["exercise-next", "exercise-current"])
        #expect(restored?.sets["set-complete"]?.actualReps == 8)
        #expect(restored?.sets["set-complete"]?.actualWeight == 135)
        #expect(restored?.pendingEdits["set-pending"]?.weight == 145)
        #expect(restored?.pendingEdits["set-pending"]?.reps == 9)
        #expect(restored?.currentExerciseId == "exercise-current")
        #expect(restored?.activeTimer?.id == timer.id)
        #expect(restored?.activeTimer?.deadline == timer.deadline)
    }

    @Test("session order rejects duplicate ids and a different workout")
    func sessionOrderRejectsInvalidOrMismatchedWorkouts() {
        let manager = WorkoutStateManager(userDefaults: MockUserDefaults())
        manager.initializeForWorkout(workoutId: "workout-order")

        #expect(manager.updateExerciseOrder(["exercise-a", "exercise-a"], forWorkoutId: "workout-order") == false)
        #expect(manager.updateExerciseOrder(["exercise-a", "exercise-b"], forWorkoutId: "other-workout") == false)
        #expect(manager.currentState?.exerciseOrder == nil)
    }

    @Test("loadState decodes drafts written before exercise tracking")
    func loadStateDecodesLegacyDraft() {
        let defaults = MockUserDefaults()
        let legacyDraft = Data(
            #"{"workoutId":"legacy-workout","sets":{},"pendingEdits":{"set-1":{"weight":125,"reps":8}},"lastUpdated":"2024-01-01T00:00:00Z"}"#.utf8
        )
        defaults.set(legacyDraft, forKey: "brad_os_workout_state")

        let manager = WorkoutStateManager(userDefaults: defaults)

        #expect(manager.currentState?.workoutId == "legacy-workout")
        #expect(manager.currentState?.currentExerciseId == nil)
        #expect(manager.currentState?.pendingEdits["set-1"]?.weight == 125)
        #expect(defaults.data(forKey: "brad_os_workout_state.legacy-workout") != nil)
        #expect(defaults.data(forKey: "brad_os_workout_state") == nil)
    }

    @Test("clearing an ended workout removes only its draft")
    func clearEndedWorkoutRemovesMatchingDraft() {
        let defaults = MockUserDefaults()
        let manager = WorkoutStateManager(userDefaults: defaults)
        manager.initializeForWorkout(workoutId: "ended-workout")
        manager.updatePendingEdit(setId: "set-1", weight: 100, reps: 10)
        manager.initializeForWorkout(workoutId: "active-workout")

        manager.clearState(for: "ended-workout")

        let freshManager = WorkoutStateManager(userDefaults: defaults)
        #expect(freshManager.loadState(for: "ended-workout") == nil)
        #expect(freshManager.loadState()?.workoutId == "active-workout")
    }

    @Test("removePendingEdit removes specific edit")
    func removePendingEditRemovesSpecific() {
        let defaults = MockUserDefaults()
        let manager = WorkoutStateManager(userDefaults: defaults)
        manager.initializeForWorkout(workoutId: "workout-1")

        manager.updatePendingEdit(setId: "set-1", weight: 100.0, reps: 10)
        manager.updatePendingEdit(setId: "set-2", weight: 150.0, reps: 8)

        manager.removePendingEdit(setId: "set-1")

        #expect(manager.getPendingEdit(setId: "set-1") == nil)
        #expect(manager.getPendingEdit(setId: "set-2") != nil)
    }

    @Test("updatePendingEdit with both nil removes edit")
    func updatePendingEditBothNilRemoves() {
        let defaults = MockUserDefaults()
        let manager = WorkoutStateManager(userDefaults: defaults)
        manager.initializeForWorkout(workoutId: "workout-1")

        manager.updatePendingEdit(setId: "set-1", weight: 100.0, reps: 10)
        manager.updatePendingEdit(setId: "set-1", weight: nil, reps: nil)

        #expect(manager.getPendingEdit(setId: "set-1") == nil)
    }
}
