import Foundation
import Observation

/// Observable store for the verified vacation policy and planning-date context.
@MainActor
@Observable
public final class VacationViewModel {
    public private(set) var snapshot: VacationSnapshot?
    public private(set) var state: VacationState
    public private(set) var planningDate: String
    public private(set) var planningTimeZone: TimeZone
    public private(set) var isShowingCachedSnapshot = false
    public private(set) var isStale = false
    public private(set) var isLoading = false
    public private(set) var isRefreshing = false
    public private(set) var isSaving = false
    public private(set) var isPreviewing = false
    public private(set) var error: APIError?
    public private(set) var preview: VacationPreview?
    public private(set) var conflictSnapshot: VacationSnapshot?
    public private(set) var pendingMutation: VacationMutationRequest?
    public private(set) var lastSaveOutcome: VacationSaveOutcome?

    private let apiClient: APIClientProtocol
    private let cacheService: VacationCacheServiceProtocol?
    private let nowProvider: @Sendable () -> Date
    private let fallbackCalendar: Calendar
    @ObservationIgnored private var activeRead: Task<Void, Never>?
    @ObservationIgnored private var verifiedRead: (time: Date, day: String)?
    private var loadRequestID = 0
    private var previewRequestID = 0
    private var mutationGeneration = 0
    private var rolloverTask: Task<Void, Never>?

    public init(
        apiClient: APIClientProtocol,
        cacheService: VacationCacheServiceProtocol? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        fallbackCalendar: Calendar = .current
    ) {
        self.apiClient = apiClient
        self.cacheService = cacheService
        self.nowProvider = now
        self.fallbackCalendar = fallbackCalendar
        let instant = now()
        let zone = fallbackCalendar.timeZone
        let date = VacationDates.planningDate(for: instant, in: zone)
        self.planningDate = date
        self.planningTimeZone = zone
        self.state = .off(planningDate: date, planningTimeZone: zone.identifier)
        restoreCachedSnapshot()
    }

    // MARK: - Derived state

    public var hasVerifiedPolicy: Bool { snapshot != nil }
    public var isPolicyUnknown: Bool { snapshot == nil && !isLoading }
    public var isPolicyUnavailable: Bool { snapshot == nil && error != nil && !isLoading }
    public var showsStaleWarning: Bool {
        guard snapshot != nil, isStale || isShowingCachedSnapshot else { return false }
        return state.isActive || state.isUpcoming
    }
    public var lastVerifiedAt: Date? { snapshot?.verifiedAt }
    public var pausedScopesToday: Set<VacationScope> { state.pausedScopes }
    public var isTrainingPausedToday: Bool { state.pausedScopes.contains(.training) }
    public var isMealPlanningPausedToday: Bool { state.pausedScopes.contains(.meals) }
    public var activeWindow: VacationWindow? { state.activeWindow }
    public var upcomingWindow: VacationWindow? { state.upcomingWindow }
    public var returnDate: String? { state.returnDate }

    public func isPaused(_ scope: VacationScope) -> Bool {
        pausedScopesToday.contains(scope)
    }

    public func isPaused(_ scope: VacationScope, on date: String) -> Bool {
        snapshot?.isPaused(on: date, scope: scope) ?? false
    }

    // MARK: - Loading and rollover

    /// App startup and tab appearances share a read. A disk snapshot can render
    /// immediately, but only a successful read in this session is considered fresh.
    public func loadIfNeeded() async {
        rolloverIfNeeded()
        if let verifiedRead, !isStale, verifiedRead.day == planningDate,
           (0..<300).contains(nowProvider().timeIntervalSince(verifiedRead.time)) {
            return
        }
        await load()
    }

    public func load(forceRefresh: Bool = false) async {
        if let activeRead, !forceRefresh {
            await activeRead.value
            return
        }
        rolloverIfNeeded()
        if snapshot == nil { restoreCachedSnapshot() }
        activeRead?.cancel()
        loadRequestID += 1
        let requestID = loadRequestID
        let read = Task { @MainActor [weak self] in
            guard let self, requestID == self.loadRequestID else { return }
            await self.fetchSnapshot(requestID: requestID)
            if requestID == self.loadRequestID { self.activeRead = nil }
        }
        activeRead = read
        await read.value
    }

    public func refresh() async {
        await load(forceRefresh: true)
    }

    public func refreshForForeground() async {
        rolloverIfNeeded()
        // Foreground bypasses the tab TTL, but can coincide with the cold launch read.
        await load()
    }

