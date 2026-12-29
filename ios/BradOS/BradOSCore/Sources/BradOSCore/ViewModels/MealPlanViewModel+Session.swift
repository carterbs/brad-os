import Foundation
import os

private let sessionTimingLog = Logger(subsystem: "com.bradcarter.brad-os", category: "timing")

extension MealPlanViewModel {
    public func loadExistingSession() async {
        let loadStart = CFAbsoluteTimeGetCurrent()
        let scopeToken = cacheService.currentScopeToken()
        let generation = nextLoadGeneration()
        isLoading = true
        defer { if generation == loadGeneration { isLoading = false } }
        error = nil
        hasNoSavedData = false
        isOfflineWithoutSavedData = false

        if publishCachedIfAvailable() {
            finishInitialLoad(source: "cache", startedAt: loadStart)
            return
        }

        if let sessionId = savedSessionId {
            do {
                let fullSession = try await apiClient.getMealPlanSession(id: sessionId)
                guard generation == loadGeneration, cacheService.isCurrentScope(token: scopeToken) else { return }
                guard publishVerifiedSession(fullSession) else { return }
                finishInitialLoad(source: "saved-session", startedAt: loadStart)
                return
            } catch {
                guard generation == loadGeneration, cacheService.isCurrentScope(token: scopeToken) else { return }
                savedSessionId = nil
            }
        }

        do {
            var latest = try await apiClient.getLatestMealPlanSession(weekStart: planningWeekStart)
            guard generation == loadGeneration, cacheService.isCurrentScope(token: scopeToken) else { return }
            if latest == nil {
                latest = try await apiClient.getLatestMealPlanSession()
            }
            guard generation == loadGeneration, cacheService.isCurrentScope(token: scopeToken) else { return }
            if let latest {
                guard publishVerifiedSession(latest) else { return }
                finishInitialLoad(source: "latest-session", startedAt: loadStart)
                return
            }
            hasNoSavedData = true
        } catch {
            guard generation == loadGeneration, cacheService.isCurrentScope(token: scopeToken) else { return }
            if session == nil {
                hasNoSavedData = true
                isOfflineWithoutSavedData = (error as? APIError)?.isNetworkError == true
            }
        }

        isLoading = false
        logLoadTiming(source: "empty", startedAt: loadStart)
    }

    private func publishCachedIfAvailable() -> Bool {
        if let cached = cacheService.getCachedScreenSnapshot(),
           cacheService.isCurrentScope(token: cached.generationToken) {
            publishCachedSnapshot(cached)
            if cached.session.weekStart == planningWeekStart { return true }
            if !cached.session.isFinalized, cached.session.weekStart == nil { return true }
        }
        if let cached = cacheService.getCachedSnapshot(), cached.session.isFinalized,
           cacheService.isCurrentScope(token: cached.generationToken) {
            publishCachedSnapshot(cached)
            cacheService.cacheForScreen(
                cached.session,
                verifiedAt: cached.verifiedAt,
                weekStartDate: cached.session.weekStart
            )
            return cached.session.weekStart == planningWeekStart
        }
        return false
    }

    private func publishCachedSnapshot(_ snapshot: MealPlanCacheSnapshot) {
        guard cacheService.isCurrentScope(token: snapshot.generationToken) else { return }
        if let current = session, current.id == snapshot.session.id,
           current.isFinalized, !snapshot.session.isFinalized {
            return
        }
        session = snapshot.session
        currentPlan = snapshot.session.plan
        cachedSnapshot = snapshot
        isShowingCachedData = true
        hasNoSavedData = false
        isOfflineWithoutSavedData = false
        savedSessionId = snapshot.session.isFinalized ? nil : snapshot.session.id
    }

    @discardableResult
    func publishVerifiedSession(_ loadedSession: MealPlanSession, verifiedAt: Date = Date()) -> Bool {
        if let current = session, current.id == loadedSession.id,
           current.isFinalized, !loadedSession.isFinalized {
            return false
        }
        session = loadedSession
        currentPlan = loadedSession.plan
        let weekStartDate = loadedSession.weekStart
        let snapshot = MealPlanCacheSnapshot(
            session: loadedSession,
            verifiedAt: verifiedAt,
            weekStartDate: weekStartDate,
            generationToken: cacheService.currentScopeToken()
        )
        cachedSnapshot = snapshot
        isShowingCachedData = false
        hasNoSavedData = false
        isOfflineWithoutSavedData = false
        cacheService.cacheForScreen(loadedSession, verifiedAt: verifiedAt, weekStartDate: weekStartDate)
        if loadedSession.isFinalized {
            cacheService.cache(loadedSession, verifiedAt: verifiedAt, weekStartDate: weekStartDate)
            savedSessionId = nil
        } else {
            savedSessionId = loadedSession.id
        }
        return true
    }

    private func finishInitialLoad(source: String, startedAt: CFAbsoluteTime) {
        isLoading = false
        scheduleShoppingListUpdate()
        logLoadTiming(source: source, startedAt: startedAt)
    }

    private func logLoadTiming(source: String, startedAt: CFAbsoluteTime) {
        let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
        sessionTimingLog.notice("[TIMING] mealPlan visible source=\(source, privacy: .public) elapsed=\(elapsedMs)ms")
    }
}
