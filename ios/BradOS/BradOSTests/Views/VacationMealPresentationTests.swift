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

    @Test("Today saved-plan status and empty states avoid verification jargon")
    func todaySavedPlanCopy() throws {
        #expect(
            MealPlanSavedStateCopy.status(
                hasSavedPlan: true,
                hasKnownWeek: true,
                planIsForCurrentWeek: false,
                isShowingCachedPlan: true,
                isOffline: false,
                cachedAt: nil
            ) == "Saved plan from an earlier week"
        )
        #expect(
            MealPlanSavedStateCopy.status(
                hasSavedPlan: true,
                hasKnownWeek: true,
                planIsForCurrentWeek: false,
                isShowingCachedPlan: true,
                isOffline: true,
                cachedAt: nil
            ) == "Offline · saved plan from an earlier week"
        )
        #expect(
            MealPlanSavedStateCopy.status(
                hasSavedPlan: true,
                hasKnownWeek: false,
                planIsForCurrentWeek: false,
                isShowingCachedPlan: true,
                isOffline: false,
                cachedAt: nil
            ) == "Saved plan"
        )
        #expect(
            MealPlanSavedStateCopy.status(
                hasSavedPlan: true,
                hasKnownWeek: true,
                planIsForCurrentWeek: true,
                isShowingCachedPlan: true,
                isOffline: false,
                cachedAt: nil
            ) == "Saved copy"
        )
        #expect(
            MealPlanSavedStateCopy.status(
                hasSavedPlan: true,
                hasKnownWeek: true,
                planIsForCurrentWeek: true,
                isShowingCachedPlan: true,
                isOffline: true,
                cachedAt: nil
            ) == "Offline · showing saved plan"
        )
        #expect(
            MealPlanSavedStateCopy.status(
                hasSavedPlan: false,
                hasKnownWeek: false,
                planIsForCurrentWeek: false,
                isShowingCachedPlan: false,
                isOffline: false,
                cachedAt: nil
            ) == nil
        )
        let timed = try #require(
            MealPlanSavedStateCopy.status(
                hasSavedPlan: true,
                hasKnownWeek: true,
                planIsForCurrentWeek: true,
                isShowingCachedPlan: true,
                isOffline: true,
                cachedAt: Date(timeIntervalSince1970: 1_800_000_000),
                locale: Locale(identifier: "en_US_POSIX")
            )
        )
        #expect(timed.hasPrefix("Offline · saved copy updated "))
        #expect(!timed.lowercased().contains("verified"))

        #expect(
            MealPlanSavedStateCopy.emptyText(
                hasSavedPlan: true,
                hasKnownWeek: true,
                planIsForCurrentWeek: false,
                isOffline: false
            ) == "No plan for this week"
        )
        #expect(
            MealPlanSavedStateCopy.emptyText(
                hasSavedPlan: true,
                hasKnownWeek: true,
                planIsForCurrentWeek: true,
                isOffline: false
            ) == "No meals planned for today"
        )
        #expect(
            MealPlanSavedStateCopy.emptyText(
                hasSavedPlan: false,
                hasKnownWeek: false,
                planIsForCurrentWeek: false,
                isOffline: true
            ) == "No saved plan · connect to load this week’s plan"
        )
        #expect(
            MealPlanSavedStateCopy.emptyText(
                hasSavedPlan: false,
                hasKnownWeek: false,
                planIsForCurrentWeek: false,
                isOffline: false
            ) == "No meal plan for this week"
        )
    }

    @Test("Meal Plan week copy names older weeks and offline copies without verification jargon")
    func mealPlanSavedPlanCopy() {
        let posix = Locale(identifier: "en_US_POSIX")
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        #expect(
            MealPlanSavedPlanCopy.cachedStatus(
                weekStart: "2026-07-06",
                isCurrentWeek: false,
                isFinalized: true,
                isOffline: false,
                cachedAt: now,
                locale: posix
            ) == "Saved plan from week of Jul 6 · no plan for this week"
        )
        #expect(
            MealPlanSavedPlanCopy.cachedStatus(
                weekStart: "2026-07-06",
                isCurrentWeek: false,
                isFinalized: false,
                isOffline: true,
                cachedAt: now,
                locale: posix
            ) == "Saved draft from week of Jul 6"
        )
        let currentOnline = MealPlanSavedPlanCopy.cachedStatus(
            weekStart: "2026-07-06",
            isCurrentWeek: true,
            isFinalized: true,
            isOffline: false,
            cachedAt: now,
            locale: posix
        )
        let currentOffline = MealPlanSavedPlanCopy.cachedStatus(
            weekStart: "2026-07-06",
            isCurrentWeek: true,
            isFinalized: true,
            isOffline: true,
            cachedAt: now,
            locale: posix
        )
        #expect(currentOnline.hasPrefix("Saved copy · updated "))
        #expect(currentOffline.hasPrefix("Offline · saved copy updated "))

        #expect(
            MealPlanSavedPlanCopy.weekNotice(
                weekStart: "2026-07-06",
                isCurrentWeek: false,
                isFinalized: true,
                locale: posix
            ) == "Saved plan from the week of Jul 6. Generate a new plan for this week."
        )
        #expect(
            MealPlanSavedPlanCopy.weekNotice(
                weekStart: "2026-07-06",
                isCurrentWeek: false,
                isFinalized: false,
                locale: posix
            ) == "Saved draft from the week of Jul 6."
        )
        #expect(
            MealPlanSavedPlanCopy.weekNotice(
                weekStart: "2026-07-06",
                isCurrentWeek: true,
                isFinalized: true,
                locale: posix
            ) == nil
        )
        #expect(
            MealPlanSavedPlanCopy.cacheDetail(error: "No meal plan found", isOffline: false)
                == "No plan for this week was returned. The saved plan is still available."
        )
        #expect(
            MealPlanSavedPlanCopy.cacheDetail(error: "Failed to refresh meal plan", isOffline: true)
                == "You’re offline. The saved plan is still available."
        )
        #expect(
            MealPlanSavedPlanCopy.cacheDetail(error: "Failed to refresh meal plan", isOffline: false)
                == "Refresh failed. The saved plan is still available."
        )
    }
}
