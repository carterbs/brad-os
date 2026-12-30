import Foundation

// MARK: - Recovery State

/// Recovery state indicating training readiness
public enum RecoveryState: String, Codable, CaseIterable {
    case ready     // Green - train as planned
    case moderate  // Yellow - reduce intensity
    case recover   // Red - rest or easy only

    public var displayName: String {
        switch self {
        case .ready: return "Ready"
        case .moderate: return "Moderate"
        case .recover: return "Recover"
        }
    }
}

// MARK: - Recovery Data

/// Complete recovery assessment data from HealthKit
public struct RecoveryData: Codable, Equatable {
    public let date: Date
    public let hrvMs: Double
    public let hrvVsBaseline: Double      // % difference from 60-day median
    public let rhrBpm: Double
    public let rhrVsBaseline: Double      // BPM difference from baseline
    public let sleepHours: Double
    public let sleepEfficiency: Double    // 0-100
    public let deepSleepPercent: Double   // 0-100
    public let score: Int                 // 0-100
    public let state: RecoveryState

    public init(
        date: Date,
        hrvMs: Double,
        hrvVsBaseline: Double,
        rhrBpm: Double,
        rhrVsBaseline: Double,
        sleepHours: Double,
        sleepEfficiency: Double,
        deepSleepPercent: Double,
        score: Int,
        state: RecoveryState
    ) {
        self.date = date
        self.hrvMs = hrvMs
        self.hrvVsBaseline = hrvVsBaseline
        self.rhrBpm = rhrBpm
        self.rhrVsBaseline = rhrVsBaseline
        self.sleepHours = sleepHours
        self.sleepEfficiency = sleepEfficiency
        self.deepSleepPercent = deepSleepPercent
        self.score = score
        self.state = state
    }

    /// Compute readiness relative to the personal baseline.
    ///
    /// Missing heart signals or sleep contribute no adjustment. The score is
    /// `75 + HRV + RHR + sleep`, rounded to the nearest integer (ties to even) and
    /// clamped to 0...100.
    public static func calculate(
        date: Date,
        hrvMs: Double?,
        hrvBaseline: RecoveryBaseline?,
        rhrBpm: Double?,
        sleepMetrics: SleepMetrics?
    ) -> RecoveryData {
        let validHRV = validReading(hrvMs)
        let validRHR = validReading(rhrBpm)
        let sleep = sleepResult(sleepMetrics)
        let rawScore = 75.0
            + hrvAdjustment(hrvMs: validHRV, baseline: hrvBaseline)
            + rhrAdjustment(rhrBpm: validRHR, baseline: hrvBaseline)
            + sleep.adjustment
        let score = clampedScore(rawScore)

        return RecoveryData(
            date: date,
            hrvMs: validHRV ?? 0,
            hrvVsBaseline: hrvVsBaseline(hrvMs: validHRV, baseline: hrvBaseline),
            rhrBpm: validRHR ?? 0,
            rhrVsBaseline: rhrVsBaseline(rhrBpm: validRHR, baseline: hrvBaseline),
            sleepHours: sleep.hours,
            sleepEfficiency: sleep.efficiency,
            deepSleepPercent: sleep.deepPercent,
            score: score,
            state: recoveryState(for: score)
        )
    }

    private static func validReading(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return value
    }

    private static func hrvAdjustment(hrvMs: Double?, baseline: RecoveryBaseline?) -> Double {
        guard let hrvMs, let baseline, baseline.hasHRVBaseline else { return 0 }
        let z = (hrvMs - baseline.hrvMedian) / baseline.hrvStdDev
        guard z.isFinite else { return 0 }
        let scaled = z * (z < 0 ? 15.0 : 10.0)
        return clamp(scaled, min: -45, max: 16)
    }

    private static func rhrAdjustment(rhrBpm: Double?, baseline: RecoveryBaseline?) -> Double {
        guard let rhrBpm, let baseline, baseline.hasRHRBaseline else { return 0 }
        return clamp(-2.5 * (rhrBpm - baseline.rhrMedian), min: -30, max: 6)
    }

    private struct SleepResult {
        let hours: Double
        let efficiency: Double
        let deepPercent: Double
        let adjustment: Double
    }

    private static func sleepResult(_ metrics: SleepMetrics?) -> SleepResult {
        guard let metrics, metrics.totalSleep.isFinite, metrics.totalSleep > 0 else {
            return SleepResult(hours: 0, efficiency: 0, deepPercent: 0, adjustment: 0)
        }
        let hours = min(24, metrics.totalSleep / 3600.0)
        let adjustment = hours >= 7
            ? min(2, 2 * (hours - 7))
            : 8 * (hours - 7)
        return SleepResult(
            hours: hours,
            efficiency: sanitizedPercentage(metrics.efficiency),
            deepPercent: sanitizedPercentage(metrics.deepPercent),
            adjustment: adjustment
        )
    }

