import SwiftUI
import WidgetKit
import BradOSCore

struct MealPlanWidgetEntryView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .caption2) private var mealIconWidth: CGFloat = 14

    let entry: MealPlanWidgetEntry

    var body: some View {
        if entry.isMealPlanningPaused {
            statusView(
                icon: "pause.circle.fill",
                title: "Meal planning paused",
                detail: entry.hasSavedPlan ? "Open Meals to view saved plan" : "Open Meals to plan your week"
            )
        } else if entry.isEmpty {
            statusView(icon: "fork.knife", title: "No Meal Plan", detail: "Open app to generate")
        } else {
            mealContent
        }
    }

    private func statusView(icon: String, title: LocalizedStringKey, detail: LocalizedStringKey) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(ThemeColors.mealPlan)
                .widgetAccentable()
                .accessibilityHidden(true)
            Text(title)
                .font(StereoFont.button)
                .foregroundStyle(ThemeColors.textPrimary)
            Text(detail)
                .font(StereoFont.caption)
                .foregroundStyle(ThemeColors.textSecondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .widgetURL(destinationURL)
    }

    private var mealContent: some View {
        let meals = displayedMeals
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(entry.dayName)
                    .font(StereoFont.section)
                    .foregroundStyle(ThemeColors.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                Text("Food for today")
                    .font(StereoFont.badge)
                    .foregroundStyle(ThemeColors.textSecondary)
            }

            Rectangle()
                .fill(ThemeColors.divider)
                .frame(height: 1)
                .accessibilityHidden(true)

            mealRow(meals.prefix(2))
            mealRow(meals.dropFirst(2))
        }
        .widgetURL(destinationURL)
    }

    private func mealRow(_ meals: ArraySlice<WidgetMealSlot>) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ForEach(meals) { meal in
                mealTile(meal)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var displayedMeals: [WidgetMealSlot] {
        var slots = [
            WidgetMealSlot(label: "Kids breakfast", icon: "sunrise", meal: meal(track: .family, type: .breakfast)),
            WidgetMealSlot(label: "Lunch", icon: "sun.max", meal: meal(track: .family, type: .lunch) ?? meal(track: .adult, type: .lunch)),
            WidgetMealSlot(label: "Dinner", icon: "moon.stars", meal: meal(track: .family, type: .dinner) ?? meal(track: .adult, type: .dinner)),
        ]
        if MealPlanFeatureFlags.current.adultBreakfastEnabled {
            slots.insert(
                WidgetMealSlot(label: "Adult breakfast", icon: "sunrise", meal: meal(track: .adult, type: .breakfast)),
                at: 1
            )
        }
        return slots
    }

    private func meal(track: MealTrack, type: MealType) -> MealPlanEntry? {
        entry.meals.first { $0.mealTrack == track && $0.mealType == type }
    }

    private func mealTile(_ slot: WidgetMealSlot) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if !dynamicTypeSize.isAccessibilitySize {
                Image(systemName: slot.icon)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(ThemeColors.mealPlan)
                    .frame(width: mealIconWidth)
                    .widgetAccentable()
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 0) {
                Text(slot.label)
                    .font(StereoFont.badge)
                    .foregroundStyle(ThemeColors.textSecondary)
                Text(slot.meal?.mealName ?? "\u{2014}")
                    .font(StereoFont.caption)
                    .foregroundStyle(slot.meal?.mealName != nil ? ThemeColors.textPrimary : ThemeColors.textSecondary)
                    .lineLimit(2)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var destinationURL: URL? {
        entry.route?.url ?? URL(string: "brados://mealplan")
    }
}

private struct WidgetMealSlot: Identifiable {
    let label: String
    let icon: String
    let meal: MealPlanEntry?

    var id: String { label }
}
