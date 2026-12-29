import Foundation

public enum HealthCategory: String, Codable, CaseIterable, Hashable, Identifiable, Sendable {
    case overview
    case training
    case recovery
    case body
    case cardio

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .overview: return "Overview"
        case .training: return "Training"
        case .recovery: return "Recovery"
        case .body: return "Body"
        case .cardio: return "Cardio"
        }
    }

    public var metrics: [HealthMetricID] {
        HealthMetricID.allCases.filter { $0.category == self }
    }
}

public enum HealthTimeRange: String, Codable, CaseIterable, Hashable, Identifiable, Sendable {
    case oneWeek = "1W"
    case oneMonth = "1M"
    case threeMonths = "3M"
    case sixMonths = "6M"
    case oneYear = "1Y"

    public var id: String { rawValue }

    public var title: String { rawValue }
}

public enum HealthMetricID: String, Codable, CaseIterable, Hashable, Identifiable, Sendable {
    case weight
    case sleep
    case hrv
    case restingHeartRate
    case bodyFat
    case leanMass
    case respiratoryRate
    case wristTemperature
    case steps
    case walkingMinutes
    case heartRateRecovery
    case cardioFitness
    case cyclingVO2Max

    public var id: String { rawValue }

    public var category: HealthCategory {
        switch self {
        case .weight, .bodyFat, .leanMass: return .body
        case .sleep, .hrv, .restingHeartRate, .respiratoryRate, .wristTemperature: return .recovery
        case .steps, .walkingMinutes, .heartRateRecovery, .cardioFitness, .cyclingVO2Max: return .cardio
        }
    }

    public var title: String {
        switch self {
        case .weight: return "Body weight"
        case .sleep: return "Sleep"
        case .hrv: return "HRV"
        case .restingHeartRate: return "Resting heart rate"
        case .bodyFat: return "Body fat"
        case .leanMass: return "Lean mass"
        case .respiratoryRate: return "Respiratory rate"
        case .wristTemperature: return "Wrist temperature"
        case .steps: return "Steps"
        case .walkingMinutes: return "Walking"
        case .heartRateRecovery: return "Heart-rate recovery"
        case .cardioFitness: return "Cardio fitness"
        case .cyclingVO2Max: return "Cycling VO₂ estimate"
        }
    }

    public var shortTitle: String {
        switch self {
        case .weight: return "Weight"
        case .sleep: return "Sleep"
        case .hrv: return "HRV"
        case .restingHeartRate: return "RHR"
        case .bodyFat: return "Body fat"
        case .leanMass: return "Lean mass"
        case .respiratoryRate: return "Respiratory"
        case .wristTemperature: return "Wrist temp"
        case .steps: return "Steps"
        case .walkingMinutes: return "Walking"
        case .heartRateRecovery: return "HR recovery"
        case .cardioFitness: return "Cardio fitness"
        case .cyclingVO2Max: return "Cycling VO₂"
        }
    }

    public var unit: String {
        switch self {
        case .weight: return "lbs"
        case .sleep: return "hrs"
        case .hrv: return "ms"
        case .restingHeartRate, .heartRateRecovery: return "bpm"
        case .bodyFat: return "%"
        case .leanMass: return "kg"
        case .respiratoryRate: return "breaths/min"
        case .wristTemperature: return "°C"
        case .steps: return "steps"
        case .walkingMinutes: return "min"
        case .cardioFitness, .cyclingVO2Max: return "mL/kg/min"
        }
    }

    public var aggregatedUnit: String {
        switch self {
        case .steps: return "steps/day"
        case .walkingMinutes: return "min/day"
        default: return unit
        }
    }

    public var precision: Int {
        switch self {
        case .bodyFat, .leanMass, .weight, .sleep, .respiratoryRate, .steps, .walkingMinutes: return 1
        case .hrv, .restingHeartRate, .heartRateRecovery: return 0
        case .wristTemperature, .cardioFitness, .cyclingVO2Max: return 2
        }
    }

