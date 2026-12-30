import WatchConnectivity
import Foundation

// MARK: - Workout Context

extension WorkoutManager {

    /// Apply an exercise update from iPhone (set logged/skipped)
    func applyExerciseUpdate(_ update: WatchExerciseUpdate) {
        guard var context = workoutContext,
              let workoutId = context.workoutId,
              isActiveWorkoutIdentity(workoutId) else { return }

        if let exerciseIndex = context.exercises.firstIndex(where: { $0.exerciseId == update.exerciseId }) {
            context.exercises[exerciseIndex].completedSets = update.completedSets

            if let setIndex = context.exercises[exerciseIndex].sets.firstIndex(where: { $0.setId == update.setId }) {
                context.exercises[exerciseIndex].sets[setIndex].status = update.newStatus
            }

            workoutContext = context
            currentExerciseIndex = findCurrentExerciseIndex(in: context)
            let committed = presentationController?.acceptWorkoutContext(context, at: Date()) ?? false
            syncPresentationState(reload: committed)
        }
    }

    /// Apply only newer iPhone snapshots. The persisted tombstone clears stale timers after reconnects.
    @discardableResult
    func handleRestTimerSnapshot(_ snapshot: RestTimerSnapshot, publish: Bool = true) -> Bool {
        let latest = RestTimerSnapshotReducer.apply(snapshot, to: restTimerSnapshot)
        guard latest != restTimerSnapshot else {
            restTimerNow = Date()
            return false
        }

        restTimerSnapshot = latest
        persistRestTimerSnapshot(latest)
        restTimerNow = Date()
        if latest.timer == nil {
            stopRestTimerTicker()
        } else {
            startRestTimerTicker()
        }
        recordRestTimerSyncCompleted()
        if publish {
            let committed = presentationController?.acceptRestTimerSnapshot(latest, at: Date()) ?? false
            syncPresentationState(reload: committed)
        }
        return true
    }

    func handleApplicationContext(_ context: WorkoutApplicationContext, at now: Date = Date()) {
        handleRestTimerSnapshot(context.restTimerSnapshot, publish: false)
        if let workoutElapsedState = context.workoutElapsedState {
            handleWorkoutElapsedState(workoutElapsedState, publish: false, at: now)
        }
        let committed = presentationController?.acceptApplicationContext(context, at: now) ?? false
        syncPresentationState(reload: committed)
    }

    @discardableResult
    func handleWorkoutElapsedState(
        _ state: WorkoutElapsedState,
        publish: Bool = true,
        at now: Date = Date()
    ) -> Bool {
        let latest = WorkoutElapsedStateReducer.apply(state, to: workoutElapsedState)
        workoutElapsedNow = now
        guard latest != workoutElapsedState else { return false }

        let finishedCurrentWorkout = !latest.isActive && workoutElapsedState?.workoutId == latest.workoutId
        workoutElapsedState = latest
        if !latest.isActive || (workoutContext?.workoutId != nil && workoutContext?.workoutId != latest.workoutId) {
            workoutContext = nil
            currentExerciseIndex = 0
        }
        persistWorkoutElapsedState(latest)
        if latest.isActive, latest.startedAt != nil {
            startWorkoutElapsedTicker()
        } else {
            stopWorkoutElapsedTicker()
        }
        if finishedCurrentWorkout, isWorkoutActive, offlineState.activeAttemptId == nil {
            Task { _ = try? await endWorkout() }
        }
        if publish {
            let committed = presentationController?.acceptWorkoutElapsedState(latest, at: now) ?? false
            syncPresentationState(reload: committed)
        }
        return true
    }

    func reconcileWorkoutElapsedState() {
        if let data = UserDefaults.standard.data(forKey: workoutElapsedStorageKey),
           let persisted = try? JSONDecoder().decode(WorkoutElapsedState.self, from: data) {
            handleWorkoutElapsedState(persisted)
        } else {
            workoutElapsedNow = Date()
            if workoutElapsedState?.isActive == true, workoutElapsedState?.startedAt != nil {
                startWorkoutElapsedTicker()
            }
        }
    }

