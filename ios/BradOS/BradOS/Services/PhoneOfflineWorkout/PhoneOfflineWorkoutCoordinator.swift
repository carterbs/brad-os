import Combine
import Foundation
import BradOSCore

enum PhoneOfflineWorkoutCoordinatorError: Error, LocalizedError, Equatable {
    case noActiveAttempt(String)
    case noCachedPackage(String)
    case scopeUnavailable
    case exerciseNotFound(String)
    case noPendingSet(String)

    var errorDescription: String? {
        switch self {
        case .noActiveAttempt(let workoutId):
            return "No local workout is active for \(workoutId)."
        case .noCachedPackage(let workoutId):
            return "Not downloaded for offline use: \(workoutId)."
        case .scopeUnavailable:
            return "Offline workout storage is unavailable for this installation."
        case .exerciseNotFound(let exerciseId):
            return "Exercise not found in the prepared workout: \(exerciseId)."
        case .noPendingSet(let exerciseId):
            return "No pending set can be removed from \(exerciseId)."
        }
    }
}

enum PhoneOfflineWorkoutSyncStatus: Equatable, Sendable {
    case savedLocally
    case syncPending
    case synced
    case needsReview
}

@MainActor
final class PhoneOfflineWorkoutCoordinator: ObservableObject, WatchOfflineWorkoutMessageHandling {
    @Published var connectedWatchId: String?
    @Published var activeScope: OfflineWorkoutScope?
    @Published private(set) var attemptsByWorkoutId: [String: [OfflineWorkoutAttemptSnapshot]] = [:]
    @Published private(set) var packagesByWorkoutId: [String: OfflineWorkoutCachedPackage] = [:]
    @Published private(set) var packagesByPackageId: [String: OfflineWorkoutCachedPackage] = [:]
    @Published private(set) var serverPackagesByPackageId: [String: ServerOfflineWorkoutPackage] = [:]
    @Published private(set) var historyOverlay: [OfflineWorkoutHistoryOverlayEntry] = []
    @Published private(set) var unresolvedConflicts: [OfflineWorkoutConflict] = []
    @Published private(set) var legacyDraftsByWorkoutId: [String: OfflineWorkoutLegacyDraft] = [:]
    @Published var healthEffectsByAttemptId: [String: PhoneWorkoutHealthEffect] = [:]
    @Published var isSyncing = false
    @Published private(set) var lastSuccessfulSyncAt: Date?
    @Published var lastErrorMessage: String?
    @Published private(set) var scopeNotice: String?

    let store: OfflineWorkoutStore
    let apiClient: any OfflineWorkoutAPIClientProtocol
    let preparedPackageStore: ServerPreparedPackageStore
    let healthRecorder: any PhoneWorkoutHealthRecording
    let healthEffectStore: PhoneWorkoutHealthEffectStore
    let localDeviceId: String
    let nowProvider: @MainActor () -> Date
    let automaticallyRetries: Bool
    private(set) var watchController: WatchWorkoutService?
    var replayRetryTask: Task<Void, Never>?
    var isReplayInFlight = false
    var pendingHandoffTransfer: OfflineWorkoutHandoffTransfer?
    private var isPrefetching = false
    var restTimer: RestTimerManager?
    var liveActivityPublisher: (any WorkoutLiveActivityPublishing)?
    private var presentedProjection: OfflineWorkoutAttemptProjection?

    init(
        store: OfflineWorkoutStore,
        apiClient: any OfflineWorkoutAPIClientProtocol,
        preparedPackageStore: ServerPreparedPackageStore,
        healthRecorder: any PhoneWorkoutHealthRecording,
        healthEffectStore: PhoneWorkoutHealthEffectStore,
        watchController: WatchWorkoutService? = nil,
        localDeviceId: String,
        nowProvider: @escaping @MainActor () -> Date = { Date() },
        automaticallyRetries: Bool = true
    ) {
        self.store = store
        self.apiClient = apiClient
        self.preparedPackageStore = preparedPackageStore
        self.healthRecorder = healthRecorder
        self.healthEffectStore = healthEffectStore
        self.watchController = watchController
        self.localDeviceId = localDeviceId
        self.nowProvider = nowProvider
        self.automaticallyRetries = automaticallyRetries
        attachWatchController(watchController)
    }

    func attachWatchController(_ controller: WatchWorkoutService?) {
        watchController = controller
        controller?.offlineWorkoutMessageHandler = self
        controller?.onWatchReachable = { [weak self] in
            Task { @MainActor in
                await self?.handleWatchReachable()
            }
        }
        controller?.onWatchPairingChanged = { [weak self] isPaired in
            guard isPaired else { return }
            Task { @MainActor in
                await self?.handleWatchPairingChanged()
            }
        }
    }

