import SwiftUI
import BradOSCore

/// Layout B: Today's meals in a large focus card + horizontal day chips below
/// Tap a chip to swap it into the focus card with animation.
struct TodayFocusView: View {
    let plan: [MealPlanEntry]
    let changedSlots: Set<String>
    var prepAheadMealIds: Set<String> = []
    let recipeCache: RecipeCacheService

    @State private var selectedMeal: MealPlanEntry?
    @State private var selection: TodayFocusSelectionState

    private let dateContext: MealPlanDateContext
    let todayDayIndex: Int
    let dayNames: [String]
    let fullDayNames: [String]

    init(
        plan: [MealPlanEntry],
        changedSlots: Set<String>,
        prepAheadMealIds: Set<String> = [],
        recipeCache: RecipeCacheService = .shared,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .current
    ) {
        self.plan = plan
        self.changedSlots = changedSlots
        self.prepAheadMealIds = prepAheadMealIds
        self.recipeCache = recipeCache
        let dateContext = MealPlanDateContext(instant: now, calendar: calendar, locale: locale)
        self.dateContext = dateContext
        self.todayDayIndex = dateContext.dayIndex
        self.dayNames = dateContext.weekdayNames(abbreviated: true)
        self.fullDayNames = dateContext.weekdayNames()
        _selection = State(initialValue: TodayFocusSelectionState(todayDayIndex: dateContext.dayIndex))
    }

    var selectedDayIndex: Int {
        selection.selectedDayIndex
    }

    var body: some View {
        VStack(spacing: Theme.Spacing.space4) {
            focusCard

            dayChipScroller
        }
        .sheet(item: $selectedMeal) { entry in
            recipePreview(for: entry)
        }
    }

    // MARK: - Focus Card

    @ViewBuilder
    private var focusCard: some View {
        let entries = entriesForDay(selectedDayIndex)

        MealDayContent(
            dayName: fullDayNames[selectedDayIndex],
            meals: entries,
            changedSlots: changedSlots,
            prepAheadMealIds: prepAheadMealIds,
            onMealTap: { selectedMeal = $0 }
        )
        .frame(maxWidth: .infinity, alignment: .leading)
        .daymarkSection()
        .auroraGlow(Theme.mealPlan, intensity: .primary)
        .animation(.easeInOut(duration: 0.25), value: selectedDayIndex)
    }

    // MARK: - Day Chip Scroller

    @ViewBuilder
    private var dayChipScroller: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(0..<7, id: \.self) { dayIndex in
                        dayChip(dayIndex)
                            .id(dayIndex)
                            .onTapGesture {
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    selection.select(dayIndex: dayIndex)
                                }
                            }
                    }
                }
                .padding(.horizontal, 2)
            }
            .onAppear {
                proxy.scrollTo(todayDayIndex, anchor: .center)
            }
        }
    }

    @ViewBuilder
    private func dayChip(_ dayIndex: Int) -> some View {
        let entries = entriesForDay(dayIndex)
        let isSelected = dayIndex == selectedDayIndex
        let marksToday = isToday(dayIndex)

        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(dayNames[dayIndex])
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundColor(isSelected ? Theme.mealPlan : Theme.textPrimary)
                if marksToday {
                    Circle()
                        .fill(Theme.mealPlan)
                        .frame(width: Theme.Dimensions.dotSM, height: Theme.Dimensions.dotSM)
                }
            }

            ForEach(entries) { entry in
                Text(entry.mealName ?? "\u{2014}")
                    .font(.system(size: 10))
                    .foregroundColor(Theme.textSecondary)
                    .lineLimit(1)
            }
        }
        .frame(width: 90, alignment: .leading)
        .frame(minHeight: 72)
        .padding(Theme.Spacing.space2)
        .background(
            isSelected
                ? AnyShapeStyle(.ultraThinMaterial)
                : AnyShapeStyle(Color.clear)
        )
        .background(isSelected ? Theme.mealPlan.opacity(0.15) : Theme.Background.surface)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                .stroke(
                    isSelected ? Theme.mealPlan.opacity(0.5) : Theme.strokeSubtle,
                    lineWidth: 1
                )
        )
    }

    // MARK: - Helpers

    func entriesForDay(_ dayIndex: Int) -> [MealPlanEntry] {
        dateContext.visibleEntries(on: dayIndex, from: plan)
    }

    func isToday(_ dayIndex: Int) -> Bool {
        selection.isToday(dayIndex)
    }
    @ViewBuilder
    private func recipePreview(for entry: MealPlanEntry) -> some View {
        if let mealId = entry.mealId {
            RecipeServingPreviewView(
                mealId: mealId,
                mealName: entry.mealName ?? "Recipe",
                recipeCache: recipeCache
            )
        }
    }
}

struct TodayFocusSelectionState {
    let todayDayIndex: Int
    private(set) var selectedDayIndex: Int

    init(todayDayIndex: Int) {
        self.todayDayIndex = todayDayIndex
        self.selectedDayIndex = todayDayIndex
    }

    mutating func select(dayIndex: Int) {
        selectedDayIndex = dayIndex
    }

    func isToday(_ dayIndex: Int) -> Bool {
        dayIndex == todayDayIndex
    }
}

#Preview("Today Focus") {
    ScrollView {
        TodayFocusView(
            plan: MealPlanSession.mockSession.plan,
            changedSlots: ["0-family-dinner", "2-family-lunch"]
        )
        .padding()
    }
    .background(AuroraBackground().ignoresSafeArea())
    .preferredColorScheme(.dark)
}
