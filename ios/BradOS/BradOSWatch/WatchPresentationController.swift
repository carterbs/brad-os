import Foundation

@MainActor
final class WatchPresentationController: WatchPresentationControlling {
    private let store: (any WatchPresentationStoring)?
    private let calendar: Calendar
    private let locale: Locale
    let clock: () -> Date

    private(set) var snapshot: WatchPresentationSnapshot?
    private var pendingWorkoutContext: WatchWorkoutContext?
    private var pendingLocalAuthority: WatchLocalWorkoutAuthority?
    private var pendingTerminalWorkoutIDs: Set<String> = []
    private var pendingCommit = false

    init(
        store: (any WatchPresentationStoring)? = nil,
        calendar: Calendar = .autoupdatingCurrent,
        locale: Locale = .autoupdatingCurrent,
        clock: @escaping () -> Date = Date.init
    ) {
        if let store {
            self.store = store
        } else {
            self.store = WatchAppGroupPresentationStore()
        }
        self.calendar = calendar
        self.locale = locale
        self.clock = clock
    }

    var planState: WatchPlanRootState? {
        let date = clock()
        return WatchPlanPresentationMapper.makeRootState(
            presentation: resolvePresentation(at: date),
            snapshot: snapshot,
            now: date,
            calendar: calendar,
            locale: locale
        )
    }

    func restore(at now: Date) -> Bool {
        if pendingCommit {
            let committed = commit(snapshot)
            if committed { clearPending() }
            return committed
        }
        guard let store else { return false }
        switch store.read() {
        case .loaded(let loaded):
            let pending = applyPendingState(to: loaded, at: now)
            snapshot = pending.snapshot
            guard pending.didChange else {
                if pending.consumed { clearPending() }
                return false
            }
            let committed = commit(pending.snapshot)
            if committed || pending.consumed { clearPending() }
            return committed
        case .empty:
            snapshot = nil
            return false
        case .corrupt:
            snapshot = nil
            clearPending()
            return store.clear()
        }
    }

    func acceptApplicationContext(_ context: WorkoutApplicationContext, at now: Date) -> Bool {
        let payload = context.watchPresentationPayload
        if payload.isCleared {
            snapshot = nil
            clearPending()
            return commit(nil)
        }
        if let incomingScope = payload.scopeToken,
           let currentScope = snapshot?.scopeToken,
           incomingScope != currentScope {
            clearPending()
        }
        let merged = WatchPresentationMerger.apply(payload, receivedAt: now, to: snapshot)
        let pending = applyPendingState(to: merged.snapshot, at: now)
        var candidate = pending.snapshot
        var didChange = merged.didChange || pending.didChange
        if let active = candidate?.active,
           candidate?.localAuthority?.workoutId == active.workoutId {
            let authorityResult = updatingLocalAuthority(in: candidate, for: active, at: now)
            candidate = authorityResult.snapshot ?? candidate
            didChange = didChange || authorityResult.didChange
        }
        snapshot = candidate
        guard didChange else {
            if pendingCommit {
                let committed = commit(snapshot)
                if committed || pending.consumed { clearPending() }
                return committed
            }
            if pending.consumed { clearPending() }
            return false
        }
        let committed = commit(candidate)
        if committed { clearPending() }
        return committed
    }

    func acceptWorkoutContext(_ context: WatchWorkoutContext, at now: Date) -> Bool {
        pendingWorkoutContext = context
        guard let current = snapshot,
              let active = makeActiveSnapshot(
                  from: context,
                  scope: current.scopeToken,
                  existing: current,
                  at: now
              ) else {
            return false
        }
        let payload = WatchApplicationContextPayload(scopeToken: current.scopeToken, active: active)
        let result = WatchPresentationMerger.apply(payload, receivedAt: now, to: current)
        let merged = result.snapshot ?? current
        let authorityResult = merged.active.map {
            updatingLocalAuthority(in: merged, for: $0, at: now)
        } ?? WatchPresentationMergeResult(snapshot: merged, didChange: false)
        let candidate = authorityResult.snapshot ?? result.snapshot
        let didChange = result.didChange || authorityResult.didChange
        guard didChange else {
            pendingWorkoutContext = nil
            if pendingCommit {
                return commit(snapshot)
            }
            return false
        }
        snapshot = candidate
        let committed = commit(candidate)
        if committed {
            pendingWorkoutContext = nil
            if candidate?.localAuthority?.workoutId == active.workoutId {
                pendingLocalAuthority = nil
            }
        }
        return committed
    }

