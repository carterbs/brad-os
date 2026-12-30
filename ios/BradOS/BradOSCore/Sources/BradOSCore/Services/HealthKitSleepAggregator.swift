import Foundation

public enum HealthKitSleepSampleKind: Hashable, Sendable {
    case inBed
    case asleepCore
    case asleepDeep
    case asleepREM
    case asleepUnspecified
    case awake

    var isAsleep: Bool {
        switch self {
        case .asleepCore, .asleepDeep, .asleepREM, .asleepUnspecified:
            return true
        case .inBed, .awake:
            return false
        }
    }
}

public struct HealthKitSleepSample: Equatable, Sendable {
    public let start: Date
    public let end: Date
    public let kind: HealthKitSleepSampleKind

    public init(start: Date, end: Date, kind: HealthKitSleepSampleKind) {
        self.start = start
        self.end = end
        self.kind = kind
    }
}

public struct HealthKitSleepNight: Equatable {
    public let wakeDate: Date
    public let metrics: SleepMetrics

    public init(wakeDate: Date, metrics: SleepMetrics) {
        self.wakeDate = wakeDate
        self.metrics = metrics
    }
}

public enum HealthKitSleepAggregator {
    public static func nightWindow(
        for wakeDate: Date,
        calendar: Calendar
    ) -> DateInterval {
        let wakeStart = calendar.startOfDay(for: wakeDate)
        let previousDay = calendar.date(byAdding: .day, value: -1, to: wakeStart) ?? wakeStart
        let start = localDate(on: previousDay, hour: 18, calendar: calendar)
        let end = localDate(on: wakeStart, hour: 12, calendar: calendar)
        return DateInterval(start: start, end: end)
    }

    public static func queryWindow(
        days: Int,
        endingOn now: Date,
        calendar: Calendar
    ) -> DateInterval? {
        let dates = wakeDates(days: days, endingOn: now, calendar: calendar)
        guard let earliest = dates.first, let latest = dates.last else { return nil }
        let start = nightWindow(for: earliest, calendar: calendar).start
        let end = nightWindow(for: latest, calendar: calendar).end
        return DateInterval(start: start, end: end)
    }

    public static func aggregate(
        samples: [HealthKitSleepSample],
        forWakeDate wakeDate: Date,
        calendar: Calendar
    ) -> SleepMetrics {
        let window = nightWindow(for: wakeDate, calendar: calendar)
        let clipped = samples.compactMap { clippedSample($0, to: window) }
        return metrics(from: clipped)
    }

    public static func nights(
        samples: [HealthKitSleepSample],
        days: Int,
        endingOn now: Date,
        calendar: Calendar
    ) -> [HealthKitSleepNight] {
        // HealthKit can return a decade of individual stages. Walk them once
        // in time order instead of scanning the full history for every night.
        guard !samples.isEmpty, days > 0 else { return [] }
        let ordered = samples.sorted { $0.start < $1.start }
        var cursor = ordered.startIndex
        var result: [HealthKitSleepNight] = []
        for wakeDate in wakeDates(days: days, endingOn: now, calendar: calendar) {
            let window = nightWindow(for: wakeDate, calendar: calendar)
            var segments: [HealthKitSleepSample] = []
            while cursor < ordered.endIndex, ordered[cursor].start < window.end {
                if let segment = clippedSample(ordered[cursor], to: window) {
                    segments.append(segment)
                }
                cursor += 1
            }
            guard !segments.isEmpty else { continue }
            let totals = metrics(from: segments)
            if totals.totalSleep > 0 {
                result.append(HealthKitSleepNight(wakeDate: wakeDate, metrics: totals))
            }
        }
        return result.reversed()
    }

