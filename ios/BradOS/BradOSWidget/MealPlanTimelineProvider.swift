import WidgetKit
import BradOSCore

struct MealPlanWidgetEntry: TimelineEntry {
    let date: Date
    let dayName: String
    let meals: [MealPlanEntry]
    let isEmpty: Bool
    let route: MealPlanWidgetRoute?
}

struct MealPlanTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> MealPlanWidgetEntry {
        let now = Date()
        let calendar = Calendar.current
        return MealPlanWidgetEntry(
            date: now,
            dayName: MealPlanWidgetRoute.weekdayName(for: now, calendar: calendar),
            meals: MealPlanFeatureFlags.current.visibleEntries(in: [
                MealPlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "p1", mealName: "Scrambled Eggs"),
                MealPlanEntry(dayIndex: 0, mealTrack: .adult, mealType: .breakfast, mealId: "p4", mealName: "Protein Oats"),
                MealPlanEntry(dayIndex: 0, mealType: .lunch, mealId: "p2", mealName: "Chicken Caesar Salad"),
                MealPlanEntry(dayIndex: 0, mealType: .dinner, mealId: "p3", mealName: "Salmon with Rice"),
            ]),
            isEmpty: false,
            route: nil
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (MealPlanWidgetEntry) -> Void) {
        let now = Date()
        let calendar = Calendar.current
        completion(makeEntry(at: now, calendar: calendar))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<MealPlanWidgetEntry>) -> Void) {
        let now = Date()
        let calendar = Calendar.current
        let entry = makeEntry(at: now, calendar: calendar)
        guard let midnight = MealPlanWidgetRoute.nextLocalMidnight(after: now, calendar: calendar) else {
            completion(Timeline(entries: [entry], policy: .never))
            return
        }
        completion(Timeline(entries: [entry], policy: .after(midnight)))
    }

    private func makeEntry(at now: Date, calendar: Calendar) -> MealPlanWidgetEntry {
        let dayName = MealPlanWidgetRoute.weekdayName(for: now, calendar: calendar)
        let cacheService = MealPlanCacheService.shared
        guard let session = cacheService.getCachedSession(), session.isFinalized else {
            return MealPlanWidgetEntry(date: now, dayName: dayName, meals: [], isEmpty: true, route: nil)
        }
        guard let route = MealPlanWidgetRoute(sessionId: session.id, displayedAt: now, calendar: calendar) else {
            return MealPlanWidgetEntry(date: now, dayName: dayName, meals: [], isEmpty: true, route: nil)
        }
        let todayMeals = MealPlanFeatureFlags.current.visibleEntries(in: session.plan)
            .filter { $0.dayIndex == route.dayIndex }
            .sorted { $0.slotSortOrder < $1.slotSortOrder }
        return MealPlanWidgetEntry(date: now, dayName: dayName, meals: todayMeals, isEmpty: false, route: route)
    }
}
