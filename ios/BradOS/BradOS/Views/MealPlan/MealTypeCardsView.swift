import SwiftUI
import BradOSCore

/// Container rendering 7 MealDayCards for a given meal type, with swipe-to-remove support
struct MealTypeCardsView: View {
    let mealType: MealType
    @ObservedObject var viewModel: MealPlanViewModel
    private let accessibilityFooter: AnyView?

    init(
        mealType: MealType,
        viewModel: MealPlanViewModel,
        accessibilityFooter: AnyView? = nil
    ) {
        self.mealType = mealType
        self._viewModel = ObservedObject(wrappedValue: viewModel)
        self.accessibilityFooter = accessibilityFooter
    }

    var body: some View {
        List {
            if mealType == .breakfast {
                breakfastSection(title: "Kids Breakfast", track: .family)
                if viewModel.featureFlags.adultBreakfastEnabled {
                    breakfastSection(title: "Adult Breakfast", track: .adult)
                }
            } else {
                ForEach(viewModel.entriesForMealType(mealType)) { entry in
                    mealRow(entry)
                }
            }

            if let accessibilityFooter {
                accessibilityFooter
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(
                        top: Theme.Spacing.space3,
                        leading: 0,
                        bottom: 0,
                        trailing: 0
                    ))
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder
    private func breakfastSection(title: String, track: MealTrack) -> some View {
        let entries = viewModel.entriesForMealType(.breakfast).filter { $0.mealTrack == track }
        if !entries.isEmpty {
            Section {
                ForEach(entries) { entry in
                    mealRow(entry)
                }
            } header: {
                Text(title)
                    .font(Theme.Font.caption)
                    .fontWeight(.semibold)
                    .foregroundColor(Theme.textSecondary)
                    .textCase(nil)
            }
        }
    }

    private func mealRow(_ entry: MealPlanEntry) -> some View {
        MealDayCard(entry: entry, viewModel: viewModel)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(
                top: Theme.Spacing.space1,
                leading: 0,
                bottom: Theme.Spacing.space1,
                trailing: 0
            ))
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if viewModel.isSlotInteractive(entry) {
                    Button(role: .destructive) {
                        viewModel.toggleRemove(for: entry)
                    } label: {
                        Label("Remove", systemImage: "trash")
                    }
                }
            }
    }
}

// MARK: - Previews

#Preview("Breakfast Tab") {
    MealTypeCardsView(mealType: .breakfast, viewModel: .preview)
        .background(AppBackground().ignoresSafeArea())
        .preferredColorScheme(.light)
}