    var formattedWorkoutElapsedTime: String? {
        workoutElapsedState?.formattedElapsedTime(at: workoutElapsedNow)
    }

    private var finishableWorkoutId: String? {
        guard let context = workoutContext,
              let workoutId = context.workoutId,
              isConfirmedActiveWorkout(workoutId),
              activeWorkoutPresentation?.progress == .allSetsFinished else { return nil }
        let sets = context.exercises.flatMap(\.sets)
        return !sets.isEmpty && sets.allSatisfy { $0.status == "completed" || $0.status == "skipped" }
            ? workoutId
            : nil
    }

    var canCompleteWorkout: Bool { finishableWorkoutId != nil }

    func requestWorkoutCompletion() {
        guard !isCompletingWorkout, let workoutId = finishableWorkoutId else { return }
        guard let session = wcSession, session.activationState == .activated, session.isReachable else {
            workoutCompletionError = "Bring your iPhone nearby and try again."
            return
        }

        isCompletingWorkout = true
        session.sendMessage(
            [WCMessageKey.completeWorkoutRequest: workoutId],
            replyHandler: { [weak self] reply in
                let success = reply["success"] as? Bool == true
                let data = reply[WCMessageKey.applicationState] as? Data
                let error = reply["error"] as? String
                Task { @MainActor in
                    guard let self else { return }
                    self.isCompletingWorkout = false
                    if !success {
                        self.workoutCompletionError = error ?? "Open Brad OS on your iPhone and try again."
                    } else if let data {
                        self.handleApplicationStateMessage([WCMessageKey.applicationState: data])
                    } else {
                        self.requestRestTimerSnapshot()
                    }
                }
            },
            errorHandler: { [weak self] _ in
                Task { @MainActor in
                    self?.isCompletingWorkout = false
                    self?.workoutCompletionError = "Couldn't reach Brad OS on your iPhone. Try again."
                    self?.recordConnectivityFailure(operation: .delivery)
                }
            }
        )
    }

    /// Send a set log request to iPhone
    func requestSetLog(setId: String, exerciseId: String) {
        guard let session = wcSession,
              session.isReachable,
              canRequestSetLog(setId: setId, exerciseId: exerciseId),
              let workoutId = workoutContext?.workoutId else { return }

        let request = WatchSetLogRequest(workoutId: workoutId, setId: setId, exerciseId: exerciseId)

        do {
            let data = try JSONEncoder().encode(request)
            let message: [String: Any] = [WCMessageKey.setLogRequest: data]
            session.sendMessage(message, replyHandler: nil, errorHandler: { [weak self] error in
                #if DEBUG
                print("[WorkoutManager] Failed to send set log request: \(error)")
                #endif
                Task { @MainActor in
                    self?.recordConnectivityFailure(operation: .delivery)
                }
            })
        } catch {
            #if DEBUG
            print("[WorkoutManager] Failed to encode set log request: \(error)")
            #endif
        }
    }

    func canRequestSetLog(setId: String, exerciseId: String) -> Bool {
        guard let context = workoutContext,
              let workoutId = context.workoutId,
              isConfirmedActiveWorkout(workoutId),
              let active = activeWorkoutPresentation,
              active.progress == .pendingSet,
              active.exerciseId == exerciseId,
              active.nextSetId == setId else { return false }
        return context.exercises.contains { exercise in
            exercise.exerciseId == exerciseId
                && exercise.sets.contains { $0.setId == setId && $0.status == "pending" }
        }
    }

    /// Find the index of the first exercise with pending sets
    func findCurrentExerciseIndex(in context: WatchWorkoutContext) -> Int {
        for (index, exercise) in context.exercises.enumerated()
        where exercise.sets.contains(where: { $0.status == "pending" }) {
            return index
        }
        return max(0, context.exercises.count - 1)
    }

