import Foundation
import os

private let sessionTimingLog = Logger(subsystem: "com.bradcarter.brad-os", category: "timing")

extension MealPlanViewModel {
    public func loadExistingSession(forDisplay: Bool = false) async {
        let loadStart = CFAbsoluteTimeGetCurrent()
        let scopeToken = cacheService.currentScopeToken()
        let generation = nextLoadGeneration()
        if forDisplay { displayLoadGeneration = generation }
        isLoading = true
        defer { if generation == loadGeneration { isLoading = false } }
        error = nil
        hasNoSavedData = false
        isOfflineWithoutSavedData = false
        isOffline = false

        if !forDisplay, publishCachedIfAvailable() {
            finishInitialLoad(source: "cache", startedAt: loadStart)
            return
        }

        if let sessionId = savedSessionId {
            do {
                let fullSession = try await apiClient.getMealPlanSession(id: sessionId)
                guard !Task.isCancelled, generation == loadGeneration, cacheService.isCurrentScope(token: scopeToken) else { return }
                guard publishVerifiedSession(fullSession) else { return }
                finishInitialLoad(source: "saved-session", startedAt: loadStart)
                return
            } catch {
                guard !Task.isCancelled, generation == loadGeneration, cacheService.isCurrentScope(token: scopeToken) else { return }
                savedSessionId = nil
            }
        }

        await loadLatestSession(generation: generation, scopeToken: scopeToken, loadStart: loadStart)
    }

    private func loadLatestSession(generation: Int, scopeToken: String?, loadStart: CFAbsoluteTime) async {
        do {
            var latest = try await apiClient.getLatestMealPlanSession(weekStart: planningWeekStart)
            guard !Task.isCancelled, generation == loadGeneration, cacheService.isCurrentScope(token: scopeToken) else { return }
            if latest == nil {
                latest = try await apiClient.getLatestMealPlanSession()
            }
            guard !Task.isCancelled, generation == loadGeneration, cacheService.isCurrentScope(token: scopeToken) else { return }
            if let latest {
                guard publishVerifiedSession(latest) else { return }
                finishInitialLoad(source: "latest-session", startedAt: loadStart)
                return
            }
            lookup = .checked(week: planningWeekStart, at: nowProvider())
            if session == nil { hasNoSavedData = true }
        } catch {
            guard !Task.isCancelled, generation == loadGeneration, cacheService.isCurrentScope(token: scopeToken) else { return }
            lookup = .failed
            isOffline = (error as? APIError)?.isNetworkError == true
            if session == nil {
                hasNoSavedData = true
                isOfflineWithoutSavedData = isOffline
            }
        }

        isLoading = false
        logLoadTiming(source: "empty", startedAt: loadStart)
    }

    func publishCachedIfAvailable() -> Bool {
        if let cached = cacheService.getCachedScreenSnapshot(),
           cacheService.isCurrentScope(token: cached.generationToken) {
            publishCachedSnapshot(cached)
            let resolvedWeek = cached.resolvedWeekStart(calendar: planningCalendar)
            if resolvedWeek == planningWeekStart { return true }
            if !cached.session.isFinalized, resolvedWeek == nil { return true }
        }
        if let cached = cacheService.getCachedSnapshot(), cached.session.isFinalized,
           cacheService.isCurrentScope(token: cached.generationToken) {
            publishCachedSnapshot(cached)
            let resolvedWeek = cached.resolvedWeekStart(calendar: planningCalendar)
            cacheService.cacheForScreen(
                cached.session,
                verifiedAt: cached.verifiedAt,
                weekStartDate: resolvedWeek
            )
            return resolvedWeek == planningWeekStart
        }
        return false
    }

    func publishCachedSnapshot(_ snapshot: MealPlanCacheSnapshot) {
        guard cacheService.isCurrentScope(token: snapshot.generationToken) else { return }
        if let current = session, current.id == snapshot.session.id,
           current.isFinalized, !snapshot.session.isFinalized {
            return
        }
        let storedSnapshot = MealPlanCacheSnapshot(
            session: snapshot.session,
            verifiedAt: snapshot.verifiedAt,
            weekStartDate: snapshot.resolvedWeekStart(calendar: planningCalendar) ?? snapshot.weekStartDate,
            generationToken: snapshot.generationToken
        )
        session = snapshot.session
        currentPlan = snapshot.session.plan
        cachedSnapshot = storedSnapshot
        isShowingCachedData = true
        hasNoSavedData = false
        isOfflineWithoutSavedData = false
        savedSessionId = snapshot.session.isFinalized ? nil : snapshot.session.id
    }

    @discardableResult
    func publishVerifiedSession(_ loadedSession: MealPlanSession, verifiedAt: Date? = nil) -> Bool {
        if let current = session, current.id == loadedSession.id,
           current.isFinalized, !loadedSession.isFinalized {
            return false
        }
        let resolvedWeek = loadedSession.resolvedWeekStart(calendar: planningCalendar)
        let verifiedAt = verifiedAt ?? nowProvider()
        lookup = .checked(week: planningWeekStart, at: verifiedAt)
        session = loadedSession
        currentPlan = loadedSession.plan
        let snapshot = MealPlanCacheSnapshot(
            session: loadedSession,
            verifiedAt: verifiedAt,
            weekStartDate: loadedSession.weekStart ?? resolvedWeek,
            generationToken: cacheService.currentScopeToken()
        )
        cachedSnapshot = snapshot
        isShowingCachedData = false
        hasNoSavedData = false
        isOfflineWithoutSavedData = false
        isOffline = false
        cacheService.cacheForScreen(loadedSession, verifiedAt: verifiedAt, weekStartDate: snapshot.weekStartDate)
        if loadedSession.isFinalized {
            cacheService.cache(loadedSession, verifiedAt: verifiedAt, weekStartDate: snapshot.weekStartDate)
            savedSessionId = nil
        } else {
            savedSessionId = loadedSession.id
        }
        return true
    }

    // MARK: - Force Refresh

    public func forceRefresh(forDisplay: Bool = false) async {
        guard !isRefreshing else { return }
        let refreshStart = CFAbsoluteTimeGetCurrent()
        let generation = nextLoadGeneration()
        if forDisplay { displayLoadGeneration = generation }
        isRefreshing = true
        let scopeToken = cacheService.currentScopeToken()
        error = nil
        defer {
            if generation == loadGeneration { isRefreshing = false }
            let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - refreshStart) * 1000)
            sessionTimingLog.notice("[TIMING] mealPlan refresh elapsed=\(elapsedMs)ms")
        }

        do {
            let dated = try await apiClient.getLatestMealPlanSession(weekStart: planningWeekStart)
            guard !Task.isCancelled, generation == loadGeneration, cacheService.isCurrentScope(token: scopeToken) else { return }
            var reloaded = dated
            if reloaded == nil {
                reloaded = try await apiClient.getLatestMealPlanSession()
            }
            guard !Task.isCancelled, generation == loadGeneration, cacheService.isCurrentScope(token: scopeToken) else { return }
            guard let latestSession = reloaded else {
                lookup = .checked(week: planningWeekStart, at: nowProvider())
                error = session == nil ? nil : "No meal plan found"
                isOffline = false
                if session == nil {
                    hasNoSavedData = true
                    isOfflineWithoutSavedData = false
                }
                return
            }
            guard publishVerifiedSession(latestSession) else { return }
            scheduleShoppingListUpdate()
        } catch {
            guard !Task.isCancelled, generation == loadGeneration, cacheService.isCurrentScope(token: scopeToken) else { return }
            lookup = .failed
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