    func acceptRestTimerSnapshot(_ snapshot: RestTimerSnapshot, at now: Date) -> Bool {
        guard let current = self.snapshot else { return false }
        let payload = WatchApplicationContextPayload(
            scopeToken: current.scopeToken,
            rest: snapshot.watchRestSnapshot
        )
        let result = WatchPresentationMerger.apply(payload, receivedAt: now, to: current)
        guard result.didChange else {
            return pendingCommit ? commit(current) : false
        }
        self.snapshot = result.snapshot
        return commit(result.snapshot)
    }

    func acceptWorkoutElapsedState(_ state: WorkoutElapsedState, at now: Date) -> Bool {
        guard let current = snapshot else { return false }
        let payload = WatchApplicationContextPayload(
            scopeToken: current.scopeToken,
            elapsed: state.watchElapsedSnapshot
        )
        let result = WatchPresentationMerger.apply(payload, receivedAt: now, to: current)
        guard result.didChange else {
            return pendingCommit ? commit(snapshot) : false
        }
        snapshot = result.snapshot
        return commit(result.snapshot)
    }

    func acceptLocalActivity(
        isActive: Bool,
        workoutId: String?,
        startedAt: Date?,
        at now: Date
    ) -> Bool {
        if isActive {
            guard let workoutId, WatchScheduleItemValidator.isValidIdentifier(workoutId) else {
                return false
            }
        }
        let authority = makeLocalAuthority(
            isActive: isActive,
            workoutId: workoutId,
            startedAt: startedAt,
            at: now
        )
        pendingLocalAuthority = authority
        guard let current = snapshot else { return false }
        let result = WatchPresentationMerger.applyingLocalAuthority(authority, to: current, at: now)
        guard result.didChange else {
            pendingLocalAuthority = nil
            if pendingCommit {
                return commit(snapshot)
            }
            return false
        }
        snapshot = result.snapshot
        let committed = commit(result.snapshot)
        if committed { pendingLocalAuthority = nil }
        return committed
    }

    func acceptTerminal(workoutId: String?, at now: Date) -> Bool {
        let resolvedId = workoutId
            ?? snapshot?.active?.workoutId
            ?? snapshot?.elapsed?.workoutId
            ?? pendingLocalAuthority?.workoutId
        if let resolvedId, WatchScheduleItemValidator.isValidIdentifier(resolvedId) {
            pendingTerminalWorkoutIDs.insert(resolvedId)
        }
        if resolvedId == nil || pendingLocalAuthority?.workoutId == resolvedId {
            pendingLocalAuthority = nil
        }
        guard let current = snapshot else { return false }
        let result = applyTerminalEvidence(to: current, at: now)
        snapshot = result.snapshot
        guard result.didChange else {
            pendingTerminalWorkoutIDs.removeAll()
            if pendingCommit {
                return commit(snapshot)
            }
            return false
        }
        let committed = commit(result.snapshot)
        if committed { pendingTerminalWorkoutIDs.removeAll() }
        return committed
    }

    func resolveRoute(_ url: URL, at now: Date) -> WatchRouteResolution? {
        WatchRouteResolutionMapper.resolve(
            url: url,
            snapshot: snapshot,
            now: now,
            calendar: calendar,
            locale: locale
        )
    }

    func resolvePresentation(at date: Date) -> WatchPresentation {
        let context = WatchPresentationReadContext(
            now: date,
            calendar: calendar,
            locale: locale,
            localAuthority: snapshot?.localAuthority
        )
        return WatchPresentationReadModel.resolve(snapshot: snapshot, context: context)
    }

    private func commit(_ newSnapshot: WatchPresentationSnapshot?) -> Bool {
        snapshot = newSnapshot
        guard let store else {
            pendingCommit = true
            return false
        }
        let committed: Bool
        if let newSnapshot {
            committed = store.write(newSnapshot)
        } else {
            committed = store.clear()
        }
        pendingCommit = !committed
        return committed
    }
}

private extension WatchPresentationController {
    struct PendingApplication {
        let snapshot: WatchPresentationSnapshot?
        let didChange: Bool
        let consumed: Bool
    }

