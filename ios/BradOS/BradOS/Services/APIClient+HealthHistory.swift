import Foundation
import BradOSCore

extension APIClient: HealthHistoryAPIProviding {

    private func healthHistoryQuery(
        start: String? = nil,
        end: String? = nil,
        cursor: String? = nil,
        limit: Int? = nil,
        recordType: DiscreteMeasurementType? = nil
    ) -> [URLQueryItem] {
        var items: [URLQueryItem] = []
        if let start { items.append(URLQueryItem(name: "start", value: start)) }
        if let end { items.append(URLQueryItem(name: "end", value: end)) }
        if let cursor { items.append(URLQueryItem(name: "cursor", value: cursor)) }
        if let limit { items.append(URLQueryItem(name: "limit", value: String(limit))) }
        if let recordType { items.append(URLQueryItem(name: "recordType", value: recordType.rawValue)) }
        return items
    }

    func getHealthHistoryStatus() async throws -> HealthHistorySyncStatus {
        try await get("/health-sync/history/v1/status")
    }

    func enrollHealthHistory(reportingTimeZone: String) async throws -> HealthHistoryEnrollment {
        struct Body: Encodable { let reportingTimeZone: String }
        let result: HealthHistoryEnrollment = try await post(
            "/health-sync/history/v1/enroll",
            body: Body(reportingTimeZone: reportingTimeZone)
        )
        invalidateCache(matching: "/health-sync/history", historyAccessChanged: true)
        return result
    }

    func commitHealthHistoryBatch(_ request: HealthHistoryBatchRequest) async throws -> HealthHistoryBatchResponse {
        let result: HealthHistoryBatchResponse = try await post(
            "/health-sync/history/v1/batches",
            body: request
        )
        invalidateCache(matching: "/health-sync/history")
        return result
    }

    func getHealthHistoryDailyMovement(
        start: String?,
        end: String?,
        cursor: String?,
        limit: Int?
    ) async throws -> HealthHistoryPage<DailyMovementRecord> {
        try await get(
            "/health-sync/history/v1/daily-movement",
            queryItems: healthHistoryQuery(start: start, end: end, cursor: cursor, limit: limit),
            cacheTTL: CacheTTL.short
        )
    }

    func getHealthHistoryWorkouts(
        start: String?,
        end: String?,
        cursor: String?,
        limit: Int?
    ) async throws -> HealthHistoryPage<ImportedWorkoutRecord> {
        try await get(
            "/health-sync/history/v1/workouts",
            queryItems: healthHistoryQuery(start: start, end: end, cursor: cursor, limit: limit),
            cacheTTL: CacheTTL.short
        )
    }

    func getHealthHistoryMeasurements(
        recordType: DiscreteMeasurementType?,
        start: String?,
        end: String?,
        cursor: String?,
        limit: Int?
    ) async throws -> HealthHistoryPage<DiscreteMeasurementRecord> {
        try await get(
            "/health-sync/history/v1/measurements",
            queryItems: healthHistoryQuery(
                start: start,
                end: end,
                cursor: cursor,
                limit: limit,
                recordType: recordType
            ),
            cacheTTL: CacheTTL.short
        )
    }

    func getHealthHistoryOvernightVitals(
        start: String?,
        end: String?,
        cursor: String?,
        limit: Int?
    ) async throws -> HealthHistoryPage<OvernightVitalsRecord> {
        try await get(
            "/health-sync/history/v1/overnight-vitals",
            queryItems: healthHistoryQuery(start: start, end: end, cursor: cursor, limit: limit),
            cacheTTL: CacheTTL.short
        )
    }

    func getHealthHistoryLegacyActivities(
        start: String,
        end: String
    ) async throws -> LegacyActivitiesResponse {
        let response: LegacyActivitiesResponse = try await get(
            "/health-sync/history/v1/legacy-activities",
            queryItems: [
                URLQueryItem(name: "start", value: start),
                URLQueryItem(name: "end", value: end),
            ],
            cacheTTL: CacheTTL.short
        )
        return response
    }

    func disconnectHealthHistory(generation: Int) async throws -> HealthHistorySyncStatus {
        struct Body: Encodable { let generation: Int }
        let result: HealthHistorySyncStatus = try await post(
            "/health-sync/history/v1/disconnect",
            body: Body(generation: generation)
        )
        invalidateCache(matching: "/health-sync/history", historyAccessChanged: true)
        return result
    }

    func deleteHealthHistoryData(generation: Int) async throws -> HealthHistoryDeleteResult {
        struct Body: Encodable { let generation: Int }
        let result: HealthHistoryDeleteResult = try await deleteRequest(
            "/health-sync/history/v1/data",
            body: Body(generation: generation)
        )
        invalidateCache(matching: "/health-sync/history", historyAccessChanged: true)
        return result
    }
}
