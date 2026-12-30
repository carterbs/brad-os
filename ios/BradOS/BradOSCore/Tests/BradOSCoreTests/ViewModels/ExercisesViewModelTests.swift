import Testing
@testable import BradOSCore

@Suite("ExercisesViewModel")
struct ExercisesViewModelTests {

    @Test("initial state is idle")
    @MainActor
    func initialStateIsIdle() {
        let vm = ExercisesViewModel(apiClient: MockAPIClient())

        #expect(vm.exercisesState.data == nil)
        #expect(vm.exercisesState.isLoading == false)
    }

    @Test("loadExercises fetches exercises")
    @MainActor
    func loadExercisesFetches() async {
        let mock = MockAPIClient()
        mock.mockExercises = Exercise.mockExercises

        let vm = ExercisesViewModel(apiClient: mock)
        await vm.loadExercises()

        #expect(vm.exercisesState.data != nil)
        #expect(vm.exercisesState.data?.isEmpty == false)
    }

    @Test("createExercise validates empty name")
    @MainActor
    func createExerciseValidatesEmptyName() async {
        let vm = ExercisesViewModel(apiClient: MockAPIClient())
        vm.newExerciseName = ""
        vm.newWeightIncrement = "5"

        let result = await vm.createExercise()

        #expect(result == false)
        #expect(vm.formValidationError != nil)
        #expect(vm.formValidationError?.contains("required") == true)
    }

    @Test("createExercise validates name length")
    @MainActor
    func createExerciseValidatesNameLength() async {
        let vm = ExercisesViewModel(apiClient: MockAPIClient())
        let longName = String(repeating: "a", count: 101)
        vm.newExerciseName = longName
        vm.newWeightIncrement = "5"

        let result = await vm.createExercise()

        #expect(result == false)
        #expect(vm.formValidationError?.contains("100") == true)
    }

    @Test("createExercise validates positive weight increment")
    @MainActor
    func createExerciseValidatesPositiveIncrement() async {
        let vm = ExercisesViewModel(apiClient: MockAPIClient())
        vm.newExerciseName = "Test"
        vm.newWeightIncrement = "0"

        let result = await vm.createExercise()

        #expect(result == false)
        #expect(vm.formValidationError?.contains("positive") == true)
    }

    @Test("createExercise validates negative weight increment")
    @MainActor
    func createExerciseValidatesNegativeIncrement() async {
        let vm = ExercisesViewModel(apiClient: MockAPIClient())
        vm.newExerciseName = "Test"
        vm.newWeightIncrement = "-5"

        let result = await vm.createExercise()

        #expect(result == false)
        #expect(vm.formValidationError?.contains("positive") == true)
    }

    @Test("createExercise succeeds with valid data")
    @MainActor
    func createExerciseSucceeds() async {
        let mock = MockAPIClient()
        let vm = ExercisesViewModel(apiClient: mock)
        vm.newExerciseName = "New Exercise"
        vm.newWeightIncrement = "2.5"

        let result = await vm.createExercise()

        #expect(result == true)
        #expect(vm.formValidationError == nil)
    }

    @Test("createExercise clears form on success")
    @MainActor
    func createExerciseClearsForm() async {
        let mock = MockAPIClient()
        let vm = ExercisesViewModel(apiClient: mock)
        vm.newExerciseName = "Test Exercise"
        vm.newWeightIncrement = "10"

        _ = await vm.createExercise()

        #expect(vm.newExerciseName.isEmpty)
        #expect(vm.newWeightIncrement == "5")
    }

    @Test("deleteExercise removes from list")
    @MainActor
    func deleteExerciseRemoves() async {
        let mock = MockAPIClient()
        mock.mockExercises = Exercise.mockExercises

        let vm = ExercisesViewModel(apiClient: mock)
        await vm.loadExercises()

        let exerciseToDelete = mock.mockExercises.first!
        let result = await vm.deleteExercise(exerciseToDelete)

        #expect(result == true)
        #expect(vm.deleteError == nil)
    }

    @Test("exercises computed property returns data")
    @MainActor
    func exercisesComputedProperty() async {
        let mock = MockAPIClient()
        mock.mockExercises = Exercise.mockExercises

        let vm = ExercisesViewModel(apiClient: mock)
        await vm.loadExercises()

        #expect(vm.exercises.count == Exercise.mockExercises.count)
    }

    @Test("isLoading computed property reflects state")
    @MainActor
    func isLoadingComputedProperty() {
        let vm = ExercisesViewModel(apiClient: MockAPIClient())

        #expect(vm.isLoading == false)
    }

