import Foundation

/// Clear older transport-level responses when the user refreshes or a reporting day expires.
public protocol HealthExplorerResponseCacheInvalidating {
    func invalidateHealthExplorerResponses()
}

enum HealthExplorerCacheSlot: String, Hashable, Sendable {
    case status
    case dailyMovement
    case workouts
    case measurements
    case overnightVitals
    case legacyActivities
    case hrv
    case rhr
    case sleep
    case weight
    case recoveryBaseline
    case trainingSummary
    case trainingCalendar
    case cyclingVO2Max
}

struct HealthExplorerCacheKey: Hashable, Sendable {
    let scope: HealthExplorerScope
    let range: HealthTimeRange
    let startDay: String
    let endDay: String
    let timeZoneIdentifier: String
    let generation: Int
    let slot: HealthExplorerCacheSlot
}

private struct HealthExplorerCacheBox<Value> {
    let value: Value
}

@MainActor
final class HealthExplorerDataLoader {
    static let pageLimit = 200
    static let maxPages = 100
    static let trainingMaxSpanDays = 185

    let apiClient: any APIClientProtocol
    let historyAPI: (any HealthHistoryAPIProviding)?
    let explorerAPI: (any HealthExplorerAPIProviding)?

    private var cache: [HealthExplorerCacheKey: Any] = [:]

    init(apiClient: any APIClientProtocol) {
        self.apiClient = apiClient
        self.historyAPI = apiClient as? any HealthHistoryAPIProviding
        self.explorerAPI = apiClient as? any HealthExplorerAPIProviding
    }

    func clearCache(includingResponses: Bool = false) {
        cache.removeAll()
        if includingResponses {
            (apiClient as? any HealthExplorerResponseCacheInvalidating)?.invalidateHealthExplorerResponses()
        }
    }

    func fetchStatus(
        key: HealthExplorerCacheKey
    ) async throws -> HealthHistorySyncStatus {
        if let cached: HealthHistorySyncStatus = cachedValue(key: key) {
            return cached
        }
        guard let historyAPI else {
            throw APIError(code: .healthSyncNotConfigured, message: "Apple Health history is unavailable.", statusCode: 503)
        }
        let status = try await historyAPI.getHealthHistoryStatus()
        store(status, key: key)
        return status
    }

    func fetchDailyMovement(
        bounds: HealthDateBounds,
        key: HealthExplorerCacheKey
    ) async throws -> [DailyMovementRecord] {
        if let cached: [DailyMovementRecord] = cachedValue(key: key) {
            return cached
        }
        guard let historyAPI else { throw providerUnavailable("Apple Health history") }
        let fetched = try await fetchAll(key: key) { cursor in
            try await historyAPI.getHealthHistoryDailyMovement(
                start: bounds.startDay,
                end: bounds.endDay,
                cursor: cursor,
                limit: Self.pageLimit
            )
        }
        let records = try await Self.filtered(fetched) { bounds.contains(day: $0.date) }
        store(records, key: key)
        return records
    }

    func fetchWorkouts(
        bounds: HealthDateBounds,
        timeZone: TimeZone,
        key: HealthExplorerCacheKey
    ) async throws -> [ImportedWorkoutRecord] {
        if let cached: [ImportedWorkoutRecord] = cachedValue(key: key) {
            return cached
        }
        guard let historyAPI else { throw providerUnavailable("Apple Health history") }
        let fetched = try await fetchAll(key: key) { cursor in
            try await historyAPI.getHealthHistoryWorkouts(
                start: HealthHistoryDates.instantString(from: bounds.start),
                end: HealthHistoryDates.instantString(from: bounds.inclusiveEnd),
                cursor: cursor,
                limit: Self.pageLimit
            )
        }
        let records = try await Self.filtered(fetched) { record in
            guard let date = HealthHistoryDates.parseInstant(record.startAt) else { return false }
            return bounds.contains(date)
        }
        store(records, key: key)
        return records
    }

    func fetchMeasurements(
        bounds: HealthDateBounds,
        key: HealthExplorerCacheKey
    ) async throws -> [DiscreteMeasurementRecord] {
        if let cached: [DiscreteMeasurementRecord] = cachedValue(key: key) {
            return cached
        }
        guard let historyAPI else { throw providerUnavailable("Apple Health history") }
        let fetched = try await fetchAll(key: key) { cursor in
            try await historyAPI.getHealthHistoryMeasurements(
                recordType: nil,
                start: HealthHistoryDates.instantString(from: bounds.start),
                end: HealthHistoryDates.instantString(from: bounds.inclusiveEnd),
                cursor: cursor,
                limit: Self.pageLimit
            )
        }
        let records = try await Self.filtered(fetched) { record in
            guard let date = HealthHistoryDates.parseInstant(record.startAt) else { return false }
            return bounds.contains(date)
        }
        store(records, key: key)
        return records
    }

