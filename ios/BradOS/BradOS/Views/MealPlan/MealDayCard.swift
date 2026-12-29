import SwiftUI
import BradOSCore

/// Individual card for one day within a meal-type tab.
/// Supports tap-to-swap and swipe-to-remove interactions.
struct MealDayCard: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let entry: MealPlanEntry
    @ObservedObject var viewModel: MealPlanViewModel

    private let dayNames = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]

    private var action: MealPlanAction? {
        viewModel.actionForEntry(entry)
    }

    private var isInteractive: Bool {
        viewModel.isSlotInteractive(entry) && !isAway
    }

    private var isAway: Bool { viewModel.isAwayDay(entry.dayIndex) }

    private var isChanged: Bool {
        viewModel.changedSlots.contains(entry.id)
    }

    private var usesAccessibilityLayout: Bool {
        dynamicTypeSize.isAccessibilitySize
    }

    private var hasBadges: Bool {
        isAway
            || viewModel.isPrepAheadForEntry(entry)
            || viewModel.effortForEntry(entry) != nil
            || action == .swap
    }

    var body: some View {
        Group {
            if usesAccessibilityLayout {
                accessibilityLayout
            } else {
                standardLayout
            }
        }
        .padding(.horizontal, Theme.Spacing.space4)
        .padding(.vertical, Theme.Spacing.space3)
        .background(isInteractive || isChanged || action != nil ? backgroundColor : Theme.Background.deep)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(borderColor)
                .frame(height: 1)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard isInteractive else { return }
            viewModel.toggleSwap(for: entry)
        }
        .animation(.easeInOut(duration: 0.2), value: action)
        .animation(.easeInOut(duration: 0.5), value: isChanged)
    }

    private var standardLayout: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                dayLabel
                mealName
            }

            Spacer()

            badgeGroup
        }
    }

    private var accessibilityLayout: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            VStack(alignment: .leading, spacing: 2) {
                dayLabel
                mealName
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if hasBadges {
                accessibilityBadges
            }
        }
    }

    private var accessibilityBadges: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Spacing.space2) {
                badgeGroup
            }
            .fixedSize(horizontal: true, vertical: false)

            VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
                badgeGroup
            }
        }
    }

    private var dayLabel: some View {
        HStack(spacing: Theme.Spacing.space1) {
            Text(dayNames[safe: entry.dayIndex] ?? "Day \(entry.dayIndex)")
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)
            if isAway {
                Text("Away")
                    .font(Theme.Font.badge)
                    .foregroundColor(Theme.neutral)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Theme.neutralFill)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))
            }
        }
    }

    @ViewBuilder
    private var mealName: some View {
        if let mealName = entry.mealName {
            let text = Text(mealName)
                .font(Theme.Font.body)
                .foregroundColor(isInteractive ? Theme.textPrimary : Theme.textSecondary)
                .strikethrough(action == .remove && !isAway, color: Theme.destructive)

            if usesAccessibilityLayout {
                text
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                text
                    .lineLimit(2)
            }
        } else {
            Text("\u{2014}")
                .font(Theme.Font.body)
                .foregroundColor(Theme.textSecondary)
        }
    }

    @ViewBuilder
    private var badgeGroup: some View {
        if isAway {
            Label("Paused", systemImage: "pause.circle")
                .font(Theme.Font.badge)
                .foregroundColor(Theme.neutral)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Theme.neutralFill)
                .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))
                .fixedSize(horizontal: usesAccessibilityLayout, vertical: usesAccessibilityLayout)
        } else {
            // Prep-ahead badge
            if viewModel.isPrepAheadForEntry(entry) {
                let fallsDuringVacation = viewModel.isPrepFallsDuringVacation(for: entry)
                Text(fallsDuringVacation ? "Prep falls during vacation" : "prep")
                    .font(Theme.Font.badge)
                    .foregroundColor(fallsDuringVacation ? Theme.textPrimary : Theme.warning)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(fallsDuringVacation ? Theme.infoFill : Theme.warningFill)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))
                    .fixedSize(horizontal: usesAccessibilityLayout, vertical: usesAccessibilityLayout)
            }
        }

        // Effort badge
        if let effort = viewModel.effortForEntry(entry) {
            HStack(spacing: 2) {
                Text("\(effort)")
                    .font(Theme.Font.badge)
                Text("effort")
                    .font(Theme.Font.badge)
            }
            .foregroundColor(Theme.textSecondary)
            .padding(Theme.Spacing.space1)
            .background(Theme.neutralFill)
            .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))
            .fixedSize(horizontal: usesAccessibilityLayout, vertical: usesAccessibilityLayout)
        }

        // Action badge
        if action == .swap && !isAway {
            Text("swap")
                .font(Theme.Font.badge)
                .foregroundColor(Theme.mealPlan)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Theme.infoFill)
                .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))
                .fixedSize(horizontal: usesAccessibilityLayout, vertical: usesAccessibilityLayout)
        }
    }

    // MARK: - Visual States

    private var backgroundColor: Color {
        if isAway {
            return Theme.neutralFill
        }
        if isChanged {
            return Theme.successFill
        }
        switch action {
        case .swap:
            return Theme.infoFill
        case .remove:
            return Theme.dangerFill
        case nil:
            return Theme.Background.surface
        }
    }

    private var borderColor: Color {
        if isAway {
            return Theme.strokeSubtle
        }
        if isChanged {
            return Theme.success
        }
        switch action {
        case .swap:
            return Theme.interactivePrimary
        case .remove:
            return Theme.destructive
        case nil:
            return Theme.strokeSubtle
        }
    }
}

// MARK: - Previews

#Preview("Normal") {
    MealDayCard(
        entry: MealPlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "m1", mealName: "Scrambled Eggs"),
        viewModel: .preview
    )
    .padding()
    .background(AppBackground().ignoresSafeArea())
    .preferredColorScheme(.light)
}

#Preview("Non-interactive") {
    MealDayCard(
        entry: MealPlanEntry(dayIndex: 4, mealType: .dinner, mealId: nil, mealName: "Eating out"),
        viewModel: .preview
    )
    .padding()
    .background(AppBackground().ignoresSafeArea())
    .preferredColorScheme(.light)
}
