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
    var isCurrentWeekVerified = true
    var awayDayIndices: Set<Int> = []
    var isArchivedPlan = false
    var prepDuringVacationMealIds: Set<String> = []
    var onViewSavedPlan: (() -> Void)?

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
        isCurrentWeekVerified: Bool = true,
        awayDayIndices: Set<Int> = [],
        isArchivedPlan: Bool = false,
        prepDuringVacationMealIds: Set<String> = [],
        onViewSavedPlan: (() -> Void)? = nil,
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
        self.isCurrentWeekVerified = isCurrentWeekVerified
        self.awayDayIndices = awayDayIndices
        self.isArchivedPlan = isArchivedPlan
        self.prepDuringVacationMealIds = prepDuringVacationMealIds
        self.onViewSavedPlan = onViewSavedPlan
        let dateContext = MealPlanDateContext(instant: now, calendar: calendar, locale: locale)
        self.dateContext = dateContext
        self.dayNames = dateContext.weekdayNames(abbreviated: true)
        self.fullDayNames = dateContext.weekdayNames()
        let planWeekIsCurrent = isCurrentWeekVerified && (planWeekStartDate.map {
            MealPlanWeekDate.isCurrentWeek($0, at: now, calendar: calendar)
        } ?? true)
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
        Group {
            if isAway(selectedDayIndex), !isArchivedPlan {
                pausedDayContent
            } else {
                MealDayContent(
                    dayName: fullDayNames[selectedDayIndex],
                    meals: entries,
                    changedSlots: changedSlots,
                    prepAheadMealIds: prepAheadMealIds,
                    prepDuringVacationMealIds: prepDuringVacationMealIds,
                    isArchivedPlan: isArchivedPlan,
                    onMealTap: { selectedMeal = $0 }
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .stereoSection()
        .animation(.easeInOut(duration: 0.25), value: selectedDayIndex)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(isAway(selectedDayIndex) ? "meal-plan-away-day" : "meal-plan-focused-day")
    }

    private var pausedDayContent: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            Text(fullDayNames[selectedDayIndex])
                .font(Theme.Font.section)
                .foregroundColor(Theme.textPrimary)

            VacationStatusBadge(
                text: VacationMealCopy.pausedTitle,
                systemImage: "pause.circle",
                tone: .neutral
            )

            Text(onViewSavedPlan != nil
                ? "Saved plan assignments stay unchanged. Meal planning resumes on the first day after vacation."
                : "Meal planning is paused today. Normal meal planning resumes on the first day after vacation.")
                .font(Theme.Font.subheadline)
                .foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            if let onViewSavedPlan {
                Button(VacationMealCopy.savedPlanButton, action: onViewSavedPlan)
                    .buttonStyle(SecondaryButtonStyle())
                    .accessibilityIdentifier("meal-plan-viewSavedPlan")
            }
        }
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
        let away = isAway(dayIndex)

        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(dayNames[dayIndex])
                    .font(Theme.Font.badge)
                    .foregroundColor(isSelected ? Theme.mealPlan : Theme.textPrimary)
                if marksToday {
                    Circle()
                        .fill(Theme.mealPlan)
                        .frame(width: Theme.Dimensions.dotSM, height: Theme.Dimensions.dotSM)
                }
            }

            if away {
                Label("Away", systemImage: "pause.circle")
                    .font(Theme.Font.badge)
                    .foregroundColor(Theme.textSecondary)
                Text(isArchivedPlan ? "Saved plan" : "Paused")
                    .font(Theme.Font.badge)
                    .foregroundColor(Theme.textTertiary)
            } else {
                ForEach(entries) { entry in
                    Text(entry.mealName ?? "\u{2014}")
                        .font(Theme.Font.badge)
                        .foregroundColor(Theme.textSecondary)
                        .lineLimit(1)
                }
            }
        }
        .frame(width: 90, alignment: .leading)
        .frame(minHeight: 72)
        .padding(Theme.Spacing.space2)
        .background(isSelected ? Theme.Background.panel : Theme.Background.surface)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                .stroke(
                    isSelected ? Theme.interactivePrimary : Theme.strokeSubtle,
                    lineWidth: 1
                )
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(dayChipAccessibilityLabel(dayIndex: dayIndex, away: away, entries: entries))
        .accessibilityIdentifier("meal-plan-day-chip-\(dayIndex)")
    }

    private func dayChipAccessibilityLabel(dayIndex: Int, away: Bool, entries: [MealPlanEntry]) -> String {
        var parts = [fullDayNames[dayIndex]]
        if isToday(dayIndex) { parts.append("Today") }
        if away {
            parts.append("Away")
            parts.append(isArchivedPlan ? "Saved plan" : "Meal planning paused")
        } else {
            parts.append(contentsOf: entries.compactMap(\.mealName))
        }
        return parts.joined(separator: ", ")
    }

    // MARK: - Helpers

    func entriesForDay(_ dayIndex: Int) -> [MealPlanEntry] {
        dateContext.visibleEntries(on: dayIndex, from: plan)
    }

    func isToday(_ dayIndex: Int) -> Bool {
        let planWeekIsCurrent = isCurrentWeekVerified && (planWeekStartDate.map {
            MealPlanWeekDate.isCurrentWeek($0, at: dateContext.instant, calendar: dateContext.calendar)
        } ?? true)
        return planWeekIsCurrent && selection.isToday(dayIndex)
    }

    func isAway(_ dayIndex: Int) -> Bool {
        let hasVerifiedWeek = isCurrentWeekVerified && (planWeekStartDate.map {
            MealPlanWeekDate.isCurrentWeek($0, at: dateContext.instant, calendar: dateContext.calendar)
        } ?? true)
        return VacationMealWeekState(awayDayIndices: awayDayIndices, hasVerifiedWeek: hasVerifiedWeek)
            .isAway(dayIndex)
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
    .background(AppBackground().ignoresSafeArea())
    .preferredColorScheme(.light)
}
