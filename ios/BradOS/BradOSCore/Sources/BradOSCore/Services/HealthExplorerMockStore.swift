import Foundation

public final class HealthExplorerMockStore: @unchecked Sendable {
    public var trainingSummary = HealthExplorerMockData.trainingSummary
    public var trainingCalendarEntries = HealthExplorerMockData.trainingEntries
    public var trainingCalendarHandler: (@Sendable (String, String) async throws -> HealthTrainingCalendar)?
    public var weightHistory = HealthExplorerMockData.weightHistory
    public var recoveryBaseline: HealthRecoveryBaseline? = HealthExplorerMockData.recoveryBaseline
    public var cyclingVO2MaxHistory = HealthExplorerMockData.cyclingVO2MaxHistory
    public var healthExplorerError: APIError?
    public var statusHandler: (@Sendable () async throws -> HealthHistorySyncStatus)?
    public var capturedTrainingCalendarRequests: [(from: String, to: String)] = []
    public var capturedWeightHistoryDays: [Int] = []
    public var capturedTrainingSummaryRequests = 0
    public var capturedRecoveryBaselineRequests = 0

    public init() {}
}
