import Foundation
import BradOSCore

extension APIClient: HealthExplorerAPIProviding {
    func getHealthTrainingSummary() async throws -> HealthTrainingSummary {
        try await get("/training/consistency")
    }

    func getHealthTrainingCalendar(from: String, to: String) async throws -> HealthTrainingCalendar {
        try await get(
            "/training/calendar",
            queryItems: [
                URLQueryItem(name: "from", value: from),
                URLQueryItem(name: "to", value: to),
            ]
        )
    }

    func getHealthWeightHistory(days: Int) async throws -> [HealthWeightRecord] {
        let boundedDays = min(max(days, 1), 365)
        return try await get(
            "/health-sync/weight",
            queryItems: [URLQueryItem(name: "days", value: String(boundedDays))]
        )
    }

    func getHealthRecoveryBaseline() async throws -> HealthRecoveryBaseline? {
        do {
            let baseline: HealthRecoveryBaseline = try await get(
                "/health-sync/baseline"
            )
            return baseline
        } catch let error as APIError where error.isNotFoundError {
            return nil
        }
    }

    func getHealthCyclingVO2MaxHistory() async throws -> [HealthCyclingVO2MaxRecord] {
        let response: CyclingVO2MaxHistoryResponse = try await get(
            "/cycling/vo2max"
        )
        return response.history
    }
}

private struct CyclingVO2MaxHistoryResponse: Decodable {
    let history: [HealthCyclingVO2MaxRecord]
}