    // MARK: - Scope and lifecycle

    func bootstrap(apiBaseURL: URL) async {
        await activateCurrentScope(apiBaseURL: apiBaseURL)
        await refreshFromStore()
        await restorePendingHandoffIfNeeded()
        if let transfer = pendingHandoffTransfer {
            await resendPendingHandoff(transfer)
        }
        resendPackagesToWatch()
        await processPendingHealthEffects()
    }

    func activateCurrentScope(apiBaseURL: URL) async {
        guard let scope = OfflineWorkoutPhoneScopeFactory.makeScope(apiBaseURL: apiBaseURL) else {
            lastErrorMessage = PhoneOfflineWorkoutCoordinatorError.scopeUnavailable.localizedDescription
            return
        }
        await activate(scope: scope)
    }

    func activate(scope: OfflineWorkoutScope) async {
        do {
            if let currentScope = activeScope, currentScope != scope {
                connectedWatchId = nil
                pendingHandoffTransfer = nil
            }
            let result = try await store.activate(scope: scope)
            activeScope = result.activeScope
            scopeNotice = result.quarantinedPreviousScope
                ? "Earlier offline workouts are kept for their original environment."
                : nil
            await refreshFromStore()
        } catch {
            recordError(error)
        }
    }

    func handleForeground(apiBaseURL: URL) async {
        // Retry starting an activity that iOS may have refused while the phone was locked.
        if presentedProjection?.status == .active { presentedProjection = nil }
        await activateCurrentScope(apiBaseURL: apiBaseURL)
        await refreshFromStore()
        await restorePendingHandoffIfNeeded()
        if let transfer = pendingHandoffTransfer {
            await resendPendingHandoff(transfer)
        }
        resendPackagesToWatch()
        await processPendingHealthEffects()
        await replayPending()
    }

    func handleBackground() {
        replayRetryTask?.cancel()
        replayRetryTask = nil
    }

    func clearScopeNotice() {
        scopeNotice = nil
    }

    // MARK: - Store read model

    func refreshFromStore() async {
        do {
            guard let scope = await store.currentScope() else {
                clearPublishedState()
                if await store.recoveryData() != nil {
                    lastErrorMessage = OfflineWorkoutStoreError.corruptStorage.localizedDescription
                }
                return
            }
            activeScope = scope
            let cachedPackages = try await store.cachedPackages()
            let overlay = try await store.historyOverlay(includeSynced: false)
            let conflicts = try await store.conflicts()
            let drafts = try await store.legacyDrafts()
            let attempts = try await store.attempts()

            packagesByWorkoutId = latestPackagesByWorkoutId(cachedPackages)
            packagesByPackageId = Dictionary(
                uniqueKeysWithValues: cachedPackages.map { ($0.package.packageId, $0) }
            )
            serverPackagesByPackageId = loadServerPackages(
                cachedPackages: cachedPackages,
                attempts: attempts,
                scope: scope
            )
            attemptsByWorkoutId = Dictionary(grouping: attempts, by: { $0.attempt.workoutId })
            historyOverlay = overlay
            unresolvedConflicts = conflicts.filter { $0.resolvedAt == nil }
            legacyDraftsByWorkoutId = Dictionary(
                uniqueKeysWithValues: drafts.filter { $0.resolvedAt == nil }.map { ($0.workoutId, $0) }
            )
            healthEffectsByAttemptId = loadHealthEffects(scopeId: scope.identifier)
            lastSuccessfulSyncAt = attempts
                .flatMap { $0.receipts.compactMap(\.acceptedAt) }
                .max()
            reconcilePresentation(attempts)
        } catch {
            recordError(error)
        }
    }

    /// Watch actions must drive the same timer and Live Activity even with no workout view mounted.
    private func reconcilePresentation(_ attempts: [OfflineWorkoutAttemptSnapshot]) {
        guard let restTimer else { return }
        let active = attempts.filter { $0.attempt.status == .active }
            .max { $0.attempt.startedAt < $1.attempt.startedAt }
        let previous = attempts.first { $0.attempt.attemptId == presentedProjection?.attemptId }
        guard let snapshot = active ?? previous, snapshot.projection != presentedProjection,
              let workout = workoutForDisplay(workoutId: snapshot.attempt.workoutId) else { return }
        presentedProjection = snapshot.projection
        restTimer.reconcileOfflineRest(snapshot.projection)
        liveActivityPublisher?.scheduleReconciliation(
            workout: workout,
            restTimerSnapshot: restTimer.latestSnapshot,
            verifiedAt: nowProvider()
        )
    }

