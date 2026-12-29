import SwiftUI
import BradOSCore

/// Tab options for the editing view's meal type picker
private enum EditingTab: String, CaseIterable {
    case breakfast = "Breakfast"
    case lunch = "Lunch"
    case dinner = "Dinner"
    case shopping = "Shopping"

    var mealType: MealType? {
        switch self {
        case .breakfast: return .breakfast
        case .lunch: return .lunch
        case .dinner: return .dinner
        case .shopping: return nil
        }
    }
}

/// Container for the meal plan editing experience with tabbed meal-type views
struct MealPlanEditingView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var viewModel: MealPlanViewModel
    @State private var selectedTab: EditingTab = .breakfast

    private var usesAccessibilityLayout: Bool {
        dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        VStack(spacing: 0) {
            tabBar

            if usesAccessibilityLayout {
                accessibilityContent
            } else {
                standardContent
                Spacer(minLength: 0)
                bottomControls
            }
        }
    }

    private var tabBar: some View {
        Group {
            if usesAccessibilityLayout {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        tabButtons(useIntrinsicWidth: true)
                    }
                }
            } else {
                HStack(spacing: 0) {
                    tabButtons(useIntrinsicWidth: false)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 48)
        .background(Theme.Background.base)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Theme.divider)
                .frame(height: 1)
        }
    }

    @ViewBuilder
    private func tabButtons(useIntrinsicWidth: Bool) -> some View {
        if useIntrinsicWidth {
            ForEach(EditingTab.allCases, id: \.self) { tab in
                tabButton(tab)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, Theme.Spacing.space4)
            }
        } else {
            ForEach(EditingTab.allCases, id: \.self) { tab in
                tabButton(tab)
            }
        }
    }

    private func tabButton(_ tab: EditingTab) -> some View {
        StereoTextTabButton(
            title: tab.rawValue,
            isSelected: selectedTab == tab
        ) {
            withAnimation(Theme.Motion.standardSpring) {
                selectedTab = tab
            }
        }
    }

    @ViewBuilder
    private var standardContent: some View {
        switch selectedTab {
        case .breakfast, .lunch, .dinner:
            if let mealType = selectedTab.mealType {
                MealTypeCardsView(mealType: mealType, viewModel: viewModel)
            }
        case .shopping:
            ScrollView {
                ShoppingListView(viewModel: viewModel)
                    .padding(Theme.Spacing.space4)
                    .padding(.bottom, Theme.Spacing.space7)
            }
        }
    }

    @ViewBuilder
    private var accessibilityContent: some View {
        switch selectedTab {
        case .breakfast, .lunch, .dinner:
            if let mealType = selectedTab.mealType {
                MealTypeCardsView(
                    mealType: mealType,
                    viewModel: viewModel,
                    accessibilityFooter: AnyView(
                        bottomControls
                            .padding(.top, Theme.Spacing.space3)
                    )
                )
            }
        case .shopping:
            ScrollView {
                VStack(spacing: Theme.Spacing.space4) {
                    ShoppingListView(viewModel: viewModel)
                    bottomControls
                }
                .padding(Theme.Spacing.space4)
                .padding(.bottom, Theme.Spacing.space7)
            }
        }
    }

    private var bottomControls: some View {
        VStack(spacing: Theme.Spacing.space2) {
            if let error = viewModel.error {
                HStack(spacing: Theme.Spacing.space2) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(Theme.destructive)
                    Text(error)
                        .font(Theme.Font.caption)
                        .foregroundColor(Theme.destructive)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, Theme.Spacing.space4)
            }

            CollapsibleCritiqueView(viewModel: viewModel)
                .padding(.horizontal, Theme.Spacing.space4)

            QueuedActionsButton(viewModel: viewModel)
                .padding(.horizontal, Theme.Spacing.space4)

            finalizeButton
        }
        .padding(.bottom, Theme.Spacing.space2)
    }

    private var finalizeButton: some View {
        Button(action: {
            Task { await viewModel.finalize() }
        }, label: {
            finalizeButtonLabel
        })
        .buttonStyle(PrimaryButtonStyle())
        .padding(.horizontal, Theme.Spacing.space4)
    }

    @ViewBuilder
    private var finalizeButtonLabel: some View {
        if usesAccessibilityLayout {
            VStack(spacing: Theme.Spacing.space1) {
                Image(systemName: "checkmark.seal")
                Text("Finalize Plan")
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, Theme.Spacing.space2)
            .frame(maxWidth: .infinity)
        } else {
            HStack {
                Image(systemName: "checkmark.seal")
                Text("Finalize Plan")
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
        }
    }
}

#Preview("Editing View") {
    MealPlanEditingView(viewModel: .preview)
        .background(AppBackground().ignoresSafeArea())
        .preferredColorScheme(.light)
}
