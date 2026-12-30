import Foundation

extension WatchOfflineWorkoutController {
    func beginHealthEffectIfNeeded(
        for snapshot: OfflineWorkoutAttemptSnapshot,
        ownsHealth: Bool
    ) async {
        guard ownsHealth,
              !hasCompetingAttempt(for: snapshot),
              let scope = await store.currentScope() else { return }
        if let existing = try? localMetadata.healthEffect(
            scopeId: scope.identifier,
            attemptId: snapshot.attempt.attemptId
        ) {
            guard shouldRestartHealth(existing, snapshot: snapshot) else { return }
        }
        var record = WatchHealthEffectRecord(
            attemptId: snapshot.attempt.attemptId,
            workoutId: snapshot.attempt.workoutId,
            stage: .startPending,
            startedAt: snapshot.attempt.startedAt,
            endedAt: snapshot.attempt.endedAt,
            retryCount: existingRetryCount(snapshot: snapshot, scope: scope),
            requiresManualRetry: false,
            lastErrorCategory: nil,
            updatedAt: now()
        )
        guard saveHealthRecord(record, scope: scope) else { return }
        guard await resolveHealthAuthorization(record: &record, scope: scope) else { return }
        if await healthExecutor.hasRecordedWorkout(workoutId: snapshot.attempt.workoutId) {
            record.stage = .completed
            record.updatedAt = now()
            _ = saveHealthRecord(record, scope: scope)
            reconciledHealthAttemptIds.insert(snapshot.attempt.attemptId)
            return
        }
        do {
            try await healthExecutor.startWorkout(
                workoutId: snapshot.attempt.workoutId,
                startedAt: snapshot.attempt.startedAt
            )
            record.stage = .active
            record.lastErrorCategory = nil
            record.requiresManualRetry = false
            record.updatedAt = now()
            _ = saveHealthRecord(record, scope: scope)
        } catch {
            applyHealthFailure(error, to: &record, scope: scope)
        }
        reconciledHealthAttemptIds.insert(snapshot.attempt.attemptId)
    }

    func finishHealthEffectIfNeeded(for snapshot: OfflineWorkoutAttemptSnapshot) async {
        guard snapshot.attempt.startedByDeviceId == localDeviceId,
              !hasCompetingAttempt(for: snapshot),
              let scope = await store.currentScope() else { return }
        let attemptId = snapshot.attempt.attemptId
        if var existing = try? localMetadata.healthEffect(
            scopeId: scope.identifier,
            attemptId: attemptId
        ) {
            if existing.stage == .completed { return }
            if existing.stage == .denied || existing.stage == .unavailable {
                if existing.endedAt == nil {
                    existing.endedAt = snapshot.attempt.endedAt ?? now()
                    existing.updatedAt = now()
                    _ = saveHealthRecord(existing, scope: scope)
                }
                return
            }
            await finishExistingHealthEffect(
                &existing,
                snapshot: snapshot,
                scope: scope
            )
            reconciledHealthAttemptIds.insert(attemptId)
            return
        }
        var record = WatchHealthEffectRecord(
            attemptId: attemptId,
            workoutId: snapshot.attempt.workoutId,
            stage: .finishPending,
            startedAt: snapshot.attempt.startedAt,
            endedAt: snapshot.attempt.endedAt ?? now(),
            retryCount: 0,
            requiresManualRetry: false,
            lastErrorCategory: nil,
            updatedAt: now()
        )
        guard saveHealthRecord(record, scope: scope) else { return }
        await runFinish(record: &record, snapshot: snapshot, scope: scope)
        reconciledHealthAttemptIds.insert(attemptId)
    }

    func retryHealthEffect(attemptId: String) async {
        guard let snapshot = try? await store.attemptSnapshot(attemptId: attemptId),
              snapshot.attempt.startedByDeviceId == localDeviceId,
              !hasCompetingAttempt(for: snapshot),
              let scope = await store.currentScope() else { return }
        let existing = try? localMetadata.healthEffect(
            scopeId: scope.identifier,
            attemptId: attemptId
        )
        if existing?.stage == .completed || existing?.stage == .unavailable {
            await refresh()
            return
        }
        if snapshot.attempt.status == .active {
            await retryActiveHealth(snapshot: snapshot, existing: existing, scope: scope)
        } else {
            await retryCompletedHealth(snapshot: snapshot, existing: existing, scope: scope)
        }
        reconciledHealthAttemptIds.insert(attemptId)
        await refresh()
    }