    func activeAttempt(forWorkoutId workoutId: String) -> OfflineWorkoutAttemptSnapshot? {
        attemptsByWorkoutId[workoutId]?
            .filter { $0.attempt.status == .active }
            .sorted { $0.attempt.startedAt > $1.attempt.startedAt }
            .first
    }

    func latestAttempt(forWorkoutId workoutId: String) -> OfflineWorkoutAttemptSnapshot? {
        if let active = activeAttempt(forWorkoutId: workoutId) {
            return active
        }
        return attemptsByWorkoutId[workoutId]?
            .filter { $0.attempt.status != .superseded }
            .sorted { lhs, rhs in
                if lhs.attempt.updatedAt != rhs.attempt.updatedAt {
                    return lhs.attempt.updatedAt > rhs.attempt.updatedAt
                }
                return lhs.attempt.attemptId < rhs.attempt.attemptId
            }
            .first
    }

    func workoutForDisplay(workoutId: String) -> Workout? {
        let snapshot = latestAttempt(forWorkoutId: workoutId)
        let package = snapshot.flatMap { packagesByPackageId[$0.attempt.packageId]?.package }
            ?? packagesByWorkoutId[workoutId]?.package
        guard let package else { return nil }
        let rawPackage = serverPackagesByPackageId[package.packageId]
        if let snapshot {
            return OfflineWorkoutWorkoutMapper.workout(
                from: snapshot,
                package: package,
                planDayName: rawPackage?.planDayName,
                durationWeeks: rawPackage?.durationWeeks
            )
        }
        return OfflineWorkoutWorkoutMapper.pendingWorkout(
            from: package,
            planDayName: rawPackage?.planDayName,
            durationWeeks: rawPackage?.durationWeeks
        )
    }

    var pendingWorkoutOverlays: [Workout] {
        attemptsByWorkoutId.keys.compactMap { workoutId in
            guard let snapshot = latestAttempt(forWorkoutId: workoutId),
                  !snapshot.isFullySynced else { return nil }
            return workoutForDisplay(workoutId: workoutId)
        }
    }

    func packageFreshness(forWorkoutId workoutId: String) -> OfflineWorkoutPackageFreshness? {
        packagesByWorkoutId[workoutId]?.freshness(at: nowProvider())
    }

    func syncStatus(for snapshot: OfflineWorkoutAttemptSnapshot) -> PhoneOfflineWorkoutSyncStatus {
        if !snapshot.unresolvedConflicts.isEmpty { return .needsReview }
        if snapshot.isFullySynced { return .synced }
        if !snapshot.pendingServerOperationIds.isEmpty { return .syncPending }
        return .savedLocally
    }

    func legacyDraft(forWorkoutId workoutId: String) -> OfflineWorkoutLegacyDraft? {
        legacyDraftsByWorkoutId[workoutId]
    }

    func healthEffect(forAttemptId attemptId: String) -> PhoneWorkoutHealthEffect? {
        healthEffectsByAttemptId[attemptId]
    }

    // MARK: - Prefetch

    func prefetchUpcomingWorkouts(
        now: Date = Date(),
        calendar: Calendar = .current
    ) async {
        guard !isPrefetching else { return }
        isPrefetching = true
        defer { isPrefetching = false }
        guard let scope = await store.currentScope(), activeScope == nil || activeScope == scope else {
            lastErrorMessage = PhoneOfflineWorkoutCoordinatorError.scopeUnavailable.localizedDescription
            return
        }
        await refreshFromStore()
        let startDate = localDateString(now, calendar: calendar)
        let end = calendar.date(byAdding: .day, value: 14, to: now) ?? now
        let endDate = localDateString(end, calendar: calendar)
        do {
            let schedule = try await apiClient.getOfflineWorkoutSchedule(
                startDate: startDate,
                endDate: endDate
            )
            let previousPackages = try await store.cachedPackages()
            let previousPackageIds = Set(previousPackages.map { $0.package.packageId })
            var preparedPackageIds = Set<String>()
            var failedWorkoutIds = Set<String>()
            var firstFailure: Error?
            for workout in schedule
            where workout.status == .pending && workout.vacationPause == nil
                && activeAttempt(forWorkoutId: workout.id) == nil {
                do {
                    let prepared = try await prepareAndCache(
                        workoutId: workout.id,
                        timeZone: calendar.timeZone.identifier,
                        scope: scope
                    )
                    preparedPackageIds.insert(prepared.package.packageId)
                    sendPackageToWatch(prepared.package)
                } catch {
                    failedWorkoutIds.insert(workout.id)
                    firstFailure = firstFailure ?? error
                }
            }
            let attemptPackageIds = Set(try await store.attempts()
                .filter { $0.attempt.status != .superseded }
                .map { $0.attempt.packageId })
            let retainedFailedPackageIds = Set(previousPackages
                .filter { failedWorkoutIds.contains($0.package.workoutId) }
                .map { $0.package.packageId })
            let keepPackageIds = preparedPackageIds
                .union(attemptPackageIds)
                .union(retainedFailedPackageIds)
            for packageId in previousPackageIds where !keepPackageIds.contains(packageId) {
                try? await store.evictPackage(packageId: packageId)
            }
            try await prunePreparedPackageCache(scope: scope)
            await refreshFromStore()
            if let firstFailure {
                recordError(firstFailure)
            } else {
                lastErrorMessage = nil
            }
        } catch {
            recordError(error)
        }
    }