    public func rolloverIfNeeded(at instant: Date? = nil) {
        updatePlanningContext(at: instant ?? nowProvider())
    }

    public func startPlanningDateMonitor() {
        rolloverTask?.cancel()
        rolloverTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let now = self.nowProvider()
                let next = self.nextPlanningMidnight(after: now)
                let delay = max(next.timeIntervalSince(now), 0.25)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self.rolloverIfNeeded()
            }
        }
    }

    public func stopPlanningDateMonitor() {
        rolloverTask?.cancel()
        rolloverTask = nil
    }

    // MARK: - Preview and save

    public func preview(_ change: VacationChangeRequest) async -> VacationPreview? {
        previewRequestID += 1
        let requestID = previewRequestID
        let scopeToken = cacheService?.currentScopeToken()
        isPreviewing = true
        preview = nil
        error = nil
        defer {
            if requestID == previewRequestID { isPreviewing = false }
        }
        do {
            let loaded = try await apiClient.previewVacation(change)
            guard requestID == previewRequestID, scopeUnchanged(scopeToken) else { return nil }
            preview = loaded
            return loaded
        } catch let apiError as APIError {
            guard requestID == previewRequestID, scopeUnchanged(scopeToken) else { return nil }
            error = apiError
            return nil
        } catch {
            guard requestID == previewRequestID, scopeUnchanged(scopeToken) else { return nil }
            self.error = APIError.network(error)
            return nil
        }
    }

    @discardableResult
    public func save(_ request: VacationMutationRequest) async -> VacationSaveOutcome {
        if isSaving {
            return .verificationPending(mutationId: pendingMutation?.mutationId ?? request.mutationId)
        }
        if pendingMutation != nil {
            if let pendingOutcome = await reconcileDifferentPendingMutation(for: request) {
                return pendingOutcome
            }
        }
        if snapshot == nil {
            await load(forceRefresh: true)
            if isSaving {
                return .verificationPending(mutationId: pendingMutation?.mutationId ?? request.mutationId)
            }
        }
        guard let confirmed = snapshot else {
            return rejectUnavailablePolicy()
        }
        if request.expectedRevision < confirmed.revision {
            return recordPreflightConflict(confirmed)
        }

        let effective = effectiveMutationRequest(for: request)
        let generation = mutationGeneration
        let scopeToken = cacheService?.currentScopeToken()
        isSaving = true
        error = nil
        conflictSnapshot = nil
        lastSaveOutcome = nil
        pendingMutation = effective
        defer {
            if generation == mutationGeneration { isSaving = false }
        }
        return await performSave(effective, generation: generation, scopeToken: scopeToken)
    }

    private func performSave(
        _ effective: VacationMutationRequest,
        generation: Int,
        scopeToken: String?
    ) async -> VacationSaveOutcome {
        do {
            let mutated = try await apiClient.mutateVacation(effective)
            guard generation == mutationGeneration, scopeUnchanged(scopeToken) else {
                return .verificationPending(mutationId: effective.mutationId)
            }
            return await verifyPersisted(
                mutated: mutated,
                expectedRevision: effective.expectedRevision,
                mutationId: effective.mutationId,
                scopeToken: scopeToken,
                generation: generation
            )
        } catch let apiError as APIError {
            guard generation == mutationGeneration, scopeUnchanged(scopeToken) else {
                return .verificationPending(mutationId: effective.mutationId)
            }
            return await handleMutationError(apiError, request: effective, scopeToken: scopeToken, generation: generation)
        } catch {
            guard generation == mutationGeneration, scopeUnchanged(scopeToken) else {
                return .verificationPending(mutationId: effective.mutationId)
            }
            let apiError = APIError.network(error)
            return await handleMutationError(apiError, request: effective, scopeToken: scopeToken, generation: generation)
        }
    }

    private func rejectUnavailablePolicy() -> VacationSaveOutcome {
        let apiError = APIError(code: .vacationUnavailable, message: "Verified vacation policy is unavailable.", statusCode: 503)
        error = apiError
        let outcome = VacationSaveOutcome.rejected(code: apiError.code, message: apiError.message)
        lastSaveOutcome = outcome
        return outcome
    }

    private func recordPreflightConflict(_ confirmed: VacationSnapshot) -> VacationSaveOutcome {
        pendingMutation = nil
        conflictSnapshot = confirmed
        error = APIError(
            code: .conflict,
            message: "Vacation policy changed; review the latest verified revision before saving.",
            statusCode: 409,
            details: APIErrorDetails(currentRevision: confirmed.revision, snapshot: confirmed)
        )
        let outcome = VacationSaveOutcome.conflict(confirmed)
        lastSaveOutcome = outcome
        return outcome
    }

    @discardableResult
    public func retryPendingMutation() async -> VacationSaveOutcome {
        guard let pending = pendingMutation else {
            return .rejected(code: .conflict, message: "There is no pending vacation save to retry.")
        }
        return await save(pending)
    }

    public func clearPreview() {
        preview = nil
    }

    public func acknowledgeConflict() {
        conflictSnapshot = nil
    }

    public func resetForScopeChange() {
        activeRead?.cancel()
        activeRead = nil
        verifiedRead = nil
        loadRequestID += 1
        previewRequestID += 1
        mutationGeneration += 1
        snapshot = nil
        preview = nil
        conflictSnapshot = nil
        pendingMutation = nil
        lastSaveOutcome = nil
        error = nil
        isShowingCachedSnapshot = false
        isStale = false
        isLoading = false
        isRefreshing = false
        isSaving = false
        isPreviewing = false
        updatePlanningContext(at: nowProvider())
    }

    // MARK: - Internal helpers

    func applyVerifiedSnapshot(_ loaded: VacationSnapshot, cached: Bool) -> Bool {
        guard loaded.isValid else { return false }
        if let current = snapshot {
            if loaded.revision < current.revision { return false }
            if loaded.revision == current.revision, loaded.verifiedAt < current.verifiedAt { return false }
        }
        snapshot = loaded
        isShowingCachedSnapshot = cached
        isStale = cached
        let now = nowProvider()
        updatePlanningContext(at: now)
        verifiedRead = cached ? nil : (now, planningDate)
        return true
    }

    private func restoreCachedSnapshot() {
        guard let cached = cacheService?.getCachedSnapshot(),
              cacheService?.isCurrentScope(token: cached.generationToken) == true else {
            return
        }
        _ = applyVerifiedSnapshot(cached.snapshot, cached: true)
    }

    private func fetchSnapshot(requestID: Int) async {
        let scopeToken = cacheService?.currentScopeToken()
        if snapshot == nil { isLoading = true } else { isRefreshing = true }
        defer {
            if requestID == loadRequestID {
                isLoading = false
                isRefreshing = false
            }
        }
        do {
            let loaded = try await apiClient.getVacationSnapshot()
            guard requestID == loadRequestID, scopeUnchanged(scopeToken) else { return }
            guard loaded.isValid else {
                error = APIError.unknown("Verified vacation policy is invalid.", statusCode: nil)
                if snapshot != nil { isStale = true; isShowingCachedSnapshot = true }
                return
            }
            guard applyVerifiedSnapshot(loaded, cached: false) else { return }
            cacheService?.cache(loaded)
            error = nil
        } catch {
            guard requestID == loadRequestID, scopeUnchanged(scopeToken), !Task.isCancelled else { return }
            self.error = error as? APIError ?? APIError.network(error)
            if snapshot != nil {
                isStale = true
                isShowingCachedSnapshot = true
            } else {
                updatePlanningContext(at: nowProvider())
            }
        }
    }

    private func updatePlanningContext(at instant: Date) {
        let zone = snapshot?.planningZone ?? fallbackCalendar.timeZone
        let computed = VacationDates.planningDate(for: instant, in: zone)
        let date = computed.isEmpty ? planningDate : computed
        planningDate = date
        planningTimeZone = zone
        if let snapshot, snapshot.isValid {
            state = snapshot.state(on: date)
        } else {
            state = .off(planningDate: date, planningTimeZone: zone.identifier)
        }
    }

    private func nextPlanningMidnight(after instant: Date) -> Date {
        if let end = VacationDates.endOfDayExclusive(for: planningDate, in: planningTimeZone), end > instant {
            return end
        }
        return instant.addingTimeInterval(60)
    }

    private func scopeUnchanged(_ token: String?) -> Bool {
        guard let cacheService else { return true }
        return cacheService.isCurrentScope(token: token)
    }

    private func effectiveMutationRequest(for request: VacationMutationRequest) -> VacationMutationRequest {
        if let pending = pendingMutation, pending.matchesRequestPayload(request) {
            return pending
        }
        return request
    }

    private func reconcileDifferentPendingMutation(
        for request: VacationMutationRequest
    ) async -> VacationSaveOutcome? {
        guard let pending = pendingMutation, !pending.matchesRequestPayload(request) else { return nil }
        let scopeToken = cacheService?.currentScopeToken()
        let generation = mutationGeneration
        if let latest = try? await apiClient.getVacationSnapshot(),
           latest.isValid,
           generation == mutationGeneration,
           scopeUnchanged(scopeToken),
           latest.revision > pending.expectedRevision {
            guard applyVerifiedSnapshot(latest, cached: false) else {
                pendingMutation = nil
                return .conflict(snapshot)
            }
            cacheService?.cache(latest)
            pendingMutation = nil
            conflictSnapshot = latest
            let conflict = VacationSaveOutcome.conflict(latest)
            lastSaveOutcome = conflict
            return conflict
        }
        pendingMutation = nil
        return nil
    }

    private func verifyPersisted(
        mutated: VacationSnapshot,
        expectedRevision: Int,
        mutationId: String,
        scopeToken: String?,
        generation: Int
    ) async -> VacationSaveOutcome {
        guard generation == mutationGeneration, scopeUnchanged(scopeToken) else {
            return .verificationPending(mutationId: mutationId)
        }
        do {
            let readback = try await apiClient.getVacationSnapshot()
            guard generation == mutationGeneration, scopeUnchanged(scopeToken) else {
                return .verificationPending(mutationId: mutationId)
            }
            guard readback.isValid,
                  readback.revision > expectedRevision,
                  readback.revision >= mutated.revision else {
                error = APIError.unknown("Couldn’t confirm the vacation change was saved.", statusCode: nil)
                return .verificationPending(mutationId: mutationId)
            }
            if !applyVerifiedSnapshot(readback, cached: false) {
                pendingMutation = nil
                conflictSnapshot = snapshot
                let outcome = VacationSaveOutcome.conflict(snapshot)
                lastSaveOutcome = outcome
                return outcome
            }
            cacheService?.cache(readback)
            pendingMutation = nil
            conflictSnapshot = nil
            error = nil
            let outcome = VacationSaveOutcome.saved(readback)
            lastSaveOutcome = outcome
            return outcome
        } catch {
            guard generation == mutationGeneration, scopeUnchanged(scopeToken), !Task.isCancelled else {
                return .verificationPending(mutationId: mutationId)
            }
            self.error = error as? APIError ?? APIError.network(error)
            return .verificationPending(mutationId: mutationId)
        }
    }

    private func handleMutationError(
        _ apiError: APIError,
        request: VacationMutationRequest,
        scopeToken: String?,
        generation: Int
    ) async -> VacationSaveOutcome {
        switch apiError.code {
        case .validationError, .forbidden, .notFound, .weekInPast, .sessionConflict, .mealPlanningPaused:
            pendingMutation = nil
            error = apiError
            let outcome = VacationSaveOutcome.rejected(code: apiError.code, message: apiError.message)
            lastSaveOutcome = outcome
            return outcome
        case .conflict, .vacationPolicyConflict:
            return await handleConflict(apiError, request: request, scopeToken: scopeToken, generation: generation)
        default:
            return reconcileAmbiguousFailure(apiError, request: request)
        }
    }

    private func handleConflict(
        _ apiError: APIError,
        request: VacationMutationRequest,
        scopeToken: String?,
        generation: Int
    ) async -> VacationSaveOutcome {
        pendingMutation = nil
        error = apiError
        var latest = apiError.details?.snapshot
        if latest == nil || latest?.isValid != true {
            latest = try? await apiClient.getVacationSnapshot()
        }
        guard generation == mutationGeneration, scopeUnchanged(scopeToken) else {
            return .conflict(nil)
        }
        if let latest, latest.isValid {
            if applyVerifiedSnapshot(latest, cached: false) {
                cacheService?.cache(latest)
                conflictSnapshot = latest
                let outcome = VacationSaveOutcome.conflict(latest)
                lastSaveOutcome = outcome
                return outcome
            }
            if let current = snapshot {
                conflictSnapshot = current
                let outcome = VacationSaveOutcome.conflict(current)
                lastSaveOutcome = outcome
                return outcome
            }
        }
        conflictSnapshot = nil
        let outcome = VacationSaveOutcome.conflict(nil)
        lastSaveOutcome = outcome
        return outcome
    }

    private func reconcileAmbiguousFailure(
        _ apiError: APIError,
        request: VacationMutationRequest
    ) -> VacationSaveOutcome {
        error = apiError
        return .verificationPending(mutationId: request.mutationId)
    }
}
