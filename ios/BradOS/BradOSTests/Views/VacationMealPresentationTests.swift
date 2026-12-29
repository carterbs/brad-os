import Foundation
import Testing
@testable import Brad_OS
import BradOSCore

@Suite("Vacation meal presentation")
struct VacationMealPresentationTests {
    @Test("only a verified current week marks away day indices")
    func awayDaysRequireVerifiedWeek() {
        let current = VacationMealWeekState(awayDayIndices: [2, 3], hasVerifiedWeek: true)
        let legacy = VacationMealWeekState(awayDayIndices: [2, 3], hasVerifiedWeek: false)

        #expect(current.isAway(2))
        #expect(!current.isAway(0))
        #expect(!current.isAllAway)
        #expect(!legacy.isAway(2))
        #expect(!legacy.isAllAway)
        #expect(VacationMealWeekState(awayDayIndices: Set(0..<7), hasVerifiedWeek: true).isAllAway)
    }

    @Test("prep-ahead badges respect away dates and archived saved plans")
    func prepLabels() {
        #expect(
            MealDayContentPresentation.prepLabel(
                mealId: "soup",
                prepAheadMealIds: ["soup"],
                prepDuringVacationMealIds: [],
                isArchivedPlan: false
            ) == "prep"
        )
        #expect(
            MealDayContentPresentation.prepLabel(
                mealId: "soup",
                prepAheadMealIds: ["soup"],
                prepDuringVacationMealIds: ["soup"],
                isArchivedPlan: false
            ) == "Prep falls during vacation"
        )
        #expect(
            MealDayContentPresentation.prepLabel(
                mealId: "soup",
                prepAheadMealIds: ["soup"],
                prepDuringVacationMealIds: ["soup"],
                isArchivedPlan: true
            ) == nil
        )
        #expect(
            MealDayContentPresentation.prepLabel(
                mealId: "salad",
                prepAheadMealIds: ["soup"],
                prepDuringVacationMealIds: [],
                isArchivedPlan: false
            ) == nil
        )
    }

    @Test("pause and saved-plan copy never claims hidden meals were consumed")
    func mealPauseCopy() {
        #expect(VacationMealCopy.pausedTitle == "Meal planning paused")
        #expect(VacationMealCopy.allAwayTitle == "Meal planning paused for this week")
        #expect(VacationMealCopy.savedPlanLabel == "Saved plan · not suggested during vacation")
        #expect(VacationMealCopy.noPlanForReturn == "No plan for this week")
        #expect(VacationMealCopy.savedPlanButton == "View saved plan")
    }
}
