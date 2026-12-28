import Foundation
import HealthKit
import BradOSCore

/// HealthKit-backed local data source for the Apple Health history feature.
/// Aggregate values are derived by pure reducers from bounded reads.
final class HealthKitHistoryReader: HealthHistoryLocalDataSource, @unchecked Sendable {
    let engine: HealthKitHistoryQuerying
    let isHealthDataAvailable: Bool

    static let quantityIdentifierOrder: [HKQuantityTypeIdentifier] = [
        .stepCount,
        .bodyMass,
        .bodyFatPercentage,
        .leanBodyMass,
        .vo2Max,
        .heartRateRecoveryOneMinute,
        .respiratoryRate,
        .appleSleepingWristTemperature,
    ]

    init(
        healthStore: HKHealthStore,
        engine: HealthKitHistoryQuerying? = nil,
        isHealthDataAvailable: Bool = HKHealthStore.isHealthDataAvailable()
    ) {
        self.engine = engine ?? HealthKitHistoryQueryEngine(healthStore: healthStore)
        self.isHealthDataAvailable = isHealthDataAvailable
    }

    func supports(_ identifier: HKQuantityTypeIdentifier) -> Bool {
        guard isHealthDataAvailable,
              let type = HKQuantityType.quantityType(forIdentifier: identifier) else { return false }
        return engine.authorizationReadTypes().contains(type)
    }

    // MARK: Authorization

    func requestHistoryAuthorization() async throws -> HealthHistoryAuthorizationResult {
        guard isHealthDataAvailable else {
            return HealthHistoryAuthorizationResult(
                supportedGroups: [],
                unsupportedGroups: HealthHistoryGroup.allCases
            )
        }
        let readTypes = engine.authorizationReadTypes()
        try await engine.requestAuthorization(readTypes: readTypes)
        let groups = Self.groupSupport(readTypes: readTypes)
        return HealthHistoryAuthorizationResult(
            supportedGroups: groups.supported,
            unsupportedGroups: groups.unsupported
        )
    }

    private static func groupSupport(
        readTypes: Set<HKObjectType>
    ) -> (supported: [HealthHistoryGroup], unsupported: [HealthHistoryGroup]) {
        func hasQuantity(_ identifier: HKQuantityTypeIdentifier) -> Bool {
            guard let type = HKQuantityType.quantityType(forIdentifier: identifier) else { return false }
            return readTypes.contains(type)
        }
        let supported = HealthHistoryGroup.allCases.filter { group in
            switch group {
            case .dailyMovement:
                return hasQuantity(.stepCount) && readTypes.contains(.workoutType())
            case .workouts:
                return readTypes.contains(.workoutType())
            case .measurements:
                return hasQuantity(.bodyFatPercentage) || hasQuantity(.leanBodyMass)
                    || hasQuantity(.vo2Max) || hasQuantity(.heartRateRecoveryOneMinute)
            case .overnightVitals:
                return readTypes.contains(HKCategoryType(.sleepAnalysis))
                    && (hasQuantity(.respiratoryRate)
                        || hasQuantity(.appleSleepingWristTemperature))
            }
        }
        let supportedSet = Set(supported)
        return (supported, HealthHistoryGroup.allCases.filter { !supportedSet.contains($0) })
    }

    // MARK: Preview

    func preview(windowDays: Int, timeZone: TimeZone, now: Date) async throws -> HealthHistoryPreview {
        let calendar = HealthHistoryDates.calendar(timeZone: timeZone)
        let endDate = calendar.startOfDay(for: now)
        let startDate = HealthHistoryDates.addingDays(-(windowDays - 1), to: endDate, timeZone: timeZone)
        let startDay = HealthHistoryDates.dayString(from: startDate, timeZone: timeZone)
        let endDay = HealthHistoryDates.dayString(from: endDate, timeZone: timeZone)
        var groups: [HealthHistoryPreview.GroupPreview] = []
        for group in HealthHistoryGroup.allCases {
            groups.append(
                await previewGroup(
                    group,
                    startDay: startDay,
                    endDay: endDay,
                    timeZone: timeZone,
                    now: now
                )
            )
        }
        return HealthHistoryPreview(
            generatedAt: HealthHistoryDates.instantString(from: now),
            reportingTimeZone: timeZone.identifier,
            windowDays: windowDays,
            groups: groups
        )
    }