    private static func sanitizedPercentage(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return clamp(value, min: 0, max: 100)
    }

    private static func clampedScore(_ rawScore: Double) -> Int {
        let bounded = clamp(rawScore, min: 0, max: 100)
        return Int(bounded.rounded(.toNearestOrEven))
    }

    private static func recoveryState(for score: Int) -> RecoveryState {
        if score >= 70 { return .ready }
        if score >= 50 { return .moderate }
        return .recover
    }

    private static func hrvVsBaseline(hrvMs: Double?, baseline: RecoveryBaseline?) -> Double {
        guard let hrvMs, let baseline,
              baseline.hrvMedian.isFinite, baseline.hrvMedian > 0 else { return 0 }
        return ((hrvMs - baseline.hrvMedian) / baseline.hrvMedian) * 100
    }

    private static func rhrVsBaseline(rhrBpm: Double?, baseline: RecoveryBaseline?) -> Double {
        guard let rhrBpm, let baseline,
              baseline.rhrMedian.isFinite, baseline.rhrMedian > 0 else { return 0 }
        return rhrBpm - baseline.rhrMedian
    }

    private static func clamp(_ value: Double, min lower: Double, max upper: Double) -> Double {
        Swift.min(upper, Swift.max(lower, value))
    }
}

// MARK: - Recovery Baseline

/// Baseline values for recovery calculation from the prior 60 local calendar
/// days, excluding today. `hrvStdDev` carries robust dispersion
/// (`1.4826 * median absolute deviation`) for wire compatibility with the
/// existing baseline schema.
public struct RecoveryBaseline: Codable, Equatable {
    public static let windowDays = 60
    public static let currentCalculationVersion = 2
    public static let minimumHRVDayCount = 3
    public static let minimumHRVDispersion = 1.0

    public let hrvMedian: Double
    public let hrvStdDev: Double
    public let rhrMedian: Double
    public let hrvDayCount: Int?
    public let rhrDayCount: Int?
    public let calculationVersion: Int?

    public init(
        hrvMedian: Double,
        hrvStdDev: Double,
        rhrMedian: Double,
        hrvDayCount: Int? = nil,
        rhrDayCount: Int? = nil,
        calculationVersion: Int? = nil
    ) {
        self.hrvMedian = hrvMedian
        self.hrvStdDev = hrvStdDev
        self.rhrMedian = rhrMedian
        self.hrvDayCount = hrvDayCount
        self.rhrDayCount = rhrDayCount
        self.calculationVersion = calculationVersion
    }

    public static let empty = RecoveryBaseline(
        hrvMedian: 0,
        hrvStdDev: 0,
        rhrMedian: 0,
        hrvDayCount: 0,
        rhrDayCount: 0,
        calculationVersion: currentCalculationVersion
    )

    public var isCurrentCalculation: Bool {
        calculationVersion == Self.currentCalculationVersion
    }

    public var hasHRVBaseline: Bool {
        guard hrvMedian.isFinite, hrvMedian > 0,
              hrvStdDev.isFinite, hrvStdDev >= Self.minimumHRVDispersion else {
            return false
        }
        if let hrvDayCount, hrvDayCount < Self.minimumHRVDayCount {
            return false
        }
        return true
    }

    public var hasRHRBaseline: Bool {
        guard rhrMedian.isFinite, rhrMedian > 0 else { return false }
        if let rhrDayCount, rhrDayCount < 1 {
            return false
        }
        return true
    }

    public var isSyncable: Bool {
        hrvMedian.isFinite && hrvMedian > 0 && hrvMedian <= 300
            && hrvStdDev.isFinite && hrvStdDev >= 0
            && rhrMedian.isFinite && rhrMedian >= 30 && rhrMedian <= 200
    }

    public var sampleCount: Int {
        let counts = [hrvDayCount, rhrDayCount].compactMap { $0 }
        guard let maxCount = counts.max() else { return 60 }
        return Swift.min(1000, Swift.max(0, maxCount))
    }

    /// Calculate a baseline from pre-aggregated daily HRV and RHR readings.
    public static func calculate(hrvReadings: [Double], rhrReadings: [Double]) -> RecoveryBaseline {
        makeBaseline(
            hrvValues: validValues(hrvReadings),
            rhrValues: validValues(rhrReadings)
        )
    }

