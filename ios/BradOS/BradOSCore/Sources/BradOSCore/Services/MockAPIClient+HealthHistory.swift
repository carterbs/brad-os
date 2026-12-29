import Foundation

// MARK: - Apple Health history

extension MockAPIClient: HealthHistoryAPIProviding {
    public var mockHealthHistoryStatusHandler: (@Sendable () async throws -> HealthHistorySyncStatus)? {
        get { mockHealthExplorer.statusHandler }
        set { mockHealthExplorer.statusHandler = newValue }
    }

    public func getHealthHistoryStatus() async throws -> HealthHistorySyncStatus {
        if let mockHealthHistoryStatusHandler {
            return try await mockHealthHistoryStatusHandler()
        }
        await simulateDelay()
        if let healthHistoryStatusError { throw healthHistoryStatusError }
        try checkForError()
        return mockHealthHistoryStatus
    }

    public func enrollHealthHistory(reportingTimeZone: String) async throws -> HealthHistoryEnrollment {
        await simulateDelay()
        try checkForError()
        mockHealthHistoryStatus = HealthHistorySyncStatus(
            schemaVersion: 1,
            configured: true,
            enrolled: true,
            enabled: true,
            generation: mockHealthHistoryStatus.generation + 1,
            reportingTimeZone: reportingTimeZone,
            lastSuccessfulCommitAt: mockHealthHistoryStatus.lastSuccessfulCommitAt,
            deletionPending: false,
            disconnectedAt: nil,
            groups: mockHealthHistoryStatus.groups
        )
        return HealthHistoryEnrollment(
            generation: mockHealthHistoryStatus.generation,
            reportingTimeZone: reportingTimeZone,
            enabled: true,
            enrolledAt: HealthHistoryDates.instantString(from: Date())
        )
    }

    public func commitHealthHistoryBatch(_ request: HealthHistoryBatchRequest) async throws -> HealthHistoryBatchResponse {
        await simulateDelay()
        try checkForError()
        capturedHealthHistoryBatches.append(request)
        let written = (request.writes?.dailyMovement?.count ?? 0)
            + (request.writes?.workouts?.count ?? 0)
            + (request.writes?.measurements?.count ?? 0)
            + (request.writes?.overnightVitals?.count ?? 0)
        let deleted = (request.deletes?.dailyMovement?.count ?? 0)
            + (request.deletes?.workouts?.count ?? 0)
            + (request.deletes?.measurements?.count ?? 0)
            + (request.deletes?.overnightVitals?.count ?? 0)
        return HealthHistoryBatchResponse(
            committed: true,
            replayed: false,
            requestId: request.requestId,
            generation: request.generation,
            committedAt: HealthHistoryDates.instantString(from: Date()),
            written: written,
            deleted: deleted,
            group: request.progress.map { progress in
                SyncGroupState(
                    group: progress.group,
                    availability: progress.availability,
                    coverageStart: progress.coverageStart,
                    coverageEnd: progress.coverageEnd,
                    lastSuccessfulCommitAt: HealthHistoryDates.instantString(from: Date()),
                    reducerVersion: progress.reducerVersion,
                    progress: progress.progress
                )
            }
        )
    }

    public func getHealthHistoryDailyMovement(
        start: String?,
        end: String?,
        cursor: String?,
        limit: Int?
    ) async throws -> HealthHistoryPage<DailyMovementRecord> {
        await simulateDelay()
        if let healthHistoryStatusError { throw healthHistoryStatusError }
        try checkForError()
        let filtered = mockDailyMovement.filter { item in
            let afterStart = start.map { item.date >= $0 } ?? true
            let beforeEnd = end.map { item.date <= $0 } ?? true
            let afterCursor = cursor.map { item.date > $0 } ?? true
            return afterStart && beforeEnd && afterCursor
        }.sorted { $0.date < $1.date }
        let cap = limit ?? 100
        let page = Array(filtered.prefix(cap))
        return HealthHistoryPage(
            items: page,
            nextCursor: filtered.count > cap ? page.last?.date : nil
        )
    }

    public func getHealthHistoryWorkouts(
        start: String?,
        end: String?,
        cursor: String?,
        limit: Int?
    ) async throws -> HealthHistoryPage<ImportedWorkoutRecord> {
        await simulateDelay()
        if let healthHistoryStatusError { throw healthHistoryStatusError }
        try checkForError()
        let startDate = start.flatMap(HealthHistoryDates.parseInstant)
        let endDate = end.flatMap(HealthHistoryDates.parseInstant)
        let filtered = mockImportedWorkouts.filter { record in
            guard let date = HealthHistoryDates.parseInstant(record.startAt) else { return false }
            let afterStart = startDate.map { date >= $0 } ?? true
            let beforeEnd = endDate.map { date <= $0 } ?? true
            let afterCursor = cursor.map { workoutCursor(record) > $0 } ?? true
            return afterStart && beforeEnd && afterCursor
        }.sorted { workoutCursor($0) < workoutCursor($1) }
        let cap = limit ?? 100
        let page = Array(filtered.prefix(cap))
        return HealthHistoryPage(
            items: page,
            nextCursor: filtered.count > cap ? page.last.map(workoutCursor) : nil
        )
    }