    func fetchOvernightVitals(
        bounds: HealthDateBounds,
        timeZone: TimeZone,
        key: HealthExplorerCacheKey
    ) async throws -> [OvernightVitalsRecord] {
        if let cached: [OvernightVitalsRecord] = cachedValue(key: key) {
            return cached
        }
        guard let historyAPI else { throw providerUnavailable("Apple Health history") }
        let fetched = try await fetchAll(key: key) { cursor in
            try await historyAPI.getHealthHistoryOvernightVitals(
                start: bounds.startDay,
                end: bounds.endDay,
                cursor: cursor,
                limit: Self.pageLimit
            )
        }
        let records = try await Self.filtered(fetched) { record in
            guard let date = HealthHistoryDates.parseDay(record.wakeDate, timeZone: timeZone) else {
                return false
            }
            return bounds.contains(date)
        }
        store(records, key: key)
        return records
    }

    func fetchLegacyActivities(
        bounds: HealthDateBounds,
        timeZone: TimeZone,
        key: HealthExplorerCacheKey
    ) async throws -> LegacyActivitiesResponse {
        if let cached: LegacyActivitiesResponse = cachedValue(key: key) {
            return cached
        }
        guard let historyAPI else { throw providerUnavailable("Apple Health history") }
        let response = try await historyAPI.getHealthHistoryLegacyActivities(
            start: bounds.startDay,
            end: bounds.endDay
        )
        let filtered = try await Self.filtered(response.activities) { activity in
            guard let date = HealthHistoryDates.parseInstant(activity.startAt) else { return false }
            let day = HealthHistoryDates.dayString(from: date, timeZone: timeZone)
            return bounds.contains(day: day)
        }
        let result = LegacyActivitiesResponse(
            legacyOwnerConfigured: response.legacyOwnerConfigured,
            activities: filtered
        )
        store(result, key: key)
        return result
    }

    func fetchHRVHistory(
        days: Int,
        key: HealthExplorerCacheKey
    ) async throws -> [HRVHistoryEntry] {
        if let cached: [HRVHistoryEntry] = cachedValue(key: key) {
            return cached
        }
        let entries = try await apiClient.getHRVHistory(days: days)
        store(entries, key: key)
        return entries
    }

    func fetchRHRHistory(
        days: Int,
        key: HealthExplorerCacheKey
    ) async throws -> [RHRHistoryEntry] {
        if let cached: [RHRHistoryEntry] = cachedValue(key: key) {
            return cached
        }
        let entries = try await apiClient.getRHRHistory(days: days)
        store(entries, key: key)
        return entries
    }

    func fetchSleepHistory(
        days: Int,
        key: HealthExplorerCacheKey
    ) async throws -> [SleepHistoryEntry] {
        if let cached: [SleepHistoryEntry] = cachedValue(key: key) {
            return cached
        }
        let entries = try await apiClient.getSleepHistory(days: days)
        store(entries, key: key)
        return entries
    }

    func fetchWeightHistory(
        days: Int = 365,
        key: HealthExplorerCacheKey
    ) async throws -> [HealthWeightRecord] {
        if let cached: [HealthWeightRecord] = cachedValue(key: key) {
            return cached
        }
        guard let explorerAPI else { throw providerUnavailable("Weight history") }
        let records = try await explorerAPI.getHealthWeightHistory(days: days)
        store(records, key: key)
        return records
    }

    func fetchRecoveryBaseline(
        key: HealthExplorerCacheKey
    ) async throws -> HealthRecoveryBaseline? {
        if let box = cache[key] as? HealthExplorerCacheBox<HealthRecoveryBaseline?> {
            return box.value
        }
        guard let explorerAPI else { throw providerUnavailable("Recovery baseline") }
        let baseline = try await explorerAPI.getHealthRecoveryBaseline()
        store(Optional(baseline), key: key)
        return baseline
    }

    func fetchTrainingSummary(
        key: HealthExplorerCacheKey
    ) async throws -> HealthTrainingSummary {
        if let cached: HealthTrainingSummary = cachedValue(key: key) {
            return cached
        }
        guard let explorerAPI else { throw providerUnavailable("Training consistency") }
        let summary = try await explorerAPI.getHealthTrainingSummary()
        store(summary, key: key)
        return summary
    }

