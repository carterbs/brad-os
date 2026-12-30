import BradOSCore
import Foundation


struct VacationMealWeekState: Equatable {
    let awayDayIndices: Set<Int>
    let hasVerifiedWeek: Bool

    func isAway(_ dayIndex: Int) -> Bool {
        hasVerifiedWeek && awayDayIndices.contains(dayIndex)
    }

    var isAllAway: Bool {
        hasVerifiedWeek && awayDayIndices.count == 7
    }
}

enum VacationMealCopy {
    static let pausedTitle = "Meal planning paused"
    static let allAwayTitle = "Meal planning paused for this week"
    static let savedPlanLabel = "Saved plan · not suggested during vacation"
    static let noPlanForReturn = "No plan for this week"
    static let savedPlanButton = "View saved plan"
}

enum MealDayContentPresentation {
    static func prepLabel(
        mealId: String,
        prepAheadMealIds: Set<String>,
        prepDuringVacationMealIds: Set<String>,
        isArchivedPlan: Bool
    ) -> String? {
        guard !isArchivedPlan, prepAheadMealIds.contains(mealId) else { return nil }
        return prepDuringVacationMealIds.contains(mealId) ? "Prep falls during vacation" : "prep"
    }
}

enum MealPlanSavedStateCopy {
    static func status(
        hasSavedPlan: Bool,
        hasKnownWeek: Bool,
        planIsForCurrentWeek: Bool,
        isShowingCachedPlan: Bool,
        isOffline: Bool,
        cachedAt: Date?,
        locale: Locale = .current
    ) -> String? {
        guard hasSavedPlan else { return nil }
        guard hasKnownWeek else { return "Saved plan" }
        guard planIsForCurrentWeek else {
            return isOffline ? "Offline · saved plan from an earlier week" : "Saved plan from an earlier week"
        }
        guard isShowingCachedPlan else { return nil }
        guard let cachedAt else {
            return isOffline ? "Offline · showing saved plan" : "Saved copy"
        }
        let updated = MealPlanSavedPlanCopy.formattedTime(cachedAt, locale: locale)
        return isOffline ? "Offline · saved copy updated \(updated)" : "Saved copy · updated \(updated)"
    }

    static func emptyText(
        hasSavedPlan: Bool,
        hasKnownWeek: Bool,
        planIsForCurrentWeek: Bool,
        isOffline: Bool
    ) -> String {
        if hasSavedPlan, hasKnownWeek, !planIsForCurrentWeek {
            return "No plan for this week"
        }
        if hasSavedPlan, hasKnownWeek, planIsForCurrentWeek {
            return "No meals planned for today"
        }
        if !hasSavedPlan, isOffline {
            return "No saved plan · connect to load this week’s plan"
        }
        return "No meal plan for this week"
    }
}

enum MealPlanSavedPlanCopy {
    static func cachedStatus(
        weekStart: String?,
        isCurrentWeek: Bool,
        isFinalized: Bool,
        isOffline: Bool,
        cachedAt: Date,
        locale: Locale = .current
    ) -> String {
        let label = isFinalized ? "Saved plan" : "Saved draft"
        if let weekStart, MealPlanWeekDate.isValidMonday(weekStart), !isCurrentWeek {
            let week = formattedWeek(weekStart, locale: locale)
            return isFinalized
                ? "\(label) from week of \(week) · no plan for this week"
                : "\(label) from week of \(week)"
        }
        let updated = formattedTime(cachedAt, locale: locale)
        return isOffline ? "Offline · saved copy updated \(updated)" : "Saved copy · updated \(updated)"
    }

    static func weekNotice(
        weekStart: String?,
        isCurrentWeek: Bool,
        isFinalized: Bool,
        locale: Locale = .current
    ) -> String? {
        guard let weekStart, MealPlanWeekDate.isValidMonday(weekStart), !isCurrentWeek else { return nil }
        let label = isFinalized ? "Saved plan" : "Saved draft"
        let week = formattedWeek(weekStart, locale: locale)
        return isFinalized
            ? "\(label) from the week of \(week). Generate a new plan for this week."
            : "\(label) from the week of \(week)."
    }

    static func cacheDetail(error: String?, isOffline: Bool) -> String {
        if error == "No meal plan found" {
            return "No plan for this week was returned. The saved plan is still available."
        }
        if isOffline {
            return "You’re offline. The saved plan is still available."
        }
        return "Refresh failed. The saved plan is still available."
    }

    static func formattedWeek(_ weekStart: String, locale: Locale = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        formatter.dateFormat = "yyyy-MM-dd"
        guard let date = formatter.date(from: weekStart) else { return weekStart }
        formatter.setLocalizedDateFormatFromTemplate("MMM d")
        return formatter.string(from: date)
    }

    static func formattedTime(_ date: Date, locale: Locale = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}
