import Foundation
import Testing
@testable import BradOSCore

@MainActor
@Suite("Exercise equipment editor view model")
struct ExerciseEquipmentEditorViewModelTests {
    private func makeExercise(setup: EquipmentSetup? = nil) -> Exercise {
        Exercise(
            id: "exercise-cable-row",
            name: "Cable Row",
            weightIncrement: 5,
            isCustom: true,
            createdAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date(timeIntervalSince1970: 200),
            equipmentSetup: setup
        )
    }

    private func makeSetup(
        revision: Int = 1,
        label: String? = "Arcadia",
        cues: [EquipmentSetupCue] = [
            EquipmentSetupCue(id: "cue-pulley", label: "Pulley", value: "low mark")
        ]
    ) -> EquipmentSetup {
        EquipmentSetup(
            schemaVersion: 1,
            revision: revision,
            equipmentLabel: label,
            cues: cues,
            updatedAt: Date(timeIntervalSince1970: 300)
        )
    }

    @Test("initializes the draft from the saved setup and preserves cue IDs")
    func initializesFromSavedSetup() {
        let setup = makeSetup()
        let model = ExerciseEquipmentEditorViewModel(
            exercise: makeExercise(setup: setup),
            apiClient: TestEquipmentSetupAPI(exercise: makeExercise(setup: setup))
        )

        #expect(model.equipmentLabel == "Arcadia")
        #expect(model.cues.map(\.id) == ["cue-pulley"])
        #expect(model.savedRevision == 1)
        #expect(model.canDelete)
        #expect(!model.isWorking)
        #expect(model.conflictMessage == nil)
    }

    @Test("adds suggested cues, removes cues, and reorders by stable identity")
    func addRemoveAndMoveCues() {
        let model = ExerciseEquipmentEditorViewModel(
            exerciseId: "exercise-cable-row",
            exerciseName: "Cable Row",
            savedSetup: nil,
            apiClient: TestEquipmentSetupAPI(exercise: makeExercise())
        )

        model.addCue(label: "Pulley")
        let firstID = model.cues[0].id
        model.addCue(label: "Attachment")
        model.addCue(label: "Bench")
        let lastID = model.cues[2].id
        model.moveCues(fromOffsets: IndexSet(integer: 2), toOffset: 0)

        #expect(model.cues.map(\.id) == [lastID, firstID, model.cues[2].id])
        #expect(model.cues.map(\.label) == ["Bench", "Pulley", "Attachment"])

        model.removeCue(id: firstID)
        #expect(model.cues.count == 2)
        #expect(!model.cues.contains { $0.id == firstID })
    }

    @Test("validation errors retain the draft and never call the API")
    func validationFailureStopsSave() async {
        let api = TestEquipmentSetupAPI(exercise: makeExercise())
        let model = ExerciseEquipmentEditorViewModel(
            exerciseId: "exercise-cable-row",
            exerciseName: "Cable Row",
            savedSetup: nil,
            apiClient: api
        )
        model.equipmentLabel = String(repeating: "E", count: 81)

        let saved = await model.save()

        #expect(!saved)
        #expect(model.validationMessage?.contains("80") == true)
        #expect(model.equipmentLabel.count == 81)
        #expect(await api.updateCount == 0)
    }

    @Test("save trims fields, uses the saved revision, updates cache, and confirms server state")
    func saveSuccess() async {
        let savedSetup = makeSetup(revision: 2)
        let exercise = makeExercise(setup: savedSetup)
        let updatedSetup = makeSetup(
            revision: 3,
            label: "Arcadia",
            cues: [EquipmentSetupCue(id: "cue-pulley", label: "Pulley", value: "mid mark")]
        )
        let updatedExercise = makeExercise(setup: updatedSetup)
        let api = TestEquipmentSetupAPI(exercise: exercise, updateResult: updatedExercise)
        let cache = RecordingEquipmentSetupCache()
        var confirmedExercise: Exercise?
        let model = ExerciseEquipmentEditorViewModel(
            exercise: exercise,
            apiClient: api,
            cache: cache,
            onConfirmedChange: { confirmedExercise = $0 }
        )
        model.equipmentLabel = "  Arcadia  "
        model.cues[0].value = "  mid mark "

        let saved = await model.save()

        let patch = await api.lastPatch
        #expect(saved)
        #expect(patch?.expectedRevision == 2)
        #expect(patch?.equipmentLabel == "Arcadia")
        #expect(patch?.cues.first?.value == "mid mark")
        #expect(model.equipmentLabel == "Arcadia")
        #expect(model.cues.first?.value == "mid mark")
        #expect(model.savedSetup?.revision == 3)
        #expect(model.isSaving == false)
        #expect(confirmedExercise?.equipmentSetup?.revision == 3)
        #expect(cache.savedExercises.last?.equipmentSetup?.revision == 3)
    }

