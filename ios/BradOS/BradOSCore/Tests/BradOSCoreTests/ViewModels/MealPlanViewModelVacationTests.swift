import Foundation
import Testing
@testable import BradOSCore

@Suite("MealPlanViewModel dated meals and vacation")
@MainActor
struct MealPlanViewModelVacationTests {
    private func date(_ iso: String) throws -> Date {
        try #require(ISO8601DateFormatter().date(from: iso))
    }

    private func vacation(
        revision: Int = 3,
        planningDate: String = "2027-01-20",
        windows: [VacationWindow]
    ) -> VacationSnapshot {
        VacationSnapshot(
            revision: revision,
            planningDate: planningDate,
            planningTimeZone: "America/New_York",
            verifiedAt: Date(timeIntervalSince1970: 1_800_000_000),
            windows: windows
        )
    }

    private func session(
        id: String = "session-1",
        weekStart: String? = "2027-01-18",
        awayDayIndices: [Int]? = nil,
        finalized: Bool = true,
        plan: [MealPlanEntry]? = nil,
        policyRevision: Int? = 3,
        updatedAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> MealPlanSession {
        MealPlanSession(
            id: id,
            plan: plan ?? [
                MealPlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "mon", mealName: "Monday"),
                MealPlanEntry(dayIndex: 1, mealType: .lunch, mealId: "tue", mealName: "Tuesday"),
                MealPlanEntry(dayIndex: 4, mealType: .dinner, mealId: "fri", mealName: "Friday")
            ],
            mealsSnapshot: [],
            history: [],
            isFinalized: finalized,
            createdAt: updatedAt,
            updatedAt: updatedAt,
            weekStart: weekStart,
            policyRevision: policyRevision,
            awayDayIndices: awayDayIndices
        )
    }

    private func makeViewModel(
        mock: MockAPIClient,
        now: Date,
        vacationSnapshot: VacationSnapshot? = nil,
        cacheService: RecordingVacationMealPlanCacheService = RecordingVacationMealPlanCacheService()
    ) -> MealPlanViewModel {
        let vm = MealPlanViewModel(
            apiClient: mock,
            recipeCache: RecipeCacheService(apiClient: mock),
            cacheService: cacheService,
            userDefaults: MockUserDefaults(),
            calendar: Calendar(identifier: .gregorian),
            now: { now },
            vacationSnapshot: vacationSnapshot
        )
        return vm
    }

    @Test("dated load requests the planning Monday and preserves the server week")
    func datedLoadRequestsPlanningMonday() async throws {
        let now = try date("2027-01-20T15:00:00Z")
        let nowVacation = vacation(
            planningDate: "2027-01-20",
            windows: [VacationWindow(id: "window-1", startDate: "2027-01-16", lastAwayDate: "2027-01-24", scopes: [.meals])]
        )
        let mock = MockAPIClient()
        mock.mockLatestMealPlanSession = session(weekStart: "2027-01-18")
        let vm = makeViewModel(mock: mock, now: now, vacationSnapshot: nowVacation)

        await vm.loadExistingSession()

        #expect(mock.capturedLatestMealPlanWeekStarts.first == "2027-01-18")
        #expect(vm.verifiedSessionWeekStart == "2027-01-18")
        #expect(vm.isCurrentWeekVerified)
        #expect(vm.snapshotIsForCurrentWeek)
        #expect(vm.cachedSnapshot?.weekStartDate == "2027-01-18")
    }

    @Test("legacy sessions use their own updated date and older weeks stay non-current")
    func legacyOlderSessionUsesUpdatedWeek() async throws {
        let now = try date("2027-01-20T15:00:00Z")
        let legacyUpdated = try date("2026-12-15T12:00:00Z")
        let mock = MockAPIClient()
        mock.mockLatestMealPlanSession = session(id: "legacy", weekStart: nil, updatedAt: legacyUpdated)
        let vm = makeViewModel(mock: mock, now: now)

        await vm.loadExistingSession()

        #expect(vm.session?.id == "legacy")
        #expect(vm.session?.weekStart == nil)
        #expect(vm.verifiedSessionWeekStart == "2026-12-14")
        #expect(!vm.isCurrentWeekVerified)
        #expect(!vm.snapshotIsForCurrentWeek)
        #expect(vm.cachedSnapshot?.weekStartDate == "2026-12-14")
        #expect(!vm.isOffline)
    }

