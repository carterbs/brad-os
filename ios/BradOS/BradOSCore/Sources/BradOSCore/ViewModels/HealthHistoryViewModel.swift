import Foundation

public enum HealthHistoryFeatureState: Equatable, Sendable {
    case idle
    case loaded
    case notConfigured
    case requiresSignIn
    case failed(String)
}

@MainActor
@Observable
public final class HealthHistoryViewModel {

    public var status: HealthHistorySyncStatus?
    public var dailyMovement: [DailyMovementRecord] = []
    public var workouts: [ImportedWorkoutRecord] = []
    public var measurements: [DiscreteMeasurementRecord] = []
    public var overnightVitals: [OvernightVitalsRecord] = []
    public var legacyActivities: [LegacyActivityProjection] = []
    public var reconciledActivities: [ReconciledActivity] = []
    public var isLoading = false
    public var error: String?
    public var featureState: HealthHistoryFeatureState = .idle
    public var reportingTimeZone: TimeZone = .current
    public var legacyOwnerConfigured = false

    private let apiClient: any HealthHistoryAPIProviding
    private let nowProvider: @Sendable () -> Date

    public init(
        apiClient: any HealthHistoryAPIProviding = MockAPIClient(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.apiClient = apiClient
        self.nowProvider = now
    }

    public var isAvailable: Bool {
        featureState == .loaded
    }

    public var unavailableMessage: String? {
        switch featureState {
        case .notConfigured:
            return "Apple Health history is not available on this server yet. Existing health sync continues to work."
        case .requiresSignIn:
            return "Sign in with the provisioned owner account under Health Sync to view this history."
        case .failed(let message):
            return message
        default:
            return nil
        }
    }

    public func load() async {
        isLoading = true
        error = nil
        defer { isLoading = false }

        do {
            let loadedStatus = try await apiClient.getHealthHistoryStatus()
            status = loadedStatus
            if !loadedStatus.configured {
                featureState = .notConfigured
                return
            }
            if let identifier = loadedStatus.reportingTimeZone,
               let zone = TimeZone(identifier: identifier) {
                reportingTimeZone = zone
            }
            let now = nowProvider()
            let today = HealthHistoryDates.dayString(from: now, timeZone: reportingTimeZone)
            let movementStart = HealthHistoryDates.dayString(
                from: HealthHistoryDates.addingDays(-29, to: now, timeZone: reportingTimeZone),
                timeZone: reportingTimeZone
            )
            let recentStart = HealthHistoryDates.dayString(
                from: HealthHistoryDates.addingDays(-89, to: now, timeZone: reportingTimeZone),
                timeZone: reportingTimeZone
            )
            let historyStart = HealthHistoryDates.dayString(
                from: HealthHistoryDates.addingDays(-364, to: now, timeZone: reportingTimeZone),
                timeZone: reportingTimeZone
            )
            let yearAgoInstant = HealthHistoryDates.instantString(
                from: HealthHistoryDates.addingDays(-364, to: now, timeZone: reportingTimeZone)
            )

            dailyMovement = try await fetchAll { cursor in
                try await apiClient.getHealthHistoryDailyMovement(
                    start: movementStart,
                    end: today,
                    cursor: cursor,
                    limit: 200
                )
            }
            workouts = try await fetchAll { cursor in
                try await apiClient.getHealthHistoryWorkouts(
                    start: yearAgoInstant,
                    end: nil,
                    cursor: cursor,
                    limit: 200
                )
            }.filter { record in
                guard let date = HealthHistoryDates.parseInstant(record.startAt) else { return false }
                let day = HealthHistoryDates.dayString(from: date, timeZone: reportingTimeZone)
                return day >= recentStart && day <= today
            }
            measurements = try await fetchAll { cursor in
                try await apiClient.getHealthHistoryMeasurements(
                    recordType: nil,
                    start: yearAgoInstant,
                    end: nil,
                    cursor: cursor,
                    limit: 200
                )
            }
            overnightVitals = try await fetchAll { cursor in
                try await apiClient.getHealthHistoryOvernightVitals(
                    start: HistoryVitalsStart.day(
                        now: now,
                        timeZone: reportingTimeZone,
                        days: 120
                    ),
                    end: today,
                    cursor: cursor,
                    limit: 200
                )
            }
            measurements = measurements
                .filter { record in
                    guard let date = HealthHistoryDates.parseInstant(record.startAt) else { return true }
                    let day = HealthHistoryDates.dayString(from: date, timeZone: reportingTimeZone)
                    return day >= historyStart
                }
                .sorted { $0.startAt < $1.startAt }
            overnightVitals.sort { $0.wakeDate < $1.wakeDate }
            dailyMovement.sort { $0.date < $1.date }

            do {
                let legacy = try await apiClient.getHealthHistoryLegacyActivities(start: recentStart, end: today)
                legacyOwnerConfigured = legacy.legacyOwnerConfigured
                legacyActivities = legacy.activities
            } catch {
                // Legacy projections are optional; imported Health data still renders.
                legacyActivities = []
                legacyOwnerConfigured = false
            }
            reconciledActivities = HealthHistoryReconciliation.reconcile(
                legacy: legacyActivities,
                imported: workouts,
                timeZone: reportingTimeZone
            )
            featureState = .loaded
        } catch let apiError as APIError {
            switch apiError.code {
            case .healthSyncNotConfigured:
                featureState = .notConfigured
            case .authRequired, .accountNotAllowed, .forbidden:
                featureState = .requiresSignIn
            default:
                error = apiError.localizedDescription
                featureState = .failed(apiError.localizedDescription)
            }
        } catch {
            self.error = error.localizedDescription
            featureState = .failed(error.localizedDescription)
        }
    }

    private func fetchAll<Item: Codable & Sendable>(
        _ fetch: (String?) async throws -> HealthHistoryPage<Item>
    ) async throws -> [Item] {
        var collected: [Item] = []
        var cursor: String?
        for _ in 0..<25 {
            let page = try await fetch(cursor)
            collected.append(contentsOf: page.items)
            guard let next = page.nextCursor, !next.isEmpty, next != cursor else { break }
            cursor = next
        }
        return collected
    }

    // MARK: Movement helpers

    /// Recent days including explicit gaps (nil records) instead of interpolating.
    public func recentMovementDays(count: Int = 7) -> [(date: String, record: DailyMovementRecord?)] {
        let byDate = Dictionary(uniqueKeysWithValues: dailyMovement.map { ($0.date, $0) })
        let now = nowProvider()
        let today = HealthHistoryDates.startOfDay(for: now, timeZone: reportingTimeZone)
        return (0..<count).reversed().map { offset in
            let day = HealthHistoryDates.addingDays(-offset, to: today, timeZone: reportingTimeZone)
            let key = HealthHistoryDates.dayString(from: day, timeZone: reportingTimeZone)
            return (key, byDate[key])
        }
    }

    public func weekStart(for date: Date) -> Date {
        var calendar = HealthHistoryDates.calendar(timeZone: reportingTimeZone)
        calendar.firstWeekday = 2
        let components = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: date)
        let start = calendar.date(from: components) ?? calendar.startOfDay(for: date)
        return calendar.startOfDay(for: start)
    }