    private func previewGroup(
        _ group: HealthHistoryGroup,
        startDay: String,
        endDay: String,
        timeZone: TimeZone,
        now: Date
    ) async -> HealthHistoryPreview.GroupPreview {
        guard isHealthDataAvailable else {
            return .init(
                group: group,
                availability: .unsupported,
                sampleCount: 0,
                bucketCount: 0,
                dateStart: nil,
                dateEnd: nil,
                message: "Health data is unavailable on this device"
            )
        }
        do {
            let data = try await fetchWindow(
                group: group,
                startDay: startDay,
                endDay: endDay,
                timeZone: timeZone,
                now: now
            )
            let dates = datesForRecords(group, data: data)
            let counts = previewCounts(group, data: data)
            return .init(
                group: group,
                availability: data.availability,
                sampleCount: counts.samples,
                bucketCount: counts.buckets,
                dateStart: dates.first,
                dateEnd: dates.last,
                message: previewMessage(group: group, availability: data.availability)
            )
        } catch {
            return .init(
                group: group,
                availability: .error,
                sampleCount: 0,
                bucketCount: 0,
                dateStart: nil,
                dateEnd: nil,
                message: "Temporary HealthKit query failure. Try again."
            )
        }
    }

    private func previewCounts(
        _ group: HealthHistoryGroup,
        data: HealthHistoryGroupData
    ) -> (samples: Int, buckets: Int) {
        switch group {
        case .dailyMovement:
            let sampleCount = data.dailyMovement.filter { $0.steps != nil }.count
                + data.sampleBuckets.count
            return (sampleCount, data.dailyMovement.count)
        case .workouts:
            return (data.workouts.count, data.workouts.count)
        case .measurements:
            return (data.measurements.count, data.measurements.count)
        case .overnightVitals:
            let sampleCount = data.overnightVitals.reduce(0) {
                $0 + ($1.respiratoryRateSampleCount ?? 0)
                    + ($1.wristTemperatureCelsius == nil ? 0 : 1)
            }
            return (sampleCount, data.overnightVitals.count)
        }
    }

    private func previewMessage(
        group: HealthHistoryGroup,
        availability: HealthHistoryAvailability
    ) -> String? {
        switch availability {
        case .none:
            return "No readable samples in this window. Health access may be limited or there may be no data."
        case .partial:
            if group == .measurements {
                return "Some measurement types have no readable samples; available readings still sync."
            }
            if group == .overnightVitals {
                return "Some Watch overnight readings are unavailable; sleep coverage still syncs."
            }
            return "Partial coverage in this window."
        case .unsupported:
            return "Not supported on this device"
        case .error:
            return "Temporary query failure"
        case .full:
            return nil
        }
    }

    private func datesForRecords(
        _ group: HealthHistoryGroup,
        data: HealthHistoryGroupData
    ) -> [String] {
        let values: [String]
        switch group {
        case .dailyMovement: values = data.dailyMovement.map(\.date)
        case .workouts: values = data.workouts.map { String($0.startAt.prefix(10)) }
        case .measurements: values = data.measurements.map { String($0.startAt.prefix(10)) }
        case .overnightVitals: values = data.overnightVitals.map(\.wakeDate)
        }
        return Array(Set(values)).sorted()
    }

    // MARK: Earliest readable

    func earliestReadableDay(for group: HealthHistoryGroup, timeZone: TimeZone) async -> String? {
        guard isHealthDataAvailable else { return nil }
        let notBefore = engine.earliestPermittedSampleDate()
        guard let earliest = await engine.earliestSampleDate(for: group, notBefore: notBefore) else {
            return nil
        }
        return HealthHistoryDates.dayString(from: earliest, timeZone: timeZone)
    }

    // MARK: Window dispatch

    struct WindowQuery {
        let start: Date
        let endExclusive: Date
        let startDay: String
        let endDay: String
        let timeZone: TimeZone
        let now: Date
    }

    func fetchWindow(
        group: HealthHistoryGroup,
        startDay: String,
        endDay: String,
        timeZone: TimeZone,
        now: Date
    ) async throws -> HealthHistoryGroupData {
        let calendar = HealthHistoryDates.calendar(timeZone: timeZone)
        guard let startDate = HealthHistoryDates.parseDay(startDay, timeZone: timeZone),
              let endDate = HealthHistoryDates.parseDay(endDay, timeZone: timeZone) else {
            return HealthHistoryGroupData(availability: .none)
        }
        let start = calendar.startOfDay(for: startDate)
        let endDayStart = calendar.startOfDay(for: endDate)
        let endExclusive = HealthHistoryDates.addingDays(1, to: endDayStart, timeZone: timeZone)
        let query = WindowQuery(
            start: start,
            endExclusive: endExclusive,
            startDay: startDay,
            endDay: endDay,
            timeZone: timeZone,
            now: now
        )
        switch group {
        case .dailyMovement:
            return try await fetchDailyMovement(query)
        case .workouts:
            return try await fetchWorkoutsWindow(
                start: start,
                endExclusive: endExclusive,
                timeZone: timeZone,
                now: now
            )
        case .measurements:
            return try await fetchMeasurementsWindow(query)
        case .overnightVitals:
            return try await fetchOvernightWindow(
                startDay: startDay,
                endDay: endDay,
                timeZone: timeZone,
                now: now
            )
        }
    }
}
