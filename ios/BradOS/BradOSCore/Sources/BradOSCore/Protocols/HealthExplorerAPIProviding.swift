import Foundation

public protocol HealthExplorerAPIProviding: Sendable {
    func getHealthTrainingSummary() async throws -> HealthTrainingSummary
    func getHealthTrainingCalendar(from: String, to: String) async throws -> HealthTrainingCalendar
    func getHealthWeightHistory(days: Int) async throws -> [HealthWeightRecord]
    func getHealthRecoveryBaseline() async throws -> HealthRecoveryBaseline?
    func getHealthCyclingVO2MaxHistory() async throws -> [HealthCyclingVO2MaxRecord]
}