    func fetchCyclingVO2MaxHistory(
        key: HealthExplorerCacheKey
    ) async throws -> [HealthCyclingVO2MaxRecord] {
        if let cached: [HealthCyclingVO2MaxRecord] = cachedValue(key: key) {
            return cached
        }
        guard let explorerAPI else { throw providerUnavailable("Cycling VO₂ history") }
        let records = try await explorerAPI.getHealthCyclingVO2MaxHistory()
        store(records, key: key)
        return records
    }

    func fetchTrainingCalendar(
        window: HealthRangeWindow,
        key: HealthExplorerCacheKey
    ) async throws -> HealthTrainingCalendar {
        if let cached: HealthTrainingCalendar = cachedValue(key: key) {
            return cached
        }
        guard let explorerAPI else { throw providerUnavailable("Training calendar") }
        let chunks = trainingChunks(window: window)
        var calendars: [HealthTrainingCalendar] = []
        for chunk in chunks {
            try Task.checkCancellation()
            calendars.append(
                try await fetchTrainingChunk(
                    from: chunk.from,
                    to: chunk.to,
                    explorerAPI: explorerAPI
                )
            )
        }
        // The training reducer deduplicates and sorts these entries once, off the main actor.
        let entries = try await Self.filtered(calendars.flatMap(\.entries)) { window.current.contains(day: $0.date) }
        guard let summary = calendars.last?.summary else {
            throw APIError.unknown("Training calendar returned no summary")
        }
        let calendar = HealthTrainingCalendar(summary: summary, entries: entries)
        store(calendar, key: key)
        return calendar
    }

    func trainingChunks(window: HealthRangeWindow) -> [(from: String, to: String)] {
        let calendar = HealthHistoryDates.calendar(timeZone: window.timeZone)
        guard let endDate = HealthHistoryDates.parseDay(
            window.current.endDay,
            timeZone: window.timeZone
        ) else {
            return []
        }
        var chunks: [(from: String, to: String)] = []
        var cursor = window.current.start
        while cursor <= endDate {
            let candidateEnd = calendar.date(
                byAdding: .day,
                value: Self.trainingMaxSpanDays,
                to: cursor
            ) ?? endDate
            let chunkEnd = min(candidateEnd, endDate)
            let from = HealthHistoryDates.dayString(from: cursor, timeZone: window.timeZone)
            let to = HealthHistoryDates.dayString(from: chunkEnd, timeZone: window.timeZone)
            chunks.append((from, to))
            guard let next = calendar.date(byAdding: .day, value: 1, to: chunkEnd) else { break }
            cursor = next
        }
        return chunks
    }

    private func fetchTrainingChunk(
        from: String,
        to: String,
        explorerAPI: any HealthExplorerAPIProviding
    ) async throws -> HealthTrainingCalendar {
        try Task.checkCancellation()
        let chunk = try await explorerAPI.getHealthTrainingCalendar(from: from, to: to)
        try Task.checkCancellation()
        return chunk
    }

    private func fetchAll<Item: Codable & Sendable>(
        key: HealthExplorerCacheKey,
        fetch: (String?) async throws -> HealthHistoryPage<Item>
    ) async throws -> [Item] {
        var items: [Item] = []
        var cursor: String?
        var seenCursors = Set<String>()
        for _ in 0..<Self.maxPages {
            try Task.checkCancellation()
            let page = try await fetch(cursor)
            try Task.checkCancellation()
            items.append(contentsOf: page.items)
            guard let next = page.nextCursor,
                  !next.isEmpty,
                  next != cursor,
                  seenCursors.insert(next).inserted else {
                return items
            }
            cursor = next
        }
        throw APIError.unknown("Health history pagination exceeded the bounded page limit")
    }

    #if compiler(>=6.2)
    @concurrent
    #endif
    nonisolated private static func filtered<Element: Sendable>(
        _ records: [Element],
        by include: @Sendable (Element) -> Bool
    ) async throws -> [Element] {
        try Task.checkCancellation()
        return try records.filter { record in
            try Task.checkCancellation()
            return include(record)
        }
    }

    private func cachedValue<Value>(
        key: HealthExplorerCacheKey
    ) -> Value? {
        (cache[key] as? HealthExplorerCacheBox<Value>)?.value
    }

    private func store<Value>(
        _ value: Value,
        key: HealthExplorerCacheKey
    ) {
        guard !Task.isCancelled else { return }
        cache[key] = HealthExplorerCacheBox(value: value)
    }

    private func providerUnavailable(_ source: String) -> APIError {
        APIError(code: .notEnrolled, message: "\(source) is unavailable.", statusCode: 503)
    }
}
