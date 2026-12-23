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
        let locale = Locale.current
        let dateContext = MealPlanDateContext(instant: now, calendar: calendar, locale: locale)
        let dayIndex = dateContext.dayIndex

        return MealPlanWidgetEntry(
            date: now,
            dayName: dateContext.weekdayName,
            meals: MealPlanFeatureFlags.current.visibleEntries(in: [
                MealPlanEntry(
                    dayIndex: dayIndex,
                    mealType: .breakfast,
                    mealId: "p1",
                    mealName: "Scrambled Eggs"
                ),
                MealPlanEntry(
                    dayIndex: dayIndex,
                    mealTrack: .adult,
                    mealType: .breakfast,
                    mealId: "p4",
                    mealName: "Protein Oats"
                ),
                MealPlanEntry(
                    dayIndex: dayIndex,
                    mealType: .lunch,
                    mealId: "p2",
                    mealName: "Chicken Caesar Salad"
                ),
                MealPlanEntry(
                    dayIndex: dayIndex,
                    mealType: .dinner,
                    mealId: "p3",
                    mealName: "Salmon with Rice"
                ),
            ]),
            isEmpty: false,
            route: nil
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (MealPlanWidgetEntry) -> Void) {
        let now = Date()
        let calendar = Calendar.current
        let locale = Locale.current
        let session = MealPlanCacheService.shared.getCachedSession()
        completion(makeEntry(at: now, calendar: calendar, locale: locale, session: session))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<MealPlanWidgetEntry>) -> Void) {
        let now = Date()
        let calendar = Calendar.current
        let locale = Locale.current
        let session = MealPlanCacheService.shared.getCachedSession()
        completion(makeTimeline(at: now, calendar: calendar, locale: locale, session: session))
    }

    func makeEntry(
        at now: Date,
        calendar: Calendar,
        locale: Locale,
        session: MealPlanSession?
    ) -> MealPlanWidgetEntry {
        let snapshot = MealPlanWidgetSnapshot(session: session, at: now, calendar: calendar, locale: locale)
        return MealPlanWidgetEntry(
            date: snapshot.date,
            dayName: snapshot.dayName,
            meals: snapshot.meals,
            isEmpty: snapshot.isEmpty,
            route: snapshot.route
        )
    }

    func nextRefreshDate(after now: Date, calendar: Calendar, locale _: Locale) -> Date? {
        MealPlanWidgetRoute.nextLocalMidnight(after: now, calendar: calendar)
    }

    func makeTimeline(
        at now: Date,
        calendar: Calendar,
        locale: Locale,
        session: MealPlanSession?
    ) -> Timeline<MealPlanWidgetEntry> {
        let entry = makeEntry(at: now, calendar: calendar, locale: locale, session: session)
        let policy = nextRefreshDate(after: now, calendar: calendar, locale: locale)
            .map { TimelineReloadPolicy.after($0) } ?? .atEnd
        return Timeline(entries: [entry], policy: policy)
    }
}
