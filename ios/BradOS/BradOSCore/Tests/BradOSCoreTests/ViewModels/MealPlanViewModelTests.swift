import Foundation
import Testing
@testable import BradOSCore

@Suite("MealPlanViewModel")
@MainActor
struct MealPlanViewModelTests {

    private func makeMeal(
        id: String,
        name: String,
        mealType: MealType,
        audience: MealAudience = .family,
        effort: Int = 1,
        hasRedMeat: Bool = false,
        prepAhead: Bool = false
    ) -> Meal {
        Meal(
            id: id,
            name: name,
            mealType: mealType,
            audience: audience,
            effort: effort,
            hasRedMeat: hasRedMeat,
            prepAhead: prepAhead,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    private func makeIngredient(
        id: String,
        name: String,
        storeSection: String = "Produce"
    ) -> Ingredient {
        Ingredient(
            id: id,
            name: name,
            storeSection: storeSection,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    private func makeRecipe(mealId: String, ingredients: [RecipeIngredient]) -> Recipe {
        Recipe(
            id: "recipe-\(mealId)",
            mealId: mealId,
            ingredients: ingredients,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    private func makePlanEntry(
        dayIndex: Int,
        mealTrack: MealTrack = .family,
        mealType: MealType,
        mealId: String,
        mealName: String
    ) -> MealPlanEntry {
        MealPlanEntry(dayIndex: dayIndex, mealTrack: mealTrack, mealType: mealType, mealId: mealId, mealName: mealName)
    }

    private func makeSession(
        id: String,
        isFinalized: Bool,
        plan: [MealPlanEntry],
        mealsSnapshot: [Meal],
        history: [ConversationMessage] = [],
        weekStart: String? = MealPlanWeekDate.currentWeekStart(for: Date(), calendar: .current)
    ) -> MealPlanSession {
        MealPlanSession(
            id: id,
            plan: plan,
            mealsSnapshot: mealsSnapshot,
            history: history,
            isFinalized: isFinalized,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            weekStart: weekStart
        )
    }

    private func shoppingItemNames(_ sections: [ShoppingListSection]) -> Set<String> {
        Set(sections.flatMap { $0.items }.map(\.name))
    }

    @Test("initial state is empty and idle")
    func initialStateIsEmptyAndIdle() {
        let vm = MealPlanViewModel(
            apiClient: MockAPIClient(),
            recipeCache: RecipeCacheService(apiClient: MockAPIClient()),
            cacheService: RecordingMealPlanCacheService(),
            userDefaults: MockUserDefaults()
        )

        #expect(vm.session == nil)
        #expect(vm.currentPlan.isEmpty)
        #expect(vm.shoppingList.isEmpty)
        #expect(vm.isLoading == false)
        #expect(vm.isSending == false)
        #expect(vm.error == nil)
    }

    @Test("loadExistingSession uses finalized disk cache before API")
    @MainActor
    func loadExistingSessionUsesFinalizedDiskCacheBeforeAPI() async {
        let cachedSession = makeSession(
            id: "cached-session",
            isFinalized: true,
            plan: [makePlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "meal-1", mealName: "Breakfast")],
            mealsSnapshot: [makeMeal(id: "meal-1", name: "Breakfast", mealType: .breakfast)]
        )

        let cacheService = RecordingMealPlanCacheService(cachedSession: cachedSession)
        let mockDefaults = MockUserDefaults()
        let mock = MockAPIClient()
        mock.shouldFail = true

        let vm = MealPlanViewModel(
            apiClient: mock,
            recipeCache: RecipeCacheService(apiClient: mock),
            cacheService: cacheService,
            userDefaults: mockDefaults
        )

        await vm.loadExistingSession()

        #expect(vm.session == cachedSession)
        #expect(vm.currentPlan == cachedSession.plan)
        #expect(vm.isShowingCachedData)
        #expect(vm.cachedSnapshot?.session.id == cachedSession.id)
        #expect(vm.isLoading == false)
        await vm.prepareShoppingList()
        #expect(vm.error == nil)
        #expect(vm.shoppingListWarning == "Couldn’t load recipes or ingredients. Refresh the meal plan to try again.")
        vm.resetForScopeChange()
        #expect(vm.shoppingListWarning == nil)
    }

    @Test("cached session displays before shopping list hydration finishes")
    @MainActor
    func cachedSessionDisplaysBeforeShoppingListHydrationFinishes() async {
        let cachedSession = makeSession(
            id: "cached-session",
            isFinalized: true,
            plan: [makePlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "meal-1", mealName: "Breakfast")],
            mealsSnapshot: [makeMeal(id: "meal-1", name: "Breakfast", mealType: .breakfast)]
        )

        let mock = MockAPIClient()
        mock.delay = 0.25
        mock.mockIngredients = [makeIngredient(id: "ingredient-1", name: "Oats", storeSection: "Pantry")]
        mock.mockRecipes = [
            makeRecipe(
                mealId: "meal-1",
                ingredients: [RecipeIngredient(ingredientId: "ingredient-1", quantity: 1, unit: "cup")]
            )
        ]

        let vm = MealPlanViewModel(
            apiClient: mock,
            recipeCache: RecipeCacheService(apiClient: mock),
            cacheService: RecordingMealPlanCacheService(cachedSession: cachedSession),
            userDefaults: MockUserDefaults()
        )

        let loadTask = Task {
            await vm.loadExistingSession()
        }

        await Task.yield()

        #expect(vm.session == cachedSession)
        #expect(vm.currentPlan == cachedSession.plan)
        #expect(vm.isLoading == false)
        #expect(vm.shoppingList.isEmpty)

        await loadTask.value

        #expect(vm.shoppingList.isEmpty)

        await vm.prepareShoppingList()

        #expect(shoppingItemNames(vm.shoppingList) == ["Oats"])
        #expect(vm.error == nil)
    }

    @Test("draft screen cache restores without waiting for the API")
    @MainActor
    func draftScreenCacheRestoresWithoutAPI() async {
        let draft = makeSession(
            id: "cached-draft",
            isFinalized: false,
            plan: [makePlanEntry(dayIndex: 0, mealType: .dinner, mealId: "meal-1", mealName: "Cached Dinner")],
            mealsSnapshot: [makeMeal(id: "meal-1", name: "Cached Dinner", mealType: .dinner)]
        )
        let mock = MockAPIClient()
        mock.shouldFail = true
        let cacheService = RecordingMealPlanCacheService(screenSession: draft)
        let vm = MealPlanViewModel(
            apiClient: mock,
            recipeCache: RecipeCacheService(apiClient: mock),
            cacheService: cacheService,
            userDefaults: MockUserDefaults()
        )

        await vm.loadExistingSession()

        #expect(vm.session == draft)
        #expect(vm.isShowingCachedData)
        #expect(vm.currentPlan == draft.plan)
        #expect(vm.isLoading == false)
        #expect(cacheService.screenCacheReadCount == 1)
    }

    @Test("entriesForMealType respects the breakfast flag", arguments: [false, true])
    func entriesForMealTypePreservesFamilyAndAdultBreakfastSlots(enabled: Bool) {
        let vm = MealPlanViewModel(
            apiClient: MockAPIClient(),
            recipeCache: RecipeCacheService(apiClient: MockAPIClient()),
            cacheService: RecordingMealPlanCacheService(),
            userDefaults: MockUserDefaults(),
            featureFlags: MealPlanFeatureFlags(adultBreakfastEnabled: enabled)
        )
        vm.currentPlan = [
            makePlanEntry(dayIndex: 0, mealTrack: .adult, mealType: .breakfast, mealId: "adult", mealName: "Protein Oats"),
            makePlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "family", mealName: "Pancakes"),
            makePlanEntry(dayIndex: 0, mealType: .lunch, mealId: "lunch", mealName: "Lunch"),
        ]

        let breakfasts = vm.entriesForMealType(.breakfast)

        #expect(breakfasts.map(\.mealTrack) == (enabled ? [.family, .adult] : [.family]))
        #expect(breakfasts.map(\.mealName) == (enabled ? ["Pancakes", "Protein Oats"] : ["Pancakes"]))
        #expect(vm.currentPlan.count == 3)
        let adult = vm.currentPlan[0]
        vm.toggleSwap(for: adult)
        #expect(vm.queuedActions.count == (enabled ? 1 : 0))
    }

    @Test("shopping list respects the breakfast flag", arguments: [false, true])
    @MainActor
    func shoppingListIncludesAdultBreakfastMealIds(enabled: Bool) async {
        let mock = MockAPIClient()
        mock.mockIngredients = [
            makeIngredient(id: "ingredient-1", name: "Oats", storeSection: "Snacks & Cereal"),
        ]
        mock.mockRecipes = [
            makeRecipe(
                mealId: "meal-adult",
                ingredients: [RecipeIngredient(ingredientId: "ingredient-1", quantity: 1, unit: "cup")]
            ),
        ]
        let session = makeSession(
            id: "adult-breakfast-session",
            isFinalized: true,
            plan: [
                makePlanEntry(
                    dayIndex: 0,
                    mealTrack: .adult,
                    mealType: .breakfast,
                    mealId: "meal-adult",
                    mealName: "Protein Oats"
                ),
            ],
            mealsSnapshot: [
                makeMeal(
                    id: "meal-adult",
                    name: "Protein Oats",
                    mealType: .breakfast,
                    audience: .adult
                ),
            ]
        )
        let vm = MealPlanViewModel(
            apiClient: mock,
            recipeCache: RecipeCacheService(apiClient: mock),
            cacheService: RecordingMealPlanCacheService(cachedSession: session),
            userDefaults: MockUserDefaults(),
            featureFlags: MealPlanFeatureFlags(adultBreakfastEnabled: enabled)
        )

        await vm.loadExistingSession()
        await vm.prepareShoppingList()

        #expect(shoppingItemNames(vm.shoppingList) == (enabled ? ["Oats"] : []))
        #expect(vm.session?.plan.count == 1)
    }

    @Test("loadExistingSession uses saved session id when present")
    @MainActor
    func loadExistingSessionUsesSavedSessionIdWhenPresent() async {
        let ingredients = [
            makeIngredient(id: "ingredient-1", name: "Cucumber", storeSection: "Produce"),
            makeIngredient(id: "ingredient-2", name: "Beans", storeSection: "Pasta & Grains")
        ]

        let recipes = [
            makeRecipe(
                mealId: "meal-1",
                ingredients: [RecipeIngredient(ingredientId: "ingredient-1", quantity: 2, unit: "cups")]
            ),
            makeRecipe(
                mealId: "meal-2",
                ingredients: [RecipeIngredient(ingredientId: "ingredient-2", quantity: 1, unit: "cup")]
            )
        ]

        let mock = MockAPIClient()
        mock.mockIngredients = ingredients
        mock.mockRecipes = recipes

        let plan = [
            makePlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "meal-1", mealName: "Breakfast"),
            makePlanEntry(dayIndex: 1, mealType: .lunch, mealId: "meal-2", mealName: "Lunch")
        ]

        let savedSession = makeSession(
            id: "saved-session-id",
            isFinalized: false,
            plan: plan,
            mealsSnapshot: [
                makeMeal(id: "meal-1", name: "Breakfast", mealType: .breakfast),
                makeMeal(id: "meal-2", name: "Lunch", mealType: .lunch),
            ]
        )
        mock.mockMealPlanSession = savedSession

        let mockDefaults = MockUserDefaults()
        mockDefaults.set("saved-session-id", forKey: "mealPlanSessionId")

        let vm = MealPlanViewModel(
            apiClient: mock,
            recipeCache: RecipeCacheService(apiClient: mock),
            cacheService: RecordingMealPlanCacheService(),
            userDefaults: mockDefaults
        )

        await vm.loadExistingSession()
        await vm.prepareShoppingList()

        #expect(vm.session == savedSession)
        #expect(vm.currentPlan == savedSession.plan)
        #expect(vm.shoppingList.isEmpty == false)
        #expect(shoppingItemNames(vm.shoppingList) == ["Cucumber", "Beans"])
        #expect(vm.isLoading == false)
        #expect(vm.error == nil)
    }

    @Test("loadExistingSession falls back to latest session when no saved id")
    @MainActor
    func loadExistingSessionFallsBackToLatestSessionWhenNoSavedId() async {
        let cacheService = RecordingMealPlanCacheService()

        let ingredients = [
            makeIngredient(id: "ingredient-1", name: "Eggs", storeSection: "Dairy & Eggs")
        ]
        let recipes = [
            makeRecipe(
                mealId: "meal-1",
                ingredients: [RecipeIngredient(ingredientId: "ingredient-1", quantity: 6, unit: "eggs")]
            )
        ]

        let latestSession = makeSession(
            id: "latest-session",
            isFinalized: true,
            plan: [makePlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "meal-1", mealName: "Breakfast")],
            mealsSnapshot: [makeMeal(id: "meal-1", name: "Breakfast", mealType: .breakfast)]
        )

        let mock = MockAPIClient()
        mock.mockIngredients = ingredients
        mock.mockRecipes = recipes
        mock.mockMealPlanSession = latestSession
        let mockDefaults = MockUserDefaults()

        let vm = MealPlanViewModel(
            apiClient: mock,
            recipeCache: RecipeCacheService(apiClient: mock),
            cacheService: cacheService,
            userDefaults: mockDefaults
        )

        await vm.loadExistingSession()
        await vm.prepareShoppingList()

        #expect(vm.session == latestSession)
        #expect(vm.currentPlan == latestSession.plan)
        #expect(shoppingItemNames(vm.shoppingList) == ["Eggs"])
        #expect(vm.error == nil)
        #expect(cacheService.cacheCallCount == 1)
        #expect(cacheService.cachedSession == latestSession)
        #expect(cacheService.cachedSession?.isFinalized == true)
    }

    @Test("verified freshness stays separate from the plan week")
    @MainActor
    func verifiedFreshnessStaysSeparateFromPlanWeek() async throws {
        let createdAt = try #require(ISO8601DateFormatter().date(from: "2026-07-08T00:15:00Z"))
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let expectedWeek = try #require(MealPlanWeekDate.currentWeekStart(for: Date(), calendar: utc))
        let session = MealPlanSession(
            id: "dated-plan",
            plan: [makePlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "meal-1", mealName: "Breakfast")],
            mealsSnapshot: [],
            history: [],
            isFinalized: true,
            createdAt: createdAt,
            updatedAt: createdAt,
            weekStart: expectedWeek
        )
        let apiClient = MockAPIClient()
        apiClient.mockLatestMealPlanSession = session
        let viewModel = MealPlanViewModel(
            apiClient: apiClient,
            recipeCache: RecipeCacheService(apiClient: apiClient),
            cacheService: RecordingMealPlanCacheService(),
            userDefaults: MockUserDefaults(),
            calendar: utc
        )

        await viewModel.loadExistingSession()

        #expect(viewModel.cachedSnapshot?.weekStartDate == expectedWeek)
        #expect(viewModel.cachedSnapshot?.weekStartDate != "2026-07-06")
        #expect(viewModel.cachedSnapshot?.verifiedAt != createdAt)
    }

