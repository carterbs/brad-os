import Foundation
import BradOSCore

extension APIClient {
    func updateExerciseEquipmentSetup(
        id: String,
        patch: ExerciseEquipmentSetupPatch
    ) async throws -> Exercise {
        var request = try buildRequest(
            path: "/exercises/\(id)/equipment-setup",
            method: "PATCH"
        )
        request.httpBody = try encoder.encode(patch)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let exercise: Exercise = try await performRequest(request)
        invalidateCache(matching: "/exercises")
        return exercise
    }

    func deleteExerciseEquipmentSetup(
        id: String,
        expectedRevision: Int
    ) async throws -> Exercise {
        let request = try buildRequest(
            path: "/exercises/\(id)/equipment-setup",
            method: "DELETE",
            queryItems: [
                URLQueryItem(name: "expected_revision", value: String(expectedRevision))
            ]
        )
        let exercise: Exercise = try await performRequest(request)
        invalidateCache(matching: "/exercises")
        return exercise
    }
}