    func prepareAndCache(
        workoutId: String,
        timeZone: String,
        scope: OfflineWorkoutScope
    ) async throws -> PreparedOfflineWorkout {
        let fetched = try await apiClient.prepareOfflineWorkout(
            id: workoutId,
            timeZone: timeZone,
            scope: scope
        )
        let prepared = try reusablePackage(for: fetched, scope: scope) ?? fetched
        try preparedPackageStore.save(prepared.serverPackage, scope: scope)
        _ = try await store.storePackage(prepared.package)
        return prepared
    }

    // Preparation changes the ID even for identical contents. Reuse today's
    // version so repeated foreground refreshes don't grow both device caches.
    private func reusablePackage(
        for fetched: PreparedOfflineWorkout,
        scope: OfflineWorkoutScope
    ) throws -> PreparedOfflineWorkout? {
        let incoming = fetched.serverPackage
        guard let cached = packagesByWorkoutId[incoming.workoutId],
              let previous = serverPackagesByPackageId[cached.package.packageId],
              cached.package.sourceScope == scope,
              previous.sourceRevision == incoming.sourceRevision,
              previous.timeZone == incoming.timeZone,
              previous.generatedAt <= incoming.generatedAt,
              incoming.generatedAt.timeIntervalSince(previous.generatedAt) < 86_400,
              previous.expiresAt > incoming.generatedAt else { return nil }
        return try ServerOfflineWorkoutMapper.prepare(.init(package: previous), scope: scope)
    }

    private func prunePreparedPackageCache(scope: OfflineWorkoutScope) async throws {
        let cached = try await store.cachedPackages()
        let attempts = try await store.attempts()
        let cachedIds = Set(cached.map { $0.package.packageId })
        let attemptIds = Set(attempts
            .filter { $0.attempt.status != .superseded }
            .map { $0.attempt.packageId })
        try preparedPackageStore.prune(
            keepingPackageIds: cachedIds.union(attemptIds), scope: scope, at: nowProvider()
        )
    }

    private func latestPackagesByWorkoutId(
        _ packages: [OfflineWorkoutCachedPackage]
    ) -> [String: OfflineWorkoutCachedPackage] {
        var result: [String: OfflineWorkoutCachedPackage] = [:]
        for package in packages {
            let workoutId = package.package.workoutId
            if let existing = result[workoutId], existing.verifiedAt >= package.verifiedAt {
                continue
            }
            result[workoutId] = package
        }
        return result
    }

    private func loadServerPackages(
        cachedPackages: [OfflineWorkoutCachedPackage],
        attempts: [OfflineWorkoutAttemptSnapshot],
        scope: OfflineWorkoutScope
    ) -> [String: ServerOfflineWorkoutPackage] {
        var packageRefs: [String: String] = [:]
        for cached in cachedPackages {
            packageRefs[cached.package.packageId] = cached.package.workoutId
        }
        for attempt in attempts where attempt.attempt.status != .superseded {
            packageRefs[attempt.attempt.packageId] = attempt.attempt.workoutId
        }
        return (try? preparedPackageStore.packages(matching: packageRefs, scope: scope)) ?? [:]
    }

    func loadHealthEffects(scopeId: String) -> [String: PhoneWorkoutHealthEffect] {
        guard let effects = try? healthEffectStore.allEffects() else { return [:] }
        var result: [String: PhoneWorkoutHealthEffect] = [:]
        for effect in effects where effect.scopeId == scopeId {
            result[effect.attemptId] = effect
        }
        return result
    }

    private func clearPublishedState() {
        connectedWatchId = nil
        activeScope = nil
        attemptsByWorkoutId = [:]
        packagesByWorkoutId = [:]
        packagesByPackageId = [:]
        serverPackagesByPackageId = [:]
        historyOverlay = []
        unresolvedConflicts = []
        legacyDraftsByWorkoutId = [:]
        healthEffectsByAttemptId = [:]
    }

    func recordError(_ error: Error) {
        lastErrorMessage = error.localizedDescription
    }

    private func localDateString(_ date: Date, calendar: Calendar) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(
            format: "%04d-%02d-%02d",
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0
        )
    }
}
