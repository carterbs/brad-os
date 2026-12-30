import Foundation
import os

private let timingLog = Logger(subsystem: "com.bradcarter.brad-os", category: "timing")
private let shoppingLog = Logger(subsystem: "com.bradcarter.brad-os", category: "shopping")

/// ViewModel for the Meal Plan feature
/// Manages plan generation, critique loop, and finalization
@MainActor
public class MealPlanViewModel: ObservableObject {
    // MARK: - Published State

    @Published public var session: MealPlanSession?
    @Published public var currentPlan: [MealPlanEntry] = []
    @Published public var isLoading = false
    @Published public var isRefreshing = false
    @Published public var isSending = false
    @Published public private(set) var isFinalizing = false
    @Published public var error: String?
    @Published public var critiqueText = ""
    @Published public var lastExplanation: String?
    @Published public var changedSlots: Set<String> = []
    @Published public var shoppingList: [ShoppingListSection] = []
    @Published public var isExportingToReminders = false
    @Published public var remindersExportResult: RemindersExportResult?
    @Published public var remindersError: String?
    @Published public var queuedActions = QueuedCritiqueActions()
    @Published public var isCritiqueExpanded = false
    @Published public internal(set) var cachedSnapshot: MealPlanCacheSnapshot?
    @Published public internal(set) var isShowingCachedData = false
    @Published public internal(set) var hasNoSavedData = false
    @Published public internal(set) var isOfflineWithoutSavedData = false
    @Published public internal(set) var isOffline = false
    @Published public internal(set) var vacationSnapshot: VacationSnapshot?
    @Published public internal(set) var planningPausedWeekStart: String?

    // MARK: - Constants

    static let sessionIdKey = "mealPlanSessionId"

    // MARK: - Dependencies

    public let featureFlags: MealPlanFeatureFlags

    public var visiblePlan: [MealPlanEntry] { featureFlags.visibleEntries(in: currentPlan) }

    let apiClient: APIClientProtocol
    public let recipeCache: RecipeCacheService
    let remindersService: RemindersServiceProtocol
    let cacheService: MealPlanCacheServiceProtocol
    let userDefaults: UserDefaultsProtocol
    let calendar: Calendar
    let nowProvider: @Sendable () -> Date
    private var shoppingListTask: Task<Void, Never>?
    var loadGeneration = 0

    // MARK: - Initialization

    public init(
        apiClient: APIClientProtocol,
        recipeCache: RecipeCacheService? = nil,
        remindersService: RemindersServiceProtocol = RemindersService(),
        cacheService: MealPlanCacheServiceProtocol? = nil,
        userDefaults: UserDefaultsProtocol = UserDefaults.standard,
        featureFlags: MealPlanFeatureFlags = .current,
        calendar: Calendar = .current,
        now: @escaping @Sendable () -> Date = { Date() },
        vacationSnapshot: VacationSnapshot? = nil
    ) {
        self.featureFlags = featureFlags
        self.apiClient = apiClient
        self.recipeCache = recipeCache ?? RecipeCacheService.shared
        self.remindersService = remindersService
        self.cacheService = cacheService ?? MealPlanCacheService.shared
        self.userDefaults = userDefaults
        self.calendar = calendar
        self.nowProvider = now
        self.vacationSnapshot = vacationSnapshot
    }

    // MARK: - Session Persistence

    var savedSessionId: String? {
        get { userDefaults.string(forKey: scopedSessionIdKey) }
        set {
            if let newValue {
                userDefaults.set(newValue, forKey: scopedSessionIdKey)
            } else {
                userDefaults.removeObject(forKey: scopedSessionIdKey)
            }
        }
    }

    var scopedSessionIdKey: String {
        guard let token = cacheService.currentScopeToken() else { return Self.sessionIdKey }
        return "\(Self.sessionIdKey).\(token)"
    }

    public var snapshotIsForCurrentWeek: Bool {
        guard let verified = verifiedSessionWeekStart, let current = planningWeekStart else { return false }
        return verified == current
    }

    // MARK: - Generate Plan

