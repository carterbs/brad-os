import Foundation

@MainActor
final class WatchOfflineWorkoutController {
    let localDeviceId: String
    let store: OfflineWorkoutStore
    let localMetadata: WatchOfflineLocalMetadataStore
    let healthExecutor: any WatchHealthEffectExecuting

    let now: () -> Date
    let calendar: Calendar
    let locale: Locale
    var transport: (any WatchOfflineTransport)?
    var state = WatchOfflineWorkoutState()
    var onStateChange: ((WatchOfflineWorkoutState) -> Void)?

    var legacyEquipmentCues: [String: [String: String]] = [:]
    var lastCompletedAttemptId: String?
    var reconciledHealthAttemptIds: Set<String> = []
    var inFlightSetIds: Set<String> = []
    var isStartingAttempt = false

    init(
        store: OfflineWorkoutStore,
        localMetadata: WatchOfflineLocalMetadataStore,
        healthExecutor: any WatchHealthEffectExecuting,
        localDeviceId: String,
        transport: (any WatchOfflineTransport)? = nil,
        now: @escaping () -> Date = Date.init,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) {
        self.store = store
        self.localMetadata = localMetadata
        self.healthExecutor = healthExecutor
        self.localDeviceId = localDeviceId
        self.transport = transport
        self.now = now
        self.calendar = calendar
        self.locale = locale
    }

    func attachTransport(_ transport: any WatchOfflineTransport) {
        self.transport = transport
    }

    func refresh() async {
        do {
            if await store.storageSchemaVersion() == nil {
                state.errorMessage = "Offline workout storage is unreadable and was preserved"
                publishState()
                return
            }
            let scope = await store.currentScope()
            let packages = try await store.cachedPackages()
            let attempts = try await store.attempts()
            state = try refreshedState(scope: scope, packages: packages, attempts: attempts)
            publishState()
        } catch {
            state.isLoading = false
            state.errorMessage = Self.safeMessage(for: error)
            publishState()
        }
    }

    private func refreshedState(
        scope: OfflineWorkoutScope?,
        packages: [OfflineWorkoutCachedPackage],
        attempts: [OfflineWorkoutAttemptSnapshot]
    ) throws -> WatchOfflineWorkoutState {
        let healthEffects = try loadHealthEffects(scope: scope)
        let peerDeviceId = try loadPeerDeviceId(scope: scope)
        let activeSnapshot = selectActiveAttempt(from: attempts)
        let activePackage = selectPackage(for: activeSnapshot, from: packages)
        let ownership = makeOwnershipDisplay(snapshot: activeSnapshot, watchDeviceId: localDeviceId)
        let activeHealth = activeSnapshot.flatMap { healthEffects[$0.attempt.attemptId] }
        let activeCues = loadActiveEquipmentCues(scope: scope, snapshot: activeSnapshot, package: activePackage)
        let completedDisplay = makeCompletedDisplay(attempts: attempts, healthEffects: healthEffects)
        return WatchOfflineWorkoutState(
            scope: scope,
            schedule: WatchOfflineScheduleBuilder.build(
                packages: deduplicatedPackages(packages, attempts: attempts),
                attempts: attempts,
                healthEffects: healthEffects,
                now: now(),
                calendar: calendar,
                locale: locale
            ),
            attempts: attempts,
            activeAttemptId: activeSnapshot?.attempt.attemptId,
            activeSnapshot: activeSnapshot,
            activePackage: activePackage,
            activeOwnership: ownership,
            activeSyncDisplay: WatchOfflineSyncDisplayBuilder.make(
                snapshot: activeSnapshot,
                healthEffect: activeHealth
            ),
                activeHealthDisplay: WatchHealthEffectDisplayBuilder.make(record: activeHealth),
                activeHealthEffect: activeHealth,
                healthEffects: healthEffects,
                activeEquipmentCues: activeCues,
            failedDraft: retainedDraft(state.failedDraft, activeSnapshot: activeSnapshot),
            conflicts: unresolvedConflicts(from: attempts),
            pendingForwardedOperations: loadMirrorOutbox(scope: scope),
            lastCompletedAttemptId: lastCompletedAttemptId,
            lastCompletedSyncDisplay: completedDisplay,
            lastSyncedAt: computeLastSyncedAt(packages: packages, attempts: attempts),
            phoneDeviceId: peerDeviceId,
            isPhoneReachable: transport?.isPhoneReachable ?? false,
            standaloneRestOperationId: try scope.flatMap {
                try localMetadata.standaloneRestOperationId(scopeId: $0.identifier)
            },
            isLoading: false,
            isSaving: state.isSaving,
            errorMessage: state.errorMessage,
            saveError: state.saveError,
                notice: state.notice,
                scopeQuarantinedNotice: state.scopeQuarantinedNotice,
                recoveryBranchNotice: ownership?.ownership == .recoveryBranch
                    ? "\(ownership?.headline ?? "Independent branch") · \(ownership?.warning ?? "")"
                    : nil
        )
    }