    @Test("legacy current-week responses resolve the current week without verification warnings")
    func legacyCurrentWeekSessionResolves() async throws {
        let now = try date("2027-01-20T15:00:00Z")
        let legacyUpdated = try date("2027-01-19T12:00:00Z")
        let mock = MockAPIClient()
        mock.mockLatestMealPlanSession = session(id: "legacy-current", weekStart: nil, updatedAt: legacyUpdated)
        let vm = makeViewModel(mock: mock, now: now)

        await vm.loadExistingSession()

        #expect(vm.session?.id == "legacy-current")
        #expect(vm.session?.weekStart == nil)
        #expect(vm.verifiedSessionWeekStart == "2027-01-18")
        #expect(vm.isCurrentWeekVerified)
        #expect(vm.snapshotIsForCurrentWeek)
        #expect(vm.hasVerifiedWeek)
        #expect(vm.cachedSnapshot?.weekStartDate == "2027-01-18")
    }

    @Test("legacy current-week sessions preserve server away overrides")
    func legacyCurrentWeekAwayOverride() async throws {
        let now = try date("2027-01-19T15:00:00Z")
        let legacyUpdated = try date("2027-01-19T12:00:00Z")
        let mock = MockAPIClient()
        mock.mockLatestMealPlanSession = session(
            id: "legacy-away",
            weekStart: nil,
            awayDayIndices: [1],
            policyRevision: 5,
            updatedAt: legacyUpdated
        )
        let olderVacation = vacation(revision: 4, planningDate: "2027-01-19", windows: [])
        let vm = makeViewModel(mock: mock, now: now, vacationSnapshot: olderVacation)

        await vm.loadExistingSession()

        #expect(vm.verifiedSessionWeekStart == "2027-01-18")
        #expect(vm.isAwayDay(1))
        #expect(vm.isCurrentDayAway)
        #expect(vm.isShowingArchivedPlan)
    }

    @Test("cached legacy snapshots keep their captured week metadata")
    func cachedLegacySnapshotWeekMetadata() async throws {
        let now = try date("2027-01-20T15:00:00Z")
        let legacyUpdated = try date("2026-12-15T12:00:00Z")
        let legacy = session(id: "legacy-cached", weekStart: nil, updatedAt: legacyUpdated)
        let currentCache = RecordingVacationMealPlanCacheService()
        currentCache.cache(legacy, verifiedAt: now, weekStartDate: "2027-01-18")
        let currentMock = MockAPIClient()
        currentMock.shouldFail = true
        let currentVM = makeViewModel(mock: currentMock, now: now, cacheService: currentCache)

        await currentVM.loadExistingSession()

        #expect(currentVM.session?.id == "legacy-cached")
        #expect(currentVM.verifiedSessionWeekStart == "2027-01-18")
        #expect(currentVM.isCurrentWeekVerified)
        #expect(currentVM.cachedSnapshot?.weekStartDate == "2027-01-18")
        #expect(currentVM.isShowingCachedData)
        #expect(!currentVM.isOffline)

        let olderCache = RecordingVacationMealPlanCacheService()
        olderCache.cache(legacy, verifiedAt: now, weekStartDate: "2026-12-14")
        let olderMock = MockAPIClient()
        olderMock.shouldFail = true
        olderMock.mockError = APIError.network(URLError(.notConnectedToInternet))
        let olderVM = makeViewModel(mock: olderMock, now: now, cacheService: olderCache)

        await olderVM.loadExistingSession()

        #expect(olderVM.session?.id == "legacy-cached")
        #expect(olderVM.verifiedSessionWeekStart == "2026-12-14")
        #expect(!olderVM.isCurrentWeekVerified)
        #expect(olderVM.cachedSnapshot?.weekStartDate == "2026-12-14")
        #expect(olderVM.isShowingCachedData)
        #expect(olderVM.isOffline)
    }