    func reconcileHealthEffects() async {
        guard let scope = await store.currentScope() else { return }
        guard let attempts = try? await store.attempts() else { return }
        for attempt in attempts where attempt.attempt.startedByDeviceId == localDeviceId
            && (attempt.attempt.status == .active
                || attempt.attempt.status == .completedLocally
                || attempt.attempt.status == .completedSynced) {
            let attemptId = attempt.attempt.attemptId
            guard !reconciledHealthAttemptIds.contains(attemptId) else { continue }
            let hasCompeting = attempts.contains { candidate in
                candidate.attempt.attemptId != attemptId
                    && candidate.attempt.workoutId == attempt.attempt.workoutId
                    && candidate.attempt.status != .superseded
            }
            guard !hasCompeting else { continue }
            let record = try? localMetadata.healthEffect(
                scopeId: scope.identifier,
                attemptId: attemptId
            )
            if attempt.attempt.status == .active {
                await reconcileActiveHealth(attempt, record: record, scope: scope)
            } else if attempt.attempt.status == .completedLocally
                        || attempt.attempt.status == .completedSynced {
                await reconcileCompletedHealth(attempt, record: record, scope: scope)
            }
        }
    }
}

private extension WatchOfflineWorkoutController {
    func shouldRestartHealth(
        _ record: WatchHealthEffectRecord,
        snapshot: OfflineWorkoutAttemptSnapshot
    ) -> Bool {
        switch record.stage {
        case .completed, .denied, .unavailable:
            return false
        case .active:
            return !healthExecutor.isSessionActive(workoutId: snapshot.attempt.workoutId)
        case .startPending:
            return !healthExecutor.isSessionActive(workoutId: snapshot.attempt.workoutId)
        case .finishPending:
            return snapshot.attempt.status == .active
        case .failed:
            return !record.requiresManualRetry
        }
    }

    func existingRetryCount(
        snapshot: OfflineWorkoutAttemptSnapshot,
        scope: OfflineWorkoutScope
    ) -> Int {
        (try? localMetadata.healthEffect(
            scopeId: scope.identifier,
            attemptId: snapshot.attempt.attemptId
        ))?.retryCount ?? 0
    }

    func hasCompetingAttempt(for snapshot: OfflineWorkoutAttemptSnapshot) -> Bool {
        state.attempts.contains { candidate in
            candidate.attempt.attemptId != snapshot.attempt.attemptId
                && candidate.attempt.workoutId == snapshot.attempt.workoutId
                && candidate.attempt.status != .superseded
        }
    }

    @discardableResult
    func saveHealthRecord(
        _ record: WatchHealthEffectRecord,
        scope: OfflineWorkoutScope
    ) -> Bool {
        do {
            try localMetadata.saveHealthEffect(record, scopeId: scope.identifier)
            return true
        } catch {
            state.errorMessage = "Health recording pending · Retry"
            return false
        }
    }

    func resolveHealthAuthorization(
        record: inout WatchHealthEffectRecord,
        scope: OfflineWorkoutScope
    ) async -> Bool {
        var status = healthExecutor.authorizationStatus()
        if status == .notDetermined {
            status = await healthExecutor.requestAuthorization()
        }
        switch status {
        case .authorized:
            return true
        case .denied:
            record.stage = .denied
            record.requiresManualRetry = true
            record.lastErrorCategory = "denied"
            record.updatedAt = now()
            _ = saveHealthRecord(record, scope: scope)
            return false
        case .unavailable:
            record.stage = .unavailable
            record.requiresManualRetry = true
            record.lastErrorCategory = "unavailable"
            record.updatedAt = now()
            _ = saveHealthRecord(record, scope: scope)
            return false
        case .notDetermined:
            applyHealthFailure(
                WatchHealthEffectExecutionError.failed(category: "authorization"),
                to: &record,
                scope: scope
            )
            return false
        }
    }

    func applyHealthFailure(
        _ error: Error,
        to record: inout WatchHealthEffectRecord,
        scope: OfflineWorkoutScope
    ) {
        if let executionError = error as? WatchHealthEffectExecutionError {
            switch executionError {
            case .denied:
                record.stage = .denied
                record.requiresManualRetry = true
            case .unavailable:
                record.stage = .unavailable
                record.requiresManualRetry = true
            case .failed:
                record.stage = .failed
                record.requiresManualRetry = false
            }
            record.lastErrorCategory = executionError.safeCategory
        } else {
            record.stage = .failed
            record.requiresManualRetry = false
            record.lastErrorCategory = "healthkit"
        }
        record.updatedAt = now()
        _ = saveHealthRecord(record, scope: scope)
    }

    func finishExistingHealthEffect(
        _ record: inout WatchHealthEffectRecord,
        snapshot: OfflineWorkoutAttemptSnapshot,
        scope: OfflineWorkoutScope
    ) async {
        record.endedAt = snapshot.attempt.endedAt ?? record.endedAt ?? now()
        record.stage = .finishPending
        record.requiresManualRetry = false
        record.lastErrorCategory = nil
        record.updatedAt = now()
        guard saveHealthRecord(record, scope: scope) else { return }
        await runFinish(record: &record, snapshot: snapshot, scope: scope)
    }

