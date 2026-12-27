import SwiftUI
import BradOSCore

/// Shared meal day content — day name header + meal rows with icons and labels.
/// Used in both the Today dashboard card and the Meal Plan focus card.
struct MealDayContent: View {
    let dayName: String
    let meals: [MealPlanEntry]
    var changedSlots: Set<String> = []
    var prepAheadMealIds: Set<String> = []
    var onMealTap: ((MealPlanEntry) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            Text(dayName)
                .font(.headline)
                .fontWeight(.bold)
                .foregroundColor(Theme.textPrimary)

            ForEach(sortedMeals) { entry in
                mealRow(entry: entry)
            }
        }
    }

    private var sortedMeals: [MealPlanEntry] {
        MealPlanFeatureFlags.current.visibleEntries(in: meals).sorted {
            if $0.dayIndex != $1.dayIndex {
                return $0.dayIndex < $1.dayIndex
            }
            return $0.slotSortOrder < $1.slotSortOrder
        }
    }

    @ViewBuilder
    private func mealRow(entry: MealPlanEntry) -> some View {
        let isChanged = changedSlots.contains(entry.id)

        if let onMealTap, entry.mealId != nil {
            Button {
                onMealTap(entry)
            } label: {
                mealRowContent(entry: entry, isChanged: isChanged, canPreviewRecipe: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Preview ingredients for \(entry.mealName ?? entry.displayLabel)")
        } else {
            mealRowContent(entry: entry, isChanged: isChanged, canPreviewRecipe: false)
        }
    }

    private func mealRowContent(
        entry: MealPlanEntry,
        isChanged: Bool,
        canPreviewRecipe: Bool
    ) -> some View {
        HStack(spacing: Theme.Spacing.space3) {
            Image(systemName: mealTypeIcon(entry.mealType))
                .font(.body)
                .foregroundColor(Theme.mealPlan)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.displayLabel)
                    .font(.caption)
                    .foregroundColor(Theme.textSecondary)
                Text(entry.mealName ?? "\u{2014}")
                    .font(.body)
                    .foregroundColor(entry.mealName != nil ? Theme.textPrimary : Theme.textSecondary)
                    .lineLimit(2)
            }

            Spacer()

            if canPreviewRecipe {
                Text("Ingredients")
                    .font(.caption2.weight(.medium))
                    .foregroundColor(Theme.interactivePrimary)
            }

            if let mealId = entry.mealId, prepAheadMealIds.contains(mealId) {
                Text("prep")
                    .font(.caption2)
                    .foregroundColor(Theme.warning)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Theme.warning.opacity(0.2))
                    .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))
            }
        }
        .padding(.vertical, Theme.Spacing.space1)
        .background(isChanged ? Theme.success.opacity(0.15) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))
    }

    private func mealTypeIcon(_ type: MealType) -> String {
        switch type {
        case .breakfast: return "sunrise"
        case .lunch: return "sun.max"
        case .dinner: return "moon.stars"
        }
    }
}

/// Dashboard card displaying today's meals from a finalized meal plan
struct MealPlanDashboardCard: View {
    let todayMeals: [MealPlanEntry]
    let isLoading: Bool
    let onTap: () -> Void
    var onLongPress: (() -> Void)?
    var prepAheadMealIds: Set<String> = []
    var prepAheadMeals: [MealPlanEntry] = []
    var isShowingCachedPlan = false
    var cachedPlanIsForCurrentWeek = true
    var cachedPlanVerifiedAt: Date?
    var date = Date()
    var calendar: Calendar = .current
    var locale: Locale = .current

    private var dateContext: MealPlanDateContext {
        MealPlanDateContext(instant: date, calendar: calendar, locale: locale)
    }

    private var dayNames: [String] {
        dateContext.weekdayNames(abbreviated: true)
    }

