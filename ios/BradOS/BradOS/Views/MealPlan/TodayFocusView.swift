import SwiftUI
import BradOSCore

struct MealPlanDaySelection: Equatable {
    let deliveryId: UUID
    let dayIndex: Int
    let todayDayIndex: Int
}

/// Layout B: Today's meals in a large focus card + horizontal day chips below
/// Tap a chip to swap it into the focus card with animation.
struct TodayFocusView: View {
    let plan: [MealPlanEntry]
    let changedSlots: Set<String>
    var prepAheadMealIds: Set<String> = []
    let widgetSelection: MealPlanDaySelection?
    let recipeCache: RecipeCacheService
    let planWeekStartDate: String?

    @State private var selectedMeal: MealPlanEntry?
    @State private var selection: TodayFocusSelectionState

    private let dateContext: MealPlanDateContext
    let dayNames: [String]
    let fullDayNames: [String]

    init(
        plan: [MealPlanEntry],
        changedSlots: Set<String>,
        prepAheadMealIds: Set<String> = [],
        widgetSelection: MealPlanDaySelection? = nil,
        recipeCache: RecipeCacheService = .shared,
        planWeekStartDate: String? = nil,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .current
    ) {
        self.plan = plan
        self.changedSlots = changedSlots
        self.prepAheadMealIds = prepAheadMealIds
        self.widgetSelection = widgetSelection
        self.recipeCache = recipeCache
        self.planWeekStartDate = planWeekStartDate
        let dateContext = MealPlanDateContext(instant: now, calendar: calendar, locale: locale)
        self.dateContext = dateContext
        self.dayNames = dateContext.weekdayNames(abbreviated: true)
        self.fullDayNames = dateContext.weekdayNames()
        let planWeekIsCurrent = planWeekStartDate.map {
            MealPlanWeekDate.isCurrentWeek($0, at: now, calendar: calendar)
        } ?? true
        _selection = State(
            initialValue: TodayFocusSelectionState(
                todayDayIndex: dateContext.dayIndex,
                selectedDayIndex: widgetSelection?.dayIndex ?? (planWeekIsCurrent ? dateContext.dayIndex : 0)
            )
        )
    }

    var selectedDayIndex: Int {
        selection.selectedDayIndex
    }

    var todayDayIndex: Int {
        selection.todayDayIndex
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
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meal-plan-focused-day")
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
                proxy.scrollTo(selectedDayIndex, anchor: .center)
            }
            .onChange(of: selectedDayIndex) { _, dayIndex in
                withAnimation(.easeInOut(duration: 0.25)) {
                    proxy.scrollTo(dayIndex, anchor: .center)
                }
            }
            .onChange(of: widgetSelection) { _, newSelection in
                guard let newSelection else { return }
                withAnimation(.easeInOut(duration: 0.25)) {
                    selection.applyWidgetSelection(
                        dayIndex: newSelection.dayIndex,
                        todayDayIndex: newSelection.todayDayIndex
                    )
                }
            }
            .onChange(of: dateContext.dayIndex) { _, todayDayIndex in
                selection.refreshToday(dayIndex: todayDayIndex)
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
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("meal-plan-day-chip-\(dayIndex)")
    }

    // MARK: - Helpers

    func entriesForDay(_ dayIndex: Int) -> [MealPlanEntry] {
        dateContext.visibleEntries(on: dayIndex, from: plan)
    }

    func isToday(_ dayIndex: Int) -> Bool {
        let planWeekIsCurrent = planWeekStartDate.map {
            MealPlanWeekDate.isCurrentWeek($0, at: dateContext.instant, calendar: dateContext.calendar)
        } ?? true
        return planWeekIsCurrent && selection.isToday(dayIndex)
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
    private(set) var todayDayIndex: Int
    private(set) var selectedDayIndex: Int

    init(todayDayIndex: Int, selectedDayIndex: Int? = nil) {
        self.todayDayIndex = todayDayIndex
        self.selectedDayIndex = Self.validDayIndex(selectedDayIndex) ?? todayDayIndex
    }

    mutating func select(dayIndex: Int) {
        selectedDayIndex = Self.validDayIndex(dayIndex) ?? todayDayIndex
    }

    mutating func applyWidgetSelection(dayIndex: Int, todayDayIndex: Int) {
        self.todayDayIndex = Self.validDayIndex(todayDayIndex) ?? self.todayDayIndex
        selectedDayIndex = Self.validDayIndex(dayIndex) ?? self.todayDayIndex
    }

    mutating func refreshToday(dayIndex: Int) {
        todayDayIndex = Self.validDayIndex(dayIndex) ?? todayDayIndex
    }

    func isToday(_ dayIndex: Int) -> Bool {
        dayIndex == todayDayIndex
    }

    private static func validDayIndex(_ dayIndex: Int?) -> Int? {
        guard let dayIndex, (0..<7).contains(dayIndex) else { return nil }
        return dayIndex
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
