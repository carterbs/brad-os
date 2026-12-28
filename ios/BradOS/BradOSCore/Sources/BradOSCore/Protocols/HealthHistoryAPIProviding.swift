import Foundation

/// Network surface for authenticated Apple Health history endpoints.
public protocol HealthHistoryAPIProviding: Sendable {
    func getHealthHistoryStatus() async throws -> HealthHistorySyncStatus
    func enrollHealthHistory(reportingTimeZone: String) async throws -> HealthHistoryEnrollment
    func commitHealthHistoryBatch(_ request: HealthHistoryBatchRequest) async throws -> HealthHistoryBatchResponse
    func getHealthHistoryDailyMovement(
        start: String?,
        end: String?,
        cursor: String?,
        limit: Int?
    ) async throws -> HealthHistoryPage<DailyMovementRecord>
    func getHealthHistoryWorkouts(
        start: String?,
        end: String?,
        cursor: String?,
        limit: Int?
    ) async throws -> HealthHistoryPage<ImportedWorkoutRecord>
    func getHealthHistoryMeasurements(
        recordType: DiscreteMeasurementType?,
        start: String?,
        end: String?,
        cursor: String?,
        limit: Int?
    ) async throws -> HealthHistoryPage<DiscreteMeasurementRecord>
    func getHealthHistoryOvernightVitals(
        start: String?,
        end: String?,
        cursor: String?,
        limit: Int?
    ) async throws -> HealthHistoryPage<OvernightVitalsRecord>
    func getHealthHistoryLegacyActivities(
        start: String,
        end: String
    ) async throws -> LegacyActivitiesResponse
    func disconnectHealthHistory(generation: Int) async throws -> HealthHistorySyncStatus
    func deleteHealthHistoryData(generation: Int) async throws -> HealthHistoryDeleteResult
}
