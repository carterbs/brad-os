import Foundation
import HealthKit

enum WatchStepsComplicationPolicy {
    static let dailyStepGoal = 10_000
    static let baselineWindowDays = 7
    static let refreshInterval: TimeInterval = 15 * 60
}

struct WatchStepsReadingResult: Equatable, Sendable {
    let todaySteps: Int?
    let usualStepsAtTime: Int?

    static let unavailable = WatchStepsReadingResult(todaySteps: nil, usualStepsAtTime: nil)
}

struct WatchStepInterval: Equatable, Sendable {
    let start: Date
    let end: Date
}

protocol WatchStepCountQuerying: Sendable {
    var isAvailable: Bool { get }
    func cumulativeSteps(from start: Date, to end: Date) async -> Int?
}

struct WatchHealthKitStepCountQuerying: WatchStepCountQuerying, @unchecked Sendable {
    private let healthStore: HKHealthStore

    init(healthStore: HKHealthStore = HKHealthStore()) {
        self.healthStore = healthStore
    }

    var isAvailable: Bool {
        HKHealthStore.isHealthDataAvailable()
            && HKQuantityType.quantityType(forIdentifier: .stepCount) != nil
    }

    func cumulativeSteps(from start: Date, to end: Date) async -> Int? {
        guard end > start,
              let stepType = HKQuantityType.quantityType(forIdentifier: .stepCount) else {
            return nil
        }
        let predicate = HKQuery.predicateForSamples(
            withStart: start,
            end: end,
            options: [.strictStartDate]
        )
        return await withCheckedContinuation { continuation in
            let query = HKStatisticsQuery(
                quantityType: stepType,
                quantitySamplePredicate: predicate,
                options: .cumulativeSum
            ) { _, statistics, error in
                continuation.resume(returning: Self.stepCount(from: statistics, error: error))
            }
            healthStore.execute(query)
        }
    }

    private static func stepCount(from statistics: HKStatistics?, error: Error?) -> Int? {
        guard error == nil,
              let statistics,
              let sum = statistics.sumQuantity() else { return nil }
        let value = sum.doubleValue(for: HKUnit.count())
        guard value.isFinite, value >= 0, value < Double(Int.max) else { return nil }
        return Int(value.rounded())
    }
}

enum WatchStepsBaseline {
    /// Median of prior same-local-time readings. Missing days are excluded; no data yields nil.
    static func usual(from values: [Int]) -> Int? {
        let valid = values.filter { $0 >= 0 }.sorted()
        guard !valid.isEmpty else { return nil }
        let middle = valid.count / 2
        if valid.count.isMultiple(of: 2) {
            let average = (Double(valid[middle - 1]) + Double(valid[middle])) / 2
            return Int(average.rounded())
        }
        return valid[middle]
    }
}

enum WatchStepsDateMath {
    static func priorDayIntervals(
        now: Date,
        calendar: Calendar,
        days: Int = WatchStepsComplicationPolicy.baselineWindowDays
    ) -> [WatchStepInterval] {
        guard days > 0 else { return [] }
        let todayStart = calendar.startOfDay(for: now)
        return (1...days).compactMap { offset in
            guard let priorDay = calendar.date(byAdding: .day, value: -offset, to: todayStart) else {
                return nil
            }
            let start = calendar.startOfDay(for: priorDay)
            guard let end = sameLocalTime(onDayContaining: start, timeOf: now, calendar: calendar),
                  end > start else {
                return nil
            }
            return WatchStepInterval(start: start, end: end)
        }
    }

    /// Resolves the same wall-clock time on another local day. Nonexistent DST times are skipped.
    static func sameLocalTime(
        onDayContaining day: Date,
        timeOf reference: Date,
        calendar: Calendar
    ) -> Date? {
        let dayParts = calendar.dateComponents([.year, .month, .day], from: day)
        let timeParts = calendar.dateComponents([.hour, .minute, .second], from: reference)
        var components = DateComponents()
        components.calendar = calendar
        components.timeZone = calendar.timeZone
        components.year = dayParts.year
        components.month = dayParts.month
        components.day = dayParts.day
        components.hour = timeParts.hour
        components.minute = timeParts.minute
        components.second = timeParts.second
        guard let resolved = calendar.date(from: components) else { return nil }
        let check = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: resolved
        )
        guard check.year == components.year,
              check.month == components.month,
              check.day == components.day,
              check.hour == components.hour,
              check.minute == components.minute,
              check.second == components.second else {
            return nil
        }
        return resolved
    }
}

struct WatchHealthKitStepsReader: Sendable {
    private let querying: any WatchStepCountQuerying

    init(querying: any WatchStepCountQuerying = WatchHealthKitStepCountQuerying()) {
        self.querying = querying
    }

    func read(at now: Date, calendar: Calendar) async -> WatchStepsReadingResult {
        guard querying.isAvailable else { return .unavailable }
        let todayStart = calendar.startOfDay(for: now)
        let todaySteps = now > todayStart
            ? await querying.cumulativeSteps(from: todayStart, to: now)
            : nil
        var priorValues: [Int] = []
        for interval in WatchStepsDateMath.priorDayIntervals(now: now, calendar: calendar) {
            if let value = await querying.cumulativeSteps(from: interval.start, to: interval.end) {
                priorValues.append(value)
            }
        }
        return WatchStepsReadingResult(
            todaySteps: todaySteps,
            usualStepsAtTime: WatchStepsBaseline.usual(from: priorValues)
        )
    }
}