    public func weekEnd(for weekStart: Date) -> Date {
        HealthHistoryDates.addingDays(6, to: weekStart, timeZone: reportingTimeZone)
    }

    public func weekDayStrings(starting weekStart: Date) -> [String] {
        (0..<7).map { offset in
            let day = HealthHistoryDates.addingDays(offset, to: weekStart, timeZone: reportingTimeZone)
            return HealthHistoryDates.dayString(from: day, timeZone: reportingTimeZone)
        }
    }

    public func activities(inWeekStarting weekStart: Date) -> [ReconciledActivity] {
        let start = weekStart
        let end = HealthHistoryDates.addingDays(7, to: weekStart, timeZone: reportingTimeZone)
        return reconciledActivities
            .filter { $0.date >= start && $0.date < end }
            .sorted { lhs, rhs in
                if lhs.date != rhs.date { return lhs.date > rhs.date }
                return lhs.id < rhs.id
            }
    }

    public func totalDurationSeconds(inWeekStarting weekStart: Date) -> Double {
        activities(inWeekStarting: weekStart).reduce(0) { $0 + ($1.durationSeconds ?? 0) }
    }

    // MARK: History helpers

    public func measurementRecords(of type: DiscreteMeasurementType) -> [DiscreteMeasurementRecord] {
        measurements
            .filter { $0.recordType == type && $0.value != nil }
            .sorted { $0.startAt < $1.startAt }
    }

    public func wristTemperatureDeviation(
        for record: OvernightVitalsRecord
    ) -> Double? {
        guard let value = record.wristTemperatureCelsius else { return nil }
        let key = HealthHistoryOvernightReducer.wristBaselineSourceKey(
            sourceName: record.sourceName,
            sourceBundle: record.sourceBundle,
            deviceRevision: record.wristTemperatureDeviceRevision
        ) ?? ""
        let prior = overnightVitals
            .filter { $0.wakeDate < record.wakeDate }
            .compactMap { prior -> NightlyTemperatureObservation? in
                guard let celsius = prior.wristTemperatureCelsius else { return nil }
                let priorKey = HealthHistoryOvernightReducer.wristBaselineSourceKey(
                    sourceName: prior.sourceName,
                    sourceBundle: prior.sourceBundle,
                    deviceRevision: prior.wristTemperatureDeviceRevision
                ) ?? ""
                return NightlyTemperatureObservation(
                    wakeDate: prior.wakeDate,
                    sourceKey: priorKey,
                    celsius: celsius
                )
            }
        return HealthHistoryOvernightReducer.bradOSDeviation(
            currentCelsius: value,
            currentSourceKey: key,
            priorNights: prior
        )
    }

    public func chartPoints(of type: DiscreteMeasurementType) -> [HealthMetricChartPoint] {
        measurementRecords(of: type).compactMap { record in
            guard let value = record.value,
                  let date = HealthHistoryDates.parseInstant(record.startAt) else { return nil }
            return HealthMetricChartPoint(date: date, value: value)
        }
    }

    public func overnightChartPoints(for metric: HealthMetric) -> [HealthMetricChartPoint] {
        overnightVitals.compactMap { record in
            guard let day = HealthHistoryDates.parseDay(record.wakeDate, timeZone: reportingTimeZone)
            else { return nil }
            if metric == .respiratoryRate {
                guard let value = record.respiratoryRateMedianBreathsPerMin else { return nil }
                return HealthMetricChartPoint(date: day, value: value)
            }
            guard let value = record.wristTemperatureCelsius else { return nil }
            return HealthMetricChartPoint(date: day, value: value)
        }
    }
}

private enum HistoryVitalsStart {
    static func day(now: Date, timeZone: TimeZone, days: Int) -> String {
        let start = HealthHistoryDates.addingDays(-(days - 1), to: now, timeZone: timeZone)
        return HealthHistoryDates.dayString(from: start, timeZone: timeZone)
    }
}