    public var aggregation: HealthMetricAggregation {
        switch self {
        case .sleep: return .averagePerRecordedNight
        case .steps, .walkingMinutes: return .averagePerCoveredDay
        default: return .latestReading
        }
    }

    public var isPinnable: Bool { true }
}

public enum HealthMetricAggregation: String, Codable, Hashable, Sendable {
    case latestReading
    case averagePerRecordedNight
    case averagePerCoveredDay
}

public struct HealthDateBounds: Equatable, Hashable, Sendable {
    public let start: Date
    public let endExclusive: Date
    public let startDay: String
    public let endDay: String
    public let dayCount: Int

    public init(
        start: Date,
        endExclusive: Date,
        startDay: String,
        endDay: String,
        dayCount: Int
    ) {
        self.start = start
        self.endExclusive = endExclusive
        self.startDay = startDay
        self.endDay = endDay
        self.dayCount = dayCount
    }

    public var inclusiveEnd: Date {
        endExclusive.addingTimeInterval(-0.001)
    }

    public func contains(_ date: Date) -> Bool {
        date >= start && date < endExclusive
    }

    public func contains(day: String) -> Bool {
        day >= startDay && day <= endDay
    }
}

public struct HealthRangeWindow: Equatable, Hashable, Sendable {
    public let range: HealthTimeRange
    public let reportingDate: Date
    public let timeZoneIdentifier: String
    public let current: HealthDateBounds
    public let previous: HealthDateBounds

    public init(
        range: HealthTimeRange,
        reportingDate: Date,
        timeZoneIdentifier: String,
        current: HealthDateBounds,
        previous: HealthDateBounds
    ) {
        self.range = range
        self.reportingDate = reportingDate
        self.timeZoneIdentifier = timeZoneIdentifier
        self.current = current
        self.previous = previous
    }

    public var timeZone: TimeZone {
        TimeZone(identifier: timeZoneIdentifier) ?? TimeZone(secondsFromGMT: 0) ?? .gmt
    }

    public var comparison: HealthDateBounds {
        HealthRangeCalendar.combinedBounds(
            start: previous.start,
            endExclusive: current.endExclusive,
            timeZone: timeZone
        )
    }

    public func displayLabel(locale: Locale = .current) -> String {
        HealthRangeCalendar.displayLabel(for: current, timeZone: timeZone, locale: locale)
    }
}

public enum HealthRangeCalendar {
    public static func window(
        for range: HealthTimeRange,
        endingOn reportingDate: Date = Date(),
        timeZone: TimeZone = .current
    ) -> HealthRangeWindow {
        let calendar = HealthHistoryDates.calendar(timeZone: timeZone)
        let reportingDayStart = calendar.startOfDay(for: reportingDate)
        let endExclusive = adding(1, .day, to: reportingDayStart, calendar: calendar)
            ?? reportingDayStart.addingTimeInterval(86_400)
        let start = rangeStart(
            range: range,
            endExclusive: endExclusive,
            calendar: calendar
        )
        let current = bounds(start: start, endExclusive: endExclusive, timeZone: timeZone)
        let previousStart = adding(
            -current.dayCount,
            .day,
            to: current.start,
            calendar: calendar
        ) ?? current.start.addingTimeInterval(-Double(current.dayCount) * 86_400)
        return HealthRangeWindow(
            range: range,
            reportingDate: reportingDate,
            timeZoneIdentifier: timeZone.identifier,
            current: current,
            previous: bounds(start: previousStart, endExclusive: current.start, timeZone: timeZone)
        )
    }

