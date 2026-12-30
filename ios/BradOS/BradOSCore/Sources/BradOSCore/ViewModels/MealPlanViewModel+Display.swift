import Foundation

/// A cache miss is unresolved until the server confirms that no plan exists.
public enum MealPlanDisplayState: Equatable, Sendable {
    case loading, content, empty, unavailable, paused
}

enum MealPlanLookup {
    case pending, cleared, failed
    case checked(week: String?, at: Date)
}

extension MealPlanViewModel {
    public var displayState: MealPlanDisplayState {
        if session != nil { return .content }
        if isLoading || isRefreshing { return .loading }
        if isMealPlanningPausedForCurrentWeek { return .paused }
        switch lookup {
        case .pending: return .loading
        case .failed: return .unavailable
        case .cleared, .checked: return .empty
        }
    }

    /// Restore the saved display and its vacation mask before the first suspension.
    public func prepareForDisplay(vacationSnapshot snapshot: VacationSnapshot?, widgetSessionID: String? = nil) {
        let policyChanged = vacationSnapshot != snapshot
        if policyChanged { updateVacationSnapshot(snapshot) }
        guard !isLoading, !isRefreshing else { return }
        let previousVerification = cachedSnapshot?.verifiedAt
        if checkSharedPlan || (widgetSessionID != nil && widgetSessionID != session?.id) {
            checkSharedPlan = false
            if session == nil, case .pending = lookup {
                // On a screen miss, this already checks the shared widget cache.
                if publishCachedIfAvailable() { restoreNewerFinalizedPlan() }
            } else {
                restoreNewerFinalizedPlan()
            }
        }
        if session != nil, policyChanged || previousVerification != cachedSnapshot?.verifiedAt {
            scheduleShoppingListUpdate()
        }
    }

    // Today writes to the shared finalized cache without updating the editor cache.
    // Remember a change while hidden so warm visits do not need to poll disk.
    func sharedPlanDidChange() {
        checkSharedPlan = true
    }

    private func restoreNewerFinalizedPlan() {
        guard session?.isFinalized != false,
              let latest = cacheService.getCachedSnapshot(),
              latest.session.isFinalized,
              latest.verifiedAt > (cachedSnapshot?.verifiedAt ?? .distantPast),
              cacheService.isCurrentScope(token: latest.generationToken),
              latest.resolvedWeekStart(calendar: planningCalendar) == planningWeekStart else { return }
        lookup = .pending
        isOffline = false
        error = nil
        publishCachedSnapshot(latest)
    }

    /// Reentering the tab should neither replace an edit nor refetch a fresh plan.
    public func loadForDisplay() async {
        guard !Task.isCancelled, !isLoading, !isRefreshing, !isSending, !isFinalizing else { return }
        if checkSharedPlan { prepareForDisplay(vacationSnapshot: vacationSnapshot) }
        if case .cleared = lookup { return }
        if case let .checked(week, date) = lookup,
           week == planningWeekStart, isFresh(date) { return }
        if let session {
            guard session.isFinalized || isShowingCachedData else { return }
            if snapshotIsForCurrentWeek, let cachedSnapshot, isFresh(cachedSnapshot.verifiedAt) { return }
            await forceRefresh(forDisplay: true)
        } else {
            await loadExistingSession(forDisplay: true)
        }
    }

    /// A fast tab return must not wait for a cancelled read to unwind. Leave user-initiated mutations alone.
    public func cancelDisplayLoad() {
        guard displayLoadGeneration == loadGeneration, isLoading || isRefreshing else { return }
        _ = nextLoadGeneration()
        isLoading = false
        isRefreshing = false
    }

    private func isFresh(_ date: Date) -> Bool {
        let age = nowProvider().timeIntervalSince(date)
        return age >= 0 && age < 300
    }
}