    func handleOfflineWatchMessage(_ message: [String: Any]) async -> [String: Any] {
        var handledAny = false
        var allSucceeded = true
        var combinedReply: [String: Any] = [:]

        if let data = message[WCMessageKey.offlinePackage] as? Data {
            let handled = await handlePackageData(data)
            handledAny = true
            allSucceeded = allSucceeded && handled
        }
        if let data = message[WCMessageKey.offlineHandoff] as? Data {
            let reply = await handleHandoffData(data)
            handledAny = true
            let succeeded = reply["received"] as? Bool == true
            allSucceeded = allSucceeded && succeeded
            combinedReply.merge(reply) { _, new in new }
        }
        if let data = message[WCMessageKey.offlineOperations] as? Data {
            let reply = await handleOperationsData(data)
            handledAny = true
            let succeeded = reply["received"] as? Bool == true
            allSucceeded = allSucceeded && succeeded
            combinedReply.merge(reply) { _, new in new }
        }
        if let data = message[WCMessageKey.offlineCustody] as? Data {
            let handled = await handleCustodyData(data)
            handledAny = true
            allSucceeded = allSucceeded && handled
        }
        if let data = message[WCMessageKey.offlineReceipts] as? Data {
            let handled = await handleReceiptsData(data)
            handledAny = true
            allSucceeded = allSucceeded && handled
        }

        guard handledAny else { return ["received": false] }
        await refresh()
        combinedReply["received"] = allSucceeded
        return combinedReply
    }

    func requestPackagePrefetch() async {
        guard let scope = await store.currentScope() else { return }
        await sendRestOrPackageRequest(scope: scope, snapshot: state.activeSnapshot, requestsPackageSync: true)
    }

    // Resend a dismissal with the next schedule request even if the phone already acknowledged the set.
    func sendRestOrPackageRequest(
        scope: OfflineWorkoutScope,
        snapshot: OfflineWorkoutAttemptSnapshot?,
        requestsPackageSync: Bool
    ) async {
        guard let transport else { return }
        let attempt = snapshot?.attempt
        let envelope = WatchOfflineOperationsEnvelope(
            scope: scope,
            senderDeviceId: localDeviceId,
            workoutId: attempt?.workoutId,
            attemptId: attempt?.attemptId,
            requestsPackageSync: requestsPackageSync,
            dismissedRestOperationId: attempt?.restDismissedOperationId
        )
        guard let data = WatchOfflineWireDecoder.encode(envelope) else { return }
        _ = await transport.sendDurable([WCMessageKey.offlineOperations: data])
    }

    func onConnectivityChanged() async {
        await reconcileHealthEffects()
        await refresh()
        // Send the active set and its deadline before waiting for the next schedule.
        await syncPendingOperations()
        await requestPackagePrefetch()
        await refresh()
    }

    func cacheLegacyEquipmentCues(from context: WatchWorkoutContext) {
        guard let workoutId = context.workoutId else { return }
        var cues: [String: String] = [:]
        for exercise in context.exercises {
            if let cue = WatchEquipmentCueFormatter.normalizedCue(exercise.equipmentCue) {
                cues[exercise.exerciseId] = cue
            }
        }
        legacyEquipmentCues[workoutId] = cues
        if let scope = state.scope {
            _ = try? localMetadata.cacheEquipmentCues(
                cues,
                scopeId: scope.identifier,
                workoutId: workoutId
            )
        }
        if let activeSnapshot = state.activeSnapshot,
           activeSnapshot.attempt.workoutId == workoutId {
            state.activeEquipmentCues = cues
            publishState()
        }
    }

    func equipmentCue(forExerciseId exerciseId: String) -> String? {
        let workoutId = state.activeSnapshot?.attempt.workoutId
            ?? state.activePackage?.workoutId
            ?? state.schedule.first?.cached.package.workoutId
        guard let workoutId else { return nil }
        return state.activeEquipmentCues[exerciseId] ?? legacyEquipmentCues[workoutId]?[exerciseId]
    }