    func reconcileRestTimer() {
        guard let data = UserDefaults.standard.data(forKey: restTimerStorageKey),
              let persisted = try? JSONDecoder().decode(RestTimerSnapshot.self, from: data) else {
            restTimerNow = Date()
            return
        }

        let latest = RestTimerSnapshotReducer.apply(persisted, to: restTimerSnapshot)
        let changed = latest != restTimerSnapshot
        restTimerSnapshot = latest
        restTimerNow = Date()
        if latest.timer == nil {
            stopRestTimerTicker()
        } else {
            startRestTimerTicker()
        }
        if changed {
            let committed = presentationController?.acceptRestTimerSnapshot(latest, at: Date()) ?? false
            syncPresentationState(reload: committed)
        }
    }

    func reconcilePresentation() {
        let committed = presentationController?.restore(at: Date()) ?? false
        syncPresentationState(reload: committed)
    }

    func resolveWatchRoute(_ url: URL) -> WatchRouteResolution? {
        let resolution = presentationController?.resolveRoute(url, at: Date())
        syncPresentationState(reload: false)
        return resolution
    }

    @discardableResult
    func handleRestTimerSyncReply(_ reply: [String: Any], at now: Date = Date()) -> Bool {
        var handled = false
        var appliedApplicationState = false
        if let data = reply[WCMessageKey.applicationState] as? Data,
           let context = try? JSONDecoder().decode(WorkoutApplicationContext.self, from: data) {
            handleApplicationContext(context, at: now)
            handled = true
            appliedApplicationState = true
        }
        if let data = reply[WCMessageKey.workoutContext] as? Data,
           let context = try? JSONDecoder().decode(WatchWorkoutContext.self, from: data) {
            handled = acceptCurrentWorkoutContext(context, at: now) || handled
        }
        if !appliedApplicationState,
           let data = reply[WCMessageKey.restTimerEvent] as? Data,
           let snapshot = try? JSONDecoder().decode(RestTimerSnapshot.self, from: data) {
            handleRestTimerSnapshot(snapshot)
            handled = true
        }
        if !handled {
            recordRestTimerSyncFailed(errorType: .decoding)
        }
        return handled
    }

    func requestRestTimerSnapshot() {
        guard let session = wcSession, session.isReachable else { return }
        session.sendMessage(
            ["restTimerSyncRequest": true],
            replyHandler: { [weak self] reply in
                let applicationData = reply[WCMessageKey.applicationState] as? Data
                let contextData = reply[WCMessageKey.workoutContext] as? Data
                let restData = reply[WCMessageKey.restTimerEvent] as? Data
                Task { @MainActor in
                    var payload: [String: Any] = [:]
                    if let applicationData {
                        payload[WCMessageKey.applicationState] = applicationData
                    }
                    if let contextData {
                        payload[WCMessageKey.workoutContext] = contextData
                    }
                    if let restData {
                        payload[WCMessageKey.restTimerEvent] = restData
                    }
                    self?.handleRestTimerSyncReply(payload)
                }
            },
            errorHandler: { [weak self] _ in
                Task { @MainActor in
                    self?.recordRestTimerSyncFailed(errorType: .network)
                    self?.recordConnectivityFailure(operation: .delivery)
                }
            }
        )
    }