    private static func wakeDates(
        days: Int,
        endingOn now: Date,
        calendar: Calendar
    ) -> [Date] {
        guard days > 0 else { return [] }
        let today = calendar.startOfDay(for: now)
        return (0..<days).reversed().compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else {
                return nil
            }
            return calendar.startOfDay(for: date)
        }
    }

    private static func localDate(
        on day: Date,
        hour: Int,
        calendar: Calendar
    ) -> Date {
        var components = calendar.dateComponents([.year, .month, .day], from: day)
        components.hour = hour
        components.minute = 0
        components.second = 0
        return calendar.date(from: components) ?? day
    }

    private static func clippedSample(
        _ sample: HealthKitSleepSample,
        to window: DateInterval
    ) -> HealthKitSleepSample? {
        guard sample.end > sample.start else { return nil }
        guard sample.start >= window.start, sample.start < window.end else { return nil }
        let end = min(sample.end, window.end)
        guard end > sample.start else { return nil }
        return HealthKitSleepSample(start: sample.start, end: end, kind: sample.kind)
    }

    private static func metrics(from samples: [HealthKitSleepSample]) -> SleepMetrics {
        let inBedIntervals = mergedIntervals(in: samples) { $0 == .inBed }
        let awakeIntervals = mergedIntervals(in: samples) { $0 == .awake }
        let asleepIntervals = mergedIntervals(in: samples) { $0.isAsleep }
        let sleepIntervals = subtract(awakeIntervals, from: asleepIntervals)

        var claimed = awakeIntervals
        let deep = claim(.asleepDeep, from: samples, claimed: &claimed)
        let rem = claim(.asleepREM, from: samples, claimed: &claimed)
        let coreStage = claim(.asleepCore, from: samples, claimed: &claimed)
        let unspecified = subtract(claimed, from: sleepIntervals)
        let core = coreStage + duration(of: unspecified)

        var metrics = SleepMetrics(
            inBed: duration(of: inBedIntervals),
            totalSleep: duration(of: sleepIntervals),
            core: core,
            deep: deep,
            rem: rem,
            awake: duration(of: awakeIntervals)
        )
        if metrics.inBed == 0 && metrics.totalSleep > 0 {
            metrics.inBed = metrics.totalSleep + metrics.awake
        }
        return metrics
    }

    private static func claim(
        _ kind: HealthKitSleepSampleKind,
        from samples: [HealthKitSleepSample],
        claimed: inout [DateInterval]
    ) -> TimeInterval {
        let intervals = mergedIntervals(in: samples) { $0 == kind }
        let available = subtract(claimed, from: intervals)
        claimed = merge(claimed + available)
        return duration(of: available)
    }

    private static func mergedIntervals(
        in samples: [HealthKitSleepSample],
        matching matches: (HealthKitSleepSampleKind) -> Bool
    ) -> [DateInterval] {
        let intervals = samples
            .filter { matches($0.kind) && $0.end > $0.start }
            .map { DateInterval(start: $0.start, end: $0.end) }
        return merge(intervals)
    }

    private static func merge(_ intervals: [DateInterval]) -> [DateInterval] {
        let sorted = intervals
            .filter { $0.end > $0.start }
            .sorted { $0.start < $1.start }
        var merged: [DateInterval] = []
        for interval in sorted {
            if let last = merged.last, interval.start <= last.end {
                merged[merged.count - 1] = DateInterval(
                    start: last.start,
                    end: max(last.end, interval.end)
                )
            } else {
                merged.append(interval)
            }
        }
        return merged
    }

    private static func subtract(
        _ cutouts: [DateInterval],
        from intervals: [DateInterval]
    ) -> [DateInterval] {
        guard !cutouts.isEmpty else { return intervals }
        var result: [DateInterval] = []
        for interval in intervals {
            var cursor = interval.start
            for cutout in cutouts {
                if cutout.end <= cursor { continue }
                if cutout.start >= interval.end { break }
                if cutout.start > cursor {
                    result.append(DateInterval(start: cursor, end: cutout.start))
                }
                cursor = max(cursor, cutout.end)
                if cursor >= interval.end { break }
            }
            if cursor < interval.end {
                result.append(DateInterval(start: cursor, end: interval.end))
            }
        }
        return result
    }

    private static func duration(of intervals: [DateInterval]) -> TimeInterval {
        var total: TimeInterval = 0
        for interval in intervals {
            total += interval.duration
        }
        return total
    }
}
