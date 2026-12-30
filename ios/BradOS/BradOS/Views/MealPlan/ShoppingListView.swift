import SwiftUI
import BradOSCore

/// Shopping list view with sectioned items and Reminders export
struct ShoppingListView: View {
    @ObservedObject var viewModel: MealPlanViewModel

    var body: some View {
        VStack(spacing: Theme.Spacing.space4) {
            if let warning = viewModel.shoppingListWarning {
                GroceryListWarning(message: warning)
            }
            if viewModel.shoppingList.isEmpty {
                if viewModel.shoppingListWarning == nil { emptyState }
            } else {
                ForEach(viewModel.shoppingList) { section in
                    sectionCard(section)
                }

                remindersButton
            }
        }
    }

    // MARK: - Empty State

    @ViewBuilder
    private var emptyState: some View {
        VStack(spacing: Theme.Spacing.space4) {
            Spacer()

            Image(systemName: "cart")
                .font(.system(size: Theme.Typography.iconLG))
                .foregroundColor(Theme.textSecondary)

            Text("Generate a meal plan to see your shopping list")
                .font(Theme.Font.subheadline)
                .foregroundColor(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Theme.Spacing.space6)

            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Section Card

    @ViewBuilder
    private func sectionCard(_ section: ShoppingListSection) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            // Section header
            HStack {
                Text(section.name)
                    .font(Theme.Font.headline)
                    .foregroundColor(Theme.textPrimary)

                Spacer()

                Text("\(section.items.count)")
                    .font(Theme.Font.caption)
                    .monospacedDigit()
                    .foregroundColor(Theme.textSecondary)
                    .padding(.horizontal, Theme.Spacing.space2)
                    .padding(.vertical, 2)
                    .background(Theme.Background.deep)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))
            }

            if section.isPantryStaples {
                Text("(you may already have these)")
                    .font(Theme.Font.caption)
                    .foregroundColor(Theme.textSecondary)
                    .italic()
            }

            // Items
            ForEach(section.items) { item in
                Text(item.displayText)
                    .font(Theme.Font.subheadline)
                    .foregroundColor(Theme.textPrimary)
                    .padding(.leading, Theme.Spacing.space1)
            }
        }
        .stereoSection(padding: Theme.Spacing.space4)
    }

    // MARK: - Save to Grocery List Button

    @ViewBuilder
    private var remindersButton: some View {
        SaveToGroceryListButton(viewModel: viewModel)
    }
}

struct GroceryListWarning: View {
    let message: String

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                Text("Grocery list incomplete")
                    .font(Theme.Font.subheadline).bold()
                Text(message)
                    .font(Theme.Font.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } icon: {
            Image(systemName: "exclamationmark.triangle")
        }
        .foregroundStyle(Theme.warning)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("meal-plan-grocery-warning")
    }
}

// MARK: - Save to Grocery List Button (reusable)

/// Standalone button for exporting the shopping list to Apple Reminders.
/// Used in both the shopping list tab and the finalized plan view.
struct SaveToGroceryListButton: View {
    @ObservedObject var viewModel: MealPlanViewModel

    var body: some View {
        VStack(spacing: Theme.Spacing.space2) {
            Button(action: {
                Task { await viewModel.exportToReminders() }
            }, label: {
                HStack(spacing: Theme.Spacing.space2) {
                    if viewModel.isExportingToReminders {
                        ProgressView()
                            .tint(Theme.textOnAccent)
                    } else if viewModel.remindersExportResult != nil {
                        Image(systemName: "checkmark.circle.fill")
                        Text("Saved to Grocery List!")
                    } else {
                        Image(systemName: "cart.badge.plus")
                        Text("Save to Grocery List")
                    }
                }
                .font(Theme.Font.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, Theme.Spacing.space2)
            })
            .buttonStyle(PrimaryButtonStyle())
            .disabled(viewModel.isExportingToReminders || !viewModel.canExportShoppingList)

            if let errorMsg = viewModel.remindersError {
                Text(errorMsg)
                    .font(Theme.Font.caption)
                    .foregroundColor(Theme.destructive)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, Theme.Spacing.space4)
            }
        }
    }
}

#Preview("Shopping List") {
    ZStack {
        AppBackground()

        ScrollView {
            ShoppingListView(viewModel: .preview)
                .padding(Theme.Spacing.space4)
        }
    }
    .preferredColorScheme(.light)
}