    @discardableResult
    func acceptCurrentWorkoutContext(
        _ context: WatchWorkoutContext,
        at now: Date = Date()
    ) -> Bool {
        let providedId: String?
        if let rawId = context.workoutId {
            guard let validId = normalizedWorkoutId(rawId) else { return false }
            providedId = validId
        } else {
            providedId = nil
        }
        if let providedId,
           !matchesCurrentWorkoutIdentity(providedId, incomingElapsed: context.elapsedState) {
            return false
        }
        if let incomingElapsed = context.elapsedState,
           let providedId,
           incomingElapsed.workoutId != providedId {
            return false
        }
        if let incomingElapsed = context.elapsedState,
           let currentElapsed = workoutElapsedState,
           currentElapsed.isActive,
           currentElapsed.workoutId == incomingElapsed.workoutId,
           incomingElapsed.revision < currentElapsed.revision {
            return false
        }

        var publishedElapsed = false
        if let incomingElapsed = context.elapsedState {
            _ = handleWorkoutElapsedState(incomingElapsed, publish: false, at: now)
            guard let currentElapsed = workoutElapsedState,
                  currentElapsed.isActive,
                  currentElapsed.workoutId == incomingElapsed.workoutId else {
                publishedElapsed = publishElapsedState(workoutElapsedState, at: now)
                syncPresentationState(reload: publishedElapsed)
                return false
            }
            publishedElapsed = publishElapsedState(currentElapsed, at: now)
        }

        guard let workoutId = providedId
                ?? workoutElapsedState?.workoutId
                ?? activeWorkoutPresentation?.workoutId,
              watchesCurrentWorkoutId(workoutId) else { return false }
        var accepted = context
        accepted.workoutId = workoutId
        workoutContext = accepted
        currentExerciseIndex = findCurrentExerciseIndex(in: accepted)
        let contextCommitted = presentationController?.acceptWorkoutContext(accepted, at: now) ?? false
        syncPresentationState(reload: publishedElapsed || contextCommitted)
        guard isActiveWorkoutIdentity(workoutId) else {
            clearWorkoutContext()
            return false
        }
        return true
    }

    func reconcileWorkoutContextAuthority() {
        guard let context = workoutContext else { return }
        if let workoutId = context.workoutId {
            guard isActiveWorkoutIdentity(workoutId) else {
                clearWorkoutContext()
                return
            }
            return
        }
        if activeWorkoutAuthority == nil, isWorkoutActive { return }
        clearWorkoutContext()
    }

    private func matchesCurrentWorkoutIdentity(
        _ workoutId: String,
        incomingElapsed: WorkoutElapsedState?
    ) -> Bool {
        if let currentElapsed = workoutElapsedState,
           currentElapsed.isActive,
           currentElapsed.workoutId != workoutId {
            return supersedesCurrentActive(incomingElapsed, workoutId: workoutId, startedAt: currentElapsed.startedAt, revision: currentElapsed.revision)
        }
        if let active = activeWorkoutPresentation, active.workoutId != workoutId {
            return supersedesCurrentActive(incomingElapsed, workoutId: workoutId, startedAt: active.startedAt, revision: active.activeRevision)
        }
        if case .some(.ended(let endedId)) = activeWorkoutAuthority, endedId == workoutId {
            return false
        }
        return true
    }

    private func supersedesCurrentActive(
        _ incoming: WorkoutElapsedState?,
        workoutId: String,
        startedAt: Date?,
        revision: UInt64
    ) -> Bool {
        guard let incoming, incoming.isActive, incoming.workoutId == workoutId else { return false }
        if let incomingStart = incoming.startedAt, let currentStart = startedAt {
            return incomingStart >= currentStart
        }
        return incoming.revision > revision
    }

    private func watchesCurrentWorkoutId(_ workoutId: String) -> Bool {
        if let currentElapsed = workoutElapsedState {
            guard currentElapsed.isActive, currentElapsed.workoutId == workoutId else { return false }
        }
        if let active = activeWorkoutPresentation, active.workoutId != workoutId {
            return false
        }
        if case .some(.ended(let endedId)) = activeWorkoutAuthority, endedId == workoutId {
            return false
        }
        return workoutElapsedState != nil || activeWorkoutPresentation != nil || isWorkoutActive
    }

    private func publishElapsedState(_ state: WorkoutElapsedState?, at now: Date) -> Bool {
        guard let state else { return false }
        return presentationController?.acceptWorkoutElapsedState(state, at: now) ?? false
    }