    /// Calculate a baseline from timestamped readings using the prior 60 local
    /// calendar days, excluding today, with daily means for each metric.
    public static func calculate(
        hrvReadings: [HRVReading],
        rhrReadings: [RHRReading],
        referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> RecoveryBaseline {
        let window = baselineWindow(referenceDate: referenceDate, calendar: calendar)
        let hrvValues = dailyMeans(
            hrvReadings,
            date: { $0.date },
            value: { $0.valueMs },
            window: window,
            calendar: calendar
        )
        let rhrValues = dailyMeans(
            rhrReadings,
            date: { $0.date },
            value: { $0.valueBpm },
            window: window,
            calendar: calendar
        )
        return makeBaseline(hrvValues: hrvValues, rhrValues: rhrValues)
    }

    public static func baselineWindow(referenceDate: Date, calendar: Calendar) -> DateInterval {
        let end = calendar.startOfDay(for: referenceDate)
        let start = calendar.date(byAdding: .day, value: -windowDays, to: end) ?? end
        return DateInterval(start: start, end: end)
    }

    /// Default baseline for previews only. Live scoring never falls back to it.
    public static var `default`: RecoveryBaseline {
        RecoveryBaseline(
            hrvMedian: 36.0,
            hrvStdDev: 15.0,
            rhrMedian: 60.0,
            hrvDayCount: windowDays,
            rhrDayCount: windowDays,
            calculationVersion: currentCalculationVersion
        )
    }

    private static func makeBaseline(hrvValues: [Double], rhrValues: [Double]) -> RecoveryBaseline {
        let hrvMedian = median(hrvValues)
        return RecoveryBaseline(
            hrvMedian: hrvMedian,
            hrvStdDev: robustDispersion(hrvValues, center: hrvMedian),
            rhrMedian: median(rhrValues),
            hrvDayCount: hrvValues.count,
            rhrDayCount: rhrValues.count,
            calculationVersion: currentCalculationVersion
        )
    }

    private static func validValues(_ values: [Double]) -> [Double] {
        values.filter { $0.isFinite && $0 > 0 }
    }

    private static func dailyMeans<T>(
        _ readings: [T],
        date: (T) -> Date,
        value: (T) -> Double,
        window: DateInterval,
        calendar: Calendar
    ) -> [Double] {
        var grouped: [Date: [Double]] = [:]
        for reading in readings {
            let readingDate = date(reading)
            let readingValue = value(reading)
            guard readingDate >= window.start, readingDate < window.end,
                  readingValue.isFinite, readingValue > 0 else { continue }
            let day = calendar.startOfDay(for: readingDate)
            grouped[day, default: []].append(readingValue)
        }
        return grouped.keys.sorted().compactMap { day in
            guard let values = grouped[day], !values.isEmpty else { return nil }
            return values.reduce(0, +) / Double(values.count)
        }
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let middle = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[middle - 1] + sorted[middle]) / 2
        }
        return sorted[middle]
    }

    private static func robustDispersion(_ values: [Double], center: Double) -> Double {
        guard values.count >= 2 else { return 0 }
        let deviations = values.map { abs($0 - center) }
        return 1.4826 * median(deviations)
    }
}

// MARK: - Sleep Metrics

/// Sleep stage breakdown from HealthKit
public struct SleepMetrics: Equatable {
    public var inBed: TimeInterval
    public var totalSleep: TimeInterval
    public var core: TimeInterval
    public var deep: TimeInterval
    public var rem: TimeInterval
    public var awake: TimeInterval

    /// Sleep efficiency as percentage (0-100)
    public var efficiency: Double {
        inBed > 0 ? (totalSleep / inBed) * 100 : 0
    }

    /// Deep sleep as percentage of total sleep (0-100)
    public var deepPercent: Double {
        totalSleep > 0 ? (deep / totalSleep) * 100 : 0
    }

    public init(
        inBed: TimeInterval = 0,
        totalSleep: TimeInterval = 0,
        core: TimeInterval = 0,
        deep: TimeInterval = 0,
        rem: TimeInterval = 0,
        awake: TimeInterval = 0
    ) {
        self.inBed = inBed
        self.totalSleep = totalSleep
        self.core = core
        self.deep = deep
        self.rem = rem
        self.awake = awake
    }
}

// MARK: - HRV Reading

/// Historical HRV reading for baseline calculation
public struct HRVReading: Equatable {
    public let date: Date
    public let valueMs: Double

    public init(date: Date, valueMs: Double) {
        self.date = date
        self.valueMs = valueMs
    }
}

// MARK: - RHR Reading

/// Historical resting heart rate reading for baseline calculation
public struct RHRReading: Equatable {
    public let date: Date
    public let valueBpm: Double

    public init(date: Date, valueBpm: Double) {
        self.date = date
        self.valueBpm = valueBpm
    }
}