    public func getHealthHistoryMeasurements(
        recordType: DiscreteMeasurementType?,
        start: String?,
        end: String?,
        cursor: String?,
        limit: Int?
    ) async throws -> HealthHistoryPage<DiscreteMeasurementRecord> {
        await simulateDelay()
        if let healthHistoryStatusError { throw healthHistoryStatusError }
        try checkForError()
        let startDate = start.flatMap(HealthHistoryDates.parseInstant)
        let endDate = end.flatMap(HealthHistoryDates.parseInstant)
        let filtered = mockMeasurements.filter { record in
            guard recordType == nil || record.recordType == recordType,
                  let date = HealthHistoryDates.parseInstant(record.startAt) else {
                return false
            }
            let afterStart = startDate.map { date >= $0 } ?? true
            let beforeEnd = endDate.map { date <= $0 } ?? true
            let afterCursor = cursor.map { measurementCursor(record) > $0 } ?? true
            return afterStart && beforeEnd && afterCursor
        }.sorted { measurementCursor($0) < measurementCursor($1) }
        let cap = limit ?? 100
        let page = Array(filtered.prefix(cap))
        return HealthHistoryPage(
            items: page,
            nextCursor: filtered.count > cap ? page.last.map(measurementCursor) : nil
        )
    }

    private func workoutCursor(_ record: ImportedWorkoutRecord) -> String {
        "\(record.startAt)|\(record.sampleId)"
    }

    private func measurementCursor(_ record: DiscreteMeasurementRecord) -> String {
        "\(record.startAt)|\(record.sampleId)"
    }

    public func getHealthHistoryOvernightVitals(
        start: String?,
        end: String?,
        cursor: String?,
        limit: Int?
    ) async throws -> HealthHistoryPage<OvernightVitalsRecord> {
        await simulateDelay()
        if let healthHistoryStatusError { throw healthHistoryStatusError }
        try checkForError()
        let filtered = mockOvernightVitals.filter { item in
            let afterStart = start.map { item.wakeDate >= $0 } ?? true
            let beforeEnd = end.map { item.wakeDate <= $0 } ?? true
            let afterCursor = cursor.map { item.wakeDate > $0 } ?? true
            return afterStart && beforeEnd && afterCursor
        }.sorted { $0.wakeDate < $1.wakeDate }
        let cap = limit ?? 100
        let page = Array(filtered.prefix(cap))
        return HealthHistoryPage(
            items: page,
            nextCursor: filtered.count > cap ? page.last?.wakeDate : nil
        )
    }

    public func getHealthHistoryLegacyActivities(
        start: String,
        end: String
    ) async throws -> LegacyActivitiesResponse {
        await simulateDelay()
        if let healthHistoryStatusError { throw healthHistoryStatusError }
        try checkForError()
        let filtered = mockLegacyActivities.filter { item in
            guard let date = HealthHistoryDates.parseInstant(item.startAt) else { return false }
            let day = HealthHistoryDates.dayString(from: date, timeZone: .current)
            return day >= start && day <= end
        }
        return LegacyActivitiesResponse(
            legacyOwnerConfigured: !filtered.isEmpty,
            activities: filtered
        )
    }

    public func disconnectHealthHistory(generation: Int) async throws -> HealthHistorySyncStatus {
        await simulateDelay()
        try checkForError()
        mockHealthHistoryStatus = HealthHistorySyncStatus(
            schemaVersion: 1,
            configured: true,
            enrolled: true,
            enabled: false,
            generation: generation + 1,
            reportingTimeZone: mockHealthHistoryStatus.reportingTimeZone,
            lastSuccessfulCommitAt: mockHealthHistoryStatus.lastSuccessfulCommitAt,
            deletionPending: false,
            disconnectedAt: HealthHistoryDates.instantString(from: Date()),
            groups: [:]
        )
        return mockHealthHistoryStatus
    }

    public func deleteHealthHistoryData(generation: Int) async throws -> HealthHistoryDeleteResult {
        await simulateDelay()
        try checkForError()
        mockDailyMovement = []
        mockImportedWorkouts = []
        mockMeasurements = []
        mockOvernightVitals = []
        mockHealthHistoryStatus = HealthHistorySyncStatus(
            schemaVersion: 1,
            configured: true,
            enrolled: true,
            enabled: false,
            generation: generation + 1,
            reportingTimeZone: mockHealthHistoryStatus.reportingTimeZone,
            lastSuccessfulCommitAt: nil,
            deletionPending: false,
            disconnectedAt: mockHealthHistoryStatus.disconnectedAt,
            groups: [:]
        )
        return HealthHistoryDeleteResult(
            deleted: 0,
            deletionPending: false,
            status: mockHealthHistoryStatus
        )
    }
}