    @Test("save failure retains the draft and reports the error")
    func saveFailureRetainsDraft() async {
        let exercise = makeExercise(setup: makeSetup())
        let api = TestEquipmentSetupAPI(exercise: exercise)
        await api.setUpdateError(APIError.network(NSError(domain: "test", code: -1)))
        var confirmed = false
        let model = ExerciseEquipmentEditorViewModel(
            exercise: exercise,
            apiClient: api,
            onConfirmedChange: { _ in confirmed = true }
        )
        model.equipmentLabel = "Draft trainer"

        let saved = await model.save()

        #expect(!saved)
        #expect(model.equipmentLabel == "Draft trainer")
        #expect(model.savedSetup?.revision == 1)
        #expect(model.errorMessage != nil)
        #expect(!confirmed)
    }

    @Test("conflict reloads current saved data but keeps the draft for retry")
    func conflictRetainsDraftAndLatestSavedSetup() async {
        let exercise = makeExercise(setup: makeSetup(revision: 1, label: "Original"))
        let latestSetup = makeSetup(revision: 2, label: "Latest")
        let latestExercise = makeExercise(setup: latestSetup)
        let api = TestEquipmentSetupAPI(exercise: exercise)
        await api.setUpdateError(APIError.conflict("changed"))
        await api.setGetResult(latestExercise)
        var confirmedExercise: Exercise?
        let model = ExerciseEquipmentEditorViewModel(
            exercise: exercise,
            apiClient: api,
            onConfirmedChange: { confirmedExercise = $0 }
        )
        model.equipmentLabel = "My draft"

        let saved = await model.save()

        #expect(!saved)
        #expect(model.equipmentLabel == "My draft")
        #expect(model.savedSetup?.revision == 2)
        #expect(model.savedSetup?.equipmentLabel == "Latest")
        #expect(model.conflictCurrentSetup == latestSetup)
        #expect(model.conflictMessage != nil)
        #expect(confirmedExercise?.equipmentSetup?.revision == 2)

        let retryExercise = makeExercise(setup: makeSetup(revision: 3, label: "My draft"))
        await api.setUpdateError(nil)
        await api.setUpdateResult(retryExercise)
        let retried = await model.save()

        #expect(retried)
        #expect(await api.lastPatch?.expectedRevision == 2)
    }

    @Test("double tap prevents duplicate writes")
    func doubleTapPreventsDuplicateWrites() async {
        let exercise = makeExercise(setup: makeSetup())
        let api = TestEquipmentSetupAPI(exercise: exercise, updateResult: exercise)
        await api.setUpdateDelay(80_000_000)
        let model = ExerciseEquipmentEditorViewModel(exercise: exercise, apiClient: api)
        model.equipmentLabel = "Changed"

        let first = Task { @MainActor in await model.save() }
        await Task.yield()
        let second = Task { @MainActor in await model.save() }
        let results = await (first.value, second.value)

        #expect(results.0 || results.1)
        #expect(!(results.0 && results.1))
        #expect(await api.updateCount == 1)
    }

