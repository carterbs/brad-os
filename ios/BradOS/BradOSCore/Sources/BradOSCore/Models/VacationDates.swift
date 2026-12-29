import Foundation

/// Civil-date arithmetic for server-owned planning dates.
///
/// Dates are calendar labels, never instants. Day arithmetic always uses a UTC
/// Gregorian calendar so DST transitions never change the number of days.
public enum VacationDates {
    private static var civilCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }

    public static func isValid(_ value: String) -> Bool {
        parseComponents(value) != nil && date(from: value) != nil
    }

    public static func date(from value: String) -> Date? {
        guard let parts = parseComponents(value) else { return nil }
        let calendar = civilCalendar
        guard let parsed = calendar.date(from: DateComponents(year: parts.year, month: parts.month, day: parts.day)) else {
            return nil
        }
        guard string(from: parsed) == value else { return nil }
        return parsed
    }

    public static func string(from date: Date) -> String {
        let parts = civilCalendar.dateComponents([.year, .month, .day], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day, (1...9999).contains(year) else {
            return ""
        }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    public static func offset(_ value: String, by days: Int) -> String? {
        guard let parsed = date(from: value) else { return nil }
        guard let shifted = civilCalendar.date(byAdding: .day, value: days, to: parsed) else { return nil }
        let formatted = string(from: shifted)
        return isValid(formatted) ? formatted : nil
    }

    public static func planningDate(for instant: Date, in timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: instant)
        guard let year = parts.year, let month = parts.month, let day = parts.day, (1...9999).contains(year) else {
            return ""
        }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    public static func startOfDay(for value: String, in timeZone: TimeZone) -> Date? {
        guard let parts = parseComponents(value) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(from: DateComponents(year: parts.year, month: parts.month, day: parts.day))
    }

    public static func endOfDayExclusive(for value: String, in timeZone: TimeZone) -> Date? {
        guard let start = startOfDay(for: value, in: timeZone) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(byAdding: .day, value: 1, to: start)
    }

    public static func inclusiveDays(from start: String, through end: String) -> Int? {
        guard let startDate = date(from: start), let endDate = date(from: end), startDate <= endDate else { return nil }
        let difference = civilCalendar.dateComponents([.day], from: startDate, to: endDate).day
        return difference.map { $0 + 1 }
    }

    public static func weekStart(for value: String) -> String? {
        guard let dayIndex = dayIndex(for: value) else { return nil }
        return offset(value, by: -dayIndex)
    }

    public static func dayIndex(for value: String) -> Int? {
        guard let parsed = date(from: value) else { return nil }
        let weekday = civilCalendar.component(.weekday, from: parsed)
        return (weekday + 5) % 7
    }

    public static func isMonday(_ value: String) -> Bool {
        dayIndex(for: value) == 0
    }

    private static func parseComponents(_ value: String) -> (year: Int, month: Int, day: Int)? {
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              (1...9999).contains(year), (1...12).contains(month), (1...31).contains(day) else {
            return nil
        }
        return (year, month, day)
    }
}

/// One coherent planning-zone date context for Today, Next, training, and meals.
public struct VacationPlanningContext: Equatable, Sendable {
    public let planningDate: String
    public let planningTimeZoneIdentifier: String
    public let planningTimeZone: TimeZone
    public let planningCalendar: Calendar
    public let weekStart: String?
    public let dayIndex: Int?

    public init(instant: Date, snapshot: VacationSnapshot?, fallbackCalendar: Calendar) {
        let snapshotZone = snapshot.flatMap { TimeZone(identifier: $0.planningTimeZone) }
        let zone = snapshotZone ?? fallbackCalendar.timeZone
        let zoneIdentifier = snapshotZone == nil
            ? fallbackCalendar.timeZone.identifier
            : snapshot?.planningTimeZone ?? zone.identifier
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        calendar.locale = Locale(identifier: "en_US_POSIX")
        calendar.firstWeekday = 2
        let date = Self.of(instant: instant, timeZone: zone)
        self.planningDate = date
        self.planningTimeZoneIdentifier = zoneIdentifier
        self.planningTimeZone = zone
        self.planningCalendar = calendar
        self.weekStart = VacationDates.weekStart(for: date)
        self.dayIndex = VacationDates.dayIndex(for: date)
    }

    public init(planningDate: String, timeZoneIdentifier: String) {
        let zone = TimeZone(identifier: timeZoneIdentifier) ?? .gmt
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        calendar.locale = Locale(identifier: "en_US_POSIX")
        calendar.firstWeekday = 2
        self.planningDate = planningDate
        self.planningTimeZoneIdentifier = timeZoneIdentifier
        self.planningTimeZone = zone
        self.planningCalendar = calendar
        self.weekStart = VacationDates.weekStart(for: planningDate)
        self.dayIndex = VacationDates.dayIndex(for: planningDate)
    }

    public var startOfPlanningDay: Date? {
        VacationDates.startOfDay(for: planningDate, in: planningTimeZone)
    }

    public func dateString(dayOffset: Int) -> String? {
        VacationDates.offset(planningDate, by: dayOffset)
    }

    private static func of(instant: Date, timeZone: TimeZone) -> String {
        VacationDates.planningDate(for: instant, in: timeZone)
    }
}
