import SwiftUI
import BradOSCore

/// Shared meal day content — day name header + meal rows with icons and labels.
/// Used in both the Today dashboard card and the Meal Plan focus card.
struct MealDayContent: View {
    let dayName: String
    let meals: [MealPlanEntry]
    var changedSlots: Set<String> = []
    var prepAheadMealIds: Set<String> = []
    var prepDuringVacationMealIds: Set<String> = []
    var isArchivedPlan = false
    var onMealTap: ((MealPlanEntry) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            Text(dayName)
                .font(Theme.Font.section)
                .foregroundColor(Theme.textPrimary)

            if isArchivedPlan {
                VacationStatusBadge(
                    text: VacationMealCopy.savedPlanLabel,
                    systemImage: "archivebox",
                    tone: .neutral
                )
            }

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
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.displayLabel)
                    .font(Theme.Font.caption)
                    .foregroundColor(Theme.textSecondary)
                Text(entry.mealName ?? "\u{2014}")
                    .font(Theme.Font.body)
                    .foregroundColor(
                        entry.mealName == nil || isArchivedPlan ? Theme.textSecondary : Theme.textPrimary
                    )
                    .lineLimit(2)
            }

            Spacer()

            if canPreviewRecipe {
                Text("Ingredients")
                    .font(Theme.Font.badge)
                    .foregroundColor(Theme.interactivePrimary)
            }

            if let prepLabel = prepLabel(for: entry) {
                Text(prepLabel)
                    .font(Theme.Font.badge)
                    .foregroundColor(prepLabel == "prep" ? Theme.warning : Theme.textPrimary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(prepLabel == "prep" ? Theme.warningFill : Theme.infoFill)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, Theme.Spacing.space1)
        .background(isChanged ? Theme.successFill : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))
    }

    private func prepLabel(for entry: MealPlanEntry) -> String? {
        guard let mealId = entry.mealId else { return nil }
        return MealDayContentPresentation.prepLabel(
            mealId: mealId,
            prepAheadMealIds: prepAheadMealIds,
            prepDuringVacationMealIds: prepDuringVacationMealIds,
            isArchivedPlan: isArchivedPlan
        )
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
    var prepDuringVacationMealIds: Set<String> = []
    var isShowingCachedPlan = false
    var cachedPlanIsForCurrentWeek = true
    var cachedPlanWeekIsVerified = true
    var cachedPlanVerifiedAt: Date?
    var date = Date()
    var calendar: Calendar = .current
    var locale: Locale = .current
    var isMealPlanningPaused = false
    var hasSavedPlan = false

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
        if isMealPlanningPaused {
            pausedContent
        } else if isLoading && todayMeals.isEmpty {
            loadingState
        } else {
            mealContent
        }
    }

    private var pausedContent: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            Text("Meal Plan")
                .font(Theme.Font.section)
                .foregroundColor(Theme.textPrimary)

            VacationStatusBadge(
                text: VacationMealCopy.pausedTitle,
                systemImage: "pause.circle",
                tone: .neutral
            )

            Text(hasSavedPlan
                ? "Saved assignments stay unchanged while meal planning is paused."
                : "Meal planning resumes when vacation ends.")
                .font(Theme.Font.subheadline)
                .foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                HStack(spacing: Theme.Spacing.space1) {
                    Text(hasSavedPlan ? VacationMealCopy.savedPlanButton : "Open Meals")
                        .font(Theme.Font.button)
                    Image(systemName: "chevron.right")
                        .font(.system(.caption))
                }
                .foregroundColor(Theme.interactivePrimary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .stereoSection()
        .accessibilityIdentifier("today.mealPlanPaused")
    }

    // MARK: - Loading State

    private var loadingState: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            Text("Meal Plan")
                .font(Theme.Font.section)
                .foregroundColor(Theme.textSecondary)
            Text("Loading...")
                .font(Theme.Font.subheadline)
                .foregroundColor(Theme.textTertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .stereoSection()
    }

    // MARK: - Meal Content

    private var mealContent: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            Text("Meal Plan")
                .font(Theme.Font.section)
                .foregroundColor(Theme.textPrimary)

            if isShowingCachedPlan {
                Text(cachedPlanStatus)
                    .font(Theme.Font.caption)
                    .foregroundColor(Theme.textSecondary)
                    .accessibilityIdentifier("today.mealPlanCacheStatus")
            }

            if todayMeals.isEmpty {
                Text(emptyMealPlanText)
                    .font(Theme.Font.subheadline)
                    .foregroundColor(Theme.textSecondary)
            } else {
                MealDayContent(
                    dayName: todayDayName,
                    meals: todayMeals,
                    prepAheadMealIds: prepAheadMealIds,
                    prepDuringVacationMealIds: prepDuringVacationMealIds
                )
            }

            if !prepAheadMeals.isEmpty {
                prepAheadSection
            }

            HStack {
                Spacer()
                HStack(spacing: Theme.Spacing.space1) {
                    Text("View Plan")
                        .font(Theme.Font.button)
                    Image(systemName: "chevron.right")
                        .font(.system(.caption))
                }
                .foregroundColor(Theme.interactivePrimary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .stereoSection()
    }

    // MARK: - Prep Ahead Section

    private var prepAheadSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            Divider()
                .overlay(Theme.strokeSubtle)

            Text("Prep Ahead")
                .font(Theme.Font.badge)
                .foregroundColor(Theme.warning)

            ForEach(prepAheadMeals) { entry in
                HStack(spacing: Theme.Spacing.space3) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(.caption))
                        .foregroundColor(Theme.warning)
                        .frame(width: 24)

                    Text(entry.mealName ?? "\u{2014}")
                        .font(Theme.Font.subheadline)
                        .foregroundColor(Theme.textPrimary)
                        .lineLimit(2)

                    Spacer()

                    Text(dayNames[entry.dayIndex])
                        .font(Theme.Font.caption)
                        .foregroundColor(Theme.textSecondary)
                }
            }
        }
    }

    private var todayDayName: String {
        dateContext.weekdayName
    }

    private var cachedPlanStatus: String {
        guard cachedPlanWeekIsVerified else { return "Saved plan · week not verified" }
        guard cachedPlanIsForCurrentWeek else { return "Saved plan is from an earlier week" }
        guard let cachedPlanVerifiedAt else { return "Saved copy · not refreshed" }
        let verifiedAt = DateFormatter.localizedString(from: cachedPlanVerifiedAt, dateStyle: .medium, timeStyle: .short)
        return "Saved copy · last verified \(verifiedAt)"
    }

    private var emptyMealPlanText: String {
        if isShowingCachedPlan && !cachedPlanWeekIsVerified {
            return "No verified plan for this week"
        }
        if isShowingCachedPlan && !cachedPlanIsForCurrentWeek {
            return "No saved plan for this week"
        }
        return "No finalized meal plan"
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
    .background(AppBackground().ignoresSafeArea())
    .preferredColorScheme(.light)
}

#Preview("Empty") {
    MealPlanDashboardCard(
        todayMeals: [],
        isLoading: false,
        onTap: {}
    )
    .padding()
    .background(AppBackground().ignoresSafeArea())
    .preferredColorScheme(.light)
}

#Preview("Loading") {
    MealPlanDashboardCard(
        todayMeals: [],
        isLoading: true,
        onTap: {}
    )
    .padding()
    .background(AppBackground().ignoresSafeArea())
    .preferredColorScheme(.light)
}