    var body: some View {
        Button(action: onTap) {
            cardContent
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .accessibilityIdentifier("today.mealPlanCard")
        .accessibilityHint("Opens the meal plan. Touch and hold to refresh it.")
        .accessibilityAction(named: Text("Refresh meal plan")) {
            refreshMealPlan()
        }
        .highPriorityGesture(
            LongPressGesture(minimumDuration: 0.5)
                .onEnded { _ in
                    refreshMealPlan()
                }
        )
    }

    @ViewBuilder
    private var cardContent: some View {
        if isLoading && todayMeals.isEmpty {
            loadingState
        } else {
            mealContent
        }
    }

    // MARK: - Loading State

    private var loadingState: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            Text("Meal Plan")
                .font(.headline)
                .foregroundColor(Theme.textSecondary)
            Text("Loading...")
                .font(.subheadline)
                .foregroundColor(Theme.textTertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .daymarkSection()
    }

    // MARK: - Meal Content

    private var mealContent: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            Text("Meal Plan")
                .font(.headline)
                .foregroundColor(Theme.textPrimary)

            if isShowingCachedPlan {
                Text(cachedPlanStatus)
                    .font(.caption)
                    .foregroundColor(Theme.textSecondary)
                    .accessibilityIdentifier("today.mealPlanCacheStatus")
            }

            if todayMeals.isEmpty {
                Text(isShowingCachedPlan && !cachedPlanIsForCurrentWeek
                    ? "No saved plan for this week"
                    : "No finalized meal plan")
                    .font(.subheadline)
                    .foregroundColor(Theme.textSecondary)
            } else {
                MealDayContent(dayName: todayDayName, meals: todayMeals, prepAheadMealIds: prepAheadMealIds)
            }

            if !prepAheadMeals.isEmpty {
                prepAheadSection
            }

            HStack {
                Spacer()
                HStack(spacing: Theme.Spacing.space1) {
                    Text("View Plan")
                        .font(.callout.weight(.semibold))
                    Image(systemName: "chevron.right")
                        .font(.caption)
                }
                .foregroundColor(Theme.interactivePrimary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .daymarkSection()
    }

    // MARK: - Prep Ahead Section

    private var prepAheadSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            Divider()
                .overlay(Theme.strokeSubtle)

            Text("Prep Ahead")
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundColor(Theme.warning)

            ForEach(prepAheadMeals) { entry in
                HStack(spacing: Theme.Spacing.space3) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.caption)
                        .foregroundColor(Theme.warning)
                        .frame(width: 24)

                    Text(entry.mealName ?? "\u{2014}")
                        .font(.subheadline)
                        .foregroundColor(Theme.textPrimary)
                        .lineLimit(2)

                    Spacer()

                    Text(dayNames[entry.dayIndex])
                        .font(.caption2)
                        .foregroundColor(Theme.textSecondary)
                }
            }
        }
    }

    private var todayDayName: String {
        dateContext.weekdayName
    }

    private var cachedPlanStatus: String {
        guard cachedPlanIsForCurrentWeek else { return "Saved plan is from an earlier week" }
        guard let cachedPlanVerifiedAt else { return "Saved copy · not refreshed" }
        let verifiedAt = DateFormatter.localizedString(from: cachedPlanVerifiedAt, dateStyle: .medium, timeStyle: .short)
        return "Saved copy · last verified \(verifiedAt)"
    }

    private func refreshMealPlan() {
        let impact = UIImpactFeedbackGenerator(style: .medium)
        impact.impactOccurred()
        onLongPress?()
    }
}

// MARK: - Previews

#Preview("With Meals") {
    MealPlanDashboardCard(
        todayMeals: [
            MealPlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "m1", mealName: "Scrambled Eggs"),
            MealPlanEntry(dayIndex: 0, mealTrack: .adult, mealType: .breakfast, mealId: "m4", mealName: "Protein Oats"),
            MealPlanEntry(dayIndex: 0, mealType: .lunch, mealId: "m2", mealName: "Chicken Caesar Salad"),
            MealPlanEntry(dayIndex: 0, mealType: .dinner, mealId: "m3", mealName: "Salmon with Rice"),
        ],
        isLoading: false,
        onTap: {}
    )
    .padding()
    .background(AuroraBackground().ignoresSafeArea())
    .preferredColorScheme(.light)
}

#Preview("Empty") {
    MealPlanDashboardCard(
        todayMeals: [],
        isLoading: false,
        onTap: {}
    )
    .padding()
    .background(AuroraBackground().ignoresSafeArea())
    .preferredColorScheme(.light)
}

#Preview("Loading") {
    MealPlanDashboardCard(
        todayMeals: [],
        isLoading: true,
        onTap: {}
    )
    .padding()
    .background(AuroraBackground().ignoresSafeArea())
    .preferredColorScheme(.light)
}