    @Test("a saved plan from another week stays dated and is not presented as this week")
    @MainActor
    func priorWeekSnapshotIsNotPresentedAsCurrent() async throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let currentWeek = try #require(MealPlanWeekDate.currentWeekStart(for: Date(), calendar: utc))
        let currentWeekDate = try #require(ISO8601DateFormatter().date(from: currentWeek + "T00:00:00Z"))
        let priorWeekDate = try #require(utc.date(byAdding: .day, value: -7, to: currentWeekDate))
        let lastWeek = try #require(MealPlanWeekDate.localDate(for: priorWeekDate, calendar: utc))
        let session = makeSession(
            id: "prior-week-session",
            isFinalized: true,
            plan: [makePlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "meal-1", mealName: "Prior Week Oats")],
            mealsSnapshot: [],
            weekStart: lastWeek
        )
        let cacheService = RecordingMealPlanCacheService(
            cachedSnapshot: MealPlanCacheSnapshot(
                session: session,
                verifiedAt: Date(),
                weekStartDate: lastWeek,
                generationToken: nil
            )
        )
        let apiClient = MockAPIClient()
        apiClient.shouldFail = true
        let viewModel = MealPlanViewModel(
            apiClient: apiClient,
            recipeCache: RecipeCacheService(apiClient: apiClient),
            cacheService: cacheService,
            userDefaults: MockUserDefaults(),
            calendar: utc
        )

        await viewModel.loadExistingSession()

        #expect(viewModel.session?.id == "prior-week-session")
        #expect(viewModel.cachedSnapshot?.weekStartDate == lastWeek)
        #expect(viewModel.snapshotIsForCurrentWeek == false)
        #expect(viewModel.isShowingCachedData)
    }

    @Test("loadExistingSession latest failure leaves view model stable")
    @MainActor
    func loadExistingSessionLatestFailureLeavesViewModelStable() async {
        let mock = MockAPIClient()
        mock.shouldFail = true

        let vm = MealPlanViewModel(
            apiClient: mock,
            recipeCache: RecipeCacheService(apiClient: mock),
            cacheService: RecordingMealPlanCacheService(),
            userDefaults: MockUserDefaults()
        )

        await vm.loadExistingSession()

        #expect(vm.isLoading == false)
        #expect(vm.session == nil)
        #expect(vm.currentPlan.isEmpty)
        #expect(vm.shoppingList.isEmpty)
        #expect(vm.error == nil)
    }

    @Test("forceRefresh keeps existing content visible and reloads latest session")
    @MainActor
    func forceRefreshKeepsContentVisibleAndReloadsLatestSession() async {
        let ingredients = [
            makeIngredient(id: "ingredient-1", name: "Pasta", storeSection: "Pasta & Grains")
        ]
        let recipes = [
            makeRecipe(
                mealId: "meal-2",
                ingredients: [RecipeIngredient(ingredientId: "ingredient-1", quantity: 1, unit: "box")]
            )
        ]

        let staleSession = makeSession(
            id: "stale-session",
            isFinalized: false,
            plan: [makePlanEntry(dayIndex: 0, mealType: .dinner, mealId: "meal-1", mealName: "Old Dinner")],
            mealsSnapshot: [makeMeal(id: "meal-1", name: "Old Dinner", mealType: .dinner)]
        )
        let latestSession = makeSession(
            id: "latest-session",
            isFinalized: true,
            plan: [makePlanEntry(dayIndex: 0, mealType: .dinner, mealId: "meal-2", mealName: "New Dinner")],
            mealsSnapshot: [makeMeal(id: "meal-2", name: "New Dinner", mealType: .dinner)]
        )

        let mock = MockAPIClient()
        mock.delay = 0.15
        mock.mockIngredients = ingredients
        mock.mockRecipes = recipes
        mock.mockMealPlanSessionsById["stale-session"] = staleSession
        mock.mockLatestMealPlanSession = latestSession

        let cacheService = RecordingMealPlanCacheService(screenSession: staleSession)
        let mockDefaults = MockUserDefaults()
        mockDefaults.set("stale-session", forKey: "mealPlanSessionId")

        let vm = MealPlanViewModel(
            apiClient: mock,
            recipeCache: RecipeCacheService(apiClient: mock),
            cacheService: cacheService,
            userDefaults: mockDefaults
        )
        vm.session = staleSession
        vm.currentPlan = staleSession.plan

        let refreshTask = Task {
            await vm.forceRefresh()
        }
        await Task.yield()

        #expect(vm.session == staleSession)
        #expect(vm.currentPlan == staleSession.plan)
        #expect(vm.isLoading == false)
        #expect(vm.isRefreshing == true)
        #expect(cacheService.invalidateCallCount == 0)
        #expect(cacheService.screenInvalidateCallCount == 0)

        await refreshTask.value
        await vm.prepareShoppingList()

        #expect(vm.session == latestSession)
        #expect(vm.currentPlan == latestSession.plan)
        #expect(shoppingItemNames(vm.shoppingList) == ["Pasta"])
        #expect(cacheService.invalidateCallCount == 0)
        #expect(cacheService.cachedSession == latestSession)
        #expect(cacheService.screenSession == latestSession)
        #expect(mockDefaults.string(forKey: "mealPlanSessionId") == nil)
        #expect(!vm.isShowingCachedData)
        #expect(vm.isRefreshing == false)
        #expect(vm.error == nil)
    }

    @Test("failed force refresh preserves visible and cached content")
    @MainActor
    func failedForceRefreshPreservesVisibleAndCachedContent() async {
        let existing = makeSession(
            id: "existing-session",
            isFinalized: false,
            plan: [makePlanEntry(dayIndex: 0, mealType: .dinner, mealId: "meal-1", mealName: "Existing Dinner")],
            mealsSnapshot: [makeMeal(id: "meal-1", name: "Existing Dinner", mealType: .dinner)]
        )
        let mock = MockAPIClient()
        mock.shouldFail = true
        let cacheService = RecordingMealPlanCacheService(screenSession: existing)
        let vm = MealPlanViewModel(
            apiClient: mock,
            recipeCache: RecipeCacheService(apiClient: mock),
            cacheService: cacheService,
            userDefaults: MockUserDefaults()
        )
        await vm.loadExistingSession()
        #expect(vm.isShowingCachedData)

        await vm.forceRefresh()

        #expect(vm.session == existing)
        #expect(vm.currentPlan == existing.plan)
        #expect(cacheService.screenSession == existing)
        #expect(cacheService.screenInvalidateCallCount == 0)
        #expect(vm.isShowingCachedData)
        #expect(vm.isRefreshing == false)
        await vm.prepareShoppingList()
        #expect(vm.error == "Failed to refresh meal plan")
        #expect(vm.refreshError == "Failed to refresh meal plan")
        #expect(vm.shoppingListWarning != nil)
    }

    @Test("empty cache and failed fetch have a distinct no-saved-data state")
    @MainActor
    func emptyCacheAndFailedFetchHaveDistinctState() async {
        let mock = MockAPIClient()
        mock.shouldFail = true
        mock.mockError = APIError.network(URLError(.notConnectedToInternet))
        let vm = MealPlanViewModel(
            apiClient: mock,
            recipeCache: RecipeCacheService(apiClient: mock),
            cacheService: RecordingMealPlanCacheService(),
            userDefaults: MockUserDefaults()
        )

        await vm.loadExistingSession()

        #expect(vm.session == nil)
        #expect(vm.hasNoSavedData)
        #expect(vm.isOfflineWithoutSavedData)
        #expect(!vm.isShowingCachedData)

        await vm.generatePlan()

        #expect(vm.session == nil)
        #expect(vm.error == nil)
    }

    @Test("cached drafts remain read only without a successful online refresh")
    @MainActor
    func cachedDraftIsReadOnly() async throws {
        let draft = makeSession(
            id: "offline-draft",
            isFinalized: false,
            plan: [makePlanEntry(dayIndex: 0, mealType: .dinner, mealId: "meal-1", mealName: "Saved Dinner")],
            mealsSnapshot: [makeMeal(id: "meal-1", name: "Saved Dinner", mealType: .dinner)]
        )
        let mock = MockAPIClient()
        let cacheService = RecordingMealPlanCacheService(screenSession: draft)
        let vm = MealPlanViewModel(
            apiClient: mock,
            recipeCache: RecipeCacheService(apiClient: mock),
            cacheService: cacheService,
            userDefaults: MockUserDefaults()
        )

        await vm.loadExistingSession()
        vm.toggleSwap(for: try #require(vm.currentPlan.first))
        vm.critiqueText = "Change the dinner"
        await vm.sendCritique()
        vm.startNewPlan()

        #expect(vm.isShowingCachedData)
        #expect(vm.queuedActions.isEmpty)
        #expect(vm.session == draft)
        #expect(vm.critiqueText == "Change the dinner")
        #expect(cacheService.screenInvalidateCallCount == 0)
    }

    @Test("late response from a prior scope cannot repopulate the screen")
    @MainActor
    func lateResponseFromPriorScopeIsDiscarded() async throws {
        let containerURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cacheService = MealPlanCacheService(containerURL: containerURL)
        let installationID = "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b"
        let productionURL = try #require(URL(string: "https://api.example.test/api/prod"))
        let developmentURL = try #require(URL(string: "https://api.example.test/api/dev"))
        let production = try #require(MealPlanCacheScope(
            installationIdentifier: installationID,
            apiBaseURL: productionURL
        ))
        let development = try #require(MealPlanCacheScope(
            installationIdentifier: installationID,
            apiBaseURL: developmentURL
        ))
        #expect(cacheService.activate(scope: production))
        let mock = MockAPIClient()
        mock.delay = 0.1
        mock.mockLatestMealPlanSession = makeSession(
            id: "same-session-id",
            isFinalized: true,
            plan: [makePlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "meal-1", mealName: "Old Scope Oats")],
            mealsSnapshot: [makeMeal(id: "meal-1", name: "Old Scope Oats", mealType: .breakfast)]
        )
        let vm = MealPlanViewModel(
            apiClient: mock,
            recipeCache: RecipeCacheService(apiClient: mock),
            cacheService: cacheService,
            userDefaults: MockUserDefaults()
        )

        let load = Task { await vm.loadExistingSession() }
        await Task.yield()
        try await Task.sleep(nanoseconds: 10_000_000)
        #expect(cacheService.activate(scope: development))
        await load.value

        #expect(vm.session == nil)
        #expect(vm.currentPlan.isEmpty)
        #expect(cacheService.getCachedSnapshot() == nil)
    }

    @Test("generatePlan success stores session id and refreshes shopping list")
    @MainActor
    func generatePlanSuccessStoresSessionIdAndRefreshesShoppingList() async {
        let ingredients = [
            makeIngredient(id: "ingredient-1", name: "Tomato", storeSection: "Produce"),
            makeIngredient(id: "ingredient-2", name: "Rice", storeSection: "Pasta & Grains")
        ]
        let recipes = [
            makeRecipe(
                mealId: "meal-1",
                ingredients: [RecipeIngredient(ingredientId: "ingredient-1", quantity: 1, unit: "piece")]
            ),
            makeRecipe(
                mealId: "meal-2",
                ingredients: [RecipeIngredient(ingredientId: "ingredient-2", quantity: 1.5, unit: "cups")]
            )
        ]

        let generatedSession = makeSession(
            id: "generated-session",
            isFinalized: false,
            plan: [
                makePlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "meal-1", mealName: "Tomato Breakfast"),
                makePlanEntry(dayIndex: 1, mealType: .lunch, mealId: "meal-2", mealName: "Rice Lunch")
            ],
            mealsSnapshot: [
                makeMeal(id: "meal-1", name: "Tomato Breakfast", mealType: .breakfast),
                makeMeal(id: "meal-2", name: "Rice Lunch", mealType: .lunch),
            ]
        )

        let mock = MockAPIClient()
        mock.mockIngredients = ingredients
        mock.mockRecipes = recipes
        mock.mockGenerateResponse = GenerateMealPlanResponse(sessionId: generatedSession.id, plan: generatedSession.plan)
        mock.mockMealPlanSession = generatedSession

        let mockDefaults = MockUserDefaults()
        let vm = MealPlanViewModel(
            apiClient: mock,
            recipeCache: RecipeCacheService(apiClient: mock),
            cacheService: RecordingMealPlanCacheService(),
            userDefaults: mockDefaults
        )

        await vm.generatePlan()

        #expect(vm.session == generatedSession)
        #expect(vm.currentPlan == generatedSession.plan)
        #expect(shoppingItemNames(vm.shoppingList) == ["Tomato", "Rice"])
        #expect(vm.error == nil)
        #expect(vm.isLoading == false)
        #expect(mockDefaults.string(forKey: "mealPlanSessionId") == generatedSession.id)
    }

    @Test("generatePlan failure sets error and clears loading")
    @MainActor
    func generatePlanFailureSetsErrorAndClearsLoading() async {
        let priorPlan = [makePlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "meal-1", mealName: "Breakfast")]
        let priorSession = makeSession(
            id: "prior-session",
            isFinalized: false,
            plan: priorPlan,
            mealsSnapshot: [makeMeal(id: "meal-1", name: "Breakfast", mealType: .breakfast)]
        )

        let mock = MockAPIClient()
        mock.shouldFail = true

        let vm = MealPlanViewModel(
            apiClient: mock,
            recipeCache: RecipeCacheService(apiClient: mock),
            cacheService: RecordingMealPlanCacheService(),
            userDefaults: MockUserDefaults()
        )
        vm.session = priorSession
        vm.currentPlan = priorPlan

        await vm.generatePlan()

        #expect(vm.error == "Failed to generate meal plan")
        #expect(vm.isLoading == false)
        #expect(vm.session == priorSession)
        #expect(vm.currentPlan == priorPlan)
    }

    @Test("submitQueuedActions sends critique and applies critique response")
    @MainActor
    func submitQueuedActionsSendsCritiqueAndAppliesCritiqueResponse() async {
        let initialSession = makeSession(
            id: "critique-session",
            isFinalized: false,
            plan: [
                makePlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "meal-1", mealName: "Breakfast"),
                makePlanEntry(dayIndex: 0, mealType: .lunch, mealId: "meal-2", mealName: "Lunch")
            ],
            mealsSnapshot: [
                makeMeal(id: "meal-1", name: "Breakfast", mealType: .breakfast),
                makeMeal(id: "meal-2", name: "Lunch", mealType: .lunch),
            ]
        )

        let critiqueSession = makeSession(
            id: "critique-session",
            isFinalized: false,
            plan: [
                makePlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "meal-3", mealName: "Critique Breakfast"),
                makePlanEntry(dayIndex: 0, mealType: .lunch, mealId: "meal-2", mealName: "Lunch")
            ],
            mealsSnapshot: [
                makeMeal(id: "meal-1", name: "Breakfast", mealType: .breakfast),
                makeMeal(id: "meal-2", name: "Lunch", mealType: .lunch),
                makeMeal(id: "meal-3", name: "Critique Breakfast", mealType: .breakfast),
            ]
        )

        let mock = MockAPIClient()
        mock.mockIngredients = [
            makeIngredient(id: "ingredient-1", name: "Apple", storeSection: "Produce"),
            makeIngredient(id: "ingredient-2", name: "Milk", storeSection: "Dairy & Eggs"),
            makeIngredient(id: "ingredient-3", name: "Spinach", storeSection: "Produce"),
        ]
        mock.mockRecipes = [
            makeRecipe(
                mealId: "meal-1",
                ingredients: [RecipeIngredient(ingredientId: "ingredient-1", quantity: 1, unit: "cup")]
            ),
            makeRecipe(
                mealId: "meal-2",
                ingredients: [RecipeIngredient(ingredientId: "ingredient-2", quantity: 1, unit: "cup")]
            ),
            makeRecipe(
                mealId: "meal-3",
                ingredients: [RecipeIngredient(ingredientId: "ingredient-3", quantity: 1, unit: "cup")]
            ),
        ]
        mock.mockCritiqueResponse = CritiqueMealPlanResponse(
            plan: critiqueSession.plan,
            explanation: "Applied requested changes.",
            operations: [
                CritiqueOperation(dayIndex: 0, mealType: .breakfast, newMealId: "meal-3"),
                CritiqueOperation(dayIndex: 0, mealType: .lunch, newMealId: nil)
            ],
            errors: []
        )
        mock.mockMealPlanSession = critiqueSession

        let vm = MealPlanViewModel(
            apiClient: mock,
            recipeCache: RecipeCacheService(apiClient: mock),
            cacheService: RecordingMealPlanCacheService(),
            userDefaults: MockUserDefaults()
        )

        vm.session = initialSession
        vm.currentPlan = initialSession.plan

        vm.toggleSwap(for: initialSession.plan[0])
        vm.toggleRemove(for: initialSession.plan[1])

        await vm.submitQueuedActions()

        #expect(vm.queuedActions.isEmpty)
        #expect(vm.currentPlan == critiqueSession.plan)
        #expect(vm.lastExplanation == "Applied requested changes.")
        #expect(vm.changedSlots == ["0-family-\(MealType.breakfast.rawValue)", "0-family-\(MealType.lunch.rawValue)"])
        #expect(vm.critiqueText.isEmpty)
        #expect(vm.isSending == false)
        #expect(vm.error == nil)
        #expect(shoppingItemNames(vm.shoppingList) == ["Spinach", "Milk"])
    }

    @Test("submitQueuedActions with empty queue is no-op")
    @MainActor
    func submitQueuedActionsWithEmptyQueueIsNoOp() async {
        let initialPlan = [
            makePlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "meal-1", mealName: "Breakfast")
        ]
        let vm = MealPlanViewModel(
            apiClient: MockAPIClient(),
            recipeCache: RecipeCacheService(apiClient: MockAPIClient()),
            cacheService: RecordingMealPlanCacheService(),
            userDefaults: MockUserDefaults()
        )

        vm.currentPlan = initialPlan

        await vm.submitQueuedActions()

        #expect(vm.queuedActions.isEmpty)
        #expect(vm.currentPlan == initialPlan)
        #expect(vm.isSending == false)
        #expect(vm.error == nil)
    }

    @Test("submitQueuedActions failure sets error and preserves queued actions")
    @MainActor
    func submitQueuedActionsFailureSetsErrorAndPreservesQueuedActions() async {
        let initialPlan = [
            makePlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "meal-1", mealName: "Breakfast")
        ]
        let session = makeSession(
            id: "critique-session",
            isFinalized: false,
            plan: initialPlan,
            mealsSnapshot: [makeMeal(id: "meal-1", name: "Breakfast", mealType: .breakfast)]
        )

        let mock = MockAPIClient()
        mock.shouldFail = true

        let vm = MealPlanViewModel(
            apiClient: mock,
            recipeCache: RecipeCacheService(apiClient: mock),
            cacheService: RecordingMealPlanCacheService(),
            userDefaults: MockUserDefaults()
        )
        vm.session = session
        vm.currentPlan = initialPlan
        vm.toggleSwap(for: initialPlan[0])

        await vm.submitQueuedActions()

        #expect(vm.error == "Failed to send critique")
        #expect(vm.isSending == false)
        #expect(vm.queuedActions.action(for: MealSlot(entry: initialPlan[0])) == .swap)
    }

    @Test("finalize success refetches session caches it and clears saved session id")
    @MainActor
    func finalizeSuccessRefetchesSessionCachesItAndClearsSavedSessionId() async {
        let ingredients = [
            makeIngredient(id: "ingredient-1", name: "Eggs", storeSection: "Dairy & Eggs"),
            makeIngredient(id: "ingredient-2", name: "Spinach", storeSection: "Produce"),
        ]
        let recipes = [
            makeRecipe(
                mealId: "meal-1",
                ingredients: [RecipeIngredient(ingredientId: "ingredient-1", quantity: 6, unit: "eggs")]
            ),
            makeRecipe(
                mealId: "meal-2",
                ingredients: [RecipeIngredient(ingredientId: "ingredient-2", quantity: 1, unit: "bag")]
            ),
        ]
        let activeSession = makeSession(
            id: "finalize-session",
            isFinalized: false,
            plan: [makePlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "meal-1", mealName: "Breakfast")],
            mealsSnapshot: [makeMeal(id: "meal-1", name: "Breakfast", mealType: .breakfast)]
        )

        let finalizedSession = makeSession(
            id: "finalize-session",
            isFinalized: true,
            plan: [makePlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "meal-2", mealName: "Breakfast")],
            mealsSnapshot: [makeMeal(id: "meal-2", name: "Breakfast", mealType: .breakfast)]
        )

        let mock = MockAPIClient()
        mock.mockIngredients = ingredients
        mock.mockRecipes = recipes
        mock.mockMealPlanSession = finalizedSession

        let cacheService = RecordingMealPlanCacheService()
        let mockDefaults = MockUserDefaults()
        mockDefaults.set("finalize-session", forKey: "mealPlanSessionId")

        let vm = MealPlanViewModel(
            apiClient: mock,
            recipeCache: RecipeCacheService(apiClient: mock),
            cacheService: cacheService,
            userDefaults: mockDefaults
        )
        vm.session = activeSession
        vm.currentPlan = activeSession.plan
        vm.shoppingList = [
            ShoppingListSection(
                id: "Dairy & Eggs",
                name: "Dairy & Eggs",
                sortOrder: 2,
                items: [
                    ShoppingListItem(
                        id: "ingredient-1",
                        name: "Eggs",
                        storeSection: "Dairy & Eggs",
                        totalQuantity: 6,
                        unit: "eggs",
                        mealCount: 1
                    )
                ],
                isPantryStaples: false
            )
        ]

        await vm.finalize()

        #expect(vm.session == finalizedSession)
        #expect(vm.currentPlan == finalizedSession.plan)
        #expect(vm.session?.isFinalized == true)
        #expect(shoppingItemNames(vm.shoppingList) == ["Spinach"])
        #expect(vm.error == nil)
        #expect(cacheService.cacheCallCount == 1)
        #expect(cacheService.cachedSession == finalizedSession)
        #expect(mockDefaults.string(forKey: "mealPlanSessionId") == nil)
    }

    @Test("finalize failure sets error and does not cache")
    @MainActor
    func finalizeFailureSetsErrorAndDoesNotCache() async {
        let activeSession = makeSession(
            id: "finalize-session",
            isFinalized: false,
            plan: [makePlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "meal-1", mealName: "Breakfast")],
            mealsSnapshot: [makeMeal(id: "meal-1", name: "Breakfast", mealType: .breakfast)]
        )

        let mock = MockAPIClient()
        mock.shouldFail = true

        let mockDefaults = MockUserDefaults()
        mockDefaults.set("finalize-session", forKey: "mealPlanSessionId")
        let cacheService = RecordingMealPlanCacheService()

        let vm = MealPlanViewModel(
            apiClient: mock,
            recipeCache: RecipeCacheService(apiClient: mock),
            cacheService: cacheService,
            userDefaults: mockDefaults
        )
        vm.session = activeSession
        vm.currentPlan = activeSession.plan

        await vm.finalize()

        #expect(vm.error == "Failed to finalize meal plan")
        #expect(vm.currentPlan == activeSession.plan)
        #expect(cacheService.cacheCallCount == 0)
        #expect(mockDefaults.string(forKey: "mealPlanSessionId") == "finalize-session")
    }

    @Test("finalize no-ops when session already finalized")
    @MainActor
    func finalizeNoOpsWhenSessionAlreadyFinalized() async {
        let finalizedSession = makeSession(
            id: "finalized-session",
            isFinalized: true,
            plan: [makePlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "meal-1", mealName: "Breakfast")],
            mealsSnapshot: [makeMeal(id: "meal-1", name: "Breakfast", mealType: .breakfast)]
        )

        let mock = MockAPIClient.failing(with: .internalError("unexpected finalize call"))
        let mockDefaults = MockUserDefaults()
        mockDefaults.set("finalized-session", forKey: "mealPlanSessionId")
        let cacheService = RecordingMealPlanCacheService()

        let vm = MealPlanViewModel(
            apiClient: mock,
            recipeCache: RecipeCacheService(apiClient: mock),
            cacheService: cacheService,
            userDefaults: mockDefaults
        )
        vm.session = finalizedSession
        vm.currentPlan = finalizedSession.plan

        await vm.finalize()

        #expect(vm.session == finalizedSession)
        #expect(vm.currentPlan == finalizedSession.plan)
        #expect(vm.error == nil)
        #expect(cacheService.cacheCallCount == 0)
        #expect(mockDefaults.string(forKey: "mealPlanSessionId") == "finalized-session")
    }

    @Test("An incomplete grocery list with no items cannot replace existing reminders")
    func missingRecipesPreventEmptyExport() async {
        let mock = MockAPIClient()
        mock.mockRecipes = []
        let lunch = makePlanEntry(dayIndex: 0, mealType: .lunch, mealId: "lunch", mealName: "Soup")
        let dinner = makePlanEntry(dayIndex: 0, mealType: .dinner, mealId: "dinner", mealName: "Salad")
        let nextLunch = makePlanEntry(dayIndex: 1, mealType: .lunch, mealId: "lunch", mealName: "Soup")
        mock.mockLatestMealPlanSession = makeSession(
            id: "no-recipes", isFinalized: true, plan: [lunch, dinner, nextLunch], mealsSnapshot: []
        )
        let vm = MealPlanViewModel(
            apiClient: mock,
            recipeCache: RecipeCacheService(apiClient: mock),
            remindersService: MockRemindersService(),
            cacheService: RecordingMealPlanCacheService(),
            userDefaults: MockUserDefaults()
        )

        await vm.forceRefresh()
        await vm.exportToReminders()

        #expect(vm.shoppingList.isEmpty)
        #expect(vm.shoppingListWarning?.components(separatedBy: "Soup").count == 2)
        #expect(vm.shoppingListWarning?.contains("Salad") == true)
        #expect(!vm.canExportShoppingList)
        #expect(vm.remindersExportResult == nil)
        #expect(!vm.isExportingToReminders)
        #expect(vm.error == nil)
    }

    @Test("A missing recipe leaves the verified meal plan and available groceries intact", arguments: [false, true])
    func missingRecipeKeepsPlanVerified(finalized: Bool) async {
        let ingredients = [
            makeIngredient(id: "ingredient-1", name: "Rice", storeSection: "Pasta & Grains")
        ]
        // Only meal-1 has a recipe; meal-2 does not
        let recipes = [
            makeRecipe(
                mealId: "meal-1",
                ingredients: [RecipeIngredient(ingredientId: "ingredient-1", quantity: 1, unit: "cup")]
            )
        ]

        let plan = [
            makePlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "meal-1", mealName: "Rice Bowl"),
            makePlanEntry(dayIndex: 0, mealType: .lunch, mealId: "meal-2", mealName: "Mystery Lunch"),
        ]

        let session = makeSession(
            id: "missing-recipe-session",
            isFinalized: finalized,
            plan: plan,
            mealsSnapshot: [
                makeMeal(id: "meal-1", name: "Rice Bowl", mealType: .breakfast),
                makeMeal(id: "meal-2", name: "Mystery Lunch", mealType: .lunch),
            ]
        )

        let mock = MockAPIClient()
        mock.mockIngredients = ingredients
        mock.mockRecipes = recipes
        mock.mockMealPlanSession = session

        let mockDefaults = MockUserDefaults()
        mockDefaults.set("missing-recipe-session", forKey: "mealPlanSessionId")

        let vm = MealPlanViewModel(
            apiClient: mock,
            recipeCache: RecipeCacheService(apiClient: mock),
            cacheService: RecordingMealPlanCacheService(),
            userDefaults: mockDefaults
        )

        await vm.loadExistingSession()
        await vm.prepareShoppingList()

        #expect(vm.error == nil)
        #expect(!vm.isShowingCachedData)
        #expect(vm.session == session)
        #expect(vm.refreshError == nil)
        #expect(vm.canExportShoppingList)
        #expect(vm.shoppingListWarning == "No recipe for “Mystery Lunch”. Add its ingredients separately.")
        #expect(shoppingItemNames(vm.shoppingList) == ["Rice"])

        mock.mockLatestMealPlanSession = makeSession(
            id: "replacement", isFinalized: true, plan: [plan[0]], mealsSnapshot: session.mealsSnapshot
        )
        await vm.forceRefresh()
        await vm.prepareShoppingList()
        #expect(vm.session?.id == "replacement")
        #expect(vm.shoppingListWarning == nil)
        #expect(vm.error == nil)
    }
}

