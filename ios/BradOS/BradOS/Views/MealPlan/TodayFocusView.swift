import SwiftUI
import BradOSCore

struct MealPlanDaySelection: Equatable {
    let deliveryId: UUID
    let dayIndex: Int?
}

/// Layout B: Today's meals in a large focus card + horizontal day chips below
/// Tap a chip to swap it into the focus card with animation.
struct TodayFocusView: View {
    let plan: [MealPlanEntry]
    let changedSlots: Set<String>
    var prepAheadMealIds: Set<String> = []
    let widgetSelection: MealPlanDaySelection?

    @State private var selectedDayIndex: Int

    private let dayNames = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
    private let fullDayNames = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]

    init(
        plan: [MealPlanEntry],
        changedSlots: Set<String>,
        prepAheadMealIds: Set<String> = [],
        widgetSelection: MealPlanDaySelection? = nil
    ) {
        self.plan = plan
        self.changedSlots = changedSlots
        self.prepAheadMealIds = prepAheadMealIds
        self.widgetSelection = widgetSelection
        // Default to today
        let weekday = Calendar.current.component(.weekday, from: Date())
        let currentDayIndex = (weekday + 5) % 7
        let requestedDayIndex = widgetSelection?.dayIndex.flatMap { (0..<7).contains($0) ? $0 : nil }
        _selectedDayIndex = State(initialValue: requestedDayIndex ?? currentDayIndex)
    }

    var body: some View {
        VStack(spacing: Theme.Spacing.space4) {
            focusCard

            dayChipScroller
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
            prepAheadMealIds: prepAheadMealIds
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
                                    selectedDayIndex = dayIndex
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
            .onChange(of: widgetSelection) { _, selection in
                guard let selection else { return }
                let requestedDayIndex = selection.dayIndex.flatMap { (0..<7).contains($0) ? $0 : nil }
                withAnimation(.easeInOut(duration: 0.25)) {
                    selectedDayIndex = requestedDayIndex ?? currentDayIndex
                }
            }
        }
    }

    @ViewBuilder
    private func dayChip(_ dayIndex: Int) -> some View {
        let entries = entriesForDay(dayIndex)
        let isSelected = dayIndex == selectedDayIndex
        let isToday = dayIndex == currentDayIndex

        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(dayNames[dayIndex])
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundColor(isSelected ? Theme.mealPlan : Theme.textPrimary)
                if isToday {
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

    private func entriesForDay(_ dayIndex: Int) -> [MealPlanEntry] {
        MealPlanFeatureFlags.current.visibleEntries(in: plan).filter { $0.dayIndex == dayIndex }
            .sorted { $0.slotSortOrder < $1.slotSortOrder }
    }

    private var currentDayIndex: Int {
        let weekday = Calendar.current.component(.weekday, from: Date())
        return (weekday + 5) % 7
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
