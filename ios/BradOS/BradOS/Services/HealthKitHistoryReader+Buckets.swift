import Foundation
import HealthKit
import BradOSCore

extension HealthKitHistoryReader {

    func rebuildBuckets(
        refs: [HealthHistoryBucketRef],
        timeZone: TimeZone,
        now: Date
    ) async throws -> HealthHistoryRebuiltBuckets {
        var rebuilt = HealthHistoryRebuiltBuckets()
        for ref in Array(Set(refs)) {
            switch ref.group {
            case .dailyMovement:
                try await rebuildDaily(ref, into: &rebuilt, timeZone: timeZone, now: now)
            case .overnightVitals:
                try await rebuildOvernight(ref, into: &rebuilt, timeZone: timeZone, now: now)
            case .measurements:
                try await rebuildMeasurement(ref, into: &rebuilt, timeZone: timeZone, now: now)
            case .workouts:
                continue
            }
        }
        return rebuilt
    }

    private func rebuildDaily(
        _ ref: HealthHistoryBucketRef,
        into rebuilt: inout HealthHistoryRebuiltBuckets,
        timeZone: TimeZone,
        now: Date
    ) async throws {
        guard let day = HealthHistoryDates.parseDay(ref.key, timeZone: timeZone) else { return }
        let start = HealthHistoryDates.startOfDay(for: day, timeZone: timeZone)
        let end = HealthHistoryDates.addingDays(1, to: start, timeZone: timeZone)
        let data = try await fetchDailyMovement(
            WindowQuery(
                start: start,
                endExclusive: end,
                startDay: ref.key,
                endDay: ref.key,
                timeZone: timeZone,
                now: now
            )
        )
        if let record = data.dailyMovement.first {
            rebuilt.records.dailyMovement.append(record)
        } else {
            rebuilt.deletedRefs.append(ref)
        }
    }

    private func rebuildOvernight(
        _ ref: HealthHistoryBucketRef,
        into rebuilt: inout HealthHistoryRebuiltBuckets,
        timeZone: TimeZone,
        now: Date
    ) async throws {
        guard HealthHistoryDates.parseDay(ref.key, timeZone: timeZone) != nil else { return }
        let data = try await fetchOvernightWindow(
            startDay: ref.key,
            endDay: ref.key,
            timeZone: timeZone,
            now: now
        )
        if let record = data.overnightVitals.first {
            rebuilt.records.overnightVitals.append(record)
        } else {
            rebuilt.deletedRefs.append(ref)
        }
    }

    private func rebuildMeasurement(
        _ ref: HealthHistoryBucketRef,
        into rebuilt: inout HealthHistoryRebuiltBuckets,
        timeZone: TimeZone,
        now: Date
    ) async throws {
        guard let day = HealthHistoryDates.parseDay(ref.key, timeZone: timeZone) else { return }
        let start = HealthHistoryDates.startOfDay(for: day, timeZone: timeZone)
        let end = HealthHistoryDates.addingDays(1, to: start, timeZone: timeZone)
        let (records, _) = try await measurementRecords(
            start: start.addingTimeInterval(-3600),
            end: end.addingTimeInterval(3600),
            timeZone: timeZone,
            now: now
        )
        rebuilt.records.measurements.append(contentsOf: records)
    }
}
