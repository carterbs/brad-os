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