    func applyPendingState(to snapshot: WatchPresentationSnapshot?, at now: Date) -> PendingApplication {
        guard let snapshot else {
            return PendingApplication(snapshot: nil, didChange: false, consumed: false)
        }
        var candidate = snapshot
        var didChange = false
        var consumed = false
        if let pendingLocalAuthority {
            let result = WatchPresentationMerger.applyingLocalAuthority(pendingLocalAuthority, to: candidate, at: now)
            candidate = result.snapshot ?? candidate
            didChange = didChange || result.didChange
            consumed = true
        }
        if let pendingWorkoutContext,
           let active = makeActiveSnapshot(
               from: pendingWorkoutContext,
               scope: candidate.scopeToken,
               existing: candidate,
               at: now
           ),
           !pendingTerminalWorkoutIDs.contains(active.workoutId) {
            let payload = WatchApplicationContextPayload(scopeToken: candidate.scopeToken, active: active)
            let result = WatchPresentationMerger.apply(payload, receivedAt: now, to: candidate)
            let merged = result.snapshot ?? candidate
            let authorityResult = merged.active.map {
                updatingLocalAuthority(in: merged, for: $0, at: now)
            } ?? WatchPresentationMergeResult(snapshot: merged, didChange: false)
            candidate = authorityResult.snapshot ?? result.snapshot ?? candidate
            didChange = didChange || result.didChange || authorityResult.didChange
            consumed = true
        }
        if !pendingTerminalWorkoutIDs.isEmpty {
            let result = applyTerminalEvidence(to: candidate, at: now)
            candidate = result.snapshot ?? candidate
            didChange = didChange || result.didChange
            consumed = true
        }
        return PendingApplication(snapshot: candidate, didChange: didChange, consumed: consumed)
    }

    func applyTerminalEvidence(
        to snapshot: WatchPresentationSnapshot?,
        at now: Date
    ) -> WatchPresentationMergeResult {
        guard let snapshot, !pendingTerminalWorkoutIDs.isEmpty else {
            return WatchPresentationMergeResult(snapshot: snapshot, didChange: false)
        }
        var candidate = snapshot
        var didChange = false
        for workoutId in pendingTerminalWorkoutIDs {
            let result = applyTerminal(workoutId: workoutId, to: candidate, at: now)
            candidate = result.snapshot ?? candidate
            didChange = didChange || result.didChange
        }
        if let authority = candidate.localAuthority,
           pendingTerminalWorkoutIDs.contains(authority.workoutId) {
            let cleared = WatchPresentationMerger.applyingLocalAuthority(nil, to: candidate, at: now)
            candidate = cleared.snapshot ?? candidate
            didChange = didChange || cleared.didChange
        }
        return WatchPresentationMergeResult(snapshot: candidate, didChange: didChange)
    }

    func applyTerminal(
        workoutId: String,
        to snapshot: WatchPresentationSnapshot,
        at now: Date
    ) -> WatchPresentationMergeResult {
        if let active = snapshot.active, active.workoutId == workoutId, active.status == .active {
            return applyingTerminal(to: active, workoutId: workoutId, snapshot: snapshot, at: now)
        }
        if let elapsed = snapshot.elapsed,
           elapsed.workoutId == workoutId,
           elapsed.status == .active {
            return applyingTerminal(to: elapsed, snapshot: snapshot, at: now)
        }
        if snapshot.active?.status != .active, snapshot.elapsed?.status != .active {
            return applyingTerminalTombstone(workoutId: workoutId, snapshot: snapshot, at: now)
        }
        return removingTerminalLift(workoutId: workoutId, snapshot: snapshot, at: now)
    }

    func applyingTerminal(
        to active: WatchActiveSnapshot,
        workoutId: String,
        snapshot: WatchPresentationSnapshot,
        at now: Date
    ) -> WatchPresentationMergeResult {
        let ended = makeEndedActive(from: active, at: now)
        let elapsed = WatchElapsedSnapshot(
            workoutId: workoutId,
            startedAt: active.startedAt,
            status: .ended,
            revision: WatchPresentationRevision.next(at: now, after: snapshot.elapsed?.revision ?? 0)
        )
        let payload = WatchApplicationContextPayload(
            scopeToken: snapshot.scopeToken,
            rest: clearedRest(after: snapshot.rest, at: now),
            elapsed: elapsed,
            active: ended
        )
        return WatchPresentationMerger.apply(payload, receivedAt: now, to: snapshot)
    }

