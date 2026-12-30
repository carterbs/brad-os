import Foundation
import Testing
@testable import BradOSCore

@Suite("Meal plan first frame and warm navigation")
@MainActor
struct MealPlanDisplayTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let api = MockAPIClient.empty
    private let cache = ScreenCache()

    private func makeModel() -> MealPlanViewModel {
        let fixedDate = now
        return MealPlanViewModel(
            apiClient: api,
            recipeCache: RecipeCacheService(apiClient: api),
            cacheService: cache,
            userDefaults: MockUserDefaults(),
            now: { fixedDate }
        )
    }

    private func session(_ id: String, age: TimeInterval = 0, finalized: Bool = true) -> MealPlanSession {
        MealPlanSession(
            id: id, plan: [], mealsSnapshot: [], history: [], isFinalized: finalized,
            createdAt: now, updatedAt: now.addingTimeInterval(-age),
            weekStart: MealPlanWeekDate.currentWeekStart(for: now, calendar: .current)
        )
    }

    @Test("No plan is shown only after a confirmed empty lookup, retained across quick returns")
    func empty() async {
        let model = makeModel()
        #expect(model.displayState == .loading)
        model.prepareForDisplay(vacationSnapshot: nil)
        #expect(model.displayState == .loading)
        await model.loadForDisplay()
        #expect(model.displayState == .empty)
        #expect(cache.reads == 1)
        await model.loadForDisplay()
        #expect(api.capturedLatestMealPlanWeekStarts.count == 1)
        model.resetForScopeChange()
        #expect(model.displayState == .loading)
    }

    @Test("Only writes to this cache invalidate the retained meal plan")
    func scopedChanges() async {
        let model = makeModel()
        model.prepareForDisplay(vacationSnapshot: nil)
        let center = NotificationCenter.default
        center.post(name: MealPlanCacheService.cacheDidChangeNotification, object: ScreenCache())
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(!model.checkSharedPlan)
        center.post(name: MealPlanCacheService.cacheDidChangeNotification, object: cache)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(model.checkSharedPlan)
    }

    @Test("No network and server failures both offer retry instead of a generation prompt")
    func failureAndRetry() async {
        let model = makeModel()
        api.shouldFail = true
        await model.loadForDisplay()
        #expect(model.displayState == .unavailable)
        #expect(!model.isOfflineWithoutSavedData)
        api.mockError = .network(URLError(.notConnectedToInternet))
        await model.forceRefresh()
        #expect(model.displayState == .unavailable)
        #expect(model.isOfflineWithoutSavedData)
        api.shouldFail = false
        api.mockLatestMealPlanSession = session("verified")
        await model.forceRefresh()
        #expect(model.displayState == .content)
        #expect(model.session?.id == "verified")
        model.startNewPlan()
        await model.loadForDisplay()
        #expect(model.displayState == .empty)
        #expect(model.session == nil)
    }

    @Test("A scoped current-week plan is available synchronously before any request")
    func cachedFirstFrame() async {
        let model = makeModel()
        cache.saved = session("saved")
        model.prepareForDisplay(vacationSnapshot: nil)
        #expect(model.displayState == .content)
        #expect(model.session?.id == "saved")
        #expect(model.isShowingCachedData)
        await model.loadForDisplay()
        model.prepareForDisplay(vacationSnapshot: nil)
        await model.loadForDisplay()
        #expect(api.capturedLatestMealPlanWeekStarts.isEmpty)
        #expect(cache.reads == 1)
    }

    @Test("An old saved plan stays on screen while verification runs")
    func stalePlan() async {
        let model = makeModel()
        cache.saved = session("saved", age: 600)
        api.mockLatestMealPlanSession = session("verified")
        api.delay = 0.1
        model.prepareForDisplay(vacationSnapshot: nil)
        let refresh = Task { await model.loadForDisplay() }
        for _ in 0..<100 where !model.isRefreshing { await Task.yield() }
        #expect(model.isRefreshing)
        #expect(model.displayState == .content)
        #expect(model.session?.id == "saved")
        await refresh.value
        #expect(model.session?.id == "verified")
        await model.loadForDisplay()
        #expect(api.capturedLatestMealPlanWeekStarts.count == 1)
    }

    @Test("Manual and automatic refresh verify the finalized plan when the latest session is a draft",
          arguments: [false, true])
    func refreshWithNewerDraft(automatic: Bool) async {
        let model = makeModel()
        let original = session("active", age: 600)
        let revised = session("active")
        cache.saved = original
        cache.finalized = original
        api.mockLatestMealPlanSession = session("draft", finalized: false)
        api.mockMealPlanSessionsById[original.id] = revised
        model.prepareForDisplay(vacationSnapshot: nil)

        if automatic {
            await model.loadForDisplay()
        } else {
            await model.forceRefresh()
        }

        #expect(model.session == revised)
        #expect(model.savedSessionId == nil)
        #expect(model.error == nil)
        #expect(!model.isShowingCachedData)
        #expect(cache.saved == revised)
        #expect(cache.finalized == revised)
    }

    @Test("A failed verification never replaces a finalized plan with an unrelated or unfinalized session")
    func invalidFinalizedRefresh() async {
        let model = makeModel()
        let active = session("active")
        cache.saved = active
        cache.finalized = active
        model.prepareForDisplay(vacationSnapshot: nil)
        api.mockLatestMealPlanSession = session("draft", finalized: false)
        for invalid in [session("active", finalized: false), session("different"), nil] {
            api.mockMealPlanSessionsById[active.id] = invalid
            await model.forceRefresh()
            #expect(model.session == active)
            #expect(model.savedSessionId == nil)
            #expect(model.isShowingCachedData)
            #expect(model.error != nil)
            #expect(!model.isRefreshing)
            #expect(cache.saved == active)
            #expect(cache.finalized == active)
        }
    }

    @Test("A missing week lookup checks the active plan by ID instead of a different week's draft")
    func noDatedMatch() async {
        let model = makeModel()
        let active = session("active")
        cache.saved = active
        api.mockLatestMealPlanSession = session("draft", finalized: false).withWeekMetadata(weekStart: "2026-12-14")
        api.mockMealPlanSessionsById[active.id] = active
        model.prepareForDisplay(vacationSnapshot: nil)
        await model.forceRefresh()
        #expect(model.session == active)
        #expect(!model.isShowingCachedData)
        #expect(model.error == nil)
    }

    @Test("A new planning week can replace last week's finalized plan")
    func weekRollover() async {
        let model = makeModel()
        cache.saved = session("old").withWeekMetadata(weekStart: "2026-12-14")
        let draft = session("current", finalized: false)
        api.mockLatestMealPlanSession = draft
        model.prepareForDisplay(vacationSnapshot: nil)
        await model.forceRefresh()
        #expect(model.session == draft)
        #expect(model.savedSessionId == draft.id)
    }

    @Test("Cold restore repairs a screen cache that a draft displaced while Today kept the finalized plan")
    func recoverFinalizedCache() {
        let model = makeModel()
        let active = session("active", age: 60)
        cache.saved = session("draft", finalized: false)
        cache.finalized = active
        model.savedSessionId = "draft"
        model.prepareForDisplay(vacationSnapshot: nil)
        #expect(model.session == active)
        #expect(model.savedSessionId == nil)
        #expect(cache.saved == active)
    }

    @Test("A finalized plan saved by Today supersedes a retained empty result or older session")
    func sharedPlan() async {
        let model = makeModel()
        await model.loadForDisplay()
        #expect(model.displayState == .empty)
        cache.finalized = session("today", age: 30)
        model.sharedPlanDidChange()
        model.prepareForDisplay(vacationSnapshot: nil)
        #expect(model.session?.id == "today")
        cache.finalized = session("widget")
        model.sharedPlanDidChange()
        model.prepareForDisplay(vacationSnapshot: nil)
        #expect(model.session?.id == "widget")
        await model.loadForDisplay()
        #expect(api.capturedLatestMealPlanWeekStarts.count == 1)
    }

    @Test("A fast tab return starts another load without waiting for the old request")
    func rapidReturn() async {
        let model = makeModel()
        api.delay = 0.1
        let old = Task { await model.loadForDisplay() }
        for _ in 0..<100 where !model.isLoading { await Task.yield() }
        #expect(model.isLoading)
        model.cancelDisplayLoad()
        #expect(!model.isLoading)
        api.mockLatestMealPlanSession = session("returned")
        await model.loadForDisplay()
        await old.value
        #expect(model.session?.id == "returned")
        #expect(api.capturedLatestMealPlanWeekStarts.count == 2)
    }

    @Test("An active draft and queued edits survive a tab return")
    func draft() async {
        let model = makeModel()
        model.publishVerifiedSession(session("draft", finalized: false), verifiedAt: now.addingTimeInterval(-600))
        model.critiqueText = "More vegetables"
        api.mockLatestMealPlanSession = session("newer")
        cache.finalized = session("widget")
        model.sharedPlanDidChange()
        model.prepareForDisplay(vacationSnapshot: nil)
        await model.loadForDisplay()
        #expect(model.session?.id == "draft")
        #expect(model.critiqueText == "More vegetables")
        #expect(!model.isShowingCachedData)
        #expect(api.capturedLatestMealPlanWeekStarts.isEmpty)
    }

    @Test("Cancelling a hidden tab does not clear a saved draft ID or publish a late result")
    func cancellation() async {
        let model = makeModel()
        model.savedSessionId = "draft"
        api.delay = 0.1
        api.mockLatestMealPlanSession = session("other")
        let load = Task { await model.loadForDisplay() }
        for _ in 0..<100 where !model.isLoading { await Task.yield() }
        #expect(model.isLoading)
        load.cancel()
        await load.value
        #expect(model.savedSessionId == "draft")
        #expect(model.session == nil)
        #expect(model.displayState == .loading)
        #expect(!model.isLoading)
    }
}

private final class ScreenCache: MealPlanCacheServiceProtocol, @unchecked Sendable {
    var saved: MealPlanSession?
    var finalized: MealPlanSession?
    var reads = 0
    func getCachedSession() -> MealPlanSession? { finalized }
    func getCachedScreenSession() -> MealPlanSession? {
        reads += 1
        return saved
    }
    func cache(_ session: MealPlanSession) { finalized = session }
    func cacheForScreen(_ session: MealPlanSession) { saved = session }
    func invalidate() {}
    func isCached(sessionId: String) -> Bool { false }
}