    @Test("offline refresh keeps the cached current plan and marks it offline")
    func offlineRefreshKeepsCachedPlan() async throws {
        let now = try date("2027-01-20T15:00:00Z")
        let cached = session(id: "cached-current", weekStart: "2027-01-18")
        let cacheService = RecordingVacationMealPlanCacheService()
        cacheService.cache(cached, verifiedAt: now, weekStartDate: "2027-01-18")
        let mock = MockAPIClient()
        mock.shouldFail = true
        mock.mockError = APIError.network(URLError(.notConnectedToInternet))
        let vm = makeViewModel(mock: mock, now: now, cacheService: cacheService)

        await vm.loadExistingSession()
        #expect(!vm.isOffline)
        #expect(vm.verifiedSessionWeekStart == "2027-01-18")

        await vm.forceRefresh()

        #expect(vm.isOffline)
        #expect(vm.isShowingCachedData)
        #expect(vm.session?.id == "cached-current")
        #expect(vm.cachedSnapshot?.weekStartDate == "2027-01-18")
    }

    @Test("partial away week keeps saved plan intact and exposes eligible slots and prep warnings")
    func partialAwayWeekMasksAndFilters() async throws {
        let now = try date("2027-01-19T15:00:00Z")
        let nowVacation = vacation(
            planningDate: "2027-01-19",
            windows: [VacationWindow(id: "window-1", startDate: "2027-01-19", lastAwayDate: "2027-01-22", scopes: [.meals])]
        )
        let saveDate = now
        let plan = [
            MealPlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "mon", mealName: "Monday"),
            MealPlanEntry(dayIndex: 1, mealType: .lunch, mealId: "tue", mealName: "Tuesday"),
            MealPlanEntry(dayIndex: 4, mealType: .dinner, mealId: "fri", mealName: "Friday"),
            MealPlanEntry(dayIndex: 5, mealType: .dinner, mealId: "sat", mealName: "Saturday"),
            MealPlanEntry(dayIndex: 6, mealType: .dinner, mealId: "sun", mealName: "Sunday")
        ]
        let saved = MealPlanSession(
            id: "partial",
            plan: plan,
            mealsSnapshot: [
                Meal(id: "sat", name: "Saturday", mealType: .dinner, effort: 2, hasRedMeat: false, prepAhead: true, createdAt: saveDate, updatedAt: saveDate),
                Meal(id: "sun", name: "Sunday", mealType: .dinner, effort: 2, hasRedMeat: false, prepAhead: true, createdAt: saveDate, updatedAt: saveDate)
            ],
            history: [],
            isFinalized: true,
            createdAt: saveDate,
            updatedAt: saveDate,
            weekStart: "2027-01-18",
            policyRevision: 3,
            awayDayIndices: [1, 2, 3, 4]
        )
        let mock = MockAPIClient()
        mock.mockLatestMealPlanSession = saved
        let vm = makeViewModel(mock: mock, now: now, vacationSnapshot: nowVacation)

        await vm.loadExistingSession()

