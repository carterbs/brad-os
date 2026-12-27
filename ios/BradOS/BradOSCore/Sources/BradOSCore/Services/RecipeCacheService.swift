import Foundation
import os

private let log = Logger(subsystem: "com.bradcarter.brad-os", category: "shopping.cache")

/// Caches ingredient and recipe data from the API for shopping list generation.
/// Call `loadIfNeeded()` once before using ingredient/recipe lookups.
@MainActor
public class RecipeCacheService: ObservableObject {
    public static let shared = RecipeCacheService()

    @Published public private(set) var isLoaded = false
    @Published public private(set) var error: String?

    /// All ingredients keyed by ID
    private var ingredientsById: [String: Ingredient] = [:]

    /// All recipes keyed by mealId
    private var recipesByMealId: [String: Recipe] = [:]
    private var loadGeneration = 0

    private let apiClient: APIClientProtocol

    public init(apiClient: APIClientProtocol = MockAPIClient()) {
        self.apiClient = apiClient
    }

    /// Load all ingredients and recipes. Call once on app launch or first use.
    public func loadIfNeeded() async {
        guard !isLoaded else {
            log.info("[cache] already loaded — \(self.ingredientsById.count) ingredients, \(self.recipesByMealId.count) recipes")
            return
        }
        log.info("[cache] loading ingredients + recipes from API…")
        let requestGeneration = loadGeneration

        async let ingredientsResult = fetchIngredients()
        async let recipesResult = fetchRecipes()
        let (ingredientOutcome, recipeOutcome) = await (ingredientsResult, recipesResult)

        guard requestGeneration == loadGeneration else { return }

        guard case .success(let loadedIngredients) = ingredientOutcome else {
            self.error = "Failed to load ingredient data"
            if case .failure(let error) = ingredientOutcome {
                log.error("[cache] FAILED to load ingredients: \(String(describing: error), privacy: .public)")
            }
            return
        }
        log.info("[cache] fetched \(loadedIngredients.count) ingredients")

        guard case .success(let loadedRecipes) = recipeOutcome else {
            self.error = "Failed to load recipe data"
            if case .failure(let error) = recipeOutcome {
                log.error("[cache] FAILED to load recipes: \(String(describing: error), privacy: .public)")
            }
            return
        }
        log.info("[cache] fetched \(loadedRecipes.count) recipes")

        ingredientsById = Dictionary(uniqueKeysWithValues: loadedIngredients.map { ($0.id, $0) })
        recipesByMealId = Dictionary(uniqueKeysWithValues: loadedRecipes.map { ($0.mealId, $0) })
        isLoaded = true
        error = nil
        log.info("[cache] loaded \(loadedIngredients.count) ingredients, \(loadedRecipes.count) recipes")
        if loadedRecipes.isEmpty {
            log.warning("[cache] recipes collection is EMPTY — no shopping list can be built")
        } else {
            let cachedMealIds = loadedRecipes.map { $0.mealId }.sorted()
            log.info("[cache] recipe mealIds in cache: \(cachedMealIds, privacy: .public)")
        }
    }

    private func fetchIngredients() async -> Result<[Ingredient], Error> {
        do {
            return .success(try await apiClient.getIngredients())
        } catch {
            return .failure(error)
        }
    }

    private func fetchRecipes() async -> Result<[Recipe], Error> {
        do {
            return .success(try await apiClient.getRecipes())
        } catch {
            return .failure(error)
        }
    }

    /// Get ingredient by ID
    public func ingredient(byId id: String) -> Ingredient? {
        ingredientsById[id]
    }

    /// Get recipe for a meal
    public func recipe(forMealId mealId: String) -> Recipe? {
        recipesByMealId[mealId]
    }

    /// Get all ingredient tuples for a set of meal IDs (for shopping list)
    public func ingredientTuples(forMealIds mealIds: [String]) -> [(ingredient: Ingredient, quantity: Double?, unit: String?)] {
        log.info("[tuples] building for \(mealIds.count) meal IDs")
        var results: [(ingredient: Ingredient, quantity: Double?, unit: String?)] = []
        var missingRecipeIds: [String] = []
        var missingIngredientIds: [String] = []
        for mealId in mealIds {
            guard let recipe = recipesByMealId[mealId] else {
                missingRecipeIds.append(mealId)
                continue
            }
            for ri in recipe.ingredients {
                guard let ingredient = ingredientsById[ri.ingredientId] else {
                    missingIngredientIds.append(ri.ingredientId)
                    continue
                }
                results.append((ingredient: ingredient, quantity: ri.quantity, unit: ri.unit))
            }
        }
        if !missingRecipeIds.isEmpty {
            log.warning("[tuples] \(missingRecipeIds.count) meal IDs had NO recipe: \(missingRecipeIds, privacy: .public)")
        }
        if !missingIngredientIds.isEmpty {
            log.warning("[tuples] \(missingIngredientIds.count) ingredient IDs missing from cache: \(missingIngredientIds, privacy: .public)")
        }
        log.info("[tuples] produced \(results.count) ingredient tuples from \(mealIds.count) meals")
        return results
    }

    /// Retires in-memory recipe data and ignores loads started in the prior scope.
    public func resetForScopeChange() {
        loadGeneration += 1
        ingredientsById = [:]
        recipesByMealId = [:]
        isLoaded = false
        error = nil
    }
}
