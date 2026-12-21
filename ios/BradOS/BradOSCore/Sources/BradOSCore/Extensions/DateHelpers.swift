import Foundation

private extension Calendar {
    /// Weekday labels in the meal plan's Monday-through-Sunday slot order.
    func mondayFirstWeekdaySymbols(abbreviated: Bool, locale: Locale) -> [String] {
        var symbolsCalendar = self
        symbolsCalendar.firstWeekday = 1

        let formatter = DateFormatter()
        formatter.calendar = symbolsCalendar
        formatter.timeZone = timeZone
        formatter.locale = locale

        let sundayFirstSymbols: [String] = abbreviated
            ? (formatter.shortWeekdaySymbols ?? [])
            : (formatter.weekdaySymbols ?? [])
        guard sundayFirstSymbols.count == 7 else { return sundayFirstSymbols }

        return Array(sundayFirstSymbols.dropFirst()) + Array(sundayFirstSymbols.prefix(1))
    }
}

/// Calendar values captured for one meal-plan date calculation.
///
/// Today, weekly meals, and the widget use this context so their local weekday and labels
/// come from the same instant, calendar, and locale.
public struct MealPlanDateContext {
    public let instant: Date
    public let calendar: Calendar
    public let locale: Locale

    public init(instant: Date, calendar: Calendar = .current, locale: Locale = .current) {
        self.instant = instant
        self.calendar = calendar
        self.locale = locale
    }

    /// Monday-based meal plan slot index: Monday = 0, Sunday = 6.
    public var dayIndex: Int {
        (calendar.component(.weekday, from: instant) + 5) % 7
    }

    /// The Monday at the start of this date's meal plan week.
    public var mondayWeekStart: Date? {
        var weekCalendar = calendar
        weekCalendar.firstWeekday = 2
        return weekCalendar.dateInterval(of: .weekOfYear, for: instant)?.start
    }

    /// The next local start of day, using calendar arithmetic across daylight-saving changes.
    public var nextStartOfDay: Date? {
        let startOfDay = calendar.startOfDay(for: instant)
        return calendar.date(byAdding: .day, value: 1, to: startOfDay)
    }

    public var weekdayName: String {
        formattedDate(template: "EEEE")
    }

    public func formattedDate(template: String) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter.string(from: instant)
    }

    public func weekdayNames(abbreviated: Bool = false) -> [String] {
        calendar.mondayFirstWeekdaySymbols(abbreviated: abbreviated, locale: locale)
    }

    /// Visible plan entries for a selected Monday-first day slot, in meal order.
    public func visibleEntries(
        on dayIndex: Int,
        from plan: [MealPlanEntry],
        featureFlags: MealPlanFeatureFlags = .current
    ) -> [MealPlanEntry] {
        featureFlags.visibleEntries(in: plan)
            .filter { $0.dayIndex == dayIndex }
            .sorted { $0.slotSortOrder < $1.slotSortOrder }
    }
}

public extension Date {
    /// Days since this date (negative if in future)
    func daysSince(_ calendar: Calendar = .current) -> Int {
        calendar.dateComponents([.day], from: self, to: Date()).day ?? 0
    }

    /// Whether this date is today
    func isToday(_ calendar: Calendar = .current) -> Bool {
        calendar.isDateInToday(self)
    }

    /// Whether this date is yesterday
    func isYesterday(_ calendar: Calendar = .current) -> Bool {
        calendar.isDateInYesterday(self)
    }
}
