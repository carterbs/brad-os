import Foundation

public extension MockAPIClient {
    func updateExerciseEquipmentSetup(
        id: String,
        patch: ExerciseEquipmentSetupPatch
    ) async throws -> Exercise {
        await simulateDelay()
        try checkForError()
        guard let index = mockExercises.firstIndex(where: { $0.id == id }) else {
            throw APIError.notFound("Exercise \(id) not found")
        }
        var exercise = mockExercises[index]
        let currentRevision = exercise.equipmentSetup?.revision ?? 0
        guard currentRevision == patch.expectedRevision else {
            throw APIError.conflict("Equipment setup changed on another device. Reload and try again.")
        }
        let now = Date()
        let setup = EquipmentSetup(
            schemaVersion: 1,
            revision: currentRevision + 1,
            equipmentLabel: patch.equipmentLabel,
            cues: patch.cues,
            updatedAt: now
        )
        exercise.equipmentSetup = setup
        exercise.updatedAt = now
        mockExercises[index] = exercise
        return exercise
    }

    func deleteExerciseEquipmentSetup(
        id: String,
        expectedRevision: Int
    ) async throws -> Exercise {
        await simulateDelay()
        try checkForError()
        guard let index = mockExercises.firstIndex(where: { $0.id == id }) else {
            throw APIError.notFound("Exercise \(id) not found")
        }
        var exercise = mockExercises[index]
        let currentRevision = exercise.equipmentSetup?.revision ?? 0
        guard currentRevision == expectedRevision else {
            throw APIError.conflict("Equipment setup changed on another device. Reload and try again.")
        }
        exercise.equipmentSetup = nil
        exercise.updatedAt = Date()
        mockExercises[index] = exercise
        return exercise
    }
}
