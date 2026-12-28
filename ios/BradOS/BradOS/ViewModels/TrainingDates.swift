import Foundation

enum TrainingRange: String, CaseIterable {
    case week = "1w"
    case month = "1mo"
    case quarter = "3mo"
    case half = "6mo"

    var unit: Calendar.Component {
        self == .week || self == .quarter ? .weekOfYear : .month
    }

    var count: Int {
        switch self {
        case .week, .month: return 1
        case .quarter: return 13
        case .half: return 6
        }
    }
}

/// Day keys represent calendar dates. Keep them stable when a device changes time zones.
struct TrainingDates {
    private let calendar: Calendar
    private let formatter: DateFormatter

    init() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.firstWeekday = 2
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        self.calendar = calendar
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        self.formatter = formatter
    }

    func key(_ day: Date) -> String { formatter.string(from: day) }
    func parse(_ key: String) -> Date? { formatter.date(from: key) }

    func shift(_ day: Date, _ count: Int, by unit: Calendar.Component = .day) -> Date {
        calendar.date(byAdding: unit, value: count, to: day) ?? day
    }

    func start(_ day: Date, _ range: TrainingRange) -> Date {
        let first = calendar.dateInterval(of: range.unit, for: day)?.start ?? day
        return shift(first, 1 - range.count, by: range.unit)
    }

    func end(_ day: Date, _ range: TrainingRange) -> Date {
        shift(calendar.dateInterval(of: range.unit, for: day)?.end ?? day, -1)
    }

    func label(_ date: Date, _ pattern: String) -> String {
        let description = DateFormatter()
        description.locale = .current
        description.calendar = calendar
        description.timeZone = calendar.timeZone
        description.dateFormat = pattern
        return description.string(from: date)
    }

    func days(_ first: Date, _ last: Date) -> [Date] {
        let count = calendar.dateComponents([.day], from: first, to: last).day ?? 0
        return (0...max(count, 0)).map { shift(first, $0) }
    }
}
