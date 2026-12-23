import Foundation

struct WeightGoalResponse: Codable, Sendable {
    let targetWeightLbs: Double
    let targetDate: String
    let startWeightLbs: Double
    let startDate: String
}

struct CyclingSyncResponse: Codable, Sendable {
    let imported: Int
    let skipped: Int
    let message: String
}

struct CyclingSyncStatus: Codable, Sendable, Equatable {
    let lastAttemptAt: String?
    let lastOutcome: String?
    let lastError: String?
    let lastSuccessfulImportAt: String?
    let historyState: String
}