        #expect(vm.currentPlan == plan)
        #expect(vm.awayDayIndices == [1, 2, 3, 4])
        #expect(vm.isAwayDay(1))
        #expect(!vm.isAwayDay(0))
        #expect(vm.isCurrentDayAway)
        #expect(vm.eligiblePlan.map(\.mealId) == ["mon", "sat", "sun"])
        #expect(vm.isShowingArchivedPlan)
        #expect(vm.isPrepFallsDuringVacation(for: plan[1]) == false)
        #expect(vm.isPrepFallsDuringVacation(for: plan[3]))
    }

    @Test("all-away week pauses generation without creating a session or recency write")
    func allAwayWeekPausesGenerationWithoutAPICall() async throws {
        let now = try date("2027-01-18T15:00:00Z")
        let nowVacation = vacation(
            revision: 7,
            planningDate: "2027-01-18",
            windows: [VacationWindow(id: "window-1", startDate: "2027-01-18", lastAwayDate: "2027-01-24", scopes: [.meals])]
        )
        let mock = MockAPIClient()
        let vm = makeViewModel(mock: mock, now: now, vacationSnapshot: nowVacation)

        await vm.generatePlan()

        #expect(vm.planningPausedWeekStart == "2027-01-18")
        #expect(vm.isMealPlanningPausedForCurrentWeek)
        #expect(mock.capturedMealPlanGenerateRequests.isEmpty)
        #expect(vm.session == nil)
        #expect(vm.error == nil)
    }

    @Test("generation sends dated week and policy revision and rejects a wrong week response")
    func generationSendsDatedWeekAndVerifiesResponseWeek() async throws {
        let now = try date("2027-01-20T15:00:00Z")
        let mock = MockAPIClient()
        mock.mockGenerateResponse = GenerateMealPlanResponse(
            sessionId: "generated",
            plan: [MealPlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "mon", mealName: "Monday")],
            weekStart: "2027-01-18",
            policyRevision: 5,
            awayDayIndices: [1, 2]
        )
        mock.mockMealPlanSession = session(
            id: "generated",
            weekStart: "2027-01-18",
            awayDayIndices: [1, 2],
            finalized: false
        )
        let awayWindow = VacationWindow(
            id: "window-1",
            startDate: "2027-01-19",
            lastAwayDate: "2027-01-20",
            scopes: [.meals]
        )
        let vm = makeViewModel(
            mock: mock,
            now: now,
            vacationSnapshot: vacation(revision: 5, windows: [awayWindow])
        )

        await vm.generatePlan()

        #expect(mock.capturedMealPlanGenerateRequests.first?.weekStart == "2027-01-18")
        #expect(mock.capturedMealPlanGenerateRequests.first?.policyRevision == 5)
        #expect(vm.session?.id == "generated")
        #expect(vm.awayDayIndices == [1, 2])
        #expect(vm.verifiedSessionWeekStart == "2027-01-18")

        mock.mockGenerateResponse = GenerateMealPlanResponse(
            sessionId: "wrong-week",
            plan: [],
            weekStart: "2027-01-25",
            policyRevision: 5,
            awayDayIndices: []
        )
        let rejected = makeViewModel(
            mock: mock,
            now: now,
            vacationSnapshot: vacation(revision: 5, windows: [awayWindow])
        )
        await rejected.generatePlan()
        #expect(rejected.session == nil)
        #expect(rejected.error != nil)
    }

    @Test("typed paused generation error sets paused state without stale success")
    func typedPausedErrorSetsPausedState() async throws {
        let now = try date("2027-01-20T15:00:00Z")
        let mock = MockAPIClient()
        mock.mockGenerateError = APIError(code: .mealPlanningPaused, message: "Meal planning paused for this week", statusCode: 422)
        let vm = makeViewModel(mock: mock, now: now)

        await vm.generatePlan()

        #expect(vm.planningPausedWeekStart == "2027-01-18")
        #expect(vm.session == nil)
        #expect(vm.error == nil)
    }

    @Test("finalize verifies readback and never resurrects a draft")
    func finalizeVerifiesReadbackAndNeverResurrectsDraft() async throws {
        let now = try date("2027-01-20T15:00:00Z")
        let draft = session(id: "draft", weekStart: "2027-01-18", finalized: false)
        let mock = MockAPIClient()
        mock.mockMealPlanSession = draft
        let defaults = MockUserDefaults()
        defaults.set("draft", forKey: "mealPlanSessionId")
        let vm = MealPlanViewModel(
            apiClient: mock,
            recipeCache: RecipeCacheService(apiClient: mock),
            cacheService: RecordingVacationMealPlanCacheService(),
            userDefaults: defaults,
            calendar: Calendar(identifier: .gregorian),
            now: { now },
            vacationSnapshot: vacation(revision: 5, windows: [])
        )
        vm.session = draft
        vm.currentPlan = draft.plan

        await vm.finalize()

        #expect(vm.session?.isFinalized == false)
        #expect(vm.error != nil)
        #expect(mock.capturedFinalizePolicyRevisions.first == 5)
        #expect(vm.session?.id == "draft")

        mock.mockMealPlanSession = session(id: "draft", weekStart: "2027-01-18", finalized: true)
        await vm.finalize()
        #expect(vm.session?.isFinalized == true)
        #expect(defaults.string(forKey: "mealPlanSessionId") == nil)
    }

    @Test("critique sends policy revision and refuses finalized sessions")
    func critiqueSendsPolicyRevisionAndRefusesFinalized() async throws {
        let now = try date("2027-01-20T15:00:00Z")
        let draft = session(id: "draft", weekStart: "2027-01-18", finalized: false)
        let mock = MockAPIClient()
        mock.mockMealPlanSession = draft
        mock.mockCritiqueResponse = CritiqueMealPlanResponse(
            plan: draft.plan,
            explanation: "Applied",
            operations: [],
            errors: [],
            weekStart: "2027-01-18",
            policyRevision: 5,
            awayDayIndices: []
        )
        let vm = makeViewModel(mock: mock, now: now, vacationSnapshot: vacation(revision: 5, windows: []))
        vm.session = draft
        vm.currentPlan = draft.plan
        vm.critiqueText = "Swap Friday"

        await vm.sendCritique()
        #expect(mock.capturedCritiquePolicyRevisions.first == 5)
        #expect(vm.lastExplanation == "Applied")

        let finalized = session(id: "done", weekStart: "2027-01-18", finalized: true)
        vm.session = finalized
        vm.critiqueText = "Should not send"
        await vm.sendCritique()
        #expect(mock.capturedCritiquePolicyRevisions.count == 1)
    }
}