    private func isActiveWorkoutIdentity(_ workoutId: String) -> Bool {
        if let authority = activeWorkoutAuthority {
            switch authority {
            case .confirmed(let active):
                guard active.workoutId == workoutId else { return false }
            case .uncertain, .ended, .inactive:
                return false
            }
        }
        if let elapsed = workoutElapsedState {
            return elapsed.isActive && elapsed.workoutId == workoutId
        }
        return isWorkoutActive
    }

    private func isConfirmedActiveWorkout(_ workoutId: String) -> Bool {
        guard let active = activeWorkoutPresentation,
              active.isConfirmed,
              active.workoutId == workoutId else { return false }
        if let elapsed = workoutElapsedState {
            guard elapsed.isActive, elapsed.workoutId == workoutId else { return false }
            if let activeStart = active.startedAt,
               let elapsedStart = elapsed.startedAt,
               activeStart != elapsedStart {
                return false
            }
        }
        return true
    }

    private func normalizedWorkoutId(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              WatchScheduleItemValidator.isValidIdentifier(trimmed) else { return nil }
        return trimmed
    }

    private func clearWorkoutContext() {
        if workoutContext != nil {
            workoutContext = nil
        }
        if currentExerciseIndex != 0 {
            currentExerciseIndex = 0
        }
    }

    private func persistRestTimerSnapshot(_ snapshot: RestTimerSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        UserDefaults.standard.set(data, forKey: restTimerStorageKey)
    }

    private func startRestTimerTicker() {
        restTimer?.invalidate()
        restTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.restTimerNow = Date()
            }
        }
    }

    private func stopRestTimerTicker() {
        restTimer?.invalidate()
        restTimer = nil
    }

    private func persistWorkoutElapsedState(_ state: WorkoutElapsedState) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        UserDefaults.standard.set(data, forKey: workoutElapsedStorageKey)
    }

    private func startWorkoutElapsedTicker() {
        workoutElapsedTimer?.invalidate()
        workoutElapsedNow = Date()
        workoutElapsedTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.workoutElapsedNow = Date()
                self?.reconcileWorkoutContextAuthority()
            }
        }
    }

    private func stopWorkoutElapsedTicker() {
        workoutElapsedTimer?.invalidate()
        workoutElapsedTimer = nil
    }
}

// MARK: - Timer

extension WorkoutManager {

    func startElapsedTimer() {
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, let startDate = self.startDate else { return }
                self.elapsedTime = Date().timeIntervalSince(startDate)
            }
        }
    }

    func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
    }

    /// Format elapsed time as MM:SS
    var formattedElapsedTime: String {
        let minutes = Int(elapsedTime) / 60
        let seconds = Int(elapsedTime) % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

// MARK: - iPhone Communication

extension WorkoutManager {

    func sendStateToiPhone() {
        guard let session = wcSession, session.isReachable else { return }

        let message: [String: Any] = [
            "isWorkoutActive": isWorkoutActive,
            "heartRate": heartRate
        ]

        session.sendMessage(message, replyHandler: nil, errorHandler: { [weak self] error in
            #if DEBUG
            print("[WorkoutManager] Failed to send state to iPhone: \(error)")
            #endif
            Task { @MainActor in
                self?.recordConnectivityFailure(operation: .delivery)
            }
        })
    }

    func sendSummaryToiPhone(_ summary: WatchWorkoutSummary) {
        guard let session = wcSession else { return }

        do {
            let summaryData = try JSONEncoder().encode(summary)
            let message: [String: Any] = [
                "summary": summaryData,
                "isWorkoutActive": false
            ]

            if session.isReachable {
                session.sendMessage(message, replyHandler: nil, errorHandler: { [weak self] error in
                    #if DEBUG
                    print("[WorkoutManager] Failed to send summary to iPhone: \(error)")
                    #endif
                    Task { @MainActor in
                        self?.recordConnectivityFailure(operation: .delivery)
                    }
                })
            } else {
                session.transferUserInfo(message)
            }
        } catch {
            #if DEBUG
            print("[WorkoutManager] Failed to encode summary: \(error)")
            #endif
        }
    }
}
