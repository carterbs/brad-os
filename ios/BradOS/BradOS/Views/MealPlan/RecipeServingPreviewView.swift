import SwiftUI
import BradOSCore

/// Read-only ingredient preview with serving adjustments kept in local view state.
struct RecipeServingPreviewView: View {
    let mealId: String
    let mealName: String
    @ObservedObject var recipeCache: RecipeCacheService

    @Environment(\.dismiss) private var dismiss
    @State private var preview = RecipeServingPreview()
    @State private var isLoading = true

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    loadingState
                } else if let recipe = recipeCache.recipe(forMealId: mealId) {
                    recipeContent(recipe)
                } else {
                    unavailableState
                }
            }
            .navigationTitle(mealName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        .task {
            await loadRecipeData()
        }
        .onDisappear {
            preview = RecipeServingPreview()
        }
    }

    private var loadingState: some View {
        VStack(spacing: Theme.Spacing.space3) {
            ProgressView()
                .tint(Theme.mealPlan)
            Text("Loading recipe ingredients...")
                .font(Theme.Font.subheadline)
                .foregroundColor(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func recipeContent(_ recipe: Recipe) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
                servingControls

                if recipe.ingredients.isEmpty {
                    Text("No ingredients are saved for this recipe.")
                        .font(Theme.Font.subheadline)
                        .foregroundColor(Theme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Theme.Spacing.space4)
                        .daymarkSection()
                } else {
                    VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
                        Text("Ingredients")
                            .font(Theme.Font.headline)
                            .foregroundColor(Theme.textPrimary)

                        ForEach(recipe.ingredients.indices, id: \.self) { index in
                            ingredientRow(recipe.ingredients[index])
                            if index < recipe.ingredients.count - 1 {
                                Divider()
                                    .overlay(Theme.strokeSubtle)
                            }
                        }
                    }
                    .padding(Theme.Spacing.space4)
                    .daymarkSection()
                }
            }
            .padding(Theme.Spacing.space4)
            .padding(.bottom, Theme.Spacing.space7)
        }
        .background(AppBackground())
    }

    private var servingControls: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            Text("Adjust servings")
                .font(Theme.Font.headline)
                .foregroundColor(Theme.textPrimary)

            Text("The recipe has no saved serving count. Start with an assumption of 4 servings.")
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)

            Stepper(value: $preview.sourceServingCount, in: 1...20) {
                Text("Source servings (assumed): \(preview.sourceServingCount)")
                    .font(Theme.Font.entry)
                    .foregroundColor(Theme.textPrimary)
            }
            .accessibilityIdentifier("recipeSourceServings")

            Stepper(value: $preview.servingCount, in: 1...20) {
                Text("Preview servings: \(preview.servingCount)")
                    .font(Theme.Font.entry)
                    .foregroundColor(Theme.textPrimary)
            }
            .accessibilityIdentifier("recipePreviewServings")
        }
        .padding(Theme.Spacing.space4)
        .daymarkSection()
    }

    private func ingredientRow(_ recipeIngredient: RecipeIngredient) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.space3) {
            Text(recipeCache.ingredient(byId: recipeIngredient.ingredientId)?.name ?? "Ingredient unavailable")
                .font(Theme.Font.body)
                .foregroundColor(Theme.textPrimary)

            Spacer(minLength: Theme.Spacing.space2)

            Text(amountLabel(for: recipeIngredient))
                .font(Theme.Font.entry)
                .foregroundColor(Theme.textSecondary)
                .multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
    }

    private var unavailableState: some View {
        VStack(spacing: Theme.Spacing.space3) {
            Image(systemName: "fork.knife.circle")
                .font(.system(.largeTitle))
                .foregroundColor(Theme.textTertiary)

            Text(recipeCache.error == nil ? "Recipe unavailable" : "Recipe ingredients couldn't be loaded")
                .font(Theme.Font.headline)
                .foregroundColor(Theme.textPrimary)

            Text(recipeCache.error == nil
                ? "There is no saved recipe for this meal."
                : "Check your connection and try loading the recipe again.")
                .font(Theme.Font.subheadline)
                .foregroundColor(Theme.textSecondary)
                .multilineTextAlignment(.center)

            if recipeCache.error != nil {
                Button("Try Again") {
                    Task { await loadRecipeData() }
                }
                .buttonStyle(SecondaryButtonStyle())
            }
        }
        .padding(Theme.Spacing.space6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func amountLabel(for recipeIngredient: RecipeIngredient) -> String {
        if let amount = preview.formattedAmount(quantity: recipeIngredient.quantity, unit: recipeIngredient.unit) {
            return amount
        }
        return recipeIngredient.quantity == nil ? "Unmeasured" : "Amount unavailable"
    }

    private func loadRecipeData() async {
        isLoading = true
        await recipeCache.loadIfNeeded()
        isLoading = false
    }
}
