import Foundation

/// A widget destination for a day in the cached, finalized meal plan.
///
/// The date is stored as a local Gregorian calendar date rather than an instant.
/// That keeps the selected weekday stable if the device timezone changes before
/// the app handles the link.
public struct MealPlanWidgetRoute: Equatable, Sendable {
    public let localDate: String
    public let sessionId: String
    public let scopeToken: String
    public let dayIndex: Int

    public var url: URL? {
        var components = URLComponents()
        components.scheme = "brados"
        components.host = "mealplan"
        components.queryItems = [
            URLQueryItem(name: "date", value: localDate),
            URLQueryItem(name: "sessionId", value: sessionId),
            URLQueryItem(name: "scope", value: scopeToken)
        ]
        return components.url
    }

    public init?(sessionId: String, displayedAt date: Date, calendar: Calendar, scopeToken: String) {
        guard let localDate = Self.localDate(for: date, calendar: calendar) else { return nil }
        self.init(localDate: localDate, sessionId: sessionId, scopeToken: scopeToken)
    }

    public init?(url: URL) {
        guard
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            components.scheme?.lowercased() == "brados",
            components.host?.lowercased() == "mealplan",
            let queryItems = components.queryItems
        else {
            return nil
        }

        let dateItems = queryItems.filter { $0.name == "date" }
        let sessionItems = queryItems.filter { $0.name == "sessionId" }
        let scopeItems = queryItems.filter { $0.name == "scope" }
        guard
            dateItems.count == 1,
            sessionItems.count == 1,
            scopeItems.count == 1,
            let date = dateItems[0].value,
            let sessionId = sessionItems[0].value,
            let scopeToken = scopeItems[0].value
        else {
            return nil
        }

        self.init(localDate: date, sessionId: sessionId, scopeToken: scopeToken)
    }

    public init?(localDate: String, sessionId: String, scopeToken: String) {
        guard
            let dayIndex = Self.dayIndex(forLocalDate: localDate),
            !sessionId.isEmpty,
            sessionId == sessionId.trimmingCharacters(in: .whitespacesAndNewlines),
            sessionId.count <= 256,
            UUID(uuidString: scopeToken) != nil
        else {
            return nil
        }

        self.localDate = localDate
        self.sessionId = sessionId
        self.scopeToken = scopeToken.lowercased()
        self.dayIndex = dayIndex
    }

    /// Returns the weekday only when this route still points at the loaded
    /// finalized session and that weekday exists in its plan.
    public func resolvedDayIndex(in session: MealPlanSession?) -> Int? {
        guard
            let session,
            session.isFinalized,
            session.id == sessionId,
            session.plan.contains(where: { $0.dayIndex == dayIndex })
        else {
            return nil
        }

        return dayIndex
    }

    /// Creates a stable local-date key using the timezone from the captured
    /// calendar snapshot.
    public static func localDate(for date: Date, calendar: Calendar) -> String? {
        var localCalendar = Calendar(identifier: .gregorian)
        localCalendar.timeZone = calendar.timeZone
        let components = localCalendar.dateComponents([.year, .month, .day], from: date)
        guard
            let year = components.year,
            let month = components.month,
            let day = components.day,
            (1...9999).contains(year)
        else {
            return nil
        }

        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    /// Formats a weekday using the same date and calendar snapshot as the
    /// widget entry.
    public static func weekdayName(for date: Date, calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = calendar.locale ?? .current
        formatter.dateFormat = "EEEE"
        return formatter.string(from: date)
    }

    /// Returns the next boundary between local calendar days, including days
    /// whose duration changes at a daylight-saving transition.
    public static func nextLocalMidnight(after date: Date, calendar: Calendar) -> Date? {
        guard let end = calendar.dateInterval(of: .day, for: date)?.end, end > date else {
            return nil
        }
        return end
    }

    private static func dayIndex(forLocalDate localDate: String) -> Int? {
        let parts = localDate.split(separator: "-", omittingEmptySubsequences: false)
        guard
            parts.count == 3,
            parts[0].count == 4,
            parts[1].count == 2,
            parts[2].count == 2,
            let year = Int(parts[0]),
            let month = Int(parts[1]),
            let day = Int(parts[2]),
            (1...9999).contains(year),
            String(format: "%04d-%02d-%02d", year, month, day) == localDate,
            let utc = TimeZone(secondsFromGMT: 0)
        else {
            return nil
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = 12

        guard
            let date = calendar.date(from: components),
            let weekday = calendar.dateComponents([.weekday], from: date).weekday
        else {
            return nil
        }

        let resolvedComponents = calendar.dateComponents([.year, .month, .day], from: date)
        guard
            resolvedComponents.year == year,
            resolvedComponents.month == month,
            resolvedComponents.day == day
        else {
            return nil
        }

        return (weekday + 5) % 7
    }
}

/// Identifies each delivery separately so a repeated tap on the same widget
/// URL can reapply its selection while Meals is already visible.
public struct MealPlanWidgetRouteDelivery: Equatable, Sendable {
    public let id: UUID
    public let route: MealPlanWidgetRoute?
    public let todayDayIndex: Int

    public init(route: MealPlanWidgetRoute?, todayDayIndex: Int) {
        id = UUID()
        self.route = route
        self.todayDayIndex = (0..<7).contains(todayDayIndex) ? todayDayIndex : 0
    }

    public func selectedDayIndex(in session: MealPlanSession?) -> Int {
        route?.resolvedDayIndex(in: session) ?? todayDayIndex
    }
}

/// The widget content and its destination, derived from one captured date context.
public struct MealPlanWidgetSnapshot {
    public let date: Date
    public let dayName: String
    public let meals: [MealPlanEntry]
    public let isEmpty: Bool
    public let route: MealPlanWidgetRoute?

    public init(
        session: MealPlanSession?,
        at date: Date,
        calendar: Calendar,
        locale: Locale,
        weekStartDate: String? = nil,
        scopeToken: String? = nil
    ) {
        let dateContext = MealPlanDateContext(instant: date, calendar: calendar, locale: locale)
        self.date = date
        self.dayName = dateContext.weekdayName

        guard
            let session,
            session.isFinalized,
            scopeToken != nil,
            weekStartDate.map({ MealPlanWeekDate.isCurrentWeek($0, at: date, calendar: calendar) }) ?? true,
            let route = MealPlanWidgetRoute(
                sessionId: session.id,
                displayedAt: date,
                calendar: calendar,
                scopeToken: scopeToken ?? ""
            )
        else {
            self.meals = []
            self.isEmpty = true
            self.route = nil
            return
        }

        self.meals = dateContext.visibleEntries(on: route.dayIndex, from: session.plan)
        self.isEmpty = false
        self.route = route
    }
}