private final class RecordingMealPlanCacheService: MealPlanCacheServiceProtocol, @unchecked Sendable {
    private(set) var cachedSession: MealPlanSession?
    private(set) var cachedSnapshot: MealPlanCacheSnapshot?
    private(set) var screenSession: MealPlanSession?
    private(set) var cacheCallCount = 0
    private(set) var invalidateCallCount = 0
    private(set) var screenCacheReadCount = 0
    private(set) var screenCacheCallCount = 0
    private(set) var screenInvalidateCallCount = 0

    init(
        cachedSession: MealPlanSession? = nil,
        screenSession: MealPlanSession? = nil,
        cachedSnapshot: MealPlanCacheSnapshot? = nil
    ) {
        self.cachedSession = cachedSession
        self.screenSession = screenSession
        self.cachedSnapshot = cachedSnapshot
    }

    func getCachedSession() -> MealPlanSession? {
        cachedSnapshot?.session ?? cachedSession
    }

    func getCachedSnapshot() -> MealPlanCacheSnapshot? {
        if let cachedSnapshot { return cachedSnapshot }
        return cachedSession.map {
            MealPlanCacheSnapshot(
                session: $0,
                verifiedAt: $0.updatedAt,
                weekStartDate: nil,
                generationToken: nil
            )
        }
    }

    func cache(_ session: MealPlanSession) {
        cacheCallCount += 1
        cachedSession = session
        cachedSnapshot = nil
    }

    func cache(_ session: MealPlanSession, verifiedAt: Date, weekStartDate: String?) {
        cacheCallCount += 1
        cachedSession = session
        cachedSnapshot = MealPlanCacheSnapshot(
            session: session,
            verifiedAt: verifiedAt,
            weekStartDate: weekStartDate,
            generationToken: nil
        )
    }

    func getCachedScreenSession() -> MealPlanSession? {
        screenCacheReadCount += 1
        return screenSession
    }

    func cacheForScreen(_ session: MealPlanSession) {
        screenCacheCallCount += 1
        screenSession = session
    }

    func invalidateScreenCache() {
        screenInvalidateCallCount += 1
        screenSession = nil
    }

    func invalidate() {
        invalidateCallCount += 1
        cachedSession = nil
        cachedSnapshot = nil
    }

    func isCached(sessionId: String) -> Bool {
        cachedSession?.id == sessionId
    }
}