private final class RecordingVacationMealPlanCacheService: MealPlanCacheServiceProtocol, @unchecked Sendable {
    private(set) var cachedSession: MealPlanSession?
    private(set) var cachedSnapshot: MealPlanCacheSnapshot?
    private(set) var screenSession: MealPlanSession?

    init(cachedSession: MealPlanSession? = nil, screenSession: MealPlanSession? = nil) {
        self.cachedSession = cachedSession
        self.screenSession = screenSession
    }

    func getCachedSession() -> MealPlanSession? { cachedSession }
    func getCachedSnapshot() -> MealPlanCacheSnapshot? {
        if let cachedSnapshot { return cachedSnapshot }
        return cachedSession.map {
            MealPlanCacheSnapshot(session: $0, verifiedAt: $0.updatedAt, weekStartDate: nil, generationToken: nil)
        }
    }
    func getCachedScreenSession() -> MealPlanSession? { screenSession }
    func cacheForScreen(_ session: MealPlanSession) { screenSession = session }
    func cache(_ session: MealPlanSession) { cachedSession = session }
    func cache(_ session: MealPlanSession, verifiedAt: Date, weekStartDate: String?) {
        cachedSession = session
        cachedSnapshot = MealPlanCacheSnapshot(
            session: session,
            verifiedAt: verifiedAt,
            weekStartDate: weekStartDate,
            generationToken: nil
        )
    }
    func cacheForScreen(_ session: MealPlanSession, verifiedAt: Date, weekStartDate: String?) {
        screenSession = session
    }
    func invalidate() { cachedSession = nil; cachedSnapshot = nil }
    func isCached(sessionId: String) -> Bool { cachedSession?.id == sessionId }
}