    @Test("loadExercises caches setups by stable exercise ID even when names match")
    @MainActor
    func loadExercisesCachesSetupsByStableID() async {
        let mock = MockAPIClient()
        let firstSetup = EquipmentSetup(
            schemaVersion: 1,
            revision: 1,
            equipmentLabel: "Arcadia",
            cues: [EquipmentSetupCue(id: "cue-a", label: "Pulley", value: "low mark")],
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        let secondSetup = EquipmentSetup(
            schemaVersion: 1,
            revision: 4,
            equipmentLabel: "Nighthawk",
            cues: [EquipmentSetupCue(id: "cue-b", label: "Bench", value: "flat")],
            updatedAt: Date(timeIntervalSince1970: 200)
        )
        mock.mockExercises = [
            Exercise(
                id: "exercise-cable-a",
                name: "Cable Row",
                weightIncrement: 5,
                isCustom: true,
                createdAt: Date(timeIntervalSince1970: 1),
                updatedAt: Date(timeIntervalSince1970: 1),
                equipmentSetup: firstSetup
            ),
            Exercise(
                id: "exercise-cable-b",
                name: "Cable Row",
                weightIncrement: 10,
                isCustom: true,
                createdAt: Date(timeIntervalSince1970: 1),
                updatedAt: Date(timeIntervalSince1970: 1),
                equipmentSetup: secondSetup
            )
        ]
        let cache = ExerciseListRecordingCache()
        let vm = ExercisesViewModel(apiClient: mock, cache: cache)

        await vm.loadExercises()

        #expect(vm.exercises.map(\.id) == ["exercise-cable-a", "exercise-cable-b"])
        #expect(cache.savedExercises.count == 2)
        #expect(cache.savedExercises.first(where: { $0.id == "exercise-cable-a" })?.equipmentSetup == firstSetup)
        #expect(cache.savedExercises.first(where: { $0.id == "exercise-cable-b" })?.equipmentSetup == secondSetup)
    }

    @Test("applyUpdatedExercise refreshes the visible row and cache without replacing identity")
    @MainActor
    func applyUpdatedExerciseUpdatesListAndCache() async {
        let mock = MockAPIClient()
        let exercise = Exercise(
            id: "exercise-1",
            name: "Cable Row",
            weightIncrement: 5,
            isCustom: true,
            createdAt: Date(timeIntervalSince1970: 1),
            updatedAt: Date(timeIntervalSince1970: 1)
        )
        mock.mockExercises = [exercise]
        let cache = ExerciseListRecordingCache()
        let vm = ExercisesViewModel(apiClient: mock, cache: cache)
        await vm.loadExercises()
        let setup = EquipmentSetup(
            schemaVersion: 1,
            revision: 1,
            equipmentLabel: "Arcadia",
            cues: [],
            updatedAt: Date(timeIntervalSince1970: 300)
        )
        var updated = exercise
        updated.equipmentSetup = setup

        vm.applyUpdatedExercise(updated)

        #expect(vm.exercises.first?.id == "exercise-1")
        #expect(vm.exercises.first?.equipmentSetup == setup)
        #expect(cache.savedExercises.last?.equipmentSetup == setup)
    }

    @Test("deleteExercise removes its scoped cache record")
    @MainActor
    func deleteExerciseRemovesCacheRecord() async {
        let mock = MockAPIClient()
        mock.mockExercises = [Exercise.mockExercises[0]]
        let cache = ExerciseListRecordingCache()
        let vm = ExercisesViewModel(apiClient: mock, cache: cache)
        await vm.loadExercises()
        let exerciseToDelete = mock.mockExercises[0]

        let deleted = await vm.deleteExercise(exerciseToDelete)

        #expect(deleted)
        #expect(cache.removedExerciseIDs == [exerciseToDelete.id])
    }
}

private final class ExerciseListRecordingCache: EquipmentSetupCaching, @unchecked Sendable {
    var savedExercises: [Exercise] = []
    var removedExerciseIDs: [String] = []

    func cachedRecord(for exerciseId: String) -> EquipmentSetupCacheRecord? { nil }
    func cache(_ exercises: [Exercise], verifiedAt: Date) { savedExercises.append(contentsOf: exercises) }
    func cache(_ exercise: Exercise, verifiedAt: Date) { savedExercises.append(exercise) }
    func remove(exerciseId: String) { removedExerciseIDs.append(exerciseId) }
}