    public func generatePlan() async {
        guard !isOfflineWithoutSavedData else { return }
        guard let weekStart = planningWeekStart else {
            error = "Failed to generate meal plan"
            return
        }
        if pauseGenerationIfNeeded(weekStart: weekStart) { return }
        let generation = nextLoadGeneration()
        isLoading = true
        defer { if generation == loadGeneration { isLoading = false } }
        error = nil
        planningPausedWeekStart = nil
        hasNoSavedData = false
        isOfflineWithoutSavedData = false
        let scopeToken = cacheService.currentScopeToken()

        do {
            let response = try await apiClient.generateMealPlan(
                weekStart: weekStart,
                policyRevision: policyRevisionForMutation
            )
            guard generation == loadGeneration, cacheService.isCurrentScope(token: scopeToken) else { return }
            if let responseWeek = response.weekStart, responseWeek != weekStart {
                throw APIError.validation("Meal plan was generated for a different week.")
            }
            let fullSession = try await apiClient.getMealPlanSession(id: response.sessionId)
            guard generation == loadGeneration, cacheService.isCurrentScope(token: scopeToken) else { return }
            let returnedWeek = fullSession.weekStart ?? response.weekStart
            if let returnedWeek, returnedWeek != weekStart {
                self.error = "This plan was created for a different week. Try again."
                return
            }
            let merged = fullSession.withWeekMetadata(
                weekStart: returnedWeek ?? weekStart,
                policyRevision: fullSession.policyRevision ?? response.policyRevision,
                awayDayIndices: fullSession.awayDayIndices ?? response.awayDayIndices
            )
            guard publishVerifiedSession(merged) else { return }
            await updateShoppingList()
        } catch let apiError as APIError {
            guard generation == loadGeneration, cacheService.isCurrentScope(token: scopeToken) else { return }
            recordGenerateFailure(apiError, weekStart: weekStart)
        } catch {
            guard generation == loadGeneration, cacheService.isCurrentScope(token: scopeToken) else { return }
            self.error = "Failed to generate meal plan"
            #if DEBUG
            print("[MealPlanViewModel] Generate error: \(error)")
            #endif
        }
    }

    private func pauseGenerationIfNeeded(weekStart: String) -> Bool {
        guard isMealPlanningPausedForCurrentWeek else { return false }
        planningPausedWeekStart = weekStart
        error = nil
        hasNoSavedData = false
        isOfflineWithoutSavedData = false
        return true
    }

    private func recordGenerateFailure(_ apiError: APIError, weekStart: String) {
        if apiError.code == .mealPlanningPaused {
            planningPausedWeekStart = weekStart
            error = nil
        } else if apiError.code == .vacationPolicyConflict || apiError.code == .conflict {
            error = apiError.message
        } else {
            error = "Failed to generate meal plan"
        }
    }

    // MARK: - Send Critique

    public func sendCritique() async {
        let text = critiqueText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isShowingCachedData, session?.isFinalized != true,
              !text.isEmpty, let sessionId = session?.id else { return }

        let scopeToken = cacheService.currentScopeToken()
        let generation = nextLoadGeneration()
        isSending = true
        defer { if generation == loadGeneration { isSending = false } }
        error = nil

        let totalStart = CFAbsoluteTimeGetCurrent()
        do {
            let response = try await apiClient.critiqueMealPlan(
                sessionId: sessionId,
                critique: text,
                policyRevision: policyRevisionForMutation
            )
            guard generation == loadGeneration, cacheService.isCurrentScope(token: scopeToken) else { return }
            guard try await applyCritiqueResponse(response, sessionId: sessionId, scopeToken: scopeToken, generation: generation) else { return }
            let totalMs = Int((CFAbsoluteTimeGetCurrent() - totalStart) * 1000)
            timingLog.notice("[TIMING] sendCritique total: \(totalMs)ms")
            scheduleChangedSlotClear(generation: generation)
        } catch {
            recordCritiqueFailure(error, startedAt: totalStart)
        }
    }

    private func applyCritiqueResponse(
        _ response: CritiqueMealPlanResponse,
        sessionId: String,
        scopeToken: String?,
        generation: Int
    ) async throws -> Bool {
        var changed = Set<String>()
        for operation in response.operations {
            changed.insert("\(operation.dayIndex)-\(operation.mealTrack.rawValue)-\(operation.mealType.rawValue)")
        }
        changedSlots = changed
        currentPlan = response.plan
        lastExplanation = response.explanation
        critiqueText = ""
        queuedActions.clear()
        await updateShoppingList()
        let fullSession = try await apiClient.getMealPlanSession(id: sessionId)
        guard generation == loadGeneration, cacheService.isCurrentScope(token: scopeToken) else { return false }
        let merged = fullSession.withWeekMetadata(
            weekStart: fullSession.weekStart ?? response.weekStart ?? session?.weekStart,
            policyRevision: fullSession.policyRevision ?? response.policyRevision,
            awayDayIndices: fullSession.awayDayIndices ?? response.awayDayIndices
        )
        return publishVerifiedSession(merged)
    }