    func applyingTerminal(
        to elapsed: WatchElapsedSnapshot,
        snapshot: WatchPresentationSnapshot,
        at now: Date
    ) -> WatchPresentationMergeResult {
        let endedElapsed = WatchElapsedSnapshot(
            workoutId: elapsed.workoutId,
            startedAt: elapsed.startedAt,
            status: .ended,
            revision: WatchPresentationRevision.next(at: now, after: elapsed.revision)
        )
        let payload = WatchApplicationContextPayload(
            scopeToken: snapshot.scopeToken,
            rest: clearedRest(after: snapshot.rest, at: now),
            elapsed: endedElapsed
        )
        let result = WatchPresentationMerger.apply(payload, receivedAt: now, to: snapshot)
        guard let updated = result.snapshot,
              updated.active?.workoutId != elapsed.workoutId else {
            return result
        }
        let removal = removingTerminalLift(workoutId: elapsed.workoutId, snapshot: updated, at: now)
        return WatchPresentationMergeResult(
            snapshot: removal.snapshot ?? updated,
            didChange: result.didChange || removal.didChange
        )
    }

    func applyingTerminalTombstone(
        workoutId: String,
        snapshot: WatchPresentationSnapshot,
        at now: Date
    ) -> WatchPresentationMergeResult {
        let previousRevision = max(snapshot.active?.revision ?? 0, snapshot.elapsed?.revision ?? 0)
        let ended = WatchActiveSnapshot(
            scopeToken: snapshot.scopeToken,
            revision: WatchPresentationRevision.next(at: now, after: previousRevision),
            workoutId: workoutId,
            status: .ended,
            startedAt: nil,
            verifiedAt: now,
            endedAt: now,
            terminalOutcome: .completed,
            isLocallyAuthoritative: true,
            exercise: .unavailable
        )
        let elapsed = WatchElapsedSnapshot(
            workoutId: workoutId, startedAt: nil, status: .ended, revision: ended.revision
        )
        let payload = WatchApplicationContextPayload(
            scopeToken: snapshot.scopeToken,
            rest: clearedRest(after: snapshot.rest, at: now),
            elapsed: elapsed,
            active: ended
        )
        return WatchPresentationMerger.apply(payload, receivedAt: now, to: snapshot)
    }

    func removingTerminalLift(
        workoutId: String,
        snapshot: WatchPresentationSnapshot,
        at now: Date
    ) -> WatchPresentationMergeResult {
        guard let schedule = snapshot.schedule else {
            return WatchPresentationMergeResult(snapshot: snapshot, didChange: false)
        }
        let revision = WatchPresentationRevision.next(at: now, after: schedule.revision)
        let removed = schedule.removingLiftActivity(id: workoutId, revision: revision, generatedAt: now)
        guard removed != schedule else {
            return WatchPresentationMergeResult(snapshot: snapshot, didChange: false)
        }
        let updated = WatchPresentationSnapshot(
            schemaVersion: snapshot.schemaVersion,
            scopeToken: snapshot.scopeToken,
            generatedAt: now,
            schedule: removed,
            active: snapshot.active,
            elapsed: snapshot.elapsed,
            rest: snapshot.rest,
            localAuthority: snapshot.localAuthority,
            dailyGlance: snapshot.dailyGlance
        )
        return WatchPresentationMergeResult(snapshot: updated, didChange: true)
    }

    func clearedRest(after rest: WatchRestSnapshot, at now: Date) -> WatchRestSnapshot {
        WatchRestSnapshot(
            revision: WatchPresentationRevision.next(at: now, after: rest.revision),
            timer: nil
        )
    }

    func updatingLocalAuthority(
        in snapshot: WatchPresentationSnapshot?,
        for active: WatchActiveSnapshot,
        at now: Date
    ) -> WatchPresentationMergeResult {
        guard let snapshot,
              let authority = snapshot.localAuthority,
              authority.workoutId == active.workoutId else {
            return WatchPresentationMergeResult(snapshot: snapshot, didChange: false)
        }
        if active.status == .ended {
            return WatchPresentationMerger.applyingLocalAuthority(nil, to: snapshot, at: now)
        }
        let exercise = active.exercise.progress == .unavailable ? nil : active.exercise
        guard authority.exercise != exercise else {
            return WatchPresentationMergeResult(snapshot: snapshot, didChange: false)
        }
        let updated = WatchLocalWorkoutAuthority(
            workoutId: authority.workoutId,
            startedAt: authority.startedAt ?? active.startedAt,
            isWorkoutActive: true,
            capturedAt: now,
            exercise: exercise
        )
        return WatchPresentationMerger.applyingLocalAuthority(updated, to: snapshot, at: now)
    }