    func equipmentCue(forExerciseId exerciseId: String, workoutId: String) -> String? {
        if state.activeSnapshot?.attempt.workoutId == workoutId,
           let activeCue = state.activeEquipmentCues[exerciseId] {
            return activeCue
        }
        if let scope = state.scope,
           let stored = try? localMetadata.equipmentCues(
               scopeId: scope.identifier,
               workoutId: workoutId
           ),
           let cue = stored[exerciseId] {
            return cue
        }
        return legacyEquipmentCues[workoutId]?[exerciseId]
    }

    func publishState() {
        onStateChange?(state)
    }

    private func handlePackageData(_ data: Data) async -> Bool {
        guard let batch = WatchOfflineWireDecoder.packages(from: data), !batch.packages.isEmpty else {
            state.errorMessage = "Plan unavailable · Refresh on iPhone"
            return false
        }
        var storedCount = 0
        var lastError: String?
        for package in batch.packages {
            do {
                try package.validate()
                let activation = try await activateScopeIfNeeded(package.sourceScope)
                if activation?.quarantinedPreviousScope == true {
                    state.scopeQuarantinedNotice = "Previous offline data is saved separately until you switch back"
                }
                _ = try await store.storePackage(
                    package,
                    verifiedAt: batch.verifiedAt ?? now()
                )
                storedCount += 1
                if let sender = batch.senderDeviceId {
                    try? localMetadata.recordPeerDeviceId(
                        sender,
                        scopeId: package.sourceScope.identifier
                    )
                }
            } catch {
                lastError = Self.safeMessage(for: error)
            }
        }
        if storedCount > 0 {
            state.errorMessage = nil
            state.notice = "Available offline"
        } else if let lastError {
            state.errorMessage = lastError
        }
        return storedCount > 0
    }

    private func activateScopeIfNeeded(
        _ scope: OfflineWorkoutScope
    ) async throws -> OfflineWorkoutScopeActivationResult? {
        let current = await store.currentScope()
        guard current != scope else { return nil }
        return try await store.activate(scope: scope)
    }

    private func loadHealthEffects(
        scope: OfflineWorkoutScope?
    ) throws -> [String: WatchHealthEffectRecord] {
        guard let scope else { return [:] }
        return try localMetadata.allHealthEffects(scopeId: scope.identifier)
    }

    private func loadPeerDeviceId(scope: OfflineWorkoutScope?) throws -> String? {
        guard let scope else { return nil }
        return try localMetadata.peerDeviceId(scopeId: scope.identifier)
    }

    private func loadMirrorOutbox(
        scope: OfflineWorkoutScope?
    ) -> [WatchMirrorOutboxEntry] {
        guard let scope,
              let outbox = try? localMetadata.allMirrorOutbox(scopeId: scope.identifier) else {
            return []
        }
        return outbox.values.flatMap { $0 }.sorted { lhs, rhs in
            if lhs.operation.attemptId != rhs.operation.attemptId {
                return lhs.operation.attemptId < rhs.operation.attemptId
            }
            return lhs.operation.localSequence < rhs.operation.localSequence
        }
    }

    private func loadActiveEquipmentCues(
        scope: OfflineWorkoutScope?,
        snapshot: OfflineWorkoutAttemptSnapshot?,
        package: OfflineWorkoutPackage?
    ) -> [String: String] {
        guard let workoutId = snapshot?.attempt.workoutId ?? package?.workoutId else { return [:] }
        var cues: [String: String] = [:]
        if let scope,
           let stored = try? localMetadata.equipmentCues(
               scopeId: scope.identifier,
               workoutId: workoutId
           ) {
            cues.merge(stored) { _, storedCue in storedCue }
        }
        if let legacy = legacyEquipmentCues[workoutId] {
            cues.merge(legacy) { _, newCue in newCue }
        }
        return cues
    }

    private func selectActiveAttempt(
        from attempts: [OfflineWorkoutAttemptSnapshot]
    ) -> OfflineWorkoutAttemptSnapshot? {
        let active = attempts.filter { $0.attempt.status == .active }
        let localWriters = active.filter {
            $0.custody.ownerDeviceId == localDeviceId
                && $0.custody.state == .active
                && $0.custody.writerGeneration == $0.attempt.writerGeneration
        }
        return (localWriters.isEmpty ? active : localWriters)
            .sorted { $0.attempt.startedAt > $1.attempt.startedAt }
            .first
    }

