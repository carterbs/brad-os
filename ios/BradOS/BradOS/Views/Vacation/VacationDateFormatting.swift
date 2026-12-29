import Foundation

/// Formats inclusive civil-date vacation ranges in the server-owned planning zone.
struct VacationDateRange: Equatable {
    let startDate: String
    let lastAwayDate: String
    let planningTimeZone: String

    private let calendar: Calendar
    private let start: Date
    private let end: Date

    init?(startDate: String, lastAwayDate: String, planningTimeZone: String) {
        guard
            let timeZone = TimeZone(identifier: planningTimeZone),
            let calendar = Self.calendar(for: timeZone),
            let start = Self.parse(startDate, calendar: calendar),
            let end = Self.parse(lastAwayDate, calendar: calendar),
            start <= end
        else {
            return nil
        }
        self.startDate = startDate
        self.lastAwayDate = lastAwayDate
        self.planningTimeZone = planningTimeZone
        self.calendar = calendar
        self.start = start
        self.end = end
    }

    var dayCount: Int {
        (calendar.dateComponents([.day], from: start, to: end).day ?? 0) + 1
    }

    var returnDate: String? {
        guard let next = calendar.date(byAdding: .day, value: 1, to: end) else { return nil }
        return Self.key(next, calendar: calendar)
    }

    func formattedRange(locale: Locale) -> String {
        let startParts = calendar.dateComponents([.year, .month, .day], from: start)
        let endParts = calendar.dateComponents([.year, .month, .day], from: end)
        if startParts.year == endParts.year, startParts.month == endParts.month, startParts.day == endParts.day {
            return format(start, template: "MMM d, yyyy", locale: locale)
        }
        if startParts.year == endParts.year, startParts.month == endParts.month {
            let startText = format(start, template: "MMM d", locale: locale)
            let endText = format(end, template: "d", locale: locale)
            let year = format(end, template: "yyyy", locale: locale)
            return "\(startText)–\(endText), \(year)"
        }
        if startParts.year == endParts.year {
            let startText = format(start, template: "MMM d", locale: locale)
            let endText = format(end, template: "MMM d, yyyy", locale: locale)
            return "\(startText)–\(endText)"
        }
        let startText = format(start, template: "MMM d, yyyy", locale: locale)
        let endText = format(end, template: "MMM d, yyyy", locale: locale)
        return "\(startText)–\(endText)"
    }

    func formattedReturnDate(locale: Locale) -> String? {
        guard let next = calendar.date(byAdding: .day, value: 1, to: end) else { return nil }
        return format(next, template: "EEE, MMM d", locale: locale)
    }

    func dayProgress(planningDate: String) -> String? {
        guard
            let date = Self.parse(planningDate, calendar: calendar),
            date >= start,
            date <= end,
            let offset = calendar.dateComponents([.day], from: start, to: date).day
        else {
            return nil
        }
        return "Day \(offset + 1) of \(dayCount)"
    }

    private func format(_ date: Date, template: String, locale: Locale) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter.string(from: date)
    }

    private static func calendar(for timeZone: TimeZone) -> Calendar? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }

    private static func parse(_ value: String, calendar: Calendar) -> Date? {
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        guard
            parts.count == 3,
            parts[0].count == 4,
            parts[1].count == 2,
            parts[2].count == 2,
            let year = Int(parts[0]),
            let month = Int(parts[1]),
            let day = Int(parts[2]),
            (1...9999).contains(year),
            let date = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12)),
            calendar.component(.year, from: date) == year,
            calendar.component(.month, from: date) == month,
            calendar.component(.day, from: date) == day
        else {
            return nil
        }
        return date
    }

    private static func key(_ date: Date, calendar: Calendar) -> String? {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        guard
            let year = parts.year,
            let month = parts.month,
            let day = parts.day,
            (1...9999).contains(year)
        else {
            return nil
        }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }
}
