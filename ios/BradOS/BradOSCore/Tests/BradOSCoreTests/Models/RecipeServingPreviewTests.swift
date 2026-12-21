import Foundation
import Testing
@testable import BradOSCore

@Suite("RecipeServingPreview")
@MainActor
struct RecipeServingPreviewTests {
    private let savedRecipe = Recipe(
        id: "recipe-1",
        mealId: "meal-1",
        ingredients: [
            RecipeIngredient(ingredientId: "ingredient-cup", quantity: 1, unit: "cup"),
            RecipeIngredient(ingredientId: "ingredient-teaspoon", quantity: 0.5, unit: "teaspoon"),
            RecipeIngredient(ingredientId: "ingredient-unmeasured", quantity: nil, unit: nil),
            RecipeIngredient(ingredientId: "ingredient-decimal", quantity: 0.8, unit: "cup")
        ],
        createdAt: Date(timeIntervalSince1970: 1_700_000_000),
        updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
    )

    @Test("4 to 6 to 4 recalculates from saved amounts without changing the recipe or shopping list")
    func recalculatesLocallyAndPreservesSourceData() async {
        let apiClient = MockAPIClient()
        apiClient.mockIngredients = [
            makeIngredient(id: "ingredient-cup", name: "Flour"),
            makeIngredient(id: "ingredient-teaspoon", name: "Salt"),
            makeIngredient(id: "ingredient-unmeasured", name: "Pepper"),
            makeIngredient(id: "ingredient-decimal", name: "Oil")
        ]
        apiClient.mockRecipes = [savedRecipe]
        let cache = RecipeCacheService(apiClient: apiClient)
        await cache.loadIfNeeded()
        let originalShoppingItems = shoppingItems(using: cache)
        #expect(originalShoppingItems["ingredient-cup"]?.totalQuantity == 1)
        #expect(originalShoppingItems["ingredient-cup"]?.unit == "cup")
        #expect(originalShoppingItems["ingredient-teaspoon"]?.totalQuantity == 0.5)
        #expect(originalShoppingItems["ingredient-unmeasured"]?.totalQuantity == nil)
        #expect(originalShoppingItems["ingredient-decimal"]?.totalQuantity == 0.8)

        var preview = RecipeServingPreview()
        #expect(preview.sourceServingCount == 4)
        #expect(preview.servingCount == 4)
        #expect(preview.formattedAmount(quantity: 1, unit: "cup") == "1 cup")
        #expect(preview.formattedAmount(quantity: 0.5, unit: "teaspoon") == "1/2 teaspoon")
        #expect(preview.formattedAmount(quantity: nil, unit: nil) == nil)

        preview.servingCount = 6
        #expect(preview.formattedAmount(quantity: 1, unit: "cup") == "1 1/2 cups")
        #expect(preview.formattedAmount(quantity: 0.5, unit: "teaspoon") == "3/4 teaspoon")
        #expect(preview.formattedAmount(quantity: nil, unit: nil) == nil)
        #expect(cache.ingredient(byId: "ingredient-unmeasured")?.name == "Pepper")
        #expect(cache.recipe(forMealId: "meal-1") == savedRecipe)
        #expect(shoppingItems(using: cache) == originalShoppingItems)

        preview.servingCount = 4
        #expect(preview.formattedAmount(quantity: 1, unit: "cup") == "1 cup")
        #expect(preview.formattedAmount(quantity: 0.5, unit: "teaspoon") == "1/2 teaspoon")

        #expect(cache.recipe(forMealId: "meal-1") == savedRecipe)
        #expect(shoppingItems(using: cache) == originalShoppingItems)
    }

    private func shoppingItems(using cache: RecipeCacheService) -> [String: ShoppingListItem] {
        Dictionary(
            uniqueKeysWithValues: ShoppingListBuilder.build(fromMealIds: ["meal-1"], using: cache)
                .flatMap(\.items)
                .map { ($0.id, $0) }
        )
    }

    @Test("uses a different source serving assumption")
    func scalesFromDifferentSourceCount() {
        let preview = RecipeServingPreview(sourceServingCount: 2, servingCount: 4)

        #expect(preview.formattedAmount(quantity: 1, unit: "cup") == "2 cups")
        #expect(preview.formattedAmount(quantity: 0.5, unit: "teaspoon") == "1 teaspoon")
    }

    @Test("formats common fractions, mixed fractions, and decimal fallbacks")
    func formatsFractionsAndDecimals() {
        var preview = RecipeServingPreview()
        preview.servingCount = 6

        #expect(preview.formattedAmount(quantity: 0.5, unit: "cup") == "3/4 cup")
        #expect(preview.formattedAmount(quantity: 1, unit: "cup") == "1 1/2 cups")
        #expect(preview.formattedAmount(quantity: 0.8, unit: "cup") == "1.2 cups")

        preview.servingCount = 4
        #expect(preview.formattedAmount(quantity: 2.0 / 3.0, unit: "cup") == "2/3 cup")
        #expect(preview.formattedAmount(quantity: 0.2, unit: "cup") == "0.2 cup")
    }

    @Test("preserves large finite and very small ingredient amounts")
    func preservesLargeAndSmallAmounts() {
        var preview = RecipeServingPreview()
        preview.servingCount = 6

        #expect(preview.formattedAmount(quantity: 1e19, unit: "cup") == "15000000000000000000 cups")
        #expect(preview.formattedAmount(quantity: 0.01, unit: "teaspoon") == "0.02 teaspoon")
    }

    @Test("does not calculate amounts for invalid serving counts")
    func rejectsInvalidServingCounts() {
        let invalidSourceCount = RecipeServingPreview(sourceServingCount: 0)
        #expect(invalidSourceCount.hasValidServingCounts == false)
        #expect(invalidSourceCount.scaledQuantity(1) == nil)

        var invalidPreviewCount = RecipeServingPreview()
        invalidPreviewCount.servingCount = -2
        #expect(invalidPreviewCount.hasValidServingCounts == false)
        #expect(invalidPreviewCount.formattedAmount(quantity: 1, unit: "cup") == nil)
    }

    private func makeIngredient(id: String, name: String) -> Ingredient {
        Ingredient(
            id: id,
            name: name,
            storeSection: "Pantry Staples",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }
}