    func runFinish(
        record: inout WatchHealthEffectRecord,
        snapshot: OfflineWorkoutAttemptSnapshot,
        scope: OfflineWorkoutScope
    ) async {
        guard await resolveHealthAuthorization(record: &record, scope: scope) else { return }
        if await healthExecutor.hasRecordedWorkout(workoutId: snapshot.attempt.workoutId) {
            record.stage = .completed
            record.requiresManualRetry = false
            record.lastErrorCategory = nil
            record.updatedAt = now()
            _ = saveHealthRecord(record, scope: scope)
            return
        }
        let endedAt = record.endedAt ?? snapshot.attempt.endedAt ?? now()
        record.endedAt = endedAt
        do {
            try await healthExecutor.finishWorkout(
                workoutId: snapshot.attempt.workoutId,
                startedAt: snapshot.attempt.startedAt,
                endedAt: endedAt
            )
            record.stage = .completed
            record.requiresManualRetry = false
            record.lastErrorCategory = nil
            record.updatedAt = now()
            _ = saveHealthRecord(record, scope: scope)
        } catch {
            applyHealthFailure(error, to: &record, scope: scope)
        }
    }

    func retryActiveHealth(
        snapshot: OfflineWorkoutAttemptSnapshot,
        existing: WatchHealthEffectRecord?,
        scope: OfflineWorkoutScope
    ) async {
        var record = existing ?? WatchHealthEffectRecord(
            attemptId: snapshot.attempt.attemptId,
            workoutId: snapshot.attempt.workoutId,
            stage: .startPending,
            startedAt: snapshot.attempt.startedAt,
            endedAt: nil,
            retryCount: 0,
            requiresManualRetry: false,
            lastErrorCategory: nil,
            updatedAt: now()
        )
        record.stage = .startPending
        record.retryCount += 1
        record.requiresManualRetry = false
        record.lastErrorCategory = nil
        record.updatedAt = now()
        guard saveHealthRecord(record, scope: scope) else { return }
        guard await resolveHealthAuthorization(record: &record, scope: scope) else { return }
        if await healthExecutor.hasRecordedWorkout(workoutId: snapshot.attempt.workoutId) {
            record.stage = .completed
            record.updatedAt = now()
            _ = saveHealthRecord(record, scope: scope)
            return
        }
        do {
            try await healthExecutor.startWorkout(
                workoutId: snapshot.attempt.workoutId,
                startedAt: snapshot.attempt.startedAt
            )
            record.stage = .active
            record.updatedAt = now()
            _ = saveHealthRecord(record, scope: scope)
        } catch {
            applyHealthFailure(error, to: &record, scope: scope)
        }
    }

    func retryCompletedHealth(
        snapshot: OfflineWorkoutAttemptSnapshot,
        existing: WatchHealthEffectRecord?,
        scope: OfflineWorkoutScope
    ) async {
        var record = existing ?? WatchHealthEffectRecord(
            attemptId: snapshot.attempt.attemptId,
            workoutId: snapshot.attempt.workoutId,
            stage: .finishPending,
            startedAt: snapshot.attempt.startedAt,
            endedAt: snapshot.attempt.endedAt ?? now(),
            retryCount: 0,
            requiresManualRetry: false,
            lastErrorCategory: nil,
            updatedAt: now()
        )
        record.endedAt = existing?.endedAt ?? snapshot.attempt.endedAt ?? now()
        record.stage = .finishPending
        record.retryCount += 1
        record.requiresManualRetry = false
        record.lastErrorCategory = nil
        record.updatedAt = now()
        guard saveHealthRecord(record, scope: scope) else { return }
        await runFinish(record: &record, snapshot: snapshot, scope: scope)
    }

    func reconcileActiveHealth(
        _ snapshot: OfflineWorkoutAttemptSnapshot,
        record: WatchHealthEffectRecord?,
        scope: OfflineWorkoutScope
    ) async {
        if let record {
            if record.stage == .failed, record.requiresManualRetry {
                return
            }
            if record.stage == .denied || record.stage == .unavailable || record.stage == .completed {
                return
            }
            if record.stage == .active,
               healthExecutor.isSessionActive(workoutId: snapshot.attempt.workoutId) {
                return
            }
            await beginHealthEffectIfNeeded(for: snapshot, ownsHealth: true)
        } else {
            await beginHealthEffectIfNeeded(for: snapshot, ownsHealth: true)
        }
    }

    func reconcileCompletedHealth(
        _ snapshot: OfflineWorkoutAttemptSnapshot,
        record: WatchHealthEffectRecord?,
        scope: OfflineWorkoutScope
    ) async {
        guard let record else {
            await finishHealthEffectIfNeeded(for: snapshot)
            return
        }
        switch record.stage {
        case .completed, .denied, .unavailable:
            return
        case .failed where record.requiresManualRetry:
            return
        case .active, .startPending, .finishPending, .failed:
            await finishHealthEffectIfNeeded(for: snapshot)
        }
    }
}