    @Test("delete clears only after server acknowledgement and retains state on failure")
    func deleteBehavior() async {
        let exercise = makeExercise(setup: makeSetup())
        let cleared = makeExercise(setup: nil)
        let api = TestEquipmentSetupAPI(exercise: exercise, deleteResult: cleared)
        let cache = RecordingEquipmentSetupCache()
        var confirmed: Exercise?
        let model = ExerciseEquipmentEditorViewModel(
            exercise: exercise,
            apiClient: api,
            cache: cache,
            onConfirmedChange: { confirmed = $0 }
        )

        let deleted = await model.deleteSetup()

        #expect(deleted)
        #expect(model.savedSetup == nil)
        #expect(!model.canDelete)
        #expect(confirmed?.equipmentSetup == nil)
        #expect(cache.savedExercises.last?.equipmentSetup == nil)

        let failingAPI = TestEquipmentSetupAPI(exercise: exercise)
        await failingAPI.setDeleteError(APIError.internalError("failed"))
        let failingModel = ExerciseEquipmentEditorViewModel(exercise: exercise, apiClient: failingAPI)
        failingModel.equipmentLabel = "Keep this draft"

        let failed = await failingModel.deleteSetup()

        #expect(!failed)
        #expect(failingModel.equipmentLabel == "Keep this draft")
        #expect(failingModel.savedSetup?.revision == 1)
        #expect(failingModel.errorMessage != nil)
    }

    @Test("cancel leaves the saved setup untouched because drafts are local until save")
    func cancelLeavesSavedSetupUntouched() async {
        let exercise = makeExercise(setup: makeSetup())
        let api = TestEquipmentSetupAPI(exercise: exercise)
        let model = ExerciseEquipmentEditorViewModel(exercise: exercise, apiClient: api)
        model.equipmentLabel = "Unsaved edit"
        model.removeCue(id: "cue-pulley")

        let reopened = ExerciseEquipmentEditorViewModel(exercise: exercise, apiClient: api)

        #expect(reopened.equipmentLabel == "Arcadia")
        #expect(reopened.cues.map(\.id) == ["cue-pulley"])
        #expect(await api.updateCount == 0)
        #expect(await api.deleteCount == 0)
    }
}

private actor TestEquipmentSetupAPI: ExerciseEquipmentSetupAPI {
    private var exercise: Exercise
    private var updateError: Error?
    private var deleteError: Error?
    private var updateResult: Exercise?
    private var deleteResult: Exercise?
    private var getResult: Exercise?
    private var updateDelayNanoseconds: UInt64 = 0
    private(set) var updateCount = 0
    private(set) var deleteCount = 0
    private(set) var lastPatch: ExerciseEquipmentSetupPatch?

    init(exercise: Exercise, updateResult: Exercise? = nil, deleteResult: Exercise? = nil) {
        self.exercise = exercise
        self.updateResult = updateResult
        self.deleteResult = deleteResult
    }

    func setUpdateError(_ error: Error?) { updateError = error }
    func setDeleteError(_ error: Error?) { deleteError = error }
    func setUpdateResult(_ exercise: Exercise?) { updateResult = exercise }
    func setGetResult(_ exercise: Exercise?) { getResult = exercise }
    func setUpdateDelay(_ nanoseconds: UInt64) { updateDelayNanoseconds = nanoseconds }

    func getExercise(id: String) async throws -> Exercise {
        if let getResult { return getResult }
        return exercise
    }

    func updateExerciseEquipmentSetup(
        id: String,
        patch: ExerciseEquipmentSetupPatch
    ) async throws -> Exercise {
        updateCount += 1
        lastPatch = patch
        if updateDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: updateDelayNanoseconds)
        }
        if let updateError { throw updateError }
        guard let updateResult else { throw APIError.internalError("Missing update result") }
        return updateResult
    }

    func deleteExerciseEquipmentSetup(id: String, expectedRevision: Int) async throws -> Exercise {
        deleteCount += 1
        if let deleteError { throw deleteError }
        guard let deleteResult else { throw APIError.internalError("Missing delete result") }
        return deleteResult
    }
}

private final class RecordingEquipmentSetupCache: EquipmentSetupCaching, @unchecked Sendable {
    var savedExercises: [Exercise] = []
    var removedExerciseIDs: [String] = []
    var cached: [String: EquipmentSetupCacheRecord] = [:]

    func cachedRecord(for exerciseId: String) -> EquipmentSetupCacheRecord? {
        cached[exerciseId]
    }

    func cache(_ exercises: [Exercise], verifiedAt: Date) {
        savedExercises.append(contentsOf: exercises)
    }

    func cache(_ exercise: Exercise, verifiedAt: Date) {
        savedExercises.append(exercise)
    }

    func remove(exerciseId: String) {
        removedExerciseIDs.append(exerciseId)
        cached.removeValue(forKey: exerciseId)
    }
}