    private func selectPackage(
        for snapshot: OfflineWorkoutAttemptSnapshot?,
        from packages: [OfflineWorkoutCachedPackage]
    ) -> OfflineWorkoutPackage? {
        guard let snapshot else { return nil }
        if let exact = packages.first(where: { $0.package.packageId == snapshot.attempt.packageId }) {
            return exact.package
        }
        return packages
            .filter { $0.package.workoutId == snapshot.attempt.workoutId }
            .sorted { $0.verifiedAt > $1.verifiedAt }
            .first?
            .package
    }

    private func deduplicatedPackages(
        _ packages: [OfflineWorkoutCachedPackage],
        attempts: [OfflineWorkoutAttemptSnapshot]
    ) -> [OfflineWorkoutCachedPackage] {
        let attemptsByPackageId = Dictionary(
            grouping: attempts.filter { $0.attempt.status != .superseded },
            by: { $0.attempt.packageId }
        )
        let grouped = Dictionary(grouping: packages, by: { $0.package.workoutId })
        return grouped.values.compactMap { candidates in
            let needed = candidates.filter { attemptsByPackageId[$0.package.packageId] != nil }
            if let neededFirst = needed.sorted(by: { $0.verifiedAt > $1.verifiedAt }).first {
                return neededFirst
            }
            return candidates.sorted { lhs, rhs in
                if lhs.verifiedAt != rhs.verifiedAt { return lhs.verifiedAt > rhs.verifiedAt }
                return lhs.package.packageId < rhs.package.packageId
            }.first
        }
    }

    private func unresolvedConflicts(
        from attempts: [OfflineWorkoutAttemptSnapshot]
    ) -> [OfflineWorkoutConflict] {
        var byId: [String: OfflineWorkoutConflict] = [:]
        for attempt in attempts {
            for conflict in attempt.conflicts where conflict.resolvedAt == nil {
                byId[conflict.conflictId] = conflict
            }
        }
        return Array(byId.values).sorted { lhs, rhs in
            if lhs.detectedAt != rhs.detectedAt { return lhs.detectedAt < rhs.detectedAt }
            return lhs.conflictId < rhs.conflictId
        }
    }

    private func computeLastSyncedAt(
        packages: [OfflineWorkoutCachedPackage],
        attempts: [OfflineWorkoutAttemptSnapshot]
    ) -> Date? {
        let packageDates = packages.map(\.verifiedAt)
        let receiptDates = attempts
            .flatMap(\.receipts)
            .filter { $0.status == .accepted }
            .compactMap(\.acceptedAt)
        return (packageDates + receiptDates).max()
    }

    private func makeCompletedDisplay(
        attempts: [OfflineWorkoutAttemptSnapshot],
        healthEffects: [String: WatchHealthEffectRecord]
    ) -> WatchOfflineSyncDisplay? {
        guard let attemptId = lastCompletedAttemptId,
              let snapshot = attempts.first(where: { $0.attempt.attemptId == attemptId }) else {
            return nil
        }
        return WatchOfflineSyncDisplayBuilder.make(
            snapshot: snapshot,
            healthEffect: healthEffects[attemptId]
        )
    }

    private func retainedDraft(
        _ draft: WatchSetDraft?,
        activeSnapshot: OfflineWorkoutAttemptSnapshot?
    ) -> WatchSetDraft? {
        guard let draft,
              let activeSnapshot,
              activeSnapshot.attempt.attemptId == draft.attemptId,
              activeSnapshot.projection.set(withId: draft.setId)?.status == .pending else {
            return nil
        }
        return draft
    }

    private func makeOwnershipDisplay(
        snapshot: OfflineWorkoutAttemptSnapshot?,
        watchDeviceId: String
    ) -> WatchOfflineOwnershipDisplay? {
        guard let snapshot else { return nil }
        return WatchOfflineOwnershipBuilder.make(snapshot: snapshot, watchDeviceId: watchDeviceId)
    }

    static func safeMessage(for error: Error) -> String {
        if let storeError = error as? OfflineWorkoutStoreError {
            switch storeError {
            case .packageUnavailable:
                return "Not downloaded for offline use"
            case .stalePackageConfirmationRequired:
                return "Saved plan requires confirmation"
            case .remainingSetsUnconfirmed:
                return "Confirm remaining sets to finish"
            case .notWriter:
                return "Read only · Continue on iPhone"
            case .attemptCompleted:
                return "Workout finished"
            default:
                return storeError.localizedDescription
            }
        }
        if let metadataError = error as? WatchOfflineLocalMetadataError {
            return metadataError.localizedDescription
        }
        return "Offline workout operation failed"
    }
}
