import SwiftUI
import BradOSCore

/// Weekly grid displaying the 7-day meal plan as day cards
struct MealPlanGridView: View {
    let plan: [MealPlanEntry]
    let changedSlots: Set<String>
    var awayDayIndices: Set<Int> = []
    var isArchivedPlan = false

    private let dayNames = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]

    var body: some View {
        VStack(spacing: 12) {
            ForEach(0..<7, id: \.self) { dayIndex in
                DayCard(
                    dayName: dayNames[dayIndex],
                    entries: entriesForDay(dayIndex),
                    changedSlots: changedSlots,
                    isAway: awayDayIndices.contains(dayIndex),
                    isArchivedPlan: isArchivedPlan
                )
            }
        }
    }

    private func entriesForDay(_ dayIndex: Int) -> [MealPlanEntry] {
        let dayEntries = MealPlanFeatureFlags.current.visibleEntries(in: plan).filter { $0.dayIndex == dayIndex }
        return dayEntries.sorted { $0.slotSortOrder < $1.slotSortOrder }
    }
}

/// A card displaying one day's meals
private struct DayCard: View {
    let dayName: String
    let entries: [MealPlanEntry]
    let changedSlots: Set<String>
    let isAway: Bool
    let isArchivedPlan: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Day header
            HStack(spacing: Theme.Spacing.space2) {
                Text(dayName)
                    .font(Theme.Font.headline)
                    .foregroundColor(isAway ? Theme.textSecondary : Theme.interactivePrimary)

                if isAway {
                    Label("Away", systemImage: "pause.circle")
                        .font(Theme.Font.badge)
                        .foregroundColor(Theme.textSecondary)
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.Spacing.space4)
            .padding(.top, Theme.Spacing.space2)
            .padding(.bottom, Theme.Spacing.space1)

            // Meal rows
            if isAway && !isArchivedPlan {
                Text(VacationMealCopy.pausedTitle)
                    .font(Theme.Font.subheadline)
                    .foregroundColor(Theme.textSecondary)
                    .padding(.horizontal, Theme.Spacing.space4)
                    .padding(.vertical, Theme.Spacing.space3)
            } else if entries.isEmpty {
                Text("No meals planned")
                    .font(Theme.Font.caption)
                    .foregroundColor(Theme.textSecondary)
                    .padding(.horizontal, Theme.Spacing.space4)
                    .padding(.vertical, Theme.Spacing.space2)
            } else {
                if isAway {
                    Text(VacationMealCopy.savedPlanLabel)
                        .font(Theme.Font.caption)
                        .foregroundColor(Theme.textSecondary)
                        .padding(.horizontal, Theme.Spacing.space4)
                        .padding(.vertical, Theme.Spacing.space2)
                }
                ForEach(entries) { entry in
                    MealRow(entry: entry, isHighlighted: changedSlots.contains(entry.id))
                }
            }
        }
        .stereoListGroup()
    }
}

/// A single meal row within a day card
private struct MealRow: View {
    let entry: MealPlanEntry
    let isHighlighted: Bool

    var body: some View {
        HStack(spacing: Theme.Spacing.space2) {
            // Meal type icon
            Image(systemName: mealTypeIcon)
                .font(.system(.caption))
                .foregroundColor(Theme.textSecondary)
                .frame(width: 20)

            // Meal type label
            Text(entry.displayLabel)
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)
                .frame(minWidth: 48, alignment: .leading)

            // Meal name
            if let mealName = entry.mealName {
                Text(mealName)
                    .font(Theme.Font.body)
                    .foregroundColor(Theme.textPrimary)
                    .lineLimit(2)
            } else {
                Text("\u{2014}")
                    .font(Theme.Font.body)
                    .foregroundColor(Theme.textSecondary)
            }

            Spacer()
        }
        .padding(.horizontal, Theme.Spacing.space4)
        .padding(.vertical, Theme.Spacing.space3)
        .background(
            isHighlighted
                ? Theme.successFill
                : Color.clear
        )
        .animation(.easeInOut(duration: 0.5), value: isHighlighted)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Theme.divider)
                .frame(height: 1)
        }
    }

    private var mealTypeIcon: String {
        switch entry.mealType {
        case .breakfast: return "sunrise"
        case .lunch: return "sun.max"
        case .dinner: return "moon.stars"
        }
    }
}

#Preview("Meal Plan Grid") {
    ScrollView {
        MealPlanGridView(
            plan: MealPlanSession.mockSession.plan,
            changedSlots: ["0-family-dinner", "2-family-lunch"]
        )
        .padding()
    }
    .background(AppBackground().ignoresSafeArea())
    .preferredColorScheme(.light)
}
