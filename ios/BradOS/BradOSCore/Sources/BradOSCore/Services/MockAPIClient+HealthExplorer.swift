import Foundation

extension MockAPIClient: HealthExplorerAPIProviding {
    public var mockTrainingSummary: HealthTrainingSummary {
        get { mockHealthExplorer.trainingSummary }
        set { mockHealthExplorer.trainingSummary = newValue }
    }

    public var mockTrainingCalendarEntries: [HealthTrainingEntry] {
        get { mockHealthExplorer.trainingCalendarEntries }
        set { mockHealthExplorer.trainingCalendarEntries = newValue }
    }

    public var mockTrainingCalendarHandler: (@Sendable (String, String) async throws -> HealthTrainingCalendar)? {
        get { mockHealthExplorer.trainingCalendarHandler }
        set { mockHealthExplorer.trainingCalendarHandler = newValue }
    }

    public var mockWeightHistory: [HealthWeightRecord] {
        get { mockHealthExplorer.weightHistory }
        set { mockHealthExplorer.weightHistory = newValue }
    }

    public var mockRecoveryBaseline: HealthRecoveryBaseline? {
        get { mockHealthExplorer.recoveryBaseline }
        set { mockHealthExplorer.recoveryBaseline = newValue }
    }

    public var mockCyclingVO2MaxHistory: [HealthCyclingVO2MaxRecord] {
        get { mockHealthExplorer.cyclingVO2MaxHistory }
        set { mockHealthExplorer.cyclingVO2MaxHistory = newValue }
    }

    public var healthExplorerError: APIError? {
        get { mockHealthExplorer.healthExplorerError }
        set { mockHealthExplorer.healthExplorerError = newValue }
    }

    public var capturedTrainingCalendarRequests: [(from: String, to: String)] {
        mockHealthExplorer.capturedTrainingCalendarRequests
    }

    public var capturedWeightHistoryDays: [Int] {
        mockHealthExplorer.capturedWeightHistoryDays
    }

    public var capturedTrainingSummaryRequests: Int {
        mockHealthExplorer.capturedTrainingSummaryRequests
    }

    public var capturedRecoveryBaselineRequests: Int {
        mockHealthExplorer.capturedRecoveryBaselineRequests
    }

    public func getHealthTrainingSummary() async throws -> HealthTrainingSummary {
        await simulateDelay()
        if let healthExplorerError { throw healthExplorerError }
        try checkForError()
        mockHealthExplorer.capturedTrainingSummaryRequests += 1
        return mockTrainingSummary
    }

    public func getHealthTrainingCalendar(
        from: String,
        to: String
    ) async throws -> HealthTrainingCalendar {
        await simulateDelay()
        if let healthExplorerError { throw healthExplorerError }
        try checkForError()
        mockHealthExplorer.capturedTrainingCalendarRequests.append((from: from, to: to))
        if let mockTrainingCalendarHandler {
            return try await mockTrainingCalendarHandler(from, to)
        }
        let entries = mockTrainingCalendarEntries.filter { entry in
            entry.date >= from && entry.date <= to
        }
        return HealthTrainingCalendar(
            summary: mockTrainingSummary,
            entries: entries
        )
    }

    public func getHealthWeightHistory(days: Int) async throws -> [HealthWeightRecord] {
        await simulateDelay()
        if let healthExplorerError { throw healthExplorerError }
        try checkForError()
        mockHealthExplorer.capturedWeightHistoryDays.append(days)
        let cap = min(max(days, 1), 365)
        return Array(
            mockWeightHistory.sorted { $0.date > $1.date }.prefix(cap)
        )
    }

    public func getHealthRecoveryBaseline() async throws -> HealthRecoveryBaseline? {
        await simulateDelay()
        if let healthExplorerError { throw healthExplorerError }
        try checkForError()
        mockHealthExplorer.capturedRecoveryBaselineRequests += 1
        return mockRecoveryBaseline
    }

    public func getHealthCyclingVO2MaxHistory() async throws -> [HealthCyclingVO2MaxRecord] {
        await simulateDelay()
        if let healthExplorerError { throw healthExplorerError }
        try checkForError()
        return Array(
            mockCyclingVO2MaxHistory.sorted { $0.date > $1.date }.prefix(10)
        )
    }
}