    private func scheduleChangedSlotClear(generation: Int) {
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if generation == loadGeneration { changedSlots = [] }
        }
    }

    private func recordCritiqueFailure(_ error: Error, startedAt: CFAbsoluteTime) {
        let totalMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
        timingLog.notice("[TIMING] sendCritique FAILED after \(totalMs)ms: \(error)")
        if let apiError = error as? APIError,
           apiError.code == .vacationPolicyConflict || apiError.code == .conflict {
            self.error = apiError.message
        } else {
            self.error = "Failed to send critique"
        }
    }

    // MARK: - Finalize

    public func finalize() async {
        guard !isShowingCachedData, !isFinalizing,
              let sessionId = session?.id, session?.isFinalized != true else { return }

        let scopeToken = cacheService.currentScopeToken()
        let generation = nextLoadGeneration()
        isFinalizing = true
        defer { if generation == loadGeneration { isFinalizing = false } }
        error = nil

        do {
            let result = try await apiClient.finalizeMealPlan(
                sessionId: sessionId,
                policyRevision: policyRevisionForMutation
            )
            guard generation == loadGeneration, cacheService.isCurrentScope(token: scopeToken) else { return }

            let fullSession = try await apiClient.getMealPlanSession(id: sessionId)
            guard generation == loadGeneration, cacheService.isCurrentScope(token: scopeToken) else { return }
            guard fullSession.isFinalized else {
                self.error = "Couldn’t confirm the meal plan was finalized"
                return
            }
            let merged = fullSession.withWeekMetadata(
                weekStart: fullSession.weekStart ?? result.weekStart ?? session?.weekStart,
                policyRevision: fullSession.policyRevision ?? result.policyRevision,
                awayDayIndices: fullSession.awayDayIndices ?? result.awayDayIndices
            )
            guard publishVerifiedSession(merged) else { return }
            await updateShoppingList()
            savedSessionId = nil
        } catch {
            if let apiError = error as? APIError,
               apiError.code == .vacationPolicyConflict || apiError.code == .conflict {
                self.error = apiError.message
            } else {
                self.error = "Failed to finalize meal plan"
            }
            #if DEBUG
            print("[MealPlanViewModel] Finalize error: \(error)")
            #endif
        }
    }

    // MARK: - Queued Actions

    private static let dayNames = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]

    /// Get entries filtered and sorted for a specific meal type
    public func entriesForMealType(_ mealType: MealType) -> [MealPlanEntry] {
        visiblePlan
            .filter { $0.mealType == mealType }
            .sorted {
                if $0.dayIndex != $1.dayIndex {
                    return $0.dayIndex < $1.dayIndex
                }
                return $0.slotSortOrder < $1.slotSortOrder
            }
    }

    /// Look up the effort level for an entry from the session's meals snapshot
    public func effortForEntry(_ entry: MealPlanEntry) -> Int? {
        guard let mealId = entry.mealId else { return nil }
        return session?.mealsSnapshot.first { $0.id == mealId }?.effort
    }

    /// Check if an entry's meal requires prep the night before
    public func isPrepAheadForEntry(_ entry: MealPlanEntry) -> Bool {
        guard let mealId = entry.mealId else { return false }
        return session?.mealsSnapshot.first { $0.id == mealId }?.prepAhead ?? false
    }

    /// Set of meal IDs that require prep ahead, for passing to child views
    public var prepAheadMealIds: Set<String> {
        guard let snapshot = session?.mealsSnapshot else { return [] }
        return Set(snapshot.filter { $0.prepAhead }.map { $0.id })
    }

    /// Whether a slot supports interaction (false for entries with no mealId, e.g. "Eating out")
    public func isSlotInteractive(_ entry: MealPlanEntry) -> Bool {
        entry.mealId != nil && featureFlags.includes(track: entry.mealTrack, type: entry.mealType)
    }

    /// Toggle swap for an entry's slot
    public func toggleSwap(for entry: MealPlanEntry) {
        guard !isShowingCachedData, isSlotInteractive(entry) else { return }
        queuedActions.toggleSwap(slot: MealSlot(entry: entry))
    }

    /// Toggle remove for an entry's slot
    public func toggleRemove(for entry: MealPlanEntry) {
        guard !isShowingCachedData, isSlotInteractive(entry) else { return }
        queuedActions.toggleRemove(slot: MealSlot(entry: entry))
    }

    /// Get the queued action for an entry, if any
    public func actionForEntry(_ entry: MealPlanEntry) -> MealPlanAction? {
        queuedActions.action(for: MealSlot(entry: entry))
    }

    /// Submit all queued actions as a natural language critique
    public func submitQueuedActions() async {
        guard !queuedActions.isEmpty else { return }
        critiqueText = queuedActions.generateCritiqueText(plan: currentPlan)
        await sendCritique()
    }

    // MARK: - Start New Plan

    public func startNewPlan() {
        guard !isShowingCachedData else { return }
        _ = nextLoadGeneration()
        shoppingListTask?.cancel()
        shoppingListTask = nil
        session = nil
        currentPlan = []
        lastExplanation = nil
        critiqueText = ""
        changedSlots = []
        shoppingList = []
        isLoading = false
        isRefreshing = false
        isSending = false
        isFinalizing = false
        isExportingToReminders = false
        remindersExportResult = nil
        remindersError = nil
        queuedActions = QueuedCritiqueActions()
        isCritiqueExpanded = false
        error = nil
        planningPausedWeekStart = nil
        isOffline = false
        cachedSnapshot = nil
        isShowingCachedData = false
        hasNoSavedData = false
        cacheService.invalidate()
        cacheService.invalidateScreenCache()
        savedSessionId = nil
    }

    // MARK: - Force Refresh

    public func forceRefresh() async {
        guard !isRefreshing else { return }
        let refreshStart = CFAbsoluteTimeGetCurrent()
        let generation = nextLoadGeneration()
        isRefreshing = true
        let scopeToken = cacheService.currentScopeToken()
        error = nil
        defer {
            if generation == loadGeneration { isRefreshing = false }
            let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - refreshStart) * 1000)
            timingLog.notice("[TIMING] mealPlan refresh elapsed=\(elapsedMs)ms")
        }

        do {
            let dated = try await apiClient.getLatestMealPlanSession(weekStart: planningWeekStart)
            guard generation == loadGeneration, cacheService.isCurrentScope(token: scopeToken) else { return }
            var reloaded = dated
            if reloaded == nil {
                reloaded = try await apiClient.getLatestMealPlanSession()
            }
            guard let latestSession = reloaded else {
                error = "No meal plan found"
                isOffline = false
                if session == nil {
                    hasNoSavedData = true
                    isOfflineWithoutSavedData = false
                }
                return
            }
            guard generation == loadGeneration, cacheService.isCurrentScope(token: scopeToken) else { return }
            guard publishVerifiedSession(latestSession) else { return }
            scheduleShoppingListUpdate()
        } catch {
            guard generation == loadGeneration, cacheService.isCurrentScope(token: scopeToken) else { return }
            self.error = "Failed to refresh meal plan"
            isOffline = (error as? APIError)?.isNetworkError == true
            if session == nil {
                hasNoSavedData = true
                isOfflineWithoutSavedData = isOffline
            }
            #if DEBUG
            print("[MealPlanViewModel] Refresh error: \(error)")
            #endif
        }
    }

    /// Clears in-memory data when the active installation or API environment changes.
    public func resetForScopeChange() {
        _ = nextLoadGeneration()
        shoppingListTask?.cancel()
        shoppingListTask = nil
        recipeCache.resetForScopeChange()
        session = nil
        currentPlan = []
        cachedSnapshot = nil
        isShowingCachedData = false
        hasNoSavedData = false
        isOfflineWithoutSavedData = false
        isOffline = false
        shoppingList = []
        queuedActions.clear()
        savedSessionId = nil
        userDefaults.removeObject(forKey: Self.sessionIdKey)
        error = nil
        vacationSnapshot = nil
        planningPausedWeekStart = nil
        critiqueText = ""
        lastExplanation = nil
        changedSlots = []
        isLoading = false
        isRefreshing = false
        isSending = false
        isFinalizing = false
    }

    // MARK: - Shopping List

    func scheduleShoppingListUpdate() {
        shoppingListTask?.cancel()
        shoppingListTask = Task { [weak self] in
            guard let self else { return }
            await self.updateShoppingList()
        }
    }

    public func prepareShoppingList() async {
        if shoppingListTask == nil {
            scheduleShoppingListUpdate()
        }
        await shoppingListTask?.value
    }

    private func updateShoppingList() async {
        let plan = eligiblePlan
        let totalEntries = plan.count
        let nilSlots = plan.filter { $0.mealId == nil }
        let mealIds = plan.compactMap { $0.mealId }

        shoppingLog.info("[updateShoppingList] plan has \(totalEntries) entries, \(mealIds.count) with mealId, \(nilSlots.count) nil slots")
        if !nilSlots.isEmpty {
            let nilDesc = nilSlots.map { "\($0.slotKey)(\($0.mealName ?? "nil"))" }.joined(separator: ", ")
            shoppingLog.info("[updateShoppingList] nil slots: \(nilDesc, privacy: .public)")
        }

        await recipeCache.loadIfNeeded()
        guard !Task.isCancelled else { return }

        // Check which meals have recipes and which don't
        var missingRecipeMeals: [String] = []
        for entry in plan {
            guard let mealId = entry.mealId else { continue }
            let hasRecipe = recipeCache.recipe(forMealId: mealId) != nil
            let symbol = hasRecipe ? "+" : "MISSING"
            shoppingLog.info("[meal→recipe] \(symbol, privacy: .public) \(entry.slotKey, privacy: .public): \(entry.mealName ?? "?", privacy: .public) (id=\(mealId, privacy: .public))")
            if !hasRecipe {
                missingRecipeMeals.append(entry.mealName ?? mealId)
            }
        }

        if !missingRecipeMeals.isEmpty {
            let names = missingRecipeMeals.joined(separator: ", ")
            self.error = "Shopping list incomplete — \(missingRecipeMeals.count) meals missing recipes: \(names)"
            shoppingLog.error("[updateShoppingList] \(missingRecipeMeals.count) meals have no recipe: \(names, privacy: .public)")
        }

        shoppingList = ShoppingListBuilder.build(fromMealIds: mealIds, using: recipeCache)

        shoppingLog.info("[updateShoppingList] final shoppingList: \(self.shoppingList.count) sections, \(self.shoppingList.reduce(0) { $0 + $1.items.count }) items")
        if shoppingList.isEmpty && !mealIds.isEmpty {
            shoppingLog.error("[updateShoppingList] EMPTY shopping list despite \(mealIds.count) meal IDs — something is wrong upstream")
        }

        // Full item dump for debugging
        for section in shoppingList {
            let items = section.items.map { $0.displayText }.joined(separator: " | ")
            shoppingLog.info("[shoppingList] \(section.name, privacy: .public) (\(section.items.count)): \(items, privacy: .public)")
        }
    }

    public func exportToReminders() async {
        isExportingToReminders = true
        remindersError = nil
        remindersExportResult = nil
        await prepareShoppingList()

        let itemCount = shoppingList.reduce(0) { $0 + $1.items.count }
        shoppingLog.info("[exportToReminders] starting — \(self.shoppingList.count) sections, \(itemCount) items")
        if shoppingList.isEmpty {
            shoppingLog.warning("[exportToReminders] shopping list is EMPTY, export will save 0 items")
        }

        do {
            let result = try await remindersService.exportToReminders(shoppingList)
            shoppingLog.info("[exportToReminders] success — saved \(result.itemCount) items to '\(result.listName, privacy: .public)'")
            remindersExportResult = result

            // Auto-clear success after 3 seconds
            Task {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                remindersExportResult = nil
            }
        } catch let error as RemindersError {
            shoppingLog.error("[exportToReminders] RemindersError: \(String(describing: error), privacy: .public)")
            switch error {
            case .accessDenied:
                remindersError = "Reminders access denied. Check Settings > BradOS > Reminders."
            case .listNotFound(let detail):
                remindersError = "Reminders list \"\(detail)\" not found."
            case .exportFailed(let message):
                remindersError = "Export failed: \(message)"
            }
        } catch {
            shoppingLog.error("[exportToReminders] unexpected error: \(error)")
            remindersError = "Export failed: \(error.localizedDescription)"
        }

        isExportingToReminders = false
    }
}

// MARK: - Preview Support

public extension MealPlanViewModel {
    static var preview: MealPlanViewModel {
        let mockClient = MockAPIClient()
        let viewModel = MealPlanViewModel(
            apiClient: mockClient,
            recipeCache: RecipeCacheService(apiClient: mockClient),
            remindersService: MockRemindersService()
        )
        viewModel.session = MealPlanSession.mockSession
        viewModel.currentPlan = MealPlanSession.mockSession.plan
        return viewModel
    }

    static var empty: MealPlanViewModel {
        let emptyClient = MockAPIClient.empty
        return MealPlanViewModel(apiClient: emptyClient, recipeCache: RecipeCacheService(apiClient: emptyClient))
    }
}