    func makeActiveSnapshot(
        from context: WatchWorkoutContext,
        scope: String,
        existing: WatchPresentationSnapshot?,
        at now: Date
    ) -> WatchActiveSnapshot? {
        let workoutId = context.workoutId ?? existing?.active?.workoutId ?? existing?.elapsed?.workoutId
        guard let workoutId, WatchScheduleItemValidator.isValidIdentifier(workoutId) else { return nil }
        let existingActive = existing?.active?.workoutId == workoutId ? existing?.active : nil
        let elapsed = existing?.elapsed?.workoutId == workoutId ? existing?.elapsed : nil
        let contextElapsed = context.elapsedState
        let previousRevision = max(
            existingActive?.revision ?? 0,
            elapsed?.revision ?? contextElapsed?.revision ?? 0
        )
        return WatchActiveSnapshot(
            scopeToken: scope,
            revision: WatchPresentationRevision.next(at: now, after: previousRevision),
            workoutId: workoutId,
            status: .active,
            startedAt: elapsed?.startedAt ?? contextElapsed?.startedAt ?? existingActive?.startedAt,
            verifiedAt: now,
            isLocallyAuthoritative: false,
            dayName: context.dayName,
            exercise: makeExerciseSnapshot(from: context)
        )
    }

    func makeExerciseSnapshot(from context: WatchWorkoutContext) -> WatchActiveExerciseSnapshot {
        let allSets = context.exercises.flatMap(\.sets)
        guard !allSets.isEmpty else { return .unavailable }
        if let exercise = context.exercises.first(where: { exercise in
            exercise.sets.contains(where: { $0.status == "pending" })
        }), let setIndex = exercise.sets.firstIndex(where: { $0.status == "pending" }) {
            let set = exercise.sets[setIndex]
            return WatchActiveExerciseSnapshot(
                progress: .pendingSet,
                exerciseId: exercise.exerciseId,
                exerciseName: exercise.name,
                nextSetId: set.setId,
                nextSetNumber: setIndex + 1,
                totalSets: exercise.totalSets > 0 ? exercise.totalSets : exercise.sets.count
            )
        }
        let lastExercise = context.exercises.last
        return WatchActiveExerciseSnapshot(
            progress: .allSetsFinished,
            exerciseId: lastExercise?.exerciseId,
            exerciseName: lastExercise?.name,
            nextSetId: nil,
            nextSetNumber: nil,
            totalSets: lastExercise?.totalSets
        )
    }

    func makeLocalAuthority(
        isActive: Bool,
        workoutId: String?,
        startedAt: Date?,
        at now: Date
    ) -> WatchLocalWorkoutAuthority? {
        guard isActive, let workoutId, WatchScheduleItemValidator.isValidIdentifier(workoutId) else {
            return nil
        }
        let exercise = snapshot?.active?.workoutId == workoutId ? snapshot?.active?.exercise : nil
        return WatchLocalWorkoutAuthority(
            workoutId: workoutId,
            startedAt: startedAt,
            isWorkoutActive: true,
            capturedAt: now,
            exercise: exercise
        )
    }

    func makeEndedActive(from active: WatchActiveSnapshot, at now: Date) -> WatchActiveSnapshot {
        WatchActiveSnapshot(
            scopeToken: active.scopeToken,
            revision: WatchPresentationRevision.next(at: now, after: active.revision),
            workoutId: active.workoutId,
            status: .ended,
            startedAt: active.startedAt,
            verifiedAt: now,
            endedAt: now,
            terminalOutcome: .completed,
            isLocallyAuthoritative: true,
            dayName: active.dayName,
            exercise: .unavailable,
            completedExerciseId: nil,
            completedSetNumber: nil,
            restGeneration: nil
        )
    }

    func clearPending() {
        pendingWorkoutContext = nil
        pendingLocalAuthority = nil
        pendingTerminalWorkoutIDs.removeAll()
    }
}
