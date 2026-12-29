import Foundation
import BradOSCore

extension APIClient {
    // MARK: - Explicit paused workout start

    func startWorkout(
        id: String,
        allowPaused: Bool,
        expectedVacationRevision: Int?
    ) async throws -> Workout {
        struct StartBody: Encodable {
            let allowPaused: Bool
            let expectedVacationRevision: Int?
        }
        let result: Workout = try await put(
            "/workouts/\(id)/start",
            body: StartBody(
                allowPaused: allowPaused,
                expectedVacationRevision: expectedVacationRevision
            )
        )
        invalidateCache(matching: "/workouts")
        return result
    }

    // MARK: - Vacation policy

    func getVacationSnapshot() async throws -> VacationSnapshot {
        try await get("/vacations")
    }

    func previewVacation(_ change: VacationChangeRequest) async throws -> VacationPreview {
        try await post("/vacations/preview", body: change)
    }

    func mutateVacation(_ request: VacationMutationRequest) async throws -> VacationSnapshot {
        let snapshot: VacationSnapshot = try await post("/vacations", body: request)
        invalidateCache(matching: "/vacations")
        invalidateCache(matching: "/workouts")
        invalidateCache(matching: "/mealplans")
        invalidateCache(matching: "/cycling/planned-rides")
        return snapshot
    }

    // MARK: - Dated meal plans

    func generateMealPlan(
        weekStart: String?,
        policyRevision: Int?
    ) async throws -> GenerateMealPlanResponse {
        struct GenerateBody: Encodable {
            let weekStart: String?
            let policyRevision: Int?

            enum CodingKeys: String, CodingKey {
                case weekStart = "week_start"
                case policyRevision = "policy_revision"
            }
        }
        return try await post(
            "/mealplans/generate",
            body: GenerateBody(weekStart: weekStart, policyRevision: policyRevision)
        )
    }

    func getLatestMealPlanSession(weekStart: String?) async throws -> MealPlanSession? {
        if let weekStart {
            return try await getOptional(
                "/mealplans/latest",
                queryItems: [URLQueryItem(name: "week_start", value: weekStart)]
            )
        }
        return try await getOptional("/mealplans/latest")
    }

    func critiqueMealPlan(
        sessionId: String,
        critique: String,
        policyRevision: Int?
    ) async throws -> CritiqueMealPlanResponse {
        struct CritiqueBody: Encodable {
            let critique: String
            let policyRevision: Int?

            enum CodingKeys: String, CodingKey {
                case critique
                case policyRevision = "policy_revision"
            }
        }
        return try await post(
            "/mealplans/\(sessionId)/critique",
            body: CritiqueBody(critique: critique, policyRevision: policyRevision)
        )
    }

    func finalizeMealPlan(
        sessionId: String,
        policyRevision: Int?
    ) async throws -> FinalizeMealPlanResponse {
        struct FinalizeBody: Encodable {
            let policyRevision: Int?

            enum CodingKeys: String, CodingKey {
                case policyRevision = "policy_revision"
            }
        }
        return try await post(
            "/mealplans/\(sessionId)/finalize",
            body: FinalizeBody(policyRevision: policyRevision)
        )
    }
}