    public static func bounds(
        start: Date,
        endExclusive: Date,
        timeZone: TimeZone
    ) -> HealthDateBounds {
        let calendar = HealthHistoryDates.calendar(timeZone: timeZone)
        let normalizedStart = calendar.startOfDay(for: start)
        let normalizedEnd = endExclusive > normalizedStart
            ? endExclusive
            : normalizedStart.addingTimeInterval(86_400)
        let dayCount = max(
            calendar.dateComponents([.day], from: normalizedStart, to: normalizedEnd).day ?? 0,
            1
        )
        let endDayDate = normalizedEnd.addingTimeInterval(-0.001)
        return HealthDateBounds(
            start: normalizedStart,
            endExclusive: normalizedEnd,
            startDay: HealthHistoryDates.dayString(from: normalizedStart, timeZone: timeZone),
            endDay: HealthHistoryDates.dayString(from: endDayDate, timeZone: timeZone),
            dayCount: dayCount
        )
    }

    public static func combinedBounds(
        start: Date,
        endExclusive: Date,
        timeZone: TimeZone
    ) -> HealthDateBounds {
        bounds(start: start, endExclusive: endExclusive, timeZone: timeZone)
    }

    public static func lookbackBounds(
        endingAt bounds: HealthDateBounds,
        days: Int,
        timeZone: TimeZone
    ) -> HealthDateBounds {
        let calendar = HealthHistoryDates.calendar(timeZone: timeZone)
        let start = adding(-max(days, 0), .day, to: bounds.start, calendar: calendar)
            ?? bounds.start
        return Self.bounds(start: start, endExclusive: bounds.endExclusive, timeZone: timeZone)
    }

    public static func dayStrings(
        in bounds: HealthDateBounds,
        timeZone: TimeZone
    ) -> [String] {
        let calendar = HealthHistoryDates.calendar(timeZone: timeZone)
        return (0..<bounds.dayCount).compactMap { offset in
            guard let day = adding(offset, .day, to: bounds.start, calendar: calendar) else {
                return nil
            }
            return HealthHistoryDates.dayString(from: day, timeZone: timeZone)
        }
    }

    public static func displayLabel(
        for bounds: HealthDateBounds,
        timeZone: TimeZone,
        locale: Locale = .current
    ) -> String {
        let calendar = HealthHistoryDates.calendar(timeZone: timeZone)
        let startDate = bounds.start
        let endDate = bounds.inclusiveEnd
        let sameYear = calendar.component(.year, from: startDate) == calendar.component(.year, from: endDate)
        let startFormat = sameYear ? "MMM d" : "MMM d, yyyy"
        let endFormat = "MMM d, yyyy"
        let start = localizedDate(startDate, format: startFormat, calendar: calendar, locale: locale)
        let end = localizedDate(endDate, format: endFormat, calendar: calendar, locale: locale)
        return "\(start) – \(end)"
    }

    private static func rangeStart(
        range: HealthTimeRange,
        endExclusive: Date,
        calendar: Calendar
    ) -> Date {
        switch range {
        case .oneWeek:
            return adding(-7, .day, to: endExclusive, calendar: calendar)
                ?? endExclusive.addingTimeInterval(-7 * 86_400)
        case .oneMonth:
            return adding(-1, .month, to: endExclusive, calendar: calendar)
                ?? endExclusive.addingTimeInterval(-30 * 86_400)
        case .threeMonths:
            return adding(-3, .month, to: endExclusive, calendar: calendar)
                ?? endExclusive.addingTimeInterval(-90 * 86_400)
        case .sixMonths:
            return adding(-6, .month, to: endExclusive, calendar: calendar)
                ?? endExclusive.addingTimeInterval(-180 * 86_400)
        case .oneYear:
            return adding(-1, .year, to: endExclusive, calendar: calendar)
                ?? endExclusive.addingTimeInterval(-365 * 86_400)
        }
    }

    private static func adding(
        _ value: Int,
        _ component: Calendar.Component,
        to date: Date,
        calendar: Calendar
    ) -> Date? {
        calendar.date(byAdding: component, value: value, to: date)
    }

    private static func localizedDate(
        _ date: Date,
        format: String,
        calendar: Calendar,
        locale: Locale
    ) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        formatter.dateFormat = format
        return formatter.string(from: date)
    }
}
