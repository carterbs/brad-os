import Foundation

/// Narrow API surface used by the equipment setup editor.
public protocol ExerciseEquipmentSetupAPI: Sendable {
    func getExercise(id: String) async throws -> Exercise
    func updateExerciseEquipmentSetup(
        id: String,
        patch: ExerciseEquipmentSetupPatch
    ) async throws -> Exercise
    func deleteExerciseEquipmentSetup(id: String, expectedRevision: Int) async throws -> Exercise
}

public extension ExerciseEquipmentSetupAPI {
    func updateExerciseEquipmentSetup(
        id _: String,
        patch _: ExerciseEquipmentSetupPatch
    ) async throws -> Exercise {
        throw APIError.internalError("Equipment setup editing is unavailable for this API client.")
    }

    func deleteExerciseEquipmentSetup(
        id _: String,
        expectedRevision _: Int
    ) async throws -> Exercise {
        throw APIError.internalError("Equipment setup editing is unavailable for this API client.")
    }
}
